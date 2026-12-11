defmodule Tokengate.Credits do
  @moduledoc """
  Resolución del gasto por sujeto: **límite mensual + top-ups**.

  Reemplaza al modelo de suscripciones. Cada request autenticado resuelve su
  crédito contra el sujeto que lo paga:

    * **usuario** — límite propio (`users.monthly_spend_limit_usd`) o, si no
      define el suyo, el de su perfil de límites; `unlimited_spend` (propio o heredado del
      perfil de límites) lo exime del tope; sus top-ups son el segundo camino de gasto.
    * **servicio** — límite propio (`services.monthly_spend_limit_usd`) con su
      `unlimited_spend`, más sus top-ups.

  ## Semántica de nulos y ceros (el único lugar donde se decide)

  | estado | significado |
  |---|---|
  | `monthly_spend_limit_usd IS NULL` | **sin límite propio**: el usuario hereda el de su perfil de límites; un perfil de límites/servicio sin límite no deja gastar salvo top-ups |
  | `monthly_spend_limit_usd = 0` | **cero**: no hay límite disponible (jamás «ilimitado») |
  | `monthly_spend_limit_usd > 0` | límite mensual del sujeto, en USD |
  | `unlimited_spend = true` | único camino a ilimitado; gana sobre límite y top-ups |

  El **ciclo** es el mes calendario UTC. No hay `reset_day` (era del modelo viejo).

  ## Orden de drenado

  El límite primero; agotado (o en cero/ausente), se drena el top-up que
  **expira antes** (`Credits.Topups.draining_order/1`, `NULLS LAST`).
  """

  import Ecto.Query

  alias Tokengate.Accounts.{Group, GroupMember, Service, User}
  alias Tokengate.Credits.{Topup, Topups}
  alias Tokengate.Metrics.{ConsumptionCounter, ConsumptionCounters, DashboardCache}

  @stats_timeout 120_000

  # Whole-table credit aggregates (spend / limit spend / top-ups, all users)
  # are shared by every page of the admin listings, so one computation per
  # window answers any search, sort or page change. Same TTL as the spend maps
  # already cached for those pages.
  @credit_aggregates_ttl_ms 5_000
  @credit_aggregates_key {:credit_user_aggregates}

  # Same convention as Logs/Metrics.StatsQueries: aggregates that span every
  # partition of request_logs get the analytics timeout, not the default 15s.
  defp stats_timeout,
    do: Application.get_env(:tokengate, :stats_query_timeout_ms, @stats_timeout)

  # Caller-supplied per-read timeout (a page that must degrade fast) overrides
  # the module default; `nil` keeps the analytics timeout. The default is left
  # untouched on purpose: `@stats_timeout` is shared by the Users page and the
  # nightly budgets read, which still want the long budget.
  defp stats_timeout(nil), do: stats_timeout()
  defp stats_timeout(ms) when is_integer(ms), do: ms

  alias Tokengate.Logs.RequestLog
  alias Tokengate.Repo

  # ---------------------------------------------------------------------------
  # Límite efectivo
  # ---------------------------------------------------------------------------

  @typedoc """
  Límite de gasto efectivo: `limit_usd` nil con `unlimited?: false` ⇒ sin
  límite y solo top-ups; `source` dice de dónde salió (`nil` = de nadie).
  """
  @type limit :: %{limit_usd: Decimal.t() | nil, unlimited?: boolean(), source: atom() | nil}

  @doc """
  Límite efectivo del miembro: el suyo si lo define, si no el del perfil de límites.
  """
  @spec user_limit(GroupMember.t()) :: limit()
  def user_limit(%GroupMember{} = member) do
    member = Repo.preload(member, [:user, :group])
    user_limit(member.user, member.group)
  end

  @spec user_limit(User.t(), Group.t() | nil) :: limit()
  def user_limit(%User{} = user, group) do
    cond do
      user.unlimited_spend ->
        %{limit_usd: nil, unlimited?: true, source: :user}

      not is_nil(user.monthly_spend_limit_usd) ->
        %{limit_usd: user.monthly_spend_limit_usd, unlimited?: false, source: :user}

      group && group.unlimited_spend ->
        %{limit_usd: nil, unlimited?: true, source: :group}

      group && not is_nil(group.monthly_spend_limit_usd) ->
        %{limit_usd: group.monthly_spend_limit_usd, unlimited?: false, source: :group}

      true ->
        %{limit_usd: nil, unlimited?: false, source: nil}
    end
  end

  @doc "Límite efectivo del servicio: el propio (no hereda de nadie)."
  @spec service_limit(Service.t()) :: limit()
  def service_limit(%Service{} = service) do
    case {service.monthly_spend_limit_usd, service.unlimited_spend} do
      {_, true} -> %{limit_usd: nil, unlimited?: true, source: :service}
      {limit, false} -> %{limit_usd: limit, unlimited?: false, source: :service}
    end
  end

  # ---------------------------------------------------------------------------
  # Plan de gasto (lo que el Manager reserva)
  # ---------------------------------------------------------------------------

  @typedoc """
  Plan de gasto de un sujeto: límite efectivo + top-ups vigentes en orden de
  drenado. Es lo que el pre-flight del proxy entrega al Manager.
  """
  @type plan :: %{
          subject: subject(),
          limit_usd: Decimal.t() | nil,
          unlimited?: boolean(),
          topups: [Tokengate.Credits.Topup.t()]
        }

  @type subject :: {:user, term()} | {:service, term()}

  @doc """
  Plan de gasto de un miembro (usuario, o el servicio detrás de un
  virtual member).
  """
  @spec plan(GroupMember.t() | Service.t()) :: plan()
  def plan(%Service{} = service) do
    limit = service_limit(service)

    %{
      subject: {:service, service.id},
      limit_usd: limit.limit_usd,
      unlimited?: limit.unlimited?,
      topups: Topups.draining_order({:service, service.id})
    }
  end

  def plan(%GroupMember{service_name: name} = member) when is_binary(name) do
    case Repo.get(Service, member.id) do
      %Service{} = service -> plan(service)
      nil -> plan_for_user(member.user_id)
    end
  end

  def plan(%GroupMember{user_id: user_id} = member) do
    member = Repo.preload(member, [:user, :group])
    limit = user_limit(member.user, member.group)

    %{
      subject: {:user, user_id},
      limit_usd: limit.limit_usd,
      unlimited?: limit.unlimited?,
      topups: Topups.draining_order({:user, user_id})
    }
  end

  defp plan_for_user(user_id) do
    user = Repo.get(User, user_id)
    group = group_for_user(user_id)

    limit =
      if user,
        do: user_limit(user, group),
        else: %{limit_usd: nil, unlimited?: false, source: nil}

    %{
      subject: {:user, user_id},
      limit_usd: limit.limit_usd,
      unlimited?: limit.unlimited?,
      topups: Topups.draining_order({:user, user_id})
    }
  end

  # ---------------------------------------------------------------------------
  # Gasto (verdad durable: request_logs)
  # ---------------------------------------------------------------------------

  @doc """
  Gasto del ciclo vigente (mes calendario UTC) del sujeto, desde los logs.
  """
  @spec monthly_spend_usd(subject()) :: Decimal.t()
  def monthly_spend_usd(subject) do
    subject
    |> spend_query(nil)
    |> select([rl], fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
    |> Repo.one()
    |> Decimal.new()
  end

  @doc """
  Gasto del sujeto **debitado al límite** (los logs sin top-up). Es el consumo
  que cuenta contra `monthly_spend_limit_usd`.
  """
  @spec spend_debited_to_limit(subject(), DateTime.t() | nil) :: Decimal.t()
  def spend_debited_to_limit(subject, from \\ nil) do
    subject
    |> spend_query(from)
    |> where([rl], is_nil(rl.credit_topup_id))
    |> select([rl], fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
    |> Repo.one()
    |> Decimal.new()
  end

  @doc """
  Gasto de varios sujetos en una query por tipo: `%{subject => usd}`.

  `opts[:only_limit]` cuenta solo lo **debitado al límite** (logs sin top-up),
  que es lo que consume `monthly_spend_limit_usd`. Los sujetos ausentes del
  resultado gastaron 0.
  """
  def spend_by_subjects(subjects, opts \\ []) do
    users = for {:user, id} <- subjects, do: id
    services = for {:service, id} <- subjects, do: id
    only_limit = Keyword.get(opts, :only_limit, false)
    populated? = counters_populated?(users, services)

    user_spend = spend_grouped_users(users, only_limit, populated?)
    service_spend = spend_grouped_services(services, only_limit, populated?)

    Map.new(subjects, fn
      {:user, id} = subject -> {subject, Map.get(user_spend, id, Decimal.new(0))}
      {:service, id} = subject -> {subject, Map.get(service_spend, id, Decimal.new(0))}
    end)
  end

  @doc """
  Spend and limit-debited spend for multiple subjects in ONE query per subject type
  using `FILTER (WHERE credit_topup_id IS NULL)`.

  Returns `%{spend: %{subject => Decimal.t()}, limit_spend: %{subject => Decimal.t()}}`.
  """
  def spend_and_limit_by_subjects(subjects, opts \\ []) when is_list(subjects) do
    users = for {:user, id} <- subjects, do: id
    services = for {:service, id} <- subjects, do: id
    populated? = counters_populated?(users, services)
    timeout = Keyword.get(opts, :timeout)

    {user_spend, user_limit} = spend_and_limit_grouped_users(users, populated?, timeout)
    {svc_spend, svc_limit} = spend_and_limit_grouped_services(services, populated?, timeout)

    spend =
      Map.new(subjects, fn
        {:user, id} = s -> {s, Map.get(user_spend, id, Decimal.new(0))}
        {:service, id} = s -> {s, Map.get(svc_spend, id, Decimal.new(0))}
      end)

    limit_spend =
      Map.new(subjects, fn
        {:user, id} = s -> {s, Map.get(user_limit, id, Decimal.new(0))}
        {:service, id} = s -> {s, Map.get(svc_limit, id, Decimal.new(0))}
      end)

    %{spend: spend, limit_spend: limit_spend}
  end

  defp spend_and_limit_for_subject({:user, id}) do
    {spend, limit} = spend_and_limit_grouped_users([id], counters_populated?(), nil)
    {Map.get(spend, id, Decimal.new(0)), Map.get(limit, id, Decimal.new(0))}
  end

  defp spend_and_limit_for_subject({:service, id}) do
    {spend, limit} = spend_and_limit_grouped_services([id], counters_populated?(), nil)
    {Map.get(spend, id, Decimal.new(0)), Map.get(limit, id, Decimal.new(0))}
  end

  defp spend_and_limit_grouped_users([], _populated?, _timeout), do: {%{}, %{}}

  defp spend_and_limit_grouped_users(user_ids, populated?, timeout),
    do: spend_and_limit(:user, user_ids, populated?, timeout)

  defp spend_and_limit_grouped_services([], _populated?, _timeout), do: {%{}, %{}}

  defp spend_and_limit_grouped_services(service_ids, populated?, timeout),
    do: spend_and_limit(:service, service_ids, populated?, timeout)

  # ---------------------------------------------------------------------------
  # Lectura del mes en curso por sujeto
  #
  # Los agregados por sujeto se leen de `consumption_counters` (un renglón por
  # sujeto por día UTC) y sólo caen a `request_logs` mientras los contadores no
  # estén poblados. El motivo es de acceso, no de semántica: `request_logs` está
  # particionada por DÍA y `inserted_at >= inicio de mes` cubre el 100% de cada
  # partición, así que con `user_id = ANY($1)` de más de un puñado de llaves el
  # planner abandona el índice covering y hace seq scan de ~25 particiones. El
  # costo quedaba atado a lo que llevas del mes, no a lo que gastaron esos
  # sujetos: 105 ms para una página de 25 usuarios y 149 ms para el listado
  # completo (2M filas, medido), contra 0.24 ms y 1.18 ms leyendo contadores.
  #
  # Los contadores los mantiene el trigger `request_logs_consumption_counters`
  # en la misma transacción del insert, en micro-USD (`numeric(12,6)` cabe
  # exacto en `ROUND(usd * 1_000_000)`), así que la suma reconcilia al
  # micro-dólar con `SUM(provider_cost_usd)`. `ConsumptionCounters.populated?/0`
  # es el mismo guard que ya usa `Logs.total_spend_by_user/0`.
  # ---------------------------------------------------------------------------

  # El veredicto de los contadores se resuelve UNA vez por lectura y se pasa
  # hacia abajo: la página de servicios pregunta por las dos mitades (usuarios y
  # servicios) y antes pagaba un `EXISTS` idéntico por cada una. Sin sujetos no
  # hay nada que agregar, así que tampoco se pregunta (una lista vacía no debe
  # costar una query).
  #
  # `ConsumptionCounters.populated?/0` memoiza su veredicto con TTL corto, así
  # que incluso los caminos que preguntan por su cuenta (una llamada suelta a
  # `spend_by_subjects/2`) no repiten el `EXISTS` dentro de la misma carga.
  defp counters_populated? do
    ConsumptionCounters.populated?()
  end

  defp counters_populated?([], []), do: false
  defp counters_populated?(_users, _services), do: counters_populated?()

  defp spend_and_limit(kind, scope, populated?, timeout \\ nil) do
    if populated? do
      spend_and_limit_from_counters(kind, scope, timeout)
    else
      spend_and_limit_from_logs(kind, scope, timeout)
    end
  end

  # `scope` es la lista de ids del sujeto, o `:all` para todo el que tenga
  # bucket en el mes (el agregado org-wide de los listados).
  defp spend_and_limit_from_counters(kind, scope, timeout) do
    column = subject_field(kind)
    from_day = month_start_date()

    query =
      from(c in ConsumptionCounter,
        where: c.day >= ^from_day,
        group_by: field(c, ^column),
        select:
          {field(c, ^column), fragment("COALESCE(SUM(?), 0)::bigint", c.spend_micro),
           fragment("COALESCE(SUM(?), 0)::bigint", c.limit_spend_micro)}
      )

    query =
      case scope do
        :all -> where(query, [c], not is_nil(field(c, ^column)))
        ids -> where(query, [c], field(c, ^column) in ^ids)
      end

    query
    |> Repo.all(timeout: stats_timeout(timeout))
    |> Enum.reduce({%{}, %{}}, fn {id, spent_micro, limit_micro}, {spend, limit_spend} ->
      {Map.put(spend, id, ConsumptionCounters.micro_to_usd(spent_micro)),
       Map.put(limit_spend, id, ConsumptionCounters.micro_to_usd(limit_micro))}
    end)
  end

  # Fallback (contadores aún sin backfill): el agregado sobre los logs, con la
  # misma forma de resultado. Se deja a propósito como la referencia contra la
  # que se reconcilian los contadores. El agregado que `spend_grouped_users/2`
  # ya no usa sigue viviendo aquí, así que las dos rutas comparten una sola
  # definición de la ventana y del filtro.
  defp spend_and_limit_from_logs(kind, scope, timeout) when kind in [:user, :service] do
    column = subject_field(kind)

    query =
      RequestLog
      |> since(nil)
      |> group_by([rl], field(rl, ^column))

    query =
      case scope do
        :all -> where(query, [rl], not is_nil(field(rl, ^column)))
        ids when is_list(ids) -> where(query, [rl], field(rl, ^column) in ^ids)
      end

    query
    |> select(
      [rl],
      {field(rl, ^column), fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
       fragment(
         "COALESCE(SUM(?) FILTER (WHERE ? IS NULL), 0)",
         rl.provider_cost_usd,
         rl.credit_topup_id
       )}
    )
    # `since(nil)` spans every partition: give it the analytics timeout.
    |> Repo.all(timeout: stats_timeout(timeout))
    |> collect_spend_and_limit()
  end

  defp collect_spend_and_limit(rows) do
    Enum.reduce(rows, {%{}, %{}}, fn {id, spent, against_limit}, {spend, limit_spend} ->
      {Map.put(spend, id, Decimal.new(to_string(spent))),
       Map.put(limit_spend, id, Decimal.new(to_string(against_limit)))}
    end)
  end

  defp subject_field(:user), do: :user_id
  defp subject_field(:service), do: :service_id

  # Los contadores bucketizan por `inserted_at::date`, que ya es UTC (la columna
  # es `timestamp without time zone` en UTC), así que la ventana es la fecha del
  # mismo `start_of_month_utc/1` que usa `since/2`.
  defp month_start_date do
    "Etc/UTC" |> Tokengate.Periods.start_of_month_utc() |> DateTime.to_date()
  end

  defp spend_grouped_users([], _only_limit, _populated?), do: %{}

  defp spend_grouped_users(user_ids, only_limit, populated?) do
    # Lectura directa de la columna del sujeto, **idéntica** a la de servicios:
    # el sufijo tiene que quedarse sin `join`. El usuario ya no depende de que
    # la membresía (`group_members`, que el cambio de sub borra en cascada)
    # siga existiendo para poder agregarse.
    {spend, limit_spend} = spend_and_limit(:user, user_ids, populated?)
    if only_limit, do: limit_spend, else: spend
  end

  defp spend_grouped_services([], _only_limit, _populated?), do: %{}

  defp spend_grouped_services(service_ids, only_limit, populated?) do
    {spend, limit_spend} = spend_and_limit(:service, service_ids, populated?)
    if only_limit, do: limit_spend, else: spend
  end

  defp spend_query({:service, service_id}, from) do
    RequestLog
    |> where([rl], rl.service_id == ^service_id)
    |> since(from)
  end

  defp spend_query({:user, user_id}, from) do
    # Columna directa: mismo query que el servicio, sin `join` a membresías.
    RequestLog
    |> where([rl], rl.user_id == ^user_id)
    |> since(from)
  end

  defp since(query, nil) do
    from = Tokengate.Periods.start_of_month_utc("Etc/UTC")
    where(query, [rl], rl.inserted_at >= ^from)
  end

  defp since(query, %DateTime{} = from), do: where(query, [rl], rl.inserted_at >= ^from)

  # ---------------------------------------------------------------------------
  # Resumen (display + pre-flight)
  # ---------------------------------------------------------------------------

  @doc """
  Whole-table credit aggregates for every user with a subject, shared through
  `DashboardCache` (single-flight, 5s TTL):

      %{
        spend: %{user_id => Decimal.t()},        # month-to-date, every log
        limit_spend: %{user_id => Decimal.t()},  # month-to-date, logs without a top-up
        topups: %{user_id => %{topups: [...], remaining_topup_usd: Decimal.t()}}
      }

  `spend`/`limit_spend` carry exactly the per-user sums `spend_by_subjects/2`
  returns for `{:user, id}` (same month window, same `only_limit` filter) and
  `topups` is `Topups.summaries/1` for every user with a live top-up. Absent
  users spent nothing, so callers default them to `Decimal.new(0)`.

  Listings use this so search, sort and paging never re-scan `request_logs`:
  they select the page's rows from these maps in memory. The key carries no
  timezone because the spending window is the UTC calendar month for everyone.
  """
  @spec user_credit_aggregates() :: %{
          spend: %{term() => Decimal.t()},
          limit_spend: %{term() => Decimal.t()},
          topups: %{term() => map()}
        }
  def user_credit_aggregates do
    if DashboardCache.available?() do
      DashboardCache.fetch_or_compute(
        @credit_aggregates_key,
        &compute_user_credit_aggregates/0,
        ttl: @credit_aggregates_ttl_ms
      )
    else
      # Release tasks and `with_repo` scripts run without the cache table.
      compute_user_credit_aggregates()
    end
  end

  defp compute_user_credit_aggregates do
    # ONE scan for both maps: `spend` and `limit_spend` are the same UTC-month
    # window over the same rows, differing only by the top-up filter. Running
    # them as two queries doubled the scan, and the covering index already
    # carries both `provider_cost_usd` and `credit_topup_id`.
    {spend, limit_spend} = spend_grouped_all_users_with_limit()

    %{
      spend: spend,
      limit_spend: limit_spend,
      topups: user_topup_summaries()
    }
  end

  # Whole-table twin of `spend_grouped_users/2` returning BOTH amounts at once:
  # the total and the part debited to the subject's limit (rows without a
  # top-up). Same grouping, same window, one pass — from the durable counters
  # (one row per user per day) instead of every retained partition of the month.
  defp spend_grouped_all_users_with_limit do
    spend_and_limit(:user, :all, counters_populated?())
  end

  # Every user with a live top-up, resolved through `Topups` (the single
  # authority on draining order and remaining credit) in a fixed number of
  # queries: the subject list plus `Topups.summaries/1`'s two.
  defp user_topup_summaries do
    now = DateTime.utc_now()

    subjects =
      Topup
      |> where([t], t.status == "active")
      |> where([t], is_nil(t.expires_at) or t.expires_at > ^now)
      |> where([t], not is_nil(t.user_id))
      |> select([t], t.user_id)
      |> distinct(true)
      |> Repo.all()
      |> Enum.map(&{:user, &1})

    Topups.summaries(subjects)
    |> Map.new(fn {{:user, id}, summary} -> {id, summary} end)
  end

  @doc """
  Resumen del sujeto: límite, gasto del mes, remanente de límite y top-ups
  vigentes con su remanente.
  """
  @spec summary(subject(), limit() | plan()) :: map()
  def summary(subject, %{limit_usd: limit_usd, unlimited?: unlimited?}) do
    {spend, against_limit} = spend_and_limit_for_subject(subject)
    topups = Topups.summary(subject)

    remaining_limit =
      case limit_usd do
        nil -> nil
        limit_usd -> max_decimal(Decimal.sub(limit_usd, against_limit), Decimal.new(0))
      end

    %{
      subject: subject,
      limit_usd: limit_usd,
      unlimited?: unlimited?,
      spend_usd: spend,
      limit_spend_usd: against_limit,
      remaining_limit_usd: remaining_limit,
      topups: topups.topups,
      remaining_topup_usd: topups.remaining_topup_usd,
      has_path?: has_path?(unlimited?, remaining_limit, topups.remaining_topup_usd)
    }
  end

  @doc "¿Queda algún camino de gasto? (ilimitado, límite con remanente o top-up)"
  def has_path?(unlimited?, remaining_limit, remaining_topup)
  def has_path?(true, _limit, _topup), do: true

  # Con límite (aunque esté agotado o en 0) un top-up vigente con remanente
  # sigue siendo camino: el motor lo drena (`reserve_plan/4` → `:topup`). Antes
  # esta cláusula lo ignoraba y marcaba «agotado» a quien sí podía gastar.
  def has_path?(false, %Decimal{} = remaining_limit, remaining_topup),
    do: Decimal.compare(remaining_limit, 0) == :gt or topup_positive?(remaining_topup)

  def has_path?(false, _limit, remaining_topup), do: topup_positive?(remaining_topup)

  defp topup_positive?(%Decimal{} = topup), do: Decimal.compare(topup, 0) == :gt
  defp topup_positive?(_), do: false

  @doc """
  Resúmenes de varias membresías en lote (para los tableros): un número fijo
  de queries — el preload de `user`/`group` para toda la lista, el gasto, el
  gasto contra límite y los top-ups — nunca una por miembro.
  `%{member_id => summary}` con las mismas llaves que `summary/2`, más `:member`.

  `opts[:cached]` (default `false`) resolves the spend, limit-spend and top-up
  maps from `user_credit_aggregates/0` — one whole-table read per 5s window,
  shared by every page — instead of aggregating `request_logs` for the given
  members. The values are identical; only their freshness is bounded by that
  cache.
  """
  def summaries(members, opts \\ []) when is_list(members) do
    members = Repo.preload(members, [:user, :group])
    credit = member_credit_maps(members, opts)

    Map.new(members, fn member ->
      subject = {:user, member.user_id}
      limit = user_limit(member.user, member.group)
      {limit_usd, unlimited?} = {limit.limit_usd, limit.unlimited?}
      spent = Map.get(credit.spend, member.user_id, Decimal.new(0))
      against_limit = Map.get(credit.limit_spend, member.user_id, Decimal.new(0))

      remaining_limit =
        case limit_usd do
          nil -> nil
          limit_usd -> max_decimal(Decimal.sub(limit_usd, against_limit), Decimal.new(0))
        end

      topup =
        Map.get(credit.topups, member.user_id, %{topups: [], remaining_topup_usd: Decimal.new(0)})

      {member.id,
       %{
         member: member,
         subject: subject,
         limit_usd: limit_usd,
         unlimited?: unlimited?,
         spend_usd: spent,
         limit_spend_usd: against_limit,
         remaining_limit_usd: remaining_limit,
         topups: topup.topups,
         remaining_topup_usd: topup.remaining_topup_usd,
         has_path?: has_path?(unlimited?, remaining_limit, topup.remaining_topup_usd)
       }}
    end)
  end

  # The three aggregates `summaries/2` reads, keyed by user id.
  defp member_credit_maps(members, opts) do
    if Keyword.get(opts, :cached, false) do
      user_credit_aggregates()
    else
      subjects = members |> Enum.map(&{:user, &1.user_id}) |> Enum.uniq()
      %{spend: spend, limit_spend: limit_spend} = spend_and_limit_by_subjects(subjects)

      %{
        spend: key_by_user_id(spend),
        limit_spend: key_by_user_id(limit_spend),
        topups: key_by_user_id(Topups.summaries(subjects))
      }
    end
  end

  defp key_by_user_id(by_subject) do
    Map.new(by_subject, fn {{:user, id}, value} -> {id, value} end)
  end

  @doc """
  Resumen de los servicios en lote, indexado por `service_id`.
  """
  def service_summaries(services, opts \\ []) when is_list(services) do
    subjects = Enum.map(services, &{:service, &1.id})
    %{spend: spend, limit_spend: limit_spend} = spend_and_limit_by_subjects(subjects, opts)
    topups = Topups.summaries(subjects)

    Map.new(services, fn service ->
      subject = {:service, service.id}
      limit = service_limit(service)
      spent = Map.get(spend, subject, Decimal.new(0))
      against_limit = Map.get(limit_spend, subject, Decimal.new(0))

      remaining_limit =
        case limit.limit_usd do
          nil -> nil
          limit_usd -> max_decimal(Decimal.sub(limit_usd, against_limit), Decimal.new(0))
        end

      topup = Map.get(topups, subject, %{topups: [], remaining_topup_usd: Decimal.new(0)})

      {service.id,
       %{
         service: service,
         subject: subject,
         limit_usd: limit.limit_usd,
         unlimited?: limit.unlimited?,
         spend_usd: spent,
         limit_spend_usd: against_limit,
         remaining_limit_usd: remaining_limit,
         topups: topup.topups,
         remaining_topup_usd: topup.remaining_topup_usd,
         has_path?: has_path?(limit.unlimited?, remaining_limit, topup.remaining_topup_usd)
       }}
    end)
  end

  # ---------------------------------------------------------------------------
  # Auxiliares
  # ---------------------------------------------------------------------------

  @doc "El perfil de límites de un usuario, o `nil` (un usuario pertenece a un solo perfil de límites)."
  def group_for_user(user_id) do
    Repo.one(
      from(gm in GroupMember,
        join: g in Group,
        on: g.id == gm.group_id,
        where: gm.user_id == ^user_id,
        select: g,
        limit: 1
      )
    )
  end

  defp max_decimal(a, b) do
    if Decimal.compare(a, b) == :lt, do: b, else: a
  end
end
