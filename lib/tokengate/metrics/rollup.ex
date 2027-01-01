defmodule Tokengate.Metrics.Rollup do
  @moduledoc """
  Durable metrics rollups over `Tokengate.Logs` (the `request_logs` table).

  This is a **pure query module** — no GenServer, no new tables. It reads
  directly from Postgres via Ecto fragments so the numbers stay consistent
  with the durable source of truth. Use `Tokengate.Metrics.Collector` for
  in-memory real-time counters.

  ## Functions

    * `hourly_series/2`     — bucketed request/cost/savings per hour
    * `top_consumers/2`     — per group-member aggregates, ranked by cost
    * `agent_breakdown/1`   — per agent_type aggregates
    * `breakdown_by_model/2` — per-model aggregates (requests, costs, tokens, tps)
    * `breakdown_by_member/2` — per-member aggregates (requests, costs, tokens, tps)
    * `cost_coverage/1` — hybrid paid/free/unpriced/unclassified split of the window
    * `breakdown_by_group/1`   — per-group aggregates (requests, costs, tokens, tps)
    * `provider_ranking/2`    — provider ranking by failures + latency, tier S/A/B/C/D
    * `usage_by_hour_of_day/2` — 24h UTC distribution (recurring usage patterns)
    * `usage_by_hour_of_day_by_provider/1` — per-hour-of-day split by provider (the
      hour card the Resumen shares with En vivo)
    * `busiest_hours/2` / `busiest_minutes/2` — top-N busiest hour/minute buckets
    * `peak_concurrency/2`    — estimated max in-flight requests (sweep line)
    * `top_errors/2`          — top HTTP error codes (>= 400) by count
  """

  import Ecto.Query, warn: false
  alias Tokengate.Accounts.ApiKey
  alias Tokengate.Accounts.GroupMember
  alias Tokengate.Accounts.Service
  alias Tokengate.Accounts.User
  # Stats reads scan raw request_logs across whole windows; cold, they can
  # exceed the DBConnection default (15s) in production. Analytics reads get
  # their own, generous budget instead of raising the Repo-wide timeout
  # (which would also cover the proxy auth/write path).
  @stats_timeout 120_000

  # Coverage guard for the FinOps hybrid reads: buckets inside the last
  # `@rollup_tail_hours` are still being re-aggregated by the worker, so the
  # rollup half stops there (same bound as `StatsQueries`' hybrid split).
  #
  # This is THE definition of the boundary between the two halves — the readers
  # stop at `reader_tail_floor/0` and the writer's refresh starts there. They
  # used to carry two separate `3`s in two modules and agreed only by luck: had
  # either moved, the refresh would have started rewriting hours the readers
  # serve from the rollup, dropping their coverage stamps every minute.
  @rollup_tail_hours 3

  @doc "Hours of raw tail the rollup does not answer for, at the very top of the window."
  @spec reader_tail_hours() :: pos_integer()
  def reader_tail_hours, do: @rollup_tail_hours

  @doc """
  First UTC hour of the raw tail: the readers serve the rollup STRICTLY before
  this instant, and the writer's refresh starts exactly here.
  """
  @spec reader_tail_floor(DateTime.t()) :: DateTime.t()
  def reader_tail_floor(now \\ DateTime.utc_now()) do
    now
    |> DateTime.add(-reader_tail_hours() * 3600, :second)
    |> DateTime.truncate(:second)
    |> floor_hour()
  end

  # TTL of the FinOps rollup-coverage verdict, same rationale (and value) as
  # `StatsQueries.@guard_cache_ttl_ms`.
  @finops_guard_ttl_ms 60_000

  defp stats_timeout,
    do: Application.get_env(:tokengate, :stats_query_timeout_ms, @stats_timeout)

  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers.Model
  alias Tokengate.Providers.ModelRoute
  alias Tokengate.Providers.Provider
  alias Tokengate.Providers.ProviderApiKey
  alias Tokengate.Providers.ProviderModel
  alias Tokengate.Repo

  # Etiqueta de los logs sin `provider_id` en el desglose horario por
  # proveedor. Tiene que ser la MISMA que la de En vivo
  # (`Logs.today_usage_by_hour_provider/0`): las dos pestañas dibujan la
  # misma tarjeta y una barra "no provider" (centinela de datos; se traduce al
  # pintar con `TokengateWeb.StatsHelpers.provider_label/1`) no puede cambiar de
  # nombre al cambiar de pestaña.
  @no_provider "no provider"

  # -----------------------------------------------------------------------
  # hourly_series/2
  # -----------------------------------------------------------------------

  @doc """
  Returns an hour-bucketed series over `request_logs`, ordered ascending.

  Each row is:

      %{
        hour: DateTime,          # truncated to the hour (in the requested timezone)
        request_count: integer,
        cost_usd: Decimal
      }

  Buckets `inserted_at` using Postgres `date_trunc("hour", inserted_at
  AT TIME ZONE ?) AT TIME ZONE ?` so the series is bucketed by **local
  hour** for the requested timezone (UTC by default). `nil` `group_id` is
  org-wide (no group join). When `group_id` is given, filters to logs whose
  group_member belongs to that group.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime); defaults to 24h ago
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:timezone` — IANA zone for local-hour bucketing; default `"Etc/UTC"`
  """
  @spec hourly_series(String.t() | nil, keyword()) :: [map()]
  def hourly_series(group_id \\ nil, opts \\ []) when is_list(opts) do
    from = Keyword.get(opts, :from) || hours_ago_default()
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    # Materialize the local-hour bucket in a subquery first: Postgres rejects
    # `GROUP BY date_trunc(... AT TIME ZONE $1)` + `SELECT date_trunc(... AT
    # TIME ZONE $2)` as "column must appear in GROUP BY" because the two
    # parametrized expressions are formally different. Grouping the outer
    # query by the subquery's materialized column sidesteps that.
    bucketed =
      RequestLog
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_join_group(group_id)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        id: rl.id,
        provider_cost_usd: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        latency_ms: rl.latency_ms
      })
      |> subquery()

    query =
      from(b in bucketed,
        group_by: b.bucket,
        order_by: b.bucket,
        select: %{
          hour: b.bucket,
          request_count: count(b.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.provider_cost_usd),
          prompt_tokens: coalesce(sum(b.prompt_tokens), 0),
          completion_tokens: coalesce(sum(b.completion_tokens), 0),
          total_latency_ms: coalesce(sum(b.latency_ms), 0)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        hour: to_utc_datetime(row.hour),
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  defp hours_ago_default do
    DateTime.utc_now()
    |> DateTime.add(-24 * 3600, :second)
    |> DateTime.truncate(:second)
  end

  # -----------------------------------------------------------------------
  # top_consumers/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per group-member aggregates ranked by total cost (descending).

  Each row is:

      %{
        group_member_id: binary,
        request_count: integer,
        cost_usd: Decimal
      }

  Joins `request_logs` to `group_members` filtered by `group_id`. `limit`
  defaults to 10.
  """
  @spec top_consumers(String.t(), pos_integer()) :: [map()]
  def top_consumers(group_id, limit \\ 10)

  def top_consumers(group_id, limit)
      when is_binary(group_id) and is_integer(limit) and limit > 0 do
    query =
      RequestLog
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> where([rl, tm], tm.group_id == ^group_id)
      |> group_by([rl, tm], rl.group_member_id)
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> limit(^limit)
      |> select([rl], %{
        group_member_id: rl.group_member_id,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # agent_breakdown/1
  # -----------------------------------------------------------------------

  @doc """
  Returns per `agent_type` aggregates.

  Shape:

      %{agent_type => %{requests: integer, cost_usd: Decimal}}

  `nil` `group_id` is org-wide. When `group_id` is given, filters to logs
  whose group_member belongs to that group.
  """
  @spec agent_breakdown(String.t() | nil) :: map()
  def agent_breakdown(group_id \\ nil)

  def agent_breakdown(nil) do
    query =
      RequestLog
      |> where([rl], not is_nil(rl.agent_type))
      |> group_by([rl], rl.agent_type)
      |> select([rl], %{
        agent_type: rl.agent_type,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.into(%{}, fn row ->
      {row.agent_type,
       %{
         requests: row.request_count,
         cost_usd: Decimal.new(to_string(row.cost_usd))
       }}
    end)
  end

  def agent_breakdown(group_id) when is_binary(group_id) do
    query =
      RequestLog
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> where([rl, tm], tm.group_id == ^group_id and not is_nil(rl.agent_type))
      |> group_by([rl], rl.agent_type)
      |> select([rl], %{
        agent_type: rl.agent_type,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.into(%{}, fn row ->
      {row.agent_type,
       %{
         requests: row.request_count,
         cost_usd: Decimal.new(to_string(row.cost_usd))
       }}
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_model/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per-model-aggregate metrics ranked by total cost (descending).

  Each row is:

      %{
        model_id: binary | nil,
        model_name: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        avg_tps: float | nil
      }

  `group_id` of `nil` is org-wide. When given, filters to logs whose
  group_member belongs to that group.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
    * `:provider_id` — restrict to logs served by that provider
  """
  @spec breakdown_by_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_model(group_id \\ nil, opts \\ [])

  def breakdown_by_model(group_id, opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    group_by = Keyword.get(opts, :group_by, :model)

    base =
      RequestLog
      |> served_only()
      |> maybe_join_group(group_id)
      |> maybe_service_id(Keyword.get(opts, :service_id))
      |> maybe_provider_id(Keyword.get(opts, :provider_id))
      |> maybe_model_id(Keyword.get(opts, :model_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_user_ids(Keyword.get(opts, :user_ids))
      |> join(:left, [rl], ma in Model, on: rl.model_id == ma.id, as: :model)

    query =
      case group_by do
        :model_provider ->
          base
          |> join(:left, [rl], p in Provider, on: rl.provider_id == p.id, as: :provider)
          |> group_by([model: ma, provider: p], [ma.id, p.id])
          |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
          |> select([rl, model: ma, provider: p], %{
            model_id: ma.id,
            model_name: ma.name,
            provider_id: p.id,
            provider_name: p.name,
            provider_logo_url: p.logo_url,
            market_input_price_per_1m: ma.market_input_price_per_1m,
            market_output_price_per_1m: ma.market_output_price_per_1m,
            market_cache_price_per_1m: ma.market_cache_price_per_1m,
            request_count: count(rl.id),
            billable_request_count:
              fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) > 0)", rl.provider_cost_usd),
            zero_cost_request_count:
              fragment(
                "COUNT(*) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0)",
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_request_count:
              fragment(
                "COUNT(*) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0)",
                rl.cost_source,
                rl.provider_cost_usd
              ),
            billable_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
                rl.prompt_tokens,
                rl.provider_cost_usd
              ),
            billable_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
                rl.completion_tokens,
                rl.provider_cost_usd
              ),
            zero_cost_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.prompt_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            zero_cost_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.completion_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.prompt_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.completion_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
            cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
            cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
            total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
          })

        _ ->
          base
          |> group_by([model: ma], ma.id)
          |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
          |> select([rl, model: ma], %{
            model_id: ma.id,
            model_name: ma.name,
            market_input_price_per_1m: ma.market_input_price_per_1m,
            market_output_price_per_1m: ma.market_output_price_per_1m,
            market_cache_price_per_1m: ma.market_cache_price_per_1m,
            request_count: count(rl.id),
            # Cobertura sobre la MISMA población que `request_count`: la ruta de
            # crudo ya filtra `router_decision` igual que el rollup horario
            # (`is_decision`), así que los cubos cuentan cada fila servida del
            # grupo con su propia `cost_source` — de pago (cualquier $> 0),
            # gratis con precio conocido ($0 upstream/manual), sin precio
            # ($0 'unpriced') — y el sin-clasificar queda como resto ($0 'none'
            # y la NULL legada).
            billable_request_count:
              fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) > 0)", rl.provider_cost_usd),
            zero_cost_request_count:
              fragment(
                "COUNT(*) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0)",
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_request_count:
              fragment(
                "COUNT(*) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0)",
                rl.cost_source,
                rl.provider_cost_usd
              ),
            billable_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
                rl.prompt_tokens,
                rl.provider_cost_usd
              ),
            billable_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
                rl.completion_tokens,
                rl.provider_cost_usd
              ),
            zero_cost_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.prompt_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            zero_cost_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.completion_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_prompt_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.prompt_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            unpriced_completion_tokens:
              fragment(
                "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
                rl.completion_tokens,
                rl.cost_source,
                rl.provider_cost_usd
              ),
            error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
            cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
            cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
            total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
          })
      end

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      base_row = %{
        model_id: row.model_id,
        model_name: row.model_name || "—",
        market_input_price_per_1m: row.market_input_price_per_1m,
        market_output_price_per_1m: row.market_output_price_per_1m,
        market_cache_price_per_1m: row.market_cache_price_per_1m,
        request_count: row.request_count,
        billable_request_count: row.billable_request_count || 0,
        zero_cost_request_count: row.zero_cost_request_count || 0,
        unpriced_request_count: row.unpriced_request_count || 0,
        billable_prompt_tokens: row.billable_prompt_tokens || 0,
        billable_completion_tokens: row.billable_completion_tokens || 0,
        zero_cost_prompt_tokens: row.zero_cost_prompt_tokens || 0,
        zero_cost_completion_tokens: row.zero_cost_completion_tokens || 0,
        unpriced_prompt_tokens: row.unpriced_prompt_tokens || 0,
        unpriced_completion_tokens: row.unpriced_completion_tokens || 0,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        total_latency_ms: row.total_latency_ms || 0,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }

      if group_by == :model_provider do
        Map.merge(base_row, %{
          provider_id: row.provider_id,
          provider_name: row.provider_name || @no_provider,
          provider_logo_url: row.provider_logo_url
        })
      else
        base_row
      end
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_member/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per-group-member aggregate metrics ranked by total cost (descending).

  Each row is:

      %{
        group_member_id: binary,
        user_id: binary,
        group_name: String.t(),
        user_email: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        avg_tps: float | nil
      }

  `group_id` of `nil` is org-wide. When given, filters to logs whose
  group_member belongs to that group.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec breakdown_by_member(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_member(group_id \\ nil, opts \\ [])

  def breakdown_by_member(group_id, opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # Atribución por USUARIO (`rl.user_id`), no por membresía: los logs cuya
    # membresía fue rotada (group_member_id NULL tras el SET NULL) siguen
    # contando para su usuario. La membresía y su grupo se resuelven con LEFT
    # JOIN — cuando viven dan el contexto (grupo, miembro), cuando no, la fila
    # sobrevive con "—".
    query =
      RequestLog
      |> join(:left, [rl], tm in GroupMember, on: rl.group_member_id == tm.id, as: :member)
      |> join(:left, [member: tm], t in assoc(tm, :group), as: :group)
      |> join(:left, [rl], u in Tokengate.Accounts.User, on: rl.user_id == u.id, as: :user)
      |> maybe_member_group_filter(group_id)
      |> maybe_model_id(Keyword.get(opts, :model_id))
      |> maybe_provider_id(Keyword.get(opts, :provider_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_user_ids(Keyword.get(opts, :user_ids))
      # Sólo logs de usuario: los de servicio (user_id nil) no son "miembros"
      # — sin esto aparecerían como fila "—" en rankings que enlazan user_id.
      # Tráfico servido solamente (misma regla que el resto de desgloses): una
      # fila `router_decision` es la llamada propia del clasificador.
      |> where([rl], rl.subject_type == "user")
      |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
      |> group_by([rl, member: tm, group: t, user: u], [u.id, tm.id, t.id])
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, member: tm, group: t, user: u], %{
        group_member_id: tm.id,
        user_id: u.id,
        group_name: t.name,
        user_email: u.email,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_user/1
  # -----------------------------------------------------------------------

  @doc """
  Returns per-user aggregate metrics — one row per USER (not per group
  membership), consolidating every membership the user holds. Ranked by
  total cost (descending).

  Each row is:

      %{
        user_id: binary,
        user_name: String.t() | nil,
        user_email: String.t(),
        memberships: non_neg_integer,
        groups: [%{id: binary, name: String.t()}],
        request_count: integer,
        cost_usd: Decimal,
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        avg_tps: float | nil
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:provider_id` — restrict to logs served by that provider
  """
  @spec breakdown_by_user(keyword()) :: [map()]
  def breakdown_by_user(opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # Atribución por USUARIO (`rl.user_id`): un usuario cuya membresía fue
    # rotada sigue apareciendo en el ranking con TODO su histórico — antes
    # el INNER JOIN a group_members lo hacía desaparecer junto a su gasto.
    # El contexto (membresías/grupos) se resuelve con LEFT JOIN.
    #
    # `subject_type = 'user'` es la MISMA regla que aplica el lado híbrido
    # (`StatsQueries.raw_by_user_rows/3`): una fila de servicio puede llevar
    # `user_id` (top-ups y atribución heredada lo pueblan), y sin el filtro el
    # ranking de usuarios sumaba tráfico de servicio en las filas mixtas y
    # contradecía a `breakdown_by_service/1`.
    #
    # Served traffic only, like every other breakdown: a `router_decision`
    # row is the classifier's own call. Without this the raw path counted it
    # while the rollup half (built on the served-only `request_count`) did
    # not, so a user's requests and cost dropped once the rollup covered the
    # window.
    query =
      RequestLog
      |> where([rl], rl.subject_type == "user")
      |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
      |> join(:left, [rl], tm in GroupMember, on: rl.group_member_id == tm.id, as: :member)
      |> join(:left, [rl], u in Tokengate.Accounts.User, on: rl.user_id == u.id, as: :user)
      |> where([user: u], not is_nil(u.id))
      |> maybe_provider_id(Keyword.get(opts, :provider_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([user: u], u.id)
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, member: tm, user: u], %{
        user_id: u.id,
        user_name: u.name,
        user_email: u.email,
        membership_count: count(tm.id, :distinct),
        # `::text` explícito: `group_id` es `:binary_id` (uuid) y un
        # `ARRAY_AGG` sin tipo llega como lista de 16 bytes crudos, no como
        # UUID en texto — con esos bytes el lookup de nombres fallaba SIEMPRE
        # y la columna de perfiles de límites salía "—" para todos.
        group_ids: fragment("ARRAY_AGG(DISTINCT ?::text)", tm.group_id),
        request_count: count(rl.id),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })

    # Resolve group names outside the aggregate so the index-driven join
    # stays a single pass (a join to groups in the GROUP BY would force a
    # second sort over the whole range scan). El par id+nombre viaja junto:
    # el id es lo único que permite enlazar el perfil de límites desde el listado, y
    # resolver el nombre antes de perder el id dejaba el perfil de límites como texto
    # muerto (el campo se llamaba `group_names` pero traía ids).
    #
    # ONE read of the names per call, and none when the window has no rows: the
    # map is built once and reused for every row instead of resolving per row,
    # and an empty period no longer pays a query for labels it will not print.
    rows = Repo.all(query, timeout: stats_timeout())
    group_names_by_id = if rows == [], do: %{}, else: Tokengate.Accounts.group_names_by_id()

    Enum.map(rows, fn row ->
      %{
        user_id: row.user_id,
        user_name: row.user_name,
        user_email: row.user_email,
        memberships: row.membership_count,
        # `|| []`: un usuario cuyos logs son todos post-rotación no tiene
        # grupo que agregar — ARRAY_AGG devuelve NULL, no array vacío.
        groups:
          (row.group_ids || [])
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&%{id: &1, name: Map.get(group_names_by_id, &1, "—")})
          |> Enum.sort_by(& &1.name),
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_service/1
  # -----------------------------------------------------------------------

  @doc """
  Returns per-service aggregate metrics ranked by total cost (descending).

  Services have a dedicated `service_id` column on `request_logs`
  (group_member_id is null).

  Each row is:

      %{
        service_id: binary,
        service_name: String.t(),
        request_count: integer,
        cost_usd: Decimal,
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        avg_tps: float | nil,
        avg_latency_ms: float | nil
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:provider_id` — restrict to logs served by that provider

  ## Hybrid read

  When the hybrid reads are on and the window reaches past the fresh tail,
  the closed part of the window ([first whole hour, fresh cutoff)) is served
  from `request_metrics_hourly` (the rollup carries the `service_id`
  dimension and every measure this breakdown sums), and only the raw edges
  are aggregated — the partial first hour and the fresh tail, exactly the
  partition `StatsQueries.raw_breakdown/3` carves. The rollup half is only
  used when the coverage guard (`StatsQueries.rollup_trusted?/3`) vouches
  for the span and every bucket of it carries the FinOps dimensions;
  otherwise the WHOLE window is read raw, the same numbers this reader has
  always published.
  """
  @spec breakdown_by_service(keyword()) :: [map()]
  def breakdown_by_service(opts \\ [])

  def breakdown_by_service(opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    case service_rollup_span(opts, from, to) do
      nil ->
        raw_breakdown_by_service(from, to, opts)

      {rollup_from, rollup_to} ->
        rollup_rows =
          breakdown_by_service_from_rollup(
            from: rollup_from,
            to: rollup_to,
            provider_id: Keyword.get(opts, :provider_id)
          )

        # Same raw-edge partition as `StatsQueries.raw_breakdown/3`: the
        # partial first hour (when `from` does not fall on an hour boundary)
        # plus everything from the rollup bound on — disjoint, together the
        # requested window.
        start_rows =
          if DateTime.compare(rollup_from, from) == :gt do
            edge_to = edge_bound(DateTime.add(rollup_from, -1, :second), to)
            service_log_rows(from, edge_to, opts)
          else
            []
          end

        tail_rows = service_log_rows(rollup_to, to, opts)

        (rollup_rows ++ start_rows ++ tail_rows)
        |> merge_service_rows()
        |> Enum.map(&service_breakdown_row/1)
    end
  end

  # One closed, hour-aligned span the rollup may answer for the service
  # breakdown, or nil when the whole window stays raw. Same span
  # `StatsQueries.rollup_window/1` carves for the other hybrid breakdowns,
  # and the same gates, cheapest first:
  #
  #   1. the hybrid reads are on (`:stats_rollup`);
  #   2. the window has a `:from` (without one there is nothing to partition);
  #   3. the opts only carry filters the rollup half can express — a filter
  #      without a rollup counterpart must fall back to raw, or the closed
  #      part would silently answer org-wide;
  #   4. the span is non-empty (a whole-hour window at least);
  #   5. every bucket of the span carries the FinOps dimensions — a bucket
  #      written before `service_id` existed lumps the service traffic into
  #      one NULL bucket whose count the coverage guard would still pass,
  #      so the service rows would silently lose their closed hours;
  #   6. the coverage guard vouches for the span (the SAME
  #      `StatsQueries.rollup_trusted?/3` the other breakdowns ask, watermarks
  #      included — reused, not rebuilt here).
  @service_rollup_keys [:from, :to, :provider_id]

  defp service_rollup_span(opts, from, to) do
    rollup_scope? = opts |> Keyword.keys() |> Enum.all?(&(&1 in @service_rollup_keys))

    if rollup_reads_enabled?() and rollup_scope? and is_struct(from, DateTime) do
      rollup_from = StatsQueries.ceil_hour(from)
      rollup_to = StatsQueries.rollup_bound(to)

      if DateTime.compare(rollup_to, rollup_from) == :gt and
           StatsQueries.probe_populated?(:dimensions, rollup_from, rollup_to, fn ->
             HourlyAggregate.dimensions_populated?(rollup_from, rollup_to)
           end) and
           StatsQueries.rollup_trusted?(opts, rollup_from, rollup_to) do
        {rollup_from, rollup_to}
      end
    end
  end

  # Upper bound of the partial first hour: the second before the rollup span
  # starts, never past the window's own end (which cannot be earlier while
  # the rollup span is non-empty, but keep the cap like `StatsQueries` does).
  defp edge_bound(rollup_from_minus_one, nil), do: rollup_from_minus_one

  defp edge_bound(rollup_from_minus_one, %DateTime{} = to),
    do: min_dt(rollup_from_minus_one, to)

  # The raw half: one grouped query over `request_logs`, in the shape the
  # breakdown has always published. Runs over the WHOLE window when the
  # rollup does not cover the closed part, and over the raw edges when it
  # does — the same query either way, so the fallback is exact by
  # construction.
  defp raw_breakdown_by_service(from, to, opts) do
    service_log_rows(from, to, opts)
    |> Enum.map(&service_breakdown_row/1)
  end

  defp service_log_rows(from, to, opts) do
    # Services have a dedicated `service_id` column (group_member_id is null).
    query =
      RequestLog
      |> served_only()
      |> join(:inner, [rl], s in Service, on: rl.service_id == s.id)
      |> maybe_provider_id(Keyword.get(opts, :provider_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl, s], s.id)
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, s], %{
        service_id: s.id,
        service_name: s.name,
        request_count: count(rl.id),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
        latency_count: fragment("COUNT(?)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      # Same additive shape both halves merge on: money normalized exactly
      # like the raw reader has always published it, latency as SUM plus the
      # sample count the averages rebuild from.
      %{
        service_id: row.service_id,
        service_name: row.service_name,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        total_latency_ms: row.total_latency_ms || 0,
        latency_count: row.latency_count || 0
      }
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_service_from_rollup/1
  # -----------------------------------------------------------------------

  @doc """
  Per-service breakdown straight from the rollup table: the closed-half
  supply of the hybrid `breakdown_by_service/1`. Same additive measures as
  the raw reader; `avg_tps`/`avg_latency_ms` are rebuilt after the raw
  edges merge, so the rows here carry the summed inputs instead.

  Options: `:from` (required, hour-aligned), `:to`, `:provider_id`.
  """
  @spec breakdown_by_service_from_rollup(keyword()) :: [map()]
  def breakdown_by_service_from_rollup(opts \\ []) do
    query =
      RequestMetricsHourly
      |> rollup_served_only()
      |> maybe_rollup_from(Keyword.fetch!(opts, :from))
      |> maybe_rollup_to(Keyword.get(opts, :to))
      |> maybe_rollup_provider_id(Keyword.get(opts, :provider_id))
      |> join(:inner, [m], s in Service, on: m.service_id == s.id, as: :service)
      |> group_by([service: s], s.id)
      |> order_by([m], desc: fragment("COALESCE(SUM(?), 0)", m.cost_micro))
      |> select([m, service: s], %{
        service_id: s.id,
        service_name: s.name,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
        latency_count: fragment("COALESCE(SUM(?), 0)::bigint", m.latency_count)
      })

    query
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        service_name: row.service_name,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: micro_to_decimal(row.cost_usd_raw),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        total_latency_ms: row.total_latency_ms || 0,
        latency_count: row.latency_count || 0
      }
    end)
  end

  # Sums the rollup half and the raw edges by their ONE identity dimension —
  # the same additive merge `StatsQueries.merge_rows/2` applies to the other
  # breakdowns, keyed by `service_id` here (the shared identity keys
  # `[:model_id, :provider_id, :user_id, :group_member_id, :group_id]` do not
  # exist on these rows).
  defp merge_service_rows(rows) do
    rows
    |> Enum.group_by(& &1.service_id)
    |> Enum.map(fn {_service_id, [row | rest]} ->
      Enum.reduce(rest, row, fn other, acc ->
        %{
          service_id: acc.service_id,
          service_name: acc.service_name,
          request_count: acc.request_count + other.request_count,
          error_count: acc.error_count + other.error_count,
          cost_usd: Decimal.add(acc.cost_usd, other.cost_usd),
          prompt_tokens: acc.prompt_tokens + other.prompt_tokens,
          completion_tokens: acc.completion_tokens + other.completion_tokens,
          cache_read_tokens: acc.cache_read_tokens + other.cache_read_tokens,
          cache_creation_tokens: acc.cache_creation_tokens + other.cache_creation_tokens,
          total_latency_ms: acc.total_latency_ms + other.total_latency_ms,
          latency_count: acc.latency_count + other.latency_count
        }
      end)
    end)
    # Ranking shared with the raw aggregates (`ORDER BY SUM(cost) DESC`),
    # volume as tie-break — same rule as `StatsQueries.sort_by_cost/1`.
    |> Enum.sort(fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.request_count > b.request_count
        :lt -> false
        :gt -> true
      end
    end)
  end

  defp service_breakdown_row(row) do
    %{
      service_id: row.service_id,
      service_name: row.service_name,
      request_count: row.request_count,
      error_count: row.error_count || 0,
      cost_usd: row.cost_usd,
      prompt_tokens: row.prompt_tokens,
      completion_tokens: row.completion_tokens,
      cache_read_tokens: row.cache_read_tokens,
      cache_creation_tokens: row.cache_creation_tokens,
      avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms),
      # Mean latency per request WITH latency (SUM ignores the NULLs), same
      # as `summary_from_rollup/1`: with no latency recorded at all it is
      # nil, not 0.
      avg_latency_ms: compute_avg_latency(row.total_latency_ms, row.latency_count)
    }
  end

  # -----------------------------------------------------------------------
  # service_summaries/2
  # -----------------------------------------------------------------------

  @doc """
  Per-service aggregates for an explicit set of service ids, keyed by
  `service_id` — the summary line the supervised-services view draws per
  service (and their totals) without one query per card.

  Services carry `service_id` on `request_logs` (`group_member_id` is null),
  which is why this filters on `service_id` and not on the member column.

  Each value is:

      %{
        service_id: binary,
        request_count: integer,
        error_count: integer,   # responses with status_code >= 400
        cost_usd: Decimal,
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        avg_latency_ms: float | nil,
        avg_tps: float | nil
      }

  Service ids without any log in the window are simply absent from the map —
  the caller falls back to zeros.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
  """
  @spec service_summaries([binary()], keyword()) :: %{binary() => map()}
  def service_summaries(service_ids, opts \\ [])

  def service_summaries([], _opts), do: %{}

  def service_summaries(service_ids, opts) when is_list(service_ids) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    query =
      RequestLog
      |> served_only()
      |> where([rl], rl.service_id in ^service_ids)
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl], rl.service_id)
      |> select([rl], %{
        service_id: rl.service_id,
        request_count: count(rl.id),
        error_count: fragment("SUM(CASE WHEN ? >= 400 THEN 1 ELSE 0 END)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
        latency_count: fragment("COUNT(?)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Map.new(fn row ->
      {row.service_id,
       %{
         service_id: row.service_id,
         request_count: row.request_count,
         error_count: row.error_count || 0,
         cost_usd: Decimal.new(to_string(row.cost_usd)),
         prompt_tokens: row.prompt_tokens,
         completion_tokens: row.completion_tokens,
         cache_read_tokens: row.cache_read_tokens,
         avg_latency_ms: compute_avg_latency(row.total_latency_ms, row.latency_count),
         avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
       }}
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_group/1
  # -----------------------------------------------------------------------

  @doc """
  Returns per-group aggregate metrics ranked by total cost (descending).

  Each row is:

      %{
        group_id: binary,
        group_name: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        avg_tps: float | nil
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:provider_id` — restrict to logs served by that provider
  """
  @spec breakdown_by_group(keyword()) :: [map()]
  def breakdown_by_group(opts \\ [])

  def breakdown_by_group(opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # INNER JOIN member/group: la atribución por GRUPO es exclusiva de los
    # logs con membresía viva — un log rotado no pertenece a ningún grupo
    # actual y un log de servicio tampoco (tiene su propio breakdown). Sin el
    # INNER, filas con group_id nil llegan a consumidores que enlazan por ese
    # id (tab Grupos de /stats) y revientan el route. El dinero rotado sigue
    # contando en las vistas por USUARIO (identidad durable).
    query =
      RequestLog
      |> served_only()
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> join(:inner, [_, tm], t in assoc(tm, :group))
      |> maybe_provider_id(Keyword.get(opts, :provider_id))
      |> maybe_model_id(Keyword.get(opts, :model_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_user_ids(Keyword.get(opts, :user_ids))
      |> group_by([rl, _, t], t.id)
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, _, t], %{
        group_id: t.id,
        group_name: t.name,
        request_count: count(rl.id),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_id: row.group_id,
        group_name: row.group_name,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_provider_for_model/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per-model-provider aggregate metrics for a specific model model,
  ranked by total provider cost (descending).

  Groups by the route that served the request (`request_logs.model_provider_id`,
  the `model_routes` id), so two offers or two keys under the same provider show
  up as separate rows. The provider comes from the row's OWN `provider_id` — not
  from a chain through the retired lane/key tables — so logs written while the
  route lived in a pool still resolve their provider instead of showing "—".

  The offer name and the key name fall back to what the row recorded
  (`model_responded` / `credential_name`) when the route is gone: history stays
  readable after a route or key is deleted.

  Each row is:

      %{
        model_provider_id: binary | nil,    # model_routes id
        provider_model_id: binary | nil,    # provider_models id (when known)
        provider_name: String.t(),
        provider_model: String.t() | nil,   # actual model name at the provider
        credential_name: String.t() | nil,  # API key name
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        avg_tps: float | nil
      }

  `model_id` of `nil` returns an empty list.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec breakdown_by_provider_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_provider_for_model(model_id, opts \\ [])

  def breakdown_by_provider_for_model(nil, _opts), do: []

  def breakdown_by_provider_for_model(model_id, opts)
      when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # Two-pass aggregation (the recipe `provider_ranking_rows/3` and
    # `model_ranking_rows/3` already use): the raw scan aggregates by the
    # columns of `request_logs` that determine the final group — its own FKs
    # plus the two text columns the COALESCEs fall back to — with NO catalog
    # joins. The catalog joins and the GROUP BY over the resolved labels then
    # run over those buckets (tens of rows), so the big sort is no longer
    # widened by `providers.name`, `providers.logo_url`,
    # `provider_api_keys.name` or `provider_models.upstream_model`.
    #
    # Every join is 1:1 from a column of `request_logs` (each matches a primary
    # key of the catalog table), so pre-aggregating by `(model_provider_id,
    # provider_model_id, provider_id, model_responded, credential_id,
    # credential_name)` and re-grouping by `COALESCE(pm.upstream_model,
    # model_responded)` / `COALESCE(ak.name, credential_name)` partitions the
    # rows exactly like the single-pass GROUP BY did: rows that differ only in
    # `model_responded` collapse into one group when the offer has an
    # `upstream_model`, and stay in separate groups when it does not.
    buckets =
      RequestLog
      |> served_only()
      |> where([rl], rl.model_id == ^model_id)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl], [
        rl.model_provider_id,
        rl.provider_model_id,
        rl.provider_id,
        rl.model_responded,
        rl.credential_id,
        rl.credential_name
      ])
      |> select([rl], %{
        model_provider_id: rl.model_provider_id,
        provider_model_id: rl.provider_model_id,
        provider_id: rl.provider_id,
        model_responded: rl.model_responded,
        credential_id: rl.credential_id,
        credential_name: rl.credential_name,
        request_count: count(rl.id),
        billable_request_count:
          fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) > 0)", rl.provider_cost_usd),
        zero_cost_request_count:
          fragment(
            "COUNT(*) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_request_count:
          fragment(
            "COUNT(*) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        billable_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.prompt_tokens,
            rl.provider_cost_usd
          ),
        billable_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.completion_tokens,
            rl.provider_cost_usd
          ),
        zero_cost_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        zero_cost_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", rl.latency_ms),
        latency_count: fragment("COUNT(?)", rl.latency_ms),
        ttft_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", rl.ttft_ms),
        ttft_count: fragment("COUNT(?)", rl.ttft_ms)
      })
      |> subquery()

    query =
      from(s in buckets,
        left_join: p in Provider,
        on: s.provider_id == p.id,
        left_join: ak in ProviderApiKey,
        on: ak.id == s.credential_id,
        # The historical route (`model_provider_id`) keeps the id of the old
        # `model_providers` row; the offer of the new row travels in
        # `provider_model_id`. The COALESCE resolves both generations.
        left_join: mr in ModelRoute,
        on: mr.id == s.model_provider_id,
        left_join: pm in ProviderModel,
        on: pm.id == fragment("COALESCE(?, ?)", s.provider_model_id, mr.provider_model_id)
      )
      |> group_by([s, p, ak, _mr, pm], [
        s.model_provider_id,
        pm.id,
        p.id,
        p.name,
        fragment("COALESCE(?, ?)", pm.upstream_model, s.model_responded),
        fragment("COALESCE(?, ?)", ak.name, s.credential_name)
      ])
      |> order_by([s], desc: fragment("COALESCE(SUM(?), 0)", s.cost_usd))
      |> select([s, p, ak, _mr, pm], %{
        model_provider_id: s.model_provider_id,
        provider_model_id: pm.id,
        provider_id: p.id,
        provider_name: p.name,
        provider_model: fragment("COALESCE(?, ?)", pm.upstream_model, s.model_responded),
        credential_name: fragment("COALESCE(?, ?)", ak.name, s.credential_name),
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", s.request_count),
        billable_request_count: fragment("COALESCE(SUM(?), 0)::bigint", s.billable_request_count),
        zero_cost_request_count:
          fragment("COALESCE(SUM(?), 0)::bigint", s.zero_cost_request_count),
        unpriced_request_count: fragment("COALESCE(SUM(?), 0)::bigint", s.unpriced_request_count),
        billable_prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.billable_prompt_tokens),
        billable_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", s.billable_completion_tokens),
        zero_cost_prompt_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", s.zero_cost_prompt_tokens),
        zero_cost_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", s.zero_cost_completion_tokens),
        unpriced_prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.unpriced_prompt_tokens),
        unpriced_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", s.unpriced_completion_tokens),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", s.error_count),
        cost_usd: fragment("COALESCE(SUM(?), 0)", s.cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", s.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", s.total_latency_ms),
        # AVG over the group is the sum of the bucket sums divided by the sum of
        # the bucket counts — the same numeric division Postgres' AVG(int) runs.
        avg_latency_ms:
          fragment(
            "SUM(?)::numeric / NULLIF(SUM(?), 0)",
            s.total_latency_ms,
            s.latency_count
          ),
        avg_ttft_ms: fragment("SUM(?)::numeric / NULLIF(SUM(?), 0)", s.ttft_sum_ms, s.ttft_count)
      })

    rows = Repo.all(query, timeout: stats_timeout())

    # `logo_url` is resolved after the aggregate (one read for the providers
    # present) instead of widening the GROUP BY with a long text column.
    logos =
      rows
      |> Enum.map(& &1.provider_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> provider_logo_urls_by_id()

    Enum.map(rows, fn row ->
      %{
        model_provider_id: row.model_provider_id,
        provider_model_id: row.provider_model_id,
        provider_id: row.provider_id,
        provider_name: row.provider_name || "—",
        provider_logo_url: Map.get(logos, row.provider_id),
        provider_model: row.provider_model,
        credential_name: row.credential_name,
        request_count: row.request_count,
        billable_request_count: row.billable_request_count || 0,
        zero_cost_request_count: row.zero_cost_request_count || 0,
        unpriced_request_count: row.unpriced_request_count || 0,
        billable_prompt_tokens: row.billable_prompt_tokens || 0,
        billable_completion_tokens: row.billable_completion_tokens || 0,
        zero_cost_prompt_tokens: row.zero_cost_prompt_tokens || 0,
        zero_cost_completion_tokens: row.zero_cost_completion_tokens || 0,
        unpriced_prompt_tokens: row.unpriced_prompt_tokens || 0,
        unpriced_completion_tokens: row.unpriced_completion_tokens || 0,
        error_count: row.error_count || 0,
        error_rate:
          if(row.request_count > 0,
            do: Float.round((row.error_count || 0) / row.request_count, 4),
            else: 0.0
          ),
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms),
        avg_latency_ms: row.avg_latency_ms && round(to_float!(row.avg_latency_ms)),
        avg_ttft_ms: row.avg_ttft_ms && round(to_float!(row.avg_ttft_ms))
      }
    end)
  end

  defp provider_logo_urls_by_id([]), do: %{}

  defp provider_logo_urls_by_id(provider_ids) do
    Provider
    |> where([p], p.id in ^provider_ids)
    |> select([p], {p.id, p.logo_url})
    |> Repo.all(timeout: stats_timeout())
    |> Map.new()
  end

  # -----------------------------------------------------------------------
  # breakdown_by_member_for_model/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per-member aggregate metrics for a specific model model,
  ranked by total provider cost (descending).

  Each row is:

      %{
        group_member_id: binary,
        user_id: binary,
        group_id: binary,
        group_name: String.t(),
        user_email: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        avg_tps: float | nil
      }

  `model_id` of `nil` returns an empty list.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec breakdown_by_member_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_member_for_model(model_id, opts \\ [])

  def breakdown_by_member_for_model(nil, _opts), do: []

  def breakdown_by_member_for_model(model_id, opts)
      when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    query =
      RequestLog
      |> served_only()
      |> where([rl], rl.model_id == ^model_id)
      |> where([rl], rl.subject_type == "user")
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> join(:inner, [_, tm], t in assoc(tm, :group))
      |> join(:inner, [_, tm], u in assoc(tm, :user))
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> group_by([rl, tm, t, u], [tm.id, t.id, u.id])
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, tm, t, u], %{
        group_member_id: tm.id,
        user_id: u.id,
        group_id: t.id,
        group_name: t.name,
        user_email: u.email,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_id: row.group_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # breakdown_by_group_for_model/2
  # -----------------------------------------------------------------------

  @doc """
  Returns per-group aggregate metrics for a specific model model,
  ranked by total provider cost (descending).

  Each row is:

      %{
        group_id: binary,
        group_name: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        prompt_tokens: integer,
        completion_tokens: integer,
        avg_tps: float | nil
      }

  `model_id` of `nil` returns an empty list.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
  """
  @spec breakdown_by_group_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_group_for_model(model_id, opts \\ [])

  def breakdown_by_group_for_model(nil, _opts), do: []

  def breakdown_by_group_for_model(model_id, opts)
      when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    query =
      RequestLog
      |> served_only()
      |> where([rl], rl.model_id == ^model_id)
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> join(:inner, [_, tm], t in assoc(tm, :group))
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl, _, t], t.id)
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, _, t], %{
        group_id: t.id,
        group_name: t.name,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_id: row.group_id,
        group_name: row.group_name,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # provider_ranking/2
  # -----------------------------------------------------------------------

  @min_sample_for_tier 10

  @doc """
  Ranking de proveedores por confiabilidad y velocidad.

  Agrupa `request_logs` por `provider_id` (join directo a `Provider`).
  Fallo = `status_code >= 400` (convención del repo, igual que Alerts).

  Score 0-100: 60% confiabilidad (`1 - error_rate`) + 40% velocidad
  (latencia promedio relativa al proveedor más rápido del período — el
  mejor obtiene 100). Tiers: S ≥ 90, A ≥ 75, B ≥ 60, C ≥ 40, D < 40.

  Proveedores con menos de #{@min_sample_for_tier} requests en el período
  quedan sin score ni tier (`"—"`) y van al final de la lista.
  Proveedores sin logs en el período no aparecen.

  Cada fila:

      %{
        provider_id: binary,
        provider_name: String.t(),
        request_count: integer,
        cost_usd: Decimal,  # what the upstream charged for the request
        error_count: integer,
        error_rate: float,
        avg_latency_ms: integer | nil,
        p95_latency_ms: integer | nil,
        avg_ttft_ms: integer | nil,
        score: integer | nil,
        tier: String.t()
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
  """
  @spec provider_ranking(String.t() | nil, keyword()) :: [map()]
  def provider_ranking(group_id \\ nil, opts \\ [])

  def provider_ranking(group_id, opts) do
    group_id
    |> provider_ranking_rows(opts)
    |> score_ranking_rows(:provider)
    |> Enum.sort_by(fn row ->
      {if(row.score, do: 0, else: 1), -(row.score || 0), row.provider_name}
    end)
  end

  @doc """
  One provider's ranking row — the SAME row `provider_ranking/2` returns for
  `provider_id` in the window (`score` and `tier` included), read in ONE
  statement instead of two.

  The score's `min_latency` is a minimum over EVERY provider's average
  latency in the window, so the whole window has to be read anyway: the rows
  are grouped by `provider_id` and the ordered-set aggregate carries a FILTER
  on the requested provider, which keeps the `percentile_cont` sort on that
  provider's samples only. The global minimum rides along as a
  `MIN(...) OVER ()` window over the catalog-joined groups — the same set the
  separate pass read before. Returns `nil` when the provider has no rows in
  the window. `opts[:group_id]` scopes it like the full ranking's first arg.
  """
  @spec provider_ranking_row(String.t() | nil, keyword()) :: map() | nil
  def provider_ranking_row(provider_id, opts \\ [])

  def provider_ranking_row(nil, _opts), do: nil

  def provider_ranking_row(provider_id, opts) when is_binary(provider_id) do
    group_id = Keyword.get(opts, :group_id)

    case Enum.find(provider_ranking_scoped_rows(group_id, opts, provider_id), fn row ->
           row.provider_id == provider_id
         end) do
      nil ->
        nil

      row ->
        # `min_latency` is the row's tag-along window value, not part of the
        # ranking row: the score takes it as a separate argument.
        {min_latency, row} = Map.pop(row, :min_latency)

        score_ranking_row(
          row,
          if(is_nil(min_latency), do: nil, else: to_float!(min_latency)),
          :provider
        )
    end
  end

  defp provider_ranking_rows(group_id, opts, provider_id \\ nil) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # Aggregate over the FK alone and resolve the catalog row AFTER: grouping
    # over (provider_id, name, key, logo_url, doc_url) forced Postgres to sort
    # every window row by TEXT columns (9.5 MB external merge at 30 days). The
    # uuid-only group key keeps the sort narrow, and the catalog join then runs
    # over one row per provider instead of one per request_log.
    agg =
      RequestLog
      |> served_only()
      |> where([rl], not is_nil(rl.provider_id))
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> filter_provider_id(provider_id)
      |> group_by([rl], rl.provider_id)
      |> select([rl], %{
        provider_id: rl.provider_id,
        request_count: count(),
        error_count:
          fragment(
            "COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none'))",
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source
          ),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
        avg_latency_ms:
          fragment(
            "AVG(?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        p95_latency_ms:
          fragment(
            "percentile_cont(0.95) WITHIN GROUP (ORDER BY ?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        avg_ttft_ms: fragment("AVG(?)", rl.ttft_ms)
      })

    from(a in subquery(agg),
      join: p in Provider,
      on: a.provider_id == p.id,
      select: %{
        provider_id: a.provider_id,
        provider_name: p.name,
        # Identidad del catálogo: viaja con la fila para que la tabla y el
        # detalle puedan pintar el logo y los datos del proveedor sin una
        # segunda query por fila.
        provider_key: p.key,
        provider_logo_url: p.logo_url,
        provider_doc_url: p.doc_url,
        request_count: a.request_count,
        error_count: a.error_count,
        cost_usd: a.cost_usd,
        prompt_tokens: a.prompt_tokens,
        completion_tokens: a.completion_tokens,
        cache_read_tokens: a.cache_read_tokens,
        cache_creation_tokens: a.cache_creation_tokens,
        total_latency_ms: a.total_latency_ms,
        avg_latency_ms: a.avg_latency_ms,
        p95_latency_ms: a.p95_latency_ms,
        avg_ttft_ms: a.avg_ttft_ms
      }
    )
    |> Repo.all(timeout: stats_timeout())
  end

  # The scoped row AND the global min the score normalizes against, in ONE
  # pass over the window — the second full-window pass this replaces read the
  # very same rows only to take `MIN(avg_latency_ms)`.
  #
  # Grouping by `provider_id` already isolates every measure per provider, so
  # only the ordered-set aggregate carries a FILTER: without it, every
  # provider's samples would be sorted for a `p95` nobody reads. The outer
  # `MIN(...) OVER ()` is computed after the catalog join, so it is a minimum
  # over exactly the groups the separate pass joined — the row of a provider
  # missing from the catalog never reaches the ranking and never moves the
  # minimum either.
  defp provider_ranking_scoped_rows(group_id, opts, provider_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    agg =
      RequestLog
      |> served_only()
      |> where([rl], not is_nil(rl.provider_id))
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl], rl.provider_id)
      |> select([rl], %{
        provider_id: rl.provider_id,
        request_count: count(),
        error_count:
          fragment(
            "COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none'))",
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source
          ),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
        avg_latency_ms:
          fragment(
            "AVG(?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        p95_latency_ms:
          fragment(
            "percentile_cont(0.95) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? = ? AND NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.provider_id,
            type(^provider_id, :binary_id),
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        avg_ttft_ms: fragment("AVG(?)", rl.ttft_ms)
      })

    from(a in subquery(agg),
      join: p in Provider,
      on: a.provider_id == p.id,
      select: %{
        provider_id: a.provider_id,
        provider_name: p.name,
        # Catalog identity travels with the row so the table and the detail
        # can paint the logo and the provider data without a second query per
        # row.
        provider_key: p.key,
        provider_logo_url: p.logo_url,
        provider_doc_url: p.doc_url,
        request_count: a.request_count,
        error_count: a.error_count,
        cost_usd: a.cost_usd,
        prompt_tokens: a.prompt_tokens,
        completion_tokens: a.completion_tokens,
        cache_read_tokens: a.cache_read_tokens,
        cache_creation_tokens: a.cache_creation_tokens,
        total_latency_ms: a.total_latency_ms,
        avg_latency_ms: a.avg_latency_ms,
        p95_latency_ms: a.p95_latency_ms,
        avg_ttft_ms: a.avg_ttft_ms,
        min_latency: fragment("MIN(?) OVER ()", a.avg_latency_ms)
      }
    )
    |> Repo.all(timeout: stats_timeout())
  end

  defp filter_provider_id(query, nil), do: query
  defp filter_provider_id(query, id), do: where(query, [rl], rl.provider_id == ^id)

  # Scores every ranking row against the min latency of the set — the
  # normalization `score_ranking_row/3` divides `speed` by.
  defp score_ranking_rows(rows, type) do
    min_latency =
      rows
      |> Enum.map(& &1.avg_latency_ms)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_float!/1)
      |> case do
        [] -> nil
        latencies -> Enum.min(latencies)
      end

    Enum.map(rows, &score_ranking_row(&1, min_latency, type))
  end

  defp score_ranking_row(row, min_latency, type) do
    avg_latency = row.avg_latency_ms && to_float!(row.avg_latency_ms)
    error_rate = if row.request_count > 0, do: row.error_count / row.request_count, else: 0.0

    {score, tier} =
      cond do
        row.request_count < @min_sample_for_tier ->
          {nil, "—"}

        is_nil(avg_latency) or avg_latency <= 0 or is_nil(min_latency) ->
          # Sin latencia comparable: score solo por confiabilidad.
          score = round(0.6 * ((1 - error_rate) * 100))
          {score, tier_for(score)}

        true ->
          reliability = (1 - error_rate) * 100
          speed = min_latency / avg_latency * 100
          score = round(0.6 * reliability + 0.4 * speed)
          {score, tier_for(score)}
      end

    base = %{
      request_count: row.request_count,
      error_count: row.error_count,
      error_rate: Float.round(error_rate, 4),
      avg_latency_ms: avg_latency && round(avg_latency),
      p95_latency_ms: row.p95_latency_ms && round(to_float!(row.p95_latency_ms)),
      avg_ttft_ms: row.avg_ttft_ms && round(to_float!(row.avg_ttft_ms)),
      score: score,
      tier: tier
    }

    case type do
      :model ->
        Map.merge(base, %{
          model_id: row.model_id,
          model_name: row.model_name
        })

      _ ->
        cost = Map.get(row, :cost_usd) || Decimal.new(0)
        prompt = Map.get(row, :prompt_tokens) || 0
        completion = Map.get(row, :completion_tokens) || 0
        cache_read = Map.get(row, :cache_read_tokens) || 0
        cache_creation = Map.get(row, :cache_creation_tokens) || 0
        total_latency = Map.get(row, :total_latency_ms) || 0

        Map.merge(base, %{
          provider_id: row.provider_id,
          provider_name: row.provider_name,
          provider_key: Map.get(row, :provider_key),
          provider_logo_url: Map.get(row, :provider_logo_url),
          provider_doc_url: Map.get(row, :provider_doc_url),
          cost_usd: Decimal.new(to_string(cost)),
          prompt_tokens: prompt,
          completion_tokens: completion,
          cache_read_tokens: cache_read,
          cache_creation_tokens: cache_creation,
          avg_tps: compute_tps(completion, total_latency)
        })
    end
  end

  # AVG/percentile_cont vienen de Postgres como float o Decimal según el
  # tipo de la columna — normalizar a float.
  defp to_float!(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float!(n) when is_integer(n), do: n / 1
  defp to_float!(n) when is_float(n), do: n

  defp tier_for(score) when score >= 90, do: "S"
  defp tier_for(score) when score >= 75, do: "A"
  defp tier_for(score) when score >= 60, do: "B"
  defp tier_for(score) when score >= 40, do: "C"
  defp tier_for(_score), do: "D"

  # -----------------------------------------------------------------------
  # model_ranking/2
  # -----------------------------------------------------------------------

  @doc """
  Ranking de models por confiabilidad (fallos) y velocidad (latencia).

  Igual que `provider_ranking/2` pero agrupado por `Model` en vez de
  por proveedor. Devuelve filas con la misma forma para reutilizar el
  rendering del tier y score.

  ## Options
    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec model_ranking(String.t() | nil, keyword()) :: [map()]
  def model_ranking(group_id \\ nil, opts \\ [])

  def model_ranking(group_id, opts) do
    group_id
    |> model_ranking_rows(opts)
    |> score_ranking_rows(:model)
    |> Enum.sort_by(fn row ->
      {if(row.score, do: 0, else: 1), -(row.score || 0), row.model_name}
    end)
  end

  @doc """
  One model's ranking row — the SAME row `model_ranking/2` returns for
  `model_id` in the window (`score` and `tier` included), without aggregating
  the rest of the catalog.

  Mirrors `provider_ranking_row/2`: the scoped aggregate filters by `model_id`
  (index `request_logs_model_inserted_desc_idx`) and the global `min_latency`
  the score normalizes against comes from a plain AVG GROUP BY over the
  window (no percentile). Returns `nil` when the model has no rows in the
  window. `opts[:group_id]` scopes it like the full ranking's first arg.
  """
  @spec model_ranking_row(String.t() | nil, keyword()) :: map() | nil
  def model_ranking_row(model_id, opts \\ [])

  def model_ranking_row(nil, _opts), do: nil

  def model_ranking_row(model_id, opts) when is_binary(model_id) do
    group_id = Keyword.get(opts, :group_id)

    case model_ranking_rows(group_id, opts, model_id) do
      [] ->
        nil

      [row] ->
        score_ranking_row(row, model_ranking_min_latency(group_id, opts), :model)
    end
  end

  defp model_ranking_rows(group_id, opts, model_id \\ nil) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    # Same shape as provider_ranking/2: aggregate on model_id alone, then join
    # the catalog for the display name. Grouping over `ma.name` made the
    # GroupAggregate sort 148k rows by TEXT (9.5 MB external merge); with the
    # uuid group key the sort key is 16 bytes and the name lookup happens once
    # per model.
    agg =
      RequestLog
      |> served_only()
      |> where([rl], not is_nil(rl.model_id))
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> filter_model_id(model_id)
      |> group_by([rl], rl.model_id)
      |> select([rl], %{
        model_id: rl.model_id,
        request_count: count(),
        error_count:
          fragment(
            "COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none'))",
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source
          ),
        avg_latency_ms:
          fragment(
            "AVG(?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        p95_latency_ms:
          fragment(
            "percentile_cont(0.95) WITHIN GROUP (ORDER BY ?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          ),
        avg_ttft_ms: fragment("AVG(?)", rl.ttft_ms)
      })

    from(a in subquery(agg),
      join: ma in Model,
      on: a.model_id == ma.id,
      select: %{
        model_id: ma.id,
        model_name: ma.name,
        request_count: a.request_count,
        error_count: a.error_count,
        avg_latency_ms: a.avg_latency_ms,
        p95_latency_ms: a.p95_latency_ms,
        avg_ttft_ms: a.avg_ttft_ms
      }
    )
    |> Repo.all(timeout: stats_timeout())
  end

  defp model_ranking_min_latency(group_id, opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    agg =
      RequestLog
      |> served_only()
      |> where([rl], not is_nil(rl.model_id))
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> group_by([rl], rl.model_id)
      |> select([rl], %{
        model_id: rl.model_id,
        avg_latency_ms:
          fragment(
            "AVG(?) FILTER (WHERE NOT ((COALESCE(?, 0) >= 400 OR COALESCE(?, 0) >= 400 OR (COALESCE(?, 0) = 200 AND ? IS NOT NULL AND ? = 'none')) AND COALESCE(?, 0) <= 0))",
            rl.latency_ms,
            rl.status_code,
            rl.provider_status_code,
            rl.status_code,
            rl.error_reason,
            rl.cost_source,
            rl.latency_ms
          )
      })

    from(a in subquery(agg),
      join: ma in Model,
      on: a.model_id == ma.id,
      select: fragment("MIN(?)", a.avg_latency_ms)
    )
    |> Repo.one(timeout: stats_timeout())
    |> case do
      nil -> nil
      value -> to_float!(value)
    end
  end

  defp filter_model_id(query, nil), do: query
  defp filter_model_id(query, id), do: where(query, [rl], rl.model_id == ^id)

  # -----------------------------------------------------------------------
  # usage_by_hour_of_day/2
  # -----------------------------------------------------------------------

  @doc """
  Distribución de requests por hora del día (hora local del timezone),
  agregada sobre el período. Devuelve siempre 24 filas (horas 0-23) con
  zero-fill — sirve para ver patrones recurrentes de uso ("¿a qué horas
  se usa más?").

  Cada fila: `%{hour: 0..23, request_count: integer}`.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
    * `:timezone` — IANA zone for the hour-of-day extraction; default `"Etc/UTC"`
  """
  @spec usage_by_hour_of_day(String.t() | nil, keyword()) :: [map()]
  def usage_by_hour_of_day(group_id \\ nil, opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    counts =
      RequestLog
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> select([rl], %{
        hour:
          fragment(
            "CAST(EXTRACT(hour FROM (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?) AS integer)",
            rl.inserted_at,
            ^timezone
          ),
        id: rl.id
      })
      |> subquery()
      |> then(fn subq ->
        from(h in subq, group_by: h.hour, select: %{hour: h.hour, request_count: count(h.id)})
      end)
      |> Repo.all(timeout: stats_timeout())
      |> Map.new(fn row -> {row.hour, row.request_count} end)

    for hour <- 0..23 do
      %{hour: hour, request_count: Map.get(counts, hour, 0)}
    end
  end

  # -----------------------------------------------------------------------
  # usage_by_hour_of_day_by_provider/1
  # -----------------------------------------------------------------------

  @doc """
  Perfil horario del período, desglosado por proveedor — la misma tarjeta
  que "Hoy por hora · por proveedor" de En vivo, agregada sobre la ventana
  del Resumen. (Con el período "Hoy" el Resumen NO pasa por acá: ese día lo
  dibuja con el agregado del día UTC en curso,
  `Tokengate.Logs.today_usage_by_hour_provider/0`, para que mida la misma
  ventana que sus KPI y que el tope global.)

  Devuelve siempre las 24 horas (`0..23`, zero-filled, para que el eje se
  dibuje siempre). La hora es la **local del timezone**, no UTC: el Resumen
  pregunta "¿a qué horas se usa?" sobre el período entero, y esa lectura es
  la del usuario. Cada fila:

      %{
        hour: 0..23,
        total_requests: integer,
        total_cost_usd: Decimal.t(),      # suma de costos cobrados
        providers: [
          %{
            provider_name: String.t(),
            requests: integer,
            cost_usd: Decimal.t()
          }
        ]
      }

  `providers` va ordenado por requests desc (el frontend apila en ese
  orden). Los logs sin `provider_id` caen en "sin proveedor".

  Barata por el mismo camino que la de En vivo: **una** consulta agregada
  agrupada por (hora, proveedor), sin joins — los nombres se resuelven
  después, en una segunda consulta acotada a los ids que aparecieron. La
  salida es idéntica a la de `Logs.today_usage_by_hour_provider/0` para que
  las DOS pestañas alimenten la misma gráfica.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
    * `:timezone` — IANA zone for the hour-of-day extraction; default `"Etc/UTC"`
  """
  @spec usage_by_hour_of_day_by_provider(keyword()) :: [map()]
  def usage_by_hour_of_day_by_provider(opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    # El bucket horario se materializa en la subquery (misma razón que en
    # `hourly_series/2`: Postgres trata `date_trunc(... AT TIME ZONE $1)` del
    # SELECT y del GROUP BY como expresiones distintas por ir con parámetros
    # separados, y exige que la columna "aparezca" en el GROUP BY).
    #
    # El nombre del proveedor tampoco entra al agregado: resolverlo exige un
    # JOIN por cada fila del período. Se agrupa por `provider_id` — lo único
    # que identifica al proveedor — y el nombre se resuelve después, sobre las
    # ~16 filas (hora × proveedor) del resultado.
    bucketed =
      RequestLog
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> select([rl], %{
        hour:
          fragment(
            "CAST(EXTRACT(hour FROM (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?) AS integer)",
            rl.inserted_at,
            ^timezone
          ),
        provider_id: rl.provider_id,
        id: rl.id,
        cost_usd: rl.provider_cost_usd
      })
      |> subquery()

    rows =
      from(b in bucketed,
        group_by: [b.hour, b.provider_id],
        select: %{
          hour: b.hour,
          provider_id: b.provider_id,
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.cost_usd),
          request_count: fragment("count(*)")
        }
      )
      |> Repo.all(timeout: stats_timeout())

    hour_provider_profile(rows)
  end

  @doc """
  Ensambla el perfil hora × proveedor a partir de filas planas
  `%{hour, provider_id, request_count, cost_usd}` — las 24 horas siempre
  presentes, proveedores colapsados por nombre. Pública porque el lado
  híbrido (`StatsQueries`) alimenta el mismo ensamblador con rollup + cola
  cruda en vez de un escaneo completo de `request_logs`.
  """
  def hour_provider_profile(rows) do
    identities = provider_identity_by_id(rows)
    by_hour = Enum.group_by(rows, & &1.hour)

    for hour <- 0..23 do
      # Varios `provider_id` pueden compartir nombre (o no tener nombre): se
      # colapsan en una sola fila del desglose, como en el resto de las
      # gráficas apiladas del hub.
      providers =
        by_hour
        |> Map.get(hour, [])
        |> Enum.map(&with_provider_identity(&1, identities))
        |> Enum.group_by(& &1.provider_name)
        |> Enum.map(fn {provider_name, entries} ->
          %{
            provider_name: provider_name,
            # El logo también se colapsa: si dos ids comparten nombre, sirve
            # cualquiera de los dos que traiga logo del catálogo.
            provider_logo_url: Enum.find_value(entries, & &1.provider_logo_url),
            requests: Enum.reduce(entries, 0, &(&1.requests + &2)),
            cost_usd:
              Enum.reduce(entries, Decimal.new(0), fn e, acc ->
                Decimal.add(acc, e.cost_usd)
              end)
          }
        end)
        |> Enum.sort_by(& &1.requests, :desc)

      %{
        hour: hour,
        total_requests: Enum.reduce(providers, 0, &(&1.requests + &2)),
        total_cost_usd:
          Enum.reduce(providers, Decimal.new(0), fn p, acc -> Decimal.add(acc, p.cost_usd) end),
        providers: providers
      }
    end
  end

  # Identidad de cada proveedor presente en las filas agregadas (nombre y logo
  # del catálogo), en una sola consulta. Un id nil o ya borrado cae al
  # `@no_provider` del llamador en vez de desaparecer del gráfico.
  defp provider_identity_by_id(rows) do
    ids = rows |> Enum.map(& &1.provider_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    case ids do
      [] ->
        %{}

      ids ->
        from(p in Provider, where: p.id in ^ids, select: {p.id, p.name, p.logo_url})
        |> Repo.all(timeout: stats_timeout())
        |> Map.new(fn {id, name, logo_url} -> {id, %{name: name, logo_url: logo_url}} end)
    end
  end

  defp with_provider_identity(row, identities) do
    identity = Map.get(identities, row.provider_id, %{name: @no_provider, logo_url: nil})

    %{
      provider_name: identity.name || @no_provider,
      provider_logo_url: identity.logo_url,
      requests: row.request_count,
      cost_usd: Decimal.new(to_string(row.cost_usd))
    }
  end

  # -----------------------------------------------------------------------
  # usage_by_model_provider_stacked/2
  # -----------------------------------------------------------------------

  @doc """
  Requests agrupados por model model, con desglose por proveedor (`providers`).

  Devuelve una lista de models, cada uno con su total de requests y la lista
  de proveedores que lo sirvieron (con requests y costo).

  Las barras horizontales de la gráfica de stats usan esta data: una barra
  por modelo, segmentos apilados por proveedor.

  ## Opciones

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec usage_by_model_provider_stacked(keyword()) :: [map()]
  def usage_by_model_provider_stacked(opts \\ []) do
    model_provider_stacked(model_provider_flat_rows(opts), Keyword.take(opts, [:sort_by, :limit]))
  end

  @doc """
  Filas planas modelo × proveedor (una por proveedor usado) sobre
  `request_logs`: `%{model_id, model_name, provider_id, provider_stats_id,
  provider_name, provider_logo_url, request_count, cost_usd}`.

  El proveedor sale de la columna `provider_id` de la propia fila: la ruta
  (`model_routes`) puede haberse borrado y el log sigue sabiendo quién lo
  sirvió. `provider_id` y `provider_stats_id` son el mismo id del PROVEEDOR —
  la misma forma que produce `StatsQueries.rollup_model_provider_rows/1`, para
  que el híbrido (rollup + cola cruda) no parta un proveedor en dos filas.

  Pública porque el híbrido (`StatsQueries`) la reusa acotada a la cola fresca.
  """
  def model_provider_flat_rows(opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    RequestLog
    |> maybe_from(from)
    |> maybe_to(to)
    |> maybe_member_ids(Keyword.get(opts, :member_ids))
    |> join(:left, [rl], ma in Model, on: rl.model_id == ma.id)
    |> join(:left, [rl], p in Provider, on: rl.provider_id == p.id)
    |> group_by(
      [rl, ma, p],
      [ma.id, ma.name, p.id, p.name, p.logo_url]
    )
    |> select(
      [rl, ma, p],
      %{
        model_id: ma.id,
        model_name: ma.name,
        provider_id: p.id,
        # Id del PROVEEDOR (no del model_provider): es el que abre su
        # detalle en /stats/providers/:id desde el Resumen.
        provider_stats_id: p.id,
        provider_name: p.name,
        provider_logo_url: p.logo_url,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      }
    )
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        model_id: row.model_id,
        model_name: row.model_name || "—",
        provider_id: row.provider_id,
        provider_stats_id: row.provider_stats_id,
        provider_name: row.provider_name || "—",
        provider_logo_url: row.provider_logo_url,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd))
      }
    end)
  end

  @doc """
  Ensambla la gráfica apilada modelo × proveedor a partir de filas planas
  `%{model_id, model_name, provider_id, provider_stats_id, provider_name,
  provider_logo_url, request_count, cost_usd}`. Pública por la misma razón
  que `hour_provider_profile/1`: el híbrido la alimenta con rollup + cola.
  """
  def model_provider_stacked(rows, opts \\ []) do
    sort_by = Keyword.get(opts, :sort_by, :requests)
    limit = Keyword.get(opts, :limit, 10)

    # Agrupar por modelo
    grouped =
      rows
      |> Enum.group_by(& &1.model_id)
      |> Enum.map(fn {model_id, entries} ->
        model_name = List.first(entries).model_name

        providers =
          entries
          |> Enum.group_by(&{&1.provider_id, &1.provider_name})
          |> Enum.map(fn {{_pid, provider_name}, p_entries} ->
            requests = Enum.reduce(p_entries, 0, &(&1.request_count + &2))

            cost =
              Enum.reduce(p_entries, Decimal.new(0), fn e, acc ->
                Decimal.add(acc, e.cost_usd)
              end)

            %{
              provider_name: provider_name,
              provider_stats_id: List.first(p_entries).provider_stats_id,
              provider_logo_url: Enum.find_value(p_entries, & &1.provider_logo_url),
              requests: requests,
              cost_usd: cost
            }
          end)
          |> Enum.sort_by(& &1.requests, :desc)

        total_requests = Enum.reduce(providers, 0, &(&1.requests + &2))

        total_cost =
          Enum.reduce(providers, Decimal.new(0), fn p, acc -> Decimal.add(acc, p.cost_usd) end)

        %{
          model_id: model_id,
          model_name: model_name,
          total_requests: total_requests,
          total_cost_usd: total_cost,
          providers: providers
        }
      end)

    sorted =
      case sort_by do
        :cost ->
          Enum.sort(grouped, fn a, b ->
            case Decimal.compare(a.total_cost_usd, b.total_cost_usd) do
              :eq -> a.total_requests >= b.total_requests
              :gt -> true
              :lt -> false
            end
          end)

        _ ->
          Enum.sort_by(grouped, & &1.total_requests, :desc)
      end

    if is_integer(limit), do: Enum.take(sorted, limit), else: sorted
  end

  # -----------------------------------------------------------------------
  # busiest_hours/2 y busiest_minutes/2
  # -----------------------------------------------------------------------

  @doc """
  Top N horas (buckets `date_trunc('hour')`) con más requests en el
  período, ordenadas desc. Cada fila: `%{bucket: DateTime, request_count}`.
  """
  @spec busiest_hours(String.t() | nil, keyword()) :: [map()]
  def busiest_hours(group_id \\ nil, opts \\ []),
    do: busiest_buckets(group_id, "hour", opts)

  @doc """
  Top N minutos (buckets `date_trunc('minute')`) con más requests en el
  período, ordenados desc. Cada fila: `%{bucket: DateTime, request_count}`.
  """
  @spec busiest_minutes(String.t() | nil, keyword()) :: [map()]
  def busiest_minutes(group_id \\ nil, opts \\ []),
    do: busiest_buckets(group_id, "minute", opts)

  # The local-day bucket is computed ONCE per row (`date_trunc(?, ts AT TIME
  # ZONE tz)` -> a local timestamp) and converted back to timestamptz once per
  # GROUP, in the outer query: the round-trip conversion is the expensive half
  # and it only has to run over the distinct buckets, not over every log. Both
  # layers are needed because Postgres only matches the group key when the
  # expression is textually identical, and the ORDER BY tie-break must keep
  # ordering by the CONVERTED bucket (the timestamptz the caller sees) so the
  # top-N at a count tie is unchanged.
  defp busiest_buckets(group_id, unit, opts) when unit in ["hour", "minute"] do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    limit = Keyword.get(opts, :limit, 5)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    metric = Keyword.get(opts, :metric, :requests)

    bucketed =
      RequestLog
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> select([rl], %{
        bucket: fragment("date_trunc(?, ? AT TIME ZONE ?)", ^unit, rl.inserted_at, ^timezone),
        provider_cost_usd: rl.provider_cost_usd
      })
      |> subquery()

    counts =
      from(b in bucketed,
        group_by: b.bucket,
        select: %{
          bucket: b.bucket,
          request_count: count(),
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.provider_cost_usd)
        }
      )
      |> subquery()

    ordered =
      case metric do
        :cost ->
          order_by(counts, [c],
            desc: c.cost_usd,
            desc: c.request_count,
            asc: fragment("? AT TIME ZONE ?", c.bucket, ^timezone)
          )

        _ ->
          order_by(counts, [c],
            desc: c.request_count,
            asc: fragment("? AT TIME ZONE ?", c.bucket, ^timezone)
          )
      end

    from(c in ordered,
      limit: ^limit,
      select: %{
        bucket: fragment("? AT TIME ZONE ?", c.bucket, ^timezone),
        request_count: c.request_count,
        cost_usd: c.cost_usd
      }
    )
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        bucket: to_utc_datetime(row.bucket),
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # peak_concurrency/2
  # -----------------------------------------------------------------------

  @doc """
  Estima el pico de requests concurrentes en el período.

  `request_logs` no persiste concurrencia — se reconstruye a partir del
  intervalo de vuelo de cada request: `[inserted_at - latency_ms, inserted_at]`
  (el log se escribe al completar). Un sweep line sobre los eventos +1/-1
  da el máximo traslape. Requests con `latency_ms` nil cuentan como
  instantáneos en su `inserted_at`.

  Devuelve `%{max_concurrent: integer, at: DateTime | nil}` — `at` es el
  primer momento en que se alcanzó el máximo; nil si no hubo requests.

  El sweep corre en Postgres (suma acumulativa sobre los eventos ordenados),
  no en memoria de la BEAM: la versión anterior cargaba `(inserted_at,
  latency_ms)` de todo el período y ordenaba en Elixir, lo que con la ventana
  completa sobre un millón de filas costaba segundos de CPU y cientos de MB por
  recarga. El resultado es idéntico — incluido el empate a favor de los
  finales (-1) sobre los inicios (+1) en el mismo timestamp.

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
  """
  @spec peak_concurrency(String.t() | nil, keyword()) :: map()
  def peak_concurrency(group_id \\ nil, opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    base =
      RequestLog
      |> maybe_join_group(group_id)
      |> maybe_from(from)
      |> maybe_to(to)

    # Cada log aporta dos eventos: su inicio (+1) y su fin (-1). El inicio
    # retrocede `latency_ms`; `nil` = instantáneo (mismo ts que el fin).
    starts =
      from(rl in base,
        select: %{
          ts:
            fragment(
              "? - (COALESCE(?, 0) * interval '1 millisecond')",
              rl.inserted_at,
              rl.latency_ms
            ),
          delta: 1
        }
      )

    ends = from(rl in base, select: %{ts: rl.inserted_at, delta: -1})

    # El orden del window reproduce el del sweep en Elixir: por timestamp y,
    # en empate, los finales (-1) antes que los inicios (+1) — un request que
    # termina justo cuando otro empieza no cuenta como concurrente.
    runs =
      from(e in subquery(union_all(starts, ^ends)),
        select: %{
          ts: e.ts,
          run: over(sum(e.delta), order_by: [asc: e.ts, asc: e.delta])
        }
      )

    # El pico es el mayor `run`; `at` el primer ts que lo alcanzó. Un `run`
    # máximo solo puede venir de un evento +1 (un -1 lo habría superado
    # antes), así que ordenar por ts ascendente da el primer instante real.
    from(r in subquery(runs),
      order_by: [desc: r.run, asc: r.ts],
      limit: 1,
      select: %{max_concurrent: r.run, at: r.ts}
    )
    |> Repo.one(timeout: stats_timeout())
    |> case do
      nil -> %{max_concurrent: 0, at: nil}
      row -> %{max_concurrent: row.max_concurrent, at: to_utc_datetime(row.at)}
    end
  end

  # -----------------------------------------------------------------------
  # member_usage_tiers/2
  # -----------------------------------------------------------------------

  @doc """
  Clasifica a los miembros de un perfil de límites en 3 tiers de uso: alto, regular, bajo.

  Combina volumen (tokens, costo, requests), frecuencia (días activos),
  y concurrencia (pico de requests simultáneos por minuto) en un score
  compuesto 0-100. Después aplica terciles para dividir en 3 grupos.

  ## Clasificación

    * `"alto"`   — score ≥ 66 (tercil superior)
    * `"regular"` — score 33-65 (tercil medio)
    * `"bajo"`   — score < 33 (tercil inferior) o sin actividad

  ## Métricas por miembro

      %{
        group_member_id: binary,
        group_name: String.t(),
        user_email: String.t(),
        user_name: String.t() | nil,
        request_count: integer,
        cost_usd: Decimal,
        prompt_tokens: integer,
        completion_tokens: integer,
        active_days: integer,        # días distintos con al menos 1 request
        peak_rpm: integer,            # máximo requests en 1 minuto
        avg_rpm: float,              # promedio de requests por minuto activo
        p95_rpm: integer,             # percentil 95 de RPM (sostenido)
        score: integer,               # 0-100 compuesto
        tier: String.t()              # "alto" | "regular" | "bajo"
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec member_usage_tiers(String.t() | nil, keyword()) :: [map()]
  def member_usage_tiers(group_id \\ nil, opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    base_query =
      RequestLog
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> join(:inner, [_, tm], t in assoc(tm, :group))
      |> join(:inner, [_, tm], u in assoc(tm, :user))
      |> maybe_member_group_filter(group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))

    # Base aggregates per member
    members =
      base_query
      |> group_by([rl, tm, t, u], [tm.id, t.name, u.email, u.name])
      |> select([rl, tm, t, u], %{
        group_member_id: tm.id,
        group_name: t.name,
        user_email: u.email,
        user_name: u.name,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        active_days:
          fragment(
            "COUNT(DISTINCT date_trunc('day', ?))",
            rl.inserted_at
          )
      })
      |> Repo.all(timeout: stats_timeout())
      |> Enum.map(fn row ->
        Map.put(row, :cost_usd, Decimal.new(to_string(row.cost_usd)))
      end)

    member_ids = Enum.map(members, & &1.group_member_id)

    # RPM stats per member (peak, avg, p95)
    rpm_stats = rpm_stats_per_member(member_ids, from, to)

    # Merge and compute score + tier
    members
    |> Enum.map(fn member ->
      stats = Map.get(rpm_stats, member.group_member_id, %{})

      member
      |> Map.merge(%{
        peak_rpm: Map.get(stats, :peak_rpm, 0),
        avg_rpm: Map.get(stats, :avg_rpm, 0.0),
        p95_rpm: Map.get(stats, :p95_rpm, 0)
      })
    end)
    |> assign_scores_and_tiers()
  end

  defp rpm_stats_per_member([], _from, _to), do: %{}

  # Buckets (member × minute) stay in Postgres: the outer aggregate turns
  # them into one row per member with max/avg/p95 — the BEAM no longer
  # materializes 50k-200k bucket rows for a 30-day window just to sort
  # them per member. `percentile_disc(0.95)` over the per-minute counts is
  # the same nearest-rank p95 the old `Enum.sort` + `ceil(0.95 * count)`
  # computed.
  defp rpm_stats_per_member(member_ids, from, to) do
    minute_buckets =
      RequestLog
      |> where([rl], rl.group_member_id in ^member_ids)
      |> maybe_from(from)
      |> maybe_to(to)
      |> group_by([rl], [rl.group_member_id, fragment("date_trunc('minute', ?)", rl.inserted_at)])
      |> select([rl], %{
        group_member_id: rl.group_member_id,
        rpm: count(rl.id)
      })
      |> subquery()

    stats =
      from(b in minute_buckets,
        group_by: b.group_member_id,
        select: %{
          group_member_id: b.group_member_id,
          bucket_count: count(b.rpm),
          peak_rpm: max(b.rpm),
          avg_rpm: fragment("AVG(?)", b.rpm),
          p95_rpm: fragment("percentile_disc(0.95) WITHIN GROUP (ORDER BY ?)", b.rpm)
        }
      )
      |> Repo.all(timeout: stats_timeout())

    stats
    |> Map.new(fn row ->
      avg_rpm =
        row.avg_rpm && row.avg_rpm |> Decimal.to_float() |> Float.round(1)

      # Same thin-sample rule as before: with <20 buckets the sample is too
      # sparse for a percentile — the peak is the honest figure.
      p95_rpm = if row.bucket_count < 20, do: row.peak_rpm, else: row.p95_rpm

      {row.group_member_id, %{peak_rpm: row.peak_rpm, avg_rpm: avg_rpm || 0.0, p95_rpm: p95_rpm}}
    end)
  end

  defp assign_scores_and_tiers(members) when members == [], do: []

  defp assign_scores_and_tiers(members) do
    # Compute max values for normalization
    max_tokens =
      members |> Enum.map(&(&1.prompt_tokens + &1.completion_tokens)) |> Enum.max(fn -> 1 end)

    max_cost = members |> Enum.map(&Decimal.to_float(&1.cost_usd)) |> Enum.max(fn -> 1.0 end)
    max_requests = members |> Enum.map(& &1.request_count) |> Enum.max(fn -> 1 end)
    max_active_days = members |> Enum.map(& &1.active_days) |> Enum.max(fn -> 1 end)
    max_peak_rpm = members |> Enum.map(& &1.peak_rpm) |> Enum.max(fn -> 1 end)
    max_p95_rpm = members |> Enum.map(& &1.p95_rpm) |> Enum.max(fn -> 1 end)

    members
    |> Enum.map(fn m ->
      total_tokens = m.prompt_tokens + m.completion_tokens
      cost_float = Decimal.to_float(m.cost_usd)

      # Weighted score 0-100
      score =
        round(
          0.25 * normalize(total_tokens, max_tokens) +
            0.20 * normalize(cost_float, max_cost) +
            0.15 * normalize(m.request_count, max_requests) +
            0.15 * normalize(m.active_days, max_active_days) +
            0.15 * normalize(m.peak_rpm, max_peak_rpm) +
            0.10 * normalize(m.p95_rpm, max_p95_rpm)
        )

      tier =
        cond do
          score >= 66 -> "alto"
          score >= 33 -> "regular"
          true -> "bajo"
        end

      Map.merge(m, %{score: score, tier: tier})
    end)
    |> Enum.sort_by(& &1.score, :desc)
  end

  defp normalize(value, max) when max > 0, do: min(value / max * 100, 100.0)
  defp normalize(_value, _max), do: 0.0

  # -----------------------------------------------------------------------
  # top_errors/2
  # -----------------------------------------------------------------------

  @doc """
  Top códigos de error HTTP en el período (status_code >= 400, la
  convención de fallo del repo), ordenados por cantidad desc.

  Cada fila: `%{status_code: integer, error_count: integer}`.

  ## Options

    * `:from`  — `inserted_at >= from` (DateTime)
    * `:to`    — `inserted_at <= to` (DateTime)
    * `:limit` — default 5
    * `:member_ids` — restrict to logs of these group-member ids (scoping)
  """
  @spec top_errors(String.t() | nil, keyword()) :: [map()]
  def top_errors(group_id \\ nil, opts \\ []) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    limit = Keyword.get(opts, :limit, 5)

    RequestLog
    |> where([rl], rl.status_code >= 400)
    |> maybe_join_group(group_id)
    |> maybe_from(from)
    |> maybe_to(to)
    |> maybe_member_ids(Keyword.get(opts, :member_ids))
    |> group_by([rl], rl.status_code)
    |> order_by([rl], desc: count(rl.id), asc: rl.status_code)
    |> limit(^limit)
    |> select([rl], %{
      status_code: rl.status_code,
      error_count: count(rl.id)
    })
    |> Repo.all(timeout: stats_timeout())
  end

  # -----------------------------------------------------------------------
  # hourly_series_for_model/2
  # -----------------------------------------------------------------------

  @doc """
  Returns an hour-bucketed series for a specific model model, including
  token breakdown and cost. Used by the cost calculator to compare real
  spend vs estimated spend.

  Each row is:

      %{
        hour: DateTime,
        request_count: integer,
        prompt_tokens: integer,
        completion_tokens: integer,
        cache_read_tokens: integer,
        cache_creation_tokens: integer,
        cost_usd: Decimal   # real provider cost (included + pay_per_token)
      }

  ## Options

    * `:from` — `inserted_at >= from` (DateTime)
    * `:to`   — `inserted_at <= to` (DateTime)
    * `:model_provider_id` — restrict to one lane (`request_logs.model_provider_id`)
    * `:credential_id` — restrict to one credential (`request_logs.credential_id`)
    * `:timezone` — IANA zone for local-hour bucketing; default `"Etc/UTC"`

  Without `:model_provider_id` / `:credential_id` the series covers every lane
  of the model, exactly as before those opts existed.
  """
  @spec hourly_series_for_model(String.t() | nil, keyword()) :: [map()]
  def hourly_series_for_model(model_id, opts \\ [])

  def hourly_series_for_model(nil, _opts), do: []

  def hourly_series_for_model(model_id, opts) when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> where([rl], rl.model_id == ^model_id)
      |> maybe_model_provider_id(Keyword.get(opts, :model_provider_id))
      |> maybe_credential_id(Keyword.get(opts, :credential_id))
      |> maybe_from(from)
      |> maybe_to(to)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        id: rl.id,
        provider_cost_usd: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        cache_read_tokens: rl.cache_read_tokens,
        cache_creation_tokens: rl.cache_creation_tokens
      })
      |> subquery()

    query =
      from(b in bucketed,
        group_by: b.bucket,
        order_by: b.bucket,
        select: %{
          hour: b.bucket,
          request_count: count(b.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.provider_cost_usd),
          prompt_tokens: coalesce(sum(b.prompt_tokens), 0),
          completion_tokens: coalesce(sum(b.completion_tokens), 0),
          cache_read_tokens: coalesce(sum(b.cache_read_tokens), 0),
          cache_creation_tokens: coalesce(sum(b.cache_creation_tokens), 0)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        hour: to_utc_datetime(row.hour),
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens
      }
    end)
  end

  # -----------------------------------------------------------------------
  # Rollup-backed reads (request_metrics_hourly)
  #
  # All of these are rollup-first with a request_logs fallback when the
  # rollup returns no rows for the range (fresh deploy before the initial
  # backfill, or genuinely no traffic — in both cases the fallback query
  # is cheap). Once `Metrics.RollupWorker` / the backfill has populated
  # the range, reads sum ≤ 24×days×dimensions rollup rows instead of
  # scanning every request log in range.
  # -----------------------------------------------------------------------

  @doc """
  Member-scoped hour-bucketed series, served from the
  `request_metrics_hourly` rollup with a `request_logs` fallback.

  Same row shape as `hourly_series/2`:

      %{hour: DateTime, request_count: integer, cost_usd: Decimal,
        prompt_tokens: integer, completion_tokens: integer,
        total_latency_ms: integer}

  `member_ids` of `[]` short-circuits to `[]` (same contract as the old
  DashboardLive implementation).

  ## Options

    * `:from` — DateTime (required)
    * `:to`   — DateTime (optional upper bound)
    * `:timezone` — IANA zone for local-hour bucketing; default `"Etc/UTC"`
  """
  @spec hourly_series_for_members([term()], keyword(), String.t()) :: [map()]
  def hourly_series_for_members(member_ids, opts \\ [], timezone \\ "Etc/UTC")
      when is_list(member_ids) do
    case hourly_series_from_rollup(
           Keyword.merge(opts, timezone: timezone, member_ids: member_ids)
         ) do
      [] when member_ids != [] ->
        request_logs_series_for_members(member_ids, opts, timezone)

      [] ->
        []

      rows ->
        rows
    end
  end

  @doc """
  Same as `hourly_series_for_members/3`, but scoped by **user id** — the
  durable identity (`request_logs.user_id`). Survives membership rotation:
  a log written under a since-deleted membership still counts for its user,
  both in the rollup half (`user_id` bucket dimension) and in the raw
  fallback.

  `[]` when `user_ids` is `[]`.
  """
  def hourly_series_for_users(user_ids, opts \\ [], timezone \\ "Etc/UTC")
      when is_list(user_ids) do
    case hourly_series_from_rollup(Keyword.merge(opts, timezone: timezone, user_ids: user_ids)) do
      [] when user_ids != [] ->
        request_logs_series_for_users(user_ids, opts, timezone)

      [] ->
        []

      rows ->
        rows
    end
  end

  @doc """
  Hour-bucketed series served directly from the `request_metrics_hourly`
  rollup table (no fallback). See `hourly_series_for_members/3`.

  ## Options

    * `:from` — DateTime (required)
    * `:to`   — DateTime (optional)
    * `:timezone` — IANA zone; default `"Etc/UTC"`
    * `:member_ids` — restrict to these group-member ids; `nil` = org-wide
  """
  @spec hourly_series_from_rollup(keyword()) :: [map()]
  def hourly_series_from_rollup(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    member_ids = Keyword.get(opts, :member_ids)
    user_ids = Keyword.get(opts, :user_ids)

    bucketed =
      RequestMetricsHourly
      |> maybe_rollup_from(from)
      |> maybe_rollup_to(to)
      |> maybe_rollup_member_ids(member_ids)
      |> maybe_rollup_user_ids(user_ids)
      |> select([m], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?",
            m.hour_utc,
            ^timezone
          ),
        request_count: m.request_count,
        cost_micro: m.cost_micro,
        prompt_tokens: m.prompt_tokens,
        completion_tokens: m.completion_tokens,
        total_latency_ms: m.total_latency_ms
      })
      |> subquery()

    from(b in bucketed,
      group_by: b.bucket,
      order_by: b.bucket,
      select: %{
        hour: b.bucket,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        cost_usd: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", b.total_latency_ms)
      }
    )
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        hour: to_utc_datetime(row.hour),
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_usd),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # request_logs fallback for hourly_series_for_members/3 — the exact query
  # DashboardLive used before the rollup existed. Kept here (not in the
  # LiveView) so the parity is testable in one place.
  defp request_logs_series_for_members(member_ids, opts, timezone) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)

    # Bucket by LOCAL hour (same subquery rationale as hourly_series/2:
    # Postgres rejects parametrized GROUP BY vs SELECT).
    bucketed =
      RequestLog
      |> where([rl], rl.group_member_id in ^member_ids and rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        id: rl.id,
        provider_cost_usd: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        latency_ms: rl.latency_ms
      })
      |> subquery()

    series_from_bucketed(bucketed)
  end

  # Raw fallback scoped by user id — same shape, durable identity. Logs whose
  # membership was rotated (group_member_id NULL) still match here.
  defp request_logs_series_for_users(user_ids, opts, timezone) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)

    bucketed =
      RequestLog
      |> where([rl], rl.user_id in ^user_ids and rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        id: rl.id,
        provider_cost_usd: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        latency_ms: rl.latency_ms
      })
      |> subquery()

    series_from_bucketed(bucketed)
  end

  defp series_from_bucketed(bucketed) do
    query =
      from(b in bucketed,
        group_by: b.bucket,
        order_by: b.bucket,
        select: %{
          hour: b.bucket,
          request_count: count(b.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.provider_cost_usd),
          prompt_tokens: coalesce(sum(b.prompt_tokens), 0),
          completion_tokens: coalesce(sum(b.completion_tokens), 0),
          total_latency_ms: coalesce(sum(b.latency_ms), 0)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        hour: to_utc_datetime(row.hour),
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  @doc """
  Member-scoped cost/token summary, rollup-first with a request_logs
  fallback. Same shape as `Logs.cost_summary_for_members/2` plus
  `:error_count`:

      %{total_cost_usd: Decimal, ..., request_count: integer, error_count: integer}

  ## Options

    * `:from` / `:to` — DateTime range (`:from` required)
    * `:member_ids` — `nil` = org-wide; `[]` returns zeroes without querying
  """
  @spec summary_for_members(keyword()) :: map()
  def summary_for_members(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    member_ids = Keyword.get(opts, :member_ids)

    cond do
      member_ids == [] ->
        zero_summary()

      true ->
        summary = summary_from_rollup(from: from, to: to, member_ids: member_ids)

        if summary.request_count == 0 do
          # No rollup rows for the range (fresh deploy before the initial
          # backfill, or genuinely no traffic) — fall back to the
          # request_logs aggregation, same contract as before the rollup.
          fallback_summary_for_members(member_ids, from, to)
        else
          summary
        end
    end
  end

  defp fallback_summary_for_members(member_ids, from, to) do
    member_ids
    |> Logs.cost_summary_for_members(%{from: from, to: to})
    |> Map.merge(%{error_count: 0})
  end

  @doc """
  Summary served directly from the `request_metrics_hourly` rollup (no
  fallback). Costs are exact-integer micro-USD sums converted back to
  Decimal — bounded rounding error of 1 micro-dollar per
  hour-bucket-dimension, invisible at dashboard precision.

  ## Options

    * `:from` / `:to` — DateTime range
    * `:member_ids` — `nil` = org-wide
  """
  @spec summary_from_rollup(keyword()) :: map()
  def summary_from_rollup(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    member_ids = Keyword.get(opts, :member_ids)
    user_ids = Keyword.get(opts, :user_ids)

    result =
      RequestMetricsHourly
      |> maybe_rollup_from(from)
      |> maybe_rollup_to(to)
      |> maybe_rollup_member_ids(member_ids)
      |> maybe_rollup_user_ids(user_ids)
      |> maybe_rollup_model_id(Keyword.get(opts, :model_id))
      |> maybe_rollup_provider_id(Keyword.get(opts, :provider_id))
      |> select([m], %{
        total_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        total_prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        total_completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        total_cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        total_cache_creation_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
        latency_count: fragment("COALESCE(SUM(?), 0)::bigint", m.latency_count),
        # Additive TTFT measures. They count EVERY sample of the bucket, the
        # classifier's own call included, so this count is the real sample
        # count behind `avg_ttft_ms`. A bucket written before the columns
        # existed sums as NULL/0 — callers ask
        # `HourlyAggregate.ttft_populated?/2` before trusting them.
        ttft_count: fragment("COALESCE(SUM(?), 0)::bigint", m.ttft_count),
        ttft_ms_total: fragment("COALESCE(SUM(?), 0)::bigint", m.ttft_ms_total)
      })
      |> Repo.one(timeout: stats_timeout())

    avg_latency_ms =
      if result.latency_count > 0,
        do: Float.round(result.total_latency_ms / result.latency_count, 1),
        else: nil

    avg_ttft_ms =
      if result.ttft_count > 0,
        do: Float.round(result.ttft_ms_total / result.ttft_count, 1),
        else: nil

    %{
      total_cost_usd: micro_to_decimal(result.total_cost_micro),
      total_prompt_tokens: result.total_prompt_tokens,
      total_completion_tokens: result.total_completion_tokens,
      total_cache_read_tokens: result.total_cache_read_tokens,
      total_cache_creation_tokens: result.total_cache_creation_tokens,
      request_count: result.request_count,
      error_count: result.error_count,
      total_latency_ms: result.total_latency_ms,
      # Sample counts either side of a hybrid merge: see
      # `StatsQueries.merge_summaries/2`. The TTFT measures are additive, so
      # the count is the real number of samples the closed span measured and
      # the mean below is the same weighted mean `Logs.cost_summary/1`
      # publishes for the same rows.
      latency_count: result.latency_count,
      ttft_count: result.ttft_count,
      ttft_ms_total: result.ttft_ms_total,
      avg_latency_ms: avg_latency_ms,
      avg_tps: compute_tps(result.total_completion_tokens, result.total_latency_ms),
      avg_ttft_ms: avg_ttft_ms
    }
  end

  defp zero_summary do
    %{
      total_cost_usd: Decimal.new(0),
      total_prompt_tokens: 0,
      total_completion_tokens: 0,
      total_cache_read_tokens: 0,
      total_cache_creation_tokens: 0,
      request_count: 0,
      error_count: 0,
      total_latency_ms: 0,
      avg_latency_ms: nil,
      avg_tps: nil,
      avg_ttft_ms: nil
    }
  end

  # -----------------------------------------------------------------------
  # Rollup coverage (self-healing input)
  # -----------------------------------------------------------------------

  @doc """
  What the rollup currently covers: the newest aggregated bucket and the total
  bucket count.

  This is DATA coverage, not work coverage — an hour without traffic has no
  bucket, so an old newest bucket is not by itself a gap. `HourlyAggregate`
  compares it against the newest raw log hour (`HourlyAggregate.gap_hours/0`)
  to decide whether the rollup is behind and the readers are falling back to
  `request_logs` for hours the rollup should already own.
  """
  @spec coverage() :: %{last_hour_utc: DateTime.t() | nil, buckets: non_neg_integer()}
  def coverage do
    row =
      Repo.one(
        from(m in RequestMetricsHourly,
          select: %{last_hour_utc: max(m.hour_utc), buckets: count(m.id)}
        ),
        timeout: stats_timeout()
      )

    %{
      last_hour_utc:
        if(is_nil(row.last_hour_utc), do: nil, else: to_utc_datetime(row.last_hour_utc)),
      buckets: row.buckets
    }
  end

  @doc """
  Newest hour the rollup holds a bucket for, `nil` when it is empty.

  Read as `ORDER BY hour_utc DESC LIMIT 1`: Postgres answers it with a
  backward index scan over `request_metrics_hourly_hour_utc_idx`, so it costs
  one index page instead of `coverage/0`'s whole-table `count(id)`. The
  worker's gauge asks this once per tick, and nothing in that path consumes
  `buckets`.
  """
  @spec newest_hour() :: DateTime.t() | nil
  def newest_hour do
    hour =
      RequestMetricsHourly
      |> order_by([m], desc: m.hour_utc)
      |> limit(1)
      |> select([m], m.hour_utc)
      |> Repo.one(timeout: stats_timeout())

    if(is_nil(hour), do: nil, else: to_utc_datetime(hour))
  end

  # -----------------------------------------------------------------------
  # Rollup breakdowns (used by StatsQueries hybrid reads)
  # -----------------------------------------------------------------------

  @doc """
  Per-model breakdown straight from the rollup table. Same row shape as
  `breakdown_by_model/2` (minus `avg_tps` recomputed from summed latency).

  Options: `:from` (required), `:to`, `:member_ids`.
  """
  @spec breakdown_by_model_from_rollup(keyword()) :: [map()]
  def breakdown_by_model_from_rollup(opts \\ []) do
    group_by = Keyword.get(opts, :group_by, :model)

    base =
      RequestMetricsHourly
      |> rollup_served_only()
      |> maybe_rollup_from(Keyword.fetch!(opts, :from))
      |> maybe_rollup_to(Keyword.get(opts, :to))
      |> maybe_rollup_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_rollup_user_ids(Keyword.get(opts, :user_ids))
      |> maybe_rollup_model_id(Keyword.get(opts, :model_id))
      |> maybe_rollup_provider_id(Keyword.get(opts, :provider_id))
      |> join(:left, [m], ma in Model, on: m.model_id == ma.id, as: :model)

    query =
      case group_by do
        :model_provider ->
          base
          |> join(:left, [m], p in Provider, on: m.provider_id == p.id, as: :provider)
          |> group_by([model: ma, provider: p], [ma.id, p.id])
          |> order_by([m], desc: fragment("COALESCE(SUM(?), 0)", m.cost_micro))
          |> select([m, model: ma, provider: p], %{
            model_id: ma.id,
            model_name: ma.name,
            provider_id: p.id,
            provider_name: p.name,
            provider_logo_url: p.logo_url,
            market_input_price_per_1m: ma.market_input_price_per_1m,
            market_output_price_per_1m: ma.market_output_price_per_1m,
            market_cache_price_per_1m: ma.market_cache_price_per_1m,
            request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
            error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
            cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
            cache_creation_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
            total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
            billable_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_request_count),
            zero_cost_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_request_count),
            unpriced_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_request_count),
            billable_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_prompt_tokens),
            billable_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_completion_tokens),
            zero_cost_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_prompt_tokens),
            zero_cost_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_completion_tokens),
            unpriced_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_prompt_tokens),
            unpriced_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_completion_tokens)
          })

        _ ->
          base
          |> group_by([model: ma], ma.id)
          |> order_by([m], desc: fragment("COALESCE(SUM(?), 0)", m.cost_micro))
          |> select([m, model: ma], %{
            model_id: ma.id,
            model_name: ma.name,
            market_input_price_per_1m: ma.market_input_price_per_1m,
            market_output_price_per_1m: ma.market_output_price_per_1m,
            market_cache_price_per_1m: ma.market_cache_price_per_1m,
            request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
            error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
            cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
            cache_creation_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
            total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
            # Medidas de cobertura ya calculadas por `HourlyAggregate` (cobertura
            # de fila: see the schema docs). El crudo del merge aplica los mismos
            # predicados sobre `request_logs.cost_source`.
            billable_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_request_count),
            zero_cost_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_request_count),
            unpriced_request_count:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_request_count),
            billable_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_prompt_tokens),
            billable_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.billable_completion_tokens),
            zero_cost_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_prompt_tokens),
            zero_cost_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_completion_tokens),
            unpriced_prompt_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_prompt_tokens),
            unpriced_completion_tokens:
              fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_completion_tokens)
          })
      end

    query
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      base_row = %{
        model_id: row.model_id,
        model_name: row.model_name || "—",
        market_input_price_per_1m: row.market_input_price_per_1m,
        market_output_price_per_1m: row.market_output_price_per_1m,
        market_cache_price_per_1m: row.market_cache_price_per_1m,
        request_count: row.request_count,
        error_count: row.error_count,
        cost_usd: micro_to_decimal(row.cost_usd_raw),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        total_latency_ms: row.total_latency_ms || 0,
        billable_request_count: row.billable_request_count || 0,
        zero_cost_request_count: row.zero_cost_request_count || 0,
        unpriced_request_count: row.unpriced_request_count || 0,
        billable_prompt_tokens: row.billable_prompt_tokens || 0,
        billable_completion_tokens: row.billable_completion_tokens || 0,
        zero_cost_prompt_tokens: row.zero_cost_prompt_tokens || 0,
        zero_cost_completion_tokens: row.zero_cost_completion_tokens || 0,
        unpriced_prompt_tokens: row.unpriced_prompt_tokens || 0,
        unpriced_completion_tokens: row.unpriced_completion_tokens || 0,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }

      if group_by == :model_provider do
        Map.merge(base_row, %{
          provider_id: row.provider_id,
          provider_name: row.provider_name || @no_provider,
          provider_logo_url: row.provider_logo_url
        })
      else
        base_row
      end
    end)
  end

  # -----------------------------------------------------------------------
  # Cost coverage (hybrid read)
  # -----------------------------------------------------------------------

  @doc """
  Cubos de cobertura de coste de la ventana: cuánto del tráfico SERVIDO
  tuvo precio conocido (pagado), fue gratis o fue sin precio ($0 `unpriced`),
  con los tokens que consumieron el tramo gratis y el sin precio. El cubo
  gratis ABSORBE el resto $0 (`none` —cache hit, error, rechazo— y la NULL
  legada): ya no existe "sin clasificar".

  La identidad que sostiene la lectura es

      request_count = billable + zero_cost + unpriced

  y vale POR MITAD: el rollup la reparte con las medidas que `HourlyAggregate`
  escribió sobre su población (`request_count` excluye `is_decision`) y el
  crudo, con los mismos predicados sobre `request_logs.cost_source` — así el
  resultado híbrido cuadra con su propio `request_count`.

  Híbrida como las lecturas FinOps vecinas (`finops_overview/1`): el rollup
  responde el tramo cerrado alineado a la hora cuando se lo justifica
  (`finops_rollup_span/2`, reconciliación de conteos incluida), la cola
  fresca ≤3 h y el bucket parcial inicial van crudos y un tramo sin
  respaldo del rollup hace caer la ventana ENTERA al crudo.

  Tokens: el rollup guarda el reparto gratis/sin precio (seis medidas) pero
  no el de pagado, así que la mitad rollup aporta tokens exactos sólo para
  gratis y sin precio — la rebanada de tokens pagados exigiría medidas
  nuevas en `request_metrics_hourly` (una migración, fuera del alcance).
  Los conteos de REQUESTS son exactos para los tres cubos en ambas mitades.

  Returns:

      %{
        request_count: integer,
        billable_requests: integer,
        zero_cost_requests: integer,
        unpriced_requests: integer,
        zero_cost_prompt_tokens: integer,
        zero_cost_completion_tokens: integer,
        unpriced_prompt_tokens: integer,
        unpriced_completion_tokens: integer,
        prompt_tokens: integer,
        completion_tokens: integer
      }

  ## Options

    * `:from` — REQUIRED; `inserted_at >= from`
    * `:to` — optional upper bound
    * `:member_ids` / `:user_ids` / `:service_id` / `:model_id` / `:provider_id`
  """
  @spec cost_coverage(keyword()) :: map()
  def cost_coverage(opts \\ []) do
    window = Map.new(opts) |> Logs.ensure_window!("Rollup.cost_coverage/1")

    legs =
      case finops_rollup_span(window, opts) do
        nil ->
          [coverage_raw_row(window.from, window.to, opts, nil)]

        %{from: rollup_from, to: rollup_to} ->
          [
            coverage_rollup_row(rollup_from, rollup_to, opts),
            coverage_raw_row(window.from, window.to, opts, {rollup_from, rollup_to})
          ]
      end

    coverage_result(legs)
  end

  # Contadores primarios de cada mitad, todos aditivos sobre la suya.
  @coverage_measures ~w(request_count billable zero_cost unpriced
    billable_prompt_tokens billable_completion_tokens
    zero_cost_prompt_tokens zero_cost_completion_tokens
    unpriced_prompt_tokens unpriced_completion_tokens
    prompt_tokens completion_tokens)a

  defp coverage_result(legs) do
    summed =
      Map.new(@coverage_measures, fn key ->
        {key, legs |> Enum.map(&(Map.get(&1, key) || 0)) |> Enum.sum()}
      end)

    effective_zero_prompt =
      max(
        summed.prompt_tokens - summed.billable_prompt_tokens - summed.unpriced_prompt_tokens,
        0
      )

    effective_zero_completion =
      max(
        summed.completion_tokens - summed.billable_completion_tokens -
          summed.unpriced_completion_tokens,
        0
      )

    %{
      request_count: summed.request_count,
      billable_requests: summed.billable,
      # El cubo gratis ABSORBE el resto $0 (`'none'` —cache hit, error,
      # rechazo— y la NULL legada): ya no existe "sin clasificar", así que
      # gratis = todo lo servido que no es de pago ni sin precio. Exacto por
      # construcción (cada mitad reparte su población de forma exhaustiva),
      # no un redondeo.
      zero_cost_requests: summed.request_count - summed.billable - summed.unpriced,
      unpriced_requests: summed.unpriced,
      billable_prompt_tokens: summed.billable_prompt_tokens,
      billable_completion_tokens: summed.billable_completion_tokens,
      zero_cost_prompt_tokens: summed.zero_cost_prompt_tokens,
      zero_cost_completion_tokens: summed.zero_cost_completion_tokens,
      effective_zero_cost_prompt_tokens: effective_zero_prompt,
      effective_zero_cost_completion_tokens: effective_zero_completion,
      unpriced_prompt_tokens: summed.unpriced_prompt_tokens,
      unpriced_completion_tokens: summed.unpriced_completion_tokens,
      prompt_tokens: summed.prompt_tokens,
      completion_tokens: summed.completion_tokens
    }
  end

  # Mitad cruda: los predicados EXACTOS con los que `HourlyAggregate` llenó
  # las seis medidas de cobertura, aplicados a `request_logs.cost_source`.
  # `edges: {rollup_from, rollup_to}` dejan fuera el tramo que ya respondió
  # el rollup (unión de mitades); `nil` es la ventana completa (el fallback).
  defp coverage_raw_row(from, to, opts, edges) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_finops_to(to)
    |> finops_outside_span(edges)
    # Tráfico servido sólo (misma regla que `finops_source/2` y que los
    # buckets): una fila `router_decision` no entra en el request_count con
    # el que cuadra la identidad.
    |> where([rl], fragment("COALESCE(?, '') <> 'router_decision'", rl.request_type))
    |> coverage_raw_scope(opts)
    |> select(
      [rl],
      %{
        request_count: count(rl.id),
        billable: fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) > 0)", rl.provider_cost_usd),
        billable_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.prompt_tokens,
            rl.provider_cost_usd
          ),
        billable_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.completion_tokens,
            rl.provider_cost_usd
          ),
        zero_cost:
          fragment(
            "COUNT(*) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced:
          fragment(
            "COUNT(*) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        zero_cost_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        zero_cost_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens)
      }
    )
    |> Repo.one(timeout: stats_timeout())
  end

  defp coverage_raw_scope(query, opts) do
    query
    |> finops_where(:service_id, Keyword.get(opts, :service_id))
    |> finops_where(:model_id, Keyword.get(opts, :model_id))
    |> finops_where(:provider_id, Keyword.get(opts, :provider_id))
    |> maybe_member_ids(Keyword.get(opts, :member_ids))
    |> maybe_user_ids(Keyword.get(opts, :user_ids))
  end

  # Mitad rollup: seis medidas YA filtradas por `is_decision` más el total
  # servido; la proyección es un rename, no un cálculo (misma idea que
  # `finops_rollup_measure_rows/3`).
  defp coverage_rollup_row(from, to, opts) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> finops_rollup_scope(opts)
    |> select(
      [m],
      %{
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        billable: fragment("COALESCE(SUM(?), 0)::bigint", m.billable_request_count),
        billable_prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.billable_prompt_tokens),
        billable_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.billable_completion_tokens),
        zero_cost: fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_request_count),
        unpriced: fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_request_count),
        zero_cost_prompt_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_prompt_tokens),
        zero_cost_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.zero_cost_completion_tokens),
        unpriced_prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_prompt_tokens),
        unpriced_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.unpriced_completion_tokens),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens)
      }
    )
    |> Repo.one(timeout: stats_timeout())
  end

  @doc """
  Per-member breakdown straight from the rollup table, with the same row
  shape as `breakdown_by_member/2`.

  Options: `:from` (required), `:to`, `:member_ids`.
  """
  @spec breakdown_by_member_from_rollup(keyword()) :: [map()]
  def breakdown_by_member_from_rollup(opts \\ []) do
    query =
      RequestMetricsHourly
      |> rollup_served_only()
      |> maybe_rollup_from(Keyword.fetch!(opts, :from))
      |> maybe_rollup_to(Keyword.get(opts, :to))
      |> maybe_rollup_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_rollup_user_ids(Keyword.get(opts, :user_ids))
      |> maybe_rollup_model_id(Keyword.get(opts, :model_id))
      |> maybe_rollup_provider_id(Keyword.get(opts, :provider_id))
      |> join(:left, [m], tm in GroupMember, on: m.group_member_id == tm.id, as: :member)
      |> join(:left, [member: tm], t in assoc(tm, :group), as: :group)
      # Usuario por la columna DURABLE del bucket (m.user_id), no vía
      # membresía: un huérfano (membresía muerta) conserva su usuario.
      |> join(:left, [m], u in Tokengate.Accounts.User, on: m.user_id == u.id, as: :user)
      # Sólo buckets con usuario atribuible (los de servicio llevan
      # user_id nil): los rankings de miembros enlazan user_id/user_email.
      |> where([user: u], not is_nil(u.id))
      # Misma regla que `breakdown_by_member/2` en crudo: una fila de
      # SERVICIO puede llevar `user_id` (atribución/recargas), y sin el filtro
      # el ranking de miembros sumaba su tráfico.
      |> where([m], m.subject_type == "user")
      |> group_by([member: tm, group: t, user: u], [tm.id, t.id, u.id])
      |> order_by([m], desc: fragment("COALESCE(SUM(?), 0)", m.cost_micro))
      |> select([m, member: tm, group: t, user: u], %{
        group_member_id: tm.id,
        user_id: u.id,
        group_name: t.name,
        user_email: u.email,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
      })

    query
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_usd_raw),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        # Published so a hybrid merge can RE-derive `avg_tps` from the summed
        # inputs; a merge that only saw the average had to drop it (an average
        # cannot be re-summed) and the merged row answered `nil`.
        total_latency_ms: row.total_latency_ms,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  @doc """
  Per-group breakdown straight from the rollup table, with the same row
  shape as `breakdown_by_group/1`.

  Options: `:from` (required), `:to`, `:member_ids`.
  """
  @spec breakdown_by_group_from_rollup(keyword()) :: [map()]
  def breakdown_by_group_from_rollup(opts \\ []) do
    query =
      RequestMetricsHourly
      |> rollup_served_only()
      |> maybe_rollup_from(Keyword.fetch!(opts, :from))
      |> maybe_rollup_to(Keyword.get(opts, :to))
      |> maybe_rollup_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_rollup_user_ids(Keyword.get(opts, :user_ids))
      |> maybe_rollup_model_id(Keyword.get(opts, :model_id))
      |> maybe_rollup_provider_id(Keyword.get(opts, :provider_id))
      |> join(:left, [m], tm in GroupMember, on: m.group_member_id == tm.id, as: :member)
      |> join(:left, [member: tm], t in assoc(tm, :group), as: :group)
      # Sólo filas con GRUPO atribuible: los huérfanos (membresía muerta) y
      # los buckets de servicio dejan group_id nil y revientan a los
      # consumidores que enlazan por ese id (tab Grupos de /stats). Ese
      # dinero se atribuye en las vistas por usuario, no aquí.
      |> where([group: t], not is_nil(t.id))
      |> group_by([group: t], t.id)
      |> order_by([m], desc: fragment("COALESCE(SUM(?), 0)", m.cost_micro))
      |> select([m, group: t], %{
        group_id: t.id,
        group_name: t.name,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
      })

    query
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        group_id: row.group_id,
        group_name: row.group_name,
        request_count: row.request_count,
        error_count: row.error_count,
        cost_usd: micro_to_decimal(row.cost_usd_raw),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  # Rollup-table filter helpers (day ranges are inclusive on `day`).
  #
  # Every rollup index is prefixed by `day` (the UTC date of `hour_utc`), so
  # a window filtered only on `hour_utc` cannot use the index prefix and
  # degenerates into a seq scan of the whole table. Bounding `day` as well
  # keeps the exact same rows (`day = hour_utc::date`, a superset of the hour
  # window) while giving PG the prefix it can range-scan.
  defp maybe_rollup_from(query, nil), do: query

  defp maybe_rollup_from(query, %DateTime{} = from) do
    query
    |> where([m], m.hour_utc >= ^from)
    |> where([m], m.day >= ^DateTime.to_date(from))
  end

  defp maybe_rollup_to(query, nil), do: query

  # Semántica exclusiva: un bucket de hora cubre [hour_utc, hour_utc + 1h),
  # así que sólo responde contenido ANTERIOR a `to`. Con `<=`, una ventana
  # que termina justo en un borde de hora (los períodos anteriores de los
  # deltas) se tragaba el bucket entero que arranca en `to` — hasta una hora
  # de tráfico fuera de la ventana en cada KPI.
  defp maybe_rollup_to(query, %DateTime{} = to) do
    query
    |> where([m], m.hour_utc < ^to)
    |> where([m], m.day <= ^DateTime.to_date(to))
  end

  defp maybe_rollup_member_ids(query, nil), do: query

  defp maybe_rollup_member_ids(query, member_ids) when is_list(member_ids) do
    where(query, [m], m.group_member_id in ^member_ids)
  end

  # Identidad durable: los buckets post-rotación llevan group_member_id NULL
  # pero user_id presente — el scoping por usuario SIEMPRE pasa por aquí,
  # nunca por member_ids, o pierde el histórico de membresías rotadas.
  defp maybe_rollup_user_ids(query, nil), do: query

  defp maybe_rollup_user_ids(query, user_ids) when is_list(user_ids) do
    where(query, [m], m.user_id in ^user_ids)
  end

  # `model_id` / `provider_id` are real rollup dimensions, so drilldowns on
  # them answer from the rollup. So is `service_id` (added with the FinOps
  # dimensions): `breakdown_by_service/1` serves its closed hours from the
  # rollup, guarded by the same coverage verdict.
  defp maybe_rollup_model_id(query, nil), do: query

  defp maybe_rollup_model_id(query, model_id) when is_binary(model_id) do
    where(query, [m], m.model_id == ^model_id)
  end

  defp maybe_rollup_provider_id(query, nil), do: query

  defp maybe_rollup_provider_id(query, provider_id) when is_binary(provider_id) do
    where(query, [m], m.provider_id == ^provider_id)
  end

  # Micro-USD → a 6-dp Decimal, the SCALE `SUM(numeric(12,6))` yields for the
  # raw path. The FinOps mappings must keep it: the CSV export prints
  # `Decimal.to_string/1` verbatim, so "identical numbers" includes the
  # rendering (`0.020000`, not `0.02`).
  defp finops_usd_from_micro(micro) when is_integer(micro) do
    sign = if micro < 0, do: "-", else: ""
    micro = abs(micro)
    fraction = micro |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
    Decimal.new("#{sign}#{div(micro, 1_000_000)}.#{fraction}")
  end

  # Integer micro-USD → Decimal USD (6dp), same convention as the Collector.
  defp micro_to_decimal(micro) when is_integer(micro) do
    micro
    |> Decimal.new()
    |> Decimal.div(Decimal.new(1_000_000))
  end

  # -----------------------------------------------------------------------
  # Internals
  # -----------------------------------------------------------------------

  defp maybe_member_group_filter(query, nil), do: query

  defp maybe_member_group_filter(query, group_id) when is_binary(group_id) do
    where(query, [rl, tm, t, u], tm.group_id == ^group_id)
  end

  defp maybe_from(query, nil), do: query
  defp maybe_from(query, from), do: where(query, [rl], rl.inserted_at >= ^from)

  # Served traffic only: the SmartRouter classifier's own billed call is not a
  # request served to a consumer (mirrors HourlyAggregate's `is_decision`).
  defp served_only(query) do
    where(query, [rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
  end

  # Rollup buckets carry their own `request_type` (`COALESCE(request_type,
  # 'chat')` at aggregation time); filter decision-only buckets out of the
  # per-dimension reads so they cannot create all-zero ghost rows.
  defp rollup_served_only(query) do
    where(query, [m], is_nil(m.request_type) or m.request_type != "router_decision")
  end

  defp maybe_api_key(query, nil), do: query
  defp maybe_api_key(query, api_key_id), do: where(query, [rl], rl.api_key_id == ^api_key_id)

  defp maybe_to(query, nil), do: query
  defp maybe_to(query, to), do: where(query, [rl], rl.inserted_at <= ^to)

  # Lane ("model × provider × credential") and credential filters: hard `where`
  # over the bucketed RequestLog, so the hourly series can be narrowed to a
  # single lane and still sum to `Logs.cost_summary/1` with the same filters.
  defp maybe_model_provider_id(query, nil), do: query

  defp maybe_model_provider_id(query, model_provider_id) when is_binary(model_provider_id) do
    where(query, [rl], rl.model_provider_id == ^model_provider_id)
  end

  defp maybe_credential_id(query, nil), do: query

  defp maybe_credential_id(query, credential_id) when is_binary(credential_id) do
    where(query, [rl], rl.credential_id == ^credential_id)
  end

  # ONE throughput formula for every surface: the shared implementation lives
  # in `Tokengate.Logs.compute_tps/2` (this module used to round here while
  # `StatsQueries`/`Logs` did not, so the same period could show 123.5 vs
  # 123.456 depending on which card asked).
  defp compute_tps(tokens, latency_ms), do: Logs.compute_tps(tokens, latency_ms)

  # Media de latencia por request con latencia registrada. nil cuando no hay
  # ninguna muestra — un 0 inventado se leería como "instantáneo".
  defp compute_avg_latency(_total_ms, 0), do: nil

  defp compute_avg_latency(total_ms, count) when is_integer(count) and count > 0 do
    Float.round(total_ms / count, 1)
  end

  defp compute_avg_latency(_total_ms, _count), do: nil

  defp to_utc_datetime(%DateTime{} = dt), do: dt

  defp to_utc_datetime(%NaiveDateTime{} = ndt) do
    # date_trunc returns a NaiveDateTime in Postgres; assume UTC.
    DateTime.from_naive!(ndt, "Etc/UTC")
  end

  defp maybe_join_group(query, nil), do: query

  defp maybe_join_group(query, group_id) when is_binary(group_id) do
    query
    |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
    |> where([rl, tm], tm.group_id == ^group_id)
  end

  # Scoping filter: restrict rows to the given group-member ids. `nil` means
  # unrestricted (admin scope); an empty list matches nothing (user with no
  # memberships sees zero rows, never org-wide data).
  defp maybe_member_ids(query, nil), do: query

  defp maybe_member_ids(query, member_ids) when is_list(member_ids) do
    where(query, [rl], rl.group_member_id in ^member_ids)
  end

  # Scoping por usuario (identidad durable, `request_logs.user_id`): los logs
  # cuya membresía fue rotada (group_member_id NULL) siguen contando.
  defp maybe_user_ids(query, nil), do: query

  defp maybe_user_ids(query, user_ids) when is_list(user_ids) do
    where(query, [rl], rl.user_id in ^user_ids)
  end

  # Single service_id filter (used for service drill-down).
  defp maybe_service_id(query, nil), do: query

  defp maybe_service_id(query, service_id) when is_binary(service_id) do
    where(query, [rl], rl.service_id == ^service_id)
  end

  # Single provider_id filter (used by the provider drill-down: its models and
  # the users/services/groups that route through it).
  defp maybe_provider_id(query, nil), do: query

  defp maybe_provider_id(query, provider_id) when is_binary(provider_id) do
    where(query, [rl], rl.provider_id == ^provider_id)
  end

  # Single model_id filter: the raw half of the hybrid breakdowns must honour
  # the same drilldown the rollup half applies, or the merged result would
  # silently mix scoped rollup rows with org-wide tail rows.
  defp maybe_model_id(query, nil), do: query

  defp maybe_model_id(query, model_id) when is_binary(model_id) do
    where(query, [rl], rl.model_id == ^model_id)
  end

  # -----------------------------------------------------------------------
  # daily_series_by_provider_for_model/2
  # -----------------------------------------------------------------------
  # Daily request count per provider for a specific model model.
  # Used by the models drill-down sparkline chart.

  def daily_series_by_provider_for_model(model_id, opts \\ [])

  def daily_series_by_provider_for_model(nil, _opts), do: []

  def daily_series_by_provider_for_model(model_id, opts)
      when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> served_only()
      |> where([rl], rl.model_id == ^model_id)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> join(:left, [rl], p in Provider, on: rl.provider_id == p.id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> select([rl, p], %{
        bucket:
          fragment(
            "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        label: p.name,
        label_logo: p.logo_url,
        id: rl.id,
        spend: rl.provider_cost_usd
      })
      |> subquery()

    query =
      from(b in bucketed,
        group_by: [b.bucket, b.label, b.label_logo],
        order_by: [b.bucket, b.label],
        select: %{
          date: b.bucket,
          label: b.label,
          label_logo: b.label_logo,
          request_count: count(b.id),
          total_cost: fragment("COALESCE(SUM(?), 0)", b.spend)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        date: to_utc_datetime(row.date),
        label: row.label || "—",
        label_logo: row.label_logo,
        request_count: row.request_count,
        total_cost_usd: Decimal.new(to_string(row.total_cost))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # daily_series_by_model_for_group/2
  # -----------------------------------------------------------------------
  # Daily request count per model for a specific group.
  # Used by the groups drill-down sparkline chart.

  def daily_series_by_model_for_group(group_id, opts \\ [])

  def daily_series_by_model_for_group(nil, _opts), do: []

  def daily_series_by_model_for_group(group_id, opts)
      when is_binary(group_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> served_only()
      |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
      |> where([rl, tm], tm.group_id == ^group_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> select([rl, tm], %{
        bucket:
          fragment(
            "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        label: rl.model_requested,
        id: rl.id,
        spend: rl.provider_cost_usd
      })
      |> subquery()

    query =
      from(b in bucketed,
        group_by: [b.bucket, b.label],
        order_by: [b.bucket, b.label],
        select: %{
          date: b.bucket,
          label: b.label,
          request_count: count(b.id),
          total_cost: fragment("COALESCE(SUM(?), 0)", b.spend)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        date: to_utc_datetime(row.date),
        label: row.label || "—",
        request_count: row.request_count,
        total_cost_usd: Decimal.new(to_string(row.total_cost))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # usage_series_by_model_for_service/2
  # -----------------------------------------------------------------------
  # serie de uso+gasto por modelo para el detalle de un servicio:
  #   * granularity: :hour  → buckets por hora (today / yesterday);
  #   * granularity: :day   → buckets por día (week / 30d).
  # Devuelve filas %{date, label, request_count, total_cost_usd} — la gráfica
  # "Spend & requests" del Overview del servicio apila por `label` con las
  # requests y muestra el costo en el tooltip.
  def usage_series_by_model_for_service(service_id, opts \\ [])

  def usage_series_by_model_for_service(nil, _opts), do: []

  def usage_series_by_model_for_service(service_id, opts)
      when is_binary(service_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    step = if Keyword.get(opts, :granularity, :day) == :hour, do: "hour", else: "day"
    api_key_id = Keyword.get(opts, :api_key_id)

    # Bucket por subquery: la expresión con placeholders (date_trunc + tz)
    # vive SOLO en el select interno; la query externa agrupa por la columna
    # del subquery, así Postgres puede casar ambas apariciones. El SUM del
    # costo se hace a nivel externo.
    bucketed =
      RequestLog
      |> where([rl], rl.service_id == ^service_id)
      |> maybe_api_key(api_key_id)
      |> maybe_from(from)
      |> maybe_to(to)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc(?, ? AT TIME ZONE ?) AT TIME ZONE ?",
            ^step,
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        label: rl.model_requested,
        count_id: rl.id,
        spend: rl.provider_cost_usd
      })
      |> subquery()

    query =
      from(b in bucketed,
        group_by: [b.bucket, b.label],
        order_by: [b.bucket, b.label],
        select: %{
          date: b.bucket,
          label: b.label,
          request_count: count(b.count_id),
          total_cost: fragment("COALESCE(SUM(?), 0)", b.spend)
        }
      )

    Repo.all(query, timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        date: to_utc_datetime(row.date),
        label: row.label || "—",
        request_count: row.request_count,
        total_cost_usd: Decimal.new(to_string(row.total_cost))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # daily_series_by_provider/1 & daily_series_by_provider_from_rollup/1
  # -----------------------------------------------------------------------

  @doc """
  Serie diaria de uso, costo y tokens por proveedor en el período, en la
  hora local del usuario. Usada por Overview para responder "¿cuándo?" en
  ventanas de varios días (week / 30d).
  """
  @spec daily_series_by_provider(keyword()) :: [map()]
  def daily_series_by_provider(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_user_ids(Keyword.get(opts, :user_ids))
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        provider_id: rl.provider_id,
        id: rl.id,
        spend: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        status_code: rl.status_code
      })
      |> subquery()

    rows =
      from(b in bucketed,
        group_by: [b.bucket, b.provider_id],
        order_by: [b.bucket],
        select: %{
          date: b.bucket,
          provider_id: b.provider_id,
          request_count: count(b.id),
          total_cost: fragment("COALESCE(SUM(?), 0)", b.spend),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
          error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", b.status_code)
        }
      )
      |> Repo.all(timeout: stats_timeout())

    attach_provider_labels(rows, :decimal)
  end

  @doc """
  Mitad rollup de `daily_series_by_provider/1`. Agrupa sobre `hour_utc` en
  buckets de día local y resuelve proveedores en una segunda query acotada.
  """
  @spec daily_series_by_provider_from_rollup(keyword()) :: [map()]
  def daily_series_by_provider_from_rollup(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestMetricsHourly
      |> maybe_rollup_from(from)
      |> maybe_rollup_to(to)
      |> maybe_rollup_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_rollup_user_ids(Keyword.get(opts, :user_ids))
      |> select([m], %{
        bucket:
          fragment(
            "date_trunc('day', (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?) AT TIME ZONE ?",
            m.hour_utc,
            ^timezone,
            ^timezone
          ),
        provider_id: m.provider_id,
        request_count: m.request_count,
        cost_micro: m.cost_micro,
        prompt_tokens: m.prompt_tokens,
        completion_tokens: m.completion_tokens,
        error_count: m.error_count
      })
      |> subquery()

    rows =
      from(b in bucketed,
        group_by: [b.bucket, b.provider_id],
        order_by: [b.bucket],
        select: %{
          date: b.bucket,
          provider_id: b.provider_id,
          request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
          cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
          error_count: fragment("COALESCE(SUM(?), 0)::bigint", b.error_count)
        }
      )
      |> Repo.all(timeout: stats_timeout())

    attach_provider_labels(rows, :micro)
  end

  defp attach_provider_labels([], _cost_kind), do: []

  defp attach_provider_labels(rows, cost_kind) do
    provider_ids = rows |> Enum.map(& &1.provider_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    identities =
      if provider_ids == [] do
        %{}
      else
        from(p in Provider, where: p.id in ^provider_ids, select: {p.id, p.name, p.logo_url})
        |> Repo.all(timeout: stats_timeout())
        |> Map.new(fn {id, name, logo} -> {id, {name, logo}} end)
      end

    Enum.map(rows, fn row ->
      {name, logo} = Map.get(identities, row.provider_id, {@no_provider, nil})

      cost =
        case cost_kind do
          :micro -> micro_to_decimal(row.cost_micro)
          :decimal -> Decimal.new(to_string(row.total_cost))
        end

      %{
        date: to_utc_datetime(row.date),
        provider_id: row.provider_id,
        label: name || @no_provider,
        label_logo: logo,
        request_count: row.request_count,
        total_cost_usd: cost,
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        error_count: row.error_count || 0
      }
    end)
  end

  # -----------------------------------------------------------------------
  # efficiency_summary/1 (Overview: por qué cuesta tanto)
  # -----------------------------------------------------------------------

  @doc """
  Single-pass economic & friction breakdown over `request_logs` (bounded by
  `Logs.ensure_window!/2`):

    * desperdicio en errores (`status_code >= 400`)
    * fallbacks recuperados (`status_code == 200` con `provider_status_code != 200`)
    * hits en caché local (`cache_hit == true`)
    * impacto de reasoning (`think == true` o `effort_applied IS NOT NULL`)
    * reparto humanos (`subject_type == "user"`) vs servicios (`"service"`)
  """
  @spec efficiency_summary(keyword()) :: map()
  def efficiency_summary(opts \\ []) do
    opts |> efficiency_measures() |> build_efficiency_summary()
  end

  @doc """
  The ADDITIVE measures of `efficiency_summary/1`: ONE bounded pass over
  `request_logs` (bounded by `Logs.ensure_window!/2`) answering the counters
  and money sums the published map is built from — errors and their cost,
  recovered fallbacks, local cache hits, thinking requests and their cost and
  completion tokens, and the human-versus-service split by `subject_type`.

  Public so `Tokengate.Metrics.StatsQueries.efficiency_summary/1` can sum it per
  arm of a hybrid window (the closed span from the rollup plus the raw edges)
  and hand the total to `build_efficiency_summary/1` — the money stays the
  `Decimal` sum of `provider_cost_usd` the published map carries, so summing
  two arms is `Decimal.add/2` key by key.
  """
  @spec efficiency_measures(keyword()) :: map()
  def efficiency_measures(opts \\ []) do
    opts_map = Map.new(opts) |> Logs.ensure_window!("Rollup.efficiency_summary/1")
    from = Map.get(opts_map, :from)
    to = Map.get(opts_map, :to)

    RequestLog
    |> maybe_from(from)
    |> maybe_to(to)
    |> maybe_member_ids(Map.get(opts_map, :member_ids))
    |> maybe_user_ids(Map.get(opts_map, :user_ids))
    |> maybe_model_id(Map.get(opts_map, :model_id))
    |> select([rl], %{
      total_requests: count(rl.id),
      total_cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      error_requests: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      error_cost_usd:
        fragment(
          "COALESCE(SUM(?) FILTER (WHERE ? >= 400), 0)",
          rl.provider_cost_usd,
          rl.status_code
        ),
      fallback_recovered_count:
        fragment(
          "COUNT(*) FILTER (WHERE ? = 200 AND ? IS NOT NULL AND ? <> 200)",
          rl.status_code,
          rl.provider_status_code,
          rl.provider_status_code
        ),
      local_cache_hits: fragment("COUNT(*) FILTER (WHERE ? = true)", rl.cache_hit),
      think_requests:
        fragment(
          "COUNT(*) FILTER (WHERE ? = true OR ? IS NOT NULL)",
          rl.think,
          rl.effort_applied
        ),
      think_cost_usd:
        fragment(
          "COALESCE(SUM(?) FILTER (WHERE ? = true OR ? IS NOT NULL), 0)",
          rl.provider_cost_usd,
          rl.think,
          rl.effort_applied
        ),
      think_completion_tokens:
        fragment(
          "COALESCE(SUM(?) FILTER (WHERE ? = true OR ? IS NOT NULL), 0)::bigint",
          rl.completion_tokens,
          rl.think,
          rl.effort_applied
        ),
      human_requests: fragment("COUNT(*) FILTER (WHERE ? = 'user')", rl.subject_type),
      human_cost_usd:
        fragment(
          "COALESCE(SUM(?) FILTER (WHERE ? = 'user'), 0)",
          rl.provider_cost_usd,
          rl.subject_type
        ),
      service_requests: fragment("COUNT(*) FILTER (WHERE ? = 'service')", rl.subject_type),
      service_cost_usd:
        fragment(
          "COALESCE(SUM(?) FILTER (WHERE ? = 'service'), 0)",
          rl.provider_cost_usd,
          rl.subject_type
        )
    })
    |> Repo.one(timeout: stats_timeout())
  end

  @doc """
  Builds the map `efficiency_summary/1` publishes from its additive measures
  (`efficiency_measures/1` or the sum of several of its arms). Pure, so the raw
  and the hybrid path publish the same shape — every derived `Decimal` is built
  here, once.
  """
  @spec build_efficiency_summary(map()) :: map()
  def build_efficiency_summary(measures) do
    %{
      total_requests: measures[:total_requests] || 0,
      total_cost_usd: Decimal.new(to_string(measures[:total_cost_usd] || 0)),
      error_requests: measures[:error_requests] || 0,
      error_cost_usd: Decimal.new(to_string(measures[:error_cost_usd] || 0)),
      fallback_recovered_count: measures[:fallback_recovered_count] || 0,
      local_cache_hits: measures[:local_cache_hits] || 0,
      think_requests: measures[:think_requests] || 0,
      think_cost_usd: Decimal.new(to_string(measures[:think_cost_usd] || 0)),
      think_completion_tokens: measures[:think_completion_tokens] || 0,
      human_requests: measures[:human_requests] || 0,
      human_cost_usd: Decimal.new(to_string(measures[:human_cost_usd] || 0)),
      service_requests: measures[:service_requests] || 0,
      service_cost_usd: Decimal.new(to_string(measures[:service_cost_usd] || 0))
    }
  end

  # -----------------------------------------------------------------------
  # FinOps — shared aggregates (global overview, series, breakdowns, per service)
  # -----------------------------------------------------------------------
  #
  # Every read here is ONE bounded pass over `request_logs`, bounded by
  # `Logs.ensure_window!/2`: a caller that forgets `:from` fails loudly instead
  # of receiving "whatever survived retention" presented as a total. The rows
  # are plain maps/lists (integers for counts/tokens, `Decimal` for money) so
  # the UI layers can render them without knowing the query shapes.
  #
  # ## `router_decision` rows
  #
  # `request_type = 'router_decision'` is the classifier's OWN billed call, not
  # served traffic (same rule as `SmartRouter.Analytics` and
  # `HourlyAggregate`). Served metrics exclude those rows entirely.
  #
  # The same money is recorded twice by design: the served row carries
  # `router_decision_cost_usd` (the decision step's price) and, when the
  # operator bills it to the subject, a separate `router_decision` row carries
  # it in `provider_cost_usd`. Adding both would report the routing cost twice,
  # so `:router_decision_cost_usd` adds the decision rows' cost to the served
  # column, which is non-zero only in the absorbed-cost mode (no decision row).
  # `finops_overview_rows/1` writes that formula once, over the measure
  # columns, so the rollup and the raw fallback cannot disagree on it.
  #
  # ## Rollup-backed
  #
  # These reads are hybrid (see `finops_source/2`): the closed part of the
  # window comes from `request_metrics_hourly` when the rollup vouches for it,
  # the partial first hour and the <= 3 h tail come from `request_logs`, and
  # an untrusted span — missing bucket, or a bucket written before the FinOps
  # dimensions existed — makes the WHOLE window raw. The return shapes are
  # unchanged: the rollup's measures are the raw aggregates, pre-computed.

  @doc """
  FinOps overview of the window in a SINGLE pass: served traffic, money, and
  the economics that explain it, split three ways.

  Returns:

      %{
        overall:  total spent/served in the window,
        users:    the `subject_type == "user"` block    (+ :active_subjects),
        services: the `subject_type == "service"` block (+ :active_subjects)
      }

  Every block carries the same counters:

    * `:requests`, `:cost_usd`, `:prompt_tokens`, `:completion_tokens`
    * `:cache_read_tokens`, `:cache_creation_tokens`
    * `:error_requests` (status >= 400) and `:error_cost_usd` (what the errors
      cost — the waste, not the volume)
    * `:fallback_recovered_count` (200 after a non-200 upstream attempt)
    * `:think_requests`, `:think_cost_usd`, `:think_completion_tokens`
      (`think == true` OR an effort was applied)
    * `:local_cache_hits` (gateway cache, nothing reached an upstream)
    * `:router_decision_cost_usd` (the decision step's spend — see the section
      comment: counted once, never folded into `:cost_usd`)
    * `:prompt_tokens_saved_est` (prompt-saving knobs' estimate)
    * `:topup_requests`, `:topup_cost_usd` (served against a top-up debit)

  `:active_subjects` (users/services blocks only) is the count of DISTINCT
  subjects that actually served traffic — the denominator an ARPU/ARPC card
  needs and a `COUNT(*)` cannot give.

  ## Options

    * `:from` — REQUIRED; `inserted_at >= from`
    * `:to` — optional upper bound
    * `:service_id` / `:api_key_id` / `:model_id` — optional scope (the
      per-service summary reuses this function with `:service_id`); `"all"` and
      `nil` both mean "no filter"
  """
  @spec finops_overview(keyword()) :: %{overall: map(), users: map(), services: map()}
  def finops_overview(opts \\ []) do
    window = finops_window!(opts, "Rollup.finops_overview/1")

    rows =
      window
      |> finops_overview_rows(opts)
      |> Repo.all(timeout: stats_timeout())

    by_scope = Map.new(rows, fn row -> {finops_scope_key(row), row} end)

    %{
      overall: finops_subject_totals(Map.get(by_scope, :total)),
      users: finops_subject_totals(Map.get(by_scope, "user"), :users),
      services: finops_subject_totals(Map.get(by_scope, "service"), :services)
    }
  end

  @doc """
  Daily (`granularity: :day`, the default) or hourly (`:hour`, bucketed in
  `:timezone`) series of served traffic split by subject kind.

  Returns `[%{date: Date.t() | DateTime.t(), subject_type: "user" | "service",
  request_count: integer, cost_usd: Decimal.t(), error_cost_usd: Decimal.t(),
  think_cost_usd: Decimal.t()}]`, ordered by `{date, subject_type}`.

  `router_decision` rows are excluded (they are not served traffic), and only
  user/service rows are returned: a legacy row with no `subject_type` has no
  subject kind to chart.
  """
  @spec finops_subject_series(keyword()) :: [map()]
  def finops_subject_series(opts \\ []) do
    window = finops_window!(opts, "Rollup.finops_subject_series/1")
    granularity = finops_granularity(opts)

    window
    |> finops_series_rows(opts, granularity)
    |> Enum.filter(&(&1.subject_type in ["user", "service"]))
    |> Enum.map(&finops_series_entry(&1, granularity))
    |> Enum.sort_by(fn entry -> {finops_sort_key(entry.date), entry.subject_type} end)
  end

  @doc """
  Served traffic broken down by `request_type` (`router_decision` excluded),
  ordered by cost desc.

  Returns `[%{request_type: String.t(), request_count: integer,
  user_requests: integer, service_requests: integer, cost_usd: Decimal.t(),
  user_cost_usd: Decimal.t(), service_cost_usd: Decimal.t(),
  prompt_tokens: integer, completion_tokens: integer,
  cache_read_tokens: integer, error_count: integer, error_cost_usd: Decimal.t()}]`.

  Each row answers "what does this KIND of request cost, and who pays for it" —
  the `user_*`/`service_*` split is the same `subject_type` attribution the
  overview publishes, so the two always add up.
  """
  @spec finops_request_type_breakdown(keyword()) :: [map()]
  def finops_request_type_breakdown(opts \\ []) do
    window = finops_window!(opts, "Rollup.finops_request_type_breakdown/1")

    window
    |> finops_request_type_rows(opts)
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        request_type: row.request_type || "unknown",
        request_count: finops_int(row.request_count),
        user_requests: finops_int(row.user_requests),
        service_requests: finops_int(row.service_requests),
        cost_usd: finops_usd_from_micro(finops_int(row.cost_micro)),
        user_cost_usd: finops_usd_from_micro(finops_int(row.user_cost_micro)),
        service_cost_usd: finops_usd_from_micro(finops_int(row.service_cost_micro)),
        prompt_tokens: finops_int(row.prompt_tokens),
        completion_tokens: finops_int(row.completion_tokens),
        cache_read_tokens: finops_int(row.cache_read_tokens),
        error_count: finops_int(row.error_count),
        error_cost_usd: finops_usd_from_micro(finops_int(row.error_cost_micro))
      }
    end)
  end

  @doc """
  One row per ACTIVE subject in the window (users and services), for the
  cost/volume scatter: who spends, how much, and how much of it was wasted.

  Returns `[%{subject_type: "user" | "service", subject_id: binary,
  label: String.t(), request_count: integer, cost_usd: Decimal.t(),
  prompt_tokens: integer, completion_tokens: integer,
  cache_read_tokens: integer, error_count: integer,
  error_cost_usd: Decimal.t(), think_cost_usd: Decimal.t(),
  topup_cost_usd: Decimal.t()}]`, ordered by cost desc.

  The names are joined in ONE statement (two dimension tables, no per-row
  lookup): `label` is the user's email, else the service's name, else `"—"`
  for a subject row whose account was deleted (the traffic is still real).
  """
  @spec finops_subject_scatter(keyword()) :: [map()]
  def finops_subject_scatter(opts \\ []) do
    window = finops_window!(opts, "Rollup.finops_subject_scatter/1")

    window
    |> finops_subject_scatter_rows(opts)
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        subject_type: row.subject_type,
        subject_id: row.user_id || row.service_id,
        label: row.user_email || row.user_name || row.service_name || "—",
        request_count: finops_int(row.request_count),
        billable_requests: finops_int(row.billable_requests),
        local_cache_hits: finops_int(row.local_cache_hits),
        cost_usd: finops_usd_from_micro(finops_int(row.cost_micro)),
        prompt_tokens: finops_int(row.prompt_tokens),
        completion_tokens: finops_int(row.completion_tokens),
        cache_read_tokens: finops_int(row.cache_read_tokens),
        error_count: finops_int(row.error_count),
        error_cost_usd: finops_usd_from_micro(finops_int(row.error_cost_micro)),
        think_cost_usd: finops_usd_from_micro(finops_int(row.think_cost_micro)),
        topup_cost_usd: finops_usd_from_micro(finops_int(row.topup_cost_micro))
      }
    end)
    |> Enum.sort_by(& &1.cost_usd, &decimal_desc/2)
  end

  @doc """
  Per-model or per-provider rows for the FinOps efficiency map:
  `[%{kind: "model" | "provider", entity_id, label, requests, billable_requests,
      cost_usd, think_cost_usd, error_cost_usd, prompt_tokens, completion_tokens,
      cache_read_tokens}]`, ranked by cost desc.

  `router_decision` rows are excluded (classifier spend lives in
  `finops_overview/1`) and `billable_requests` is the denominator of the honest
  `$/req`: local cache hits write `$0` and must not buy efficiency.
  """
  @spec finops_entity_scatter(:model | :provider, keyword()) :: [map()]
  def finops_entity_scatter(kind, opts \\ [])

  def finops_entity_scatter(kind, opts) when kind in [:model, :provider] do
    window = finops_window!(opts, "Rollup.finops_entity_scatter/2")
    dimension = if kind == :model, do: :model_id, else: :provider_id

    rows =
      from(b in subquery(finops_source(window, opts)),
        where: b.request_type != "router_decision",
        group_by: field(b, ^dimension),
        select: %{
          entity_id: field(b, ^dimension),
          request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
          billable_requests: fragment("COALESCE(SUM(?), 0)::bigint", b.billable_request_count),
          cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
          think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_micro),
          error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
          cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens)
        }
      )
      |> Repo.all(timeout: stats_timeout())

    labels = finops_entity_labels(kind, Enum.map(rows, & &1.entity_id))

    rows
    |> Enum.map(fn row ->
      %{
        kind: Atom.to_string(kind),
        entity_id: row.entity_id,
        label: Map.get(labels, row.entity_id, "—"),
        requests: finops_int(row.request_count),
        billable_requests: finops_int(row.billable_requests),
        cost_usd: finops_usd_from_micro(finops_int(row.cost_micro)),
        think_cost_usd: finops_usd_from_micro(finops_int(row.think_cost_micro)),
        error_cost_usd: finops_usd_from_micro(finops_int(row.error_cost_micro)),
        prompt_tokens: finops_int(row.prompt_tokens),
        completion_tokens: finops_int(row.completion_tokens),
        cache_read_tokens: finops_int(row.cache_read_tokens)
      }
    end)
    |> Enum.sort_by(& &1.cost_usd, &decimal_desc/2)
  end

  defp finops_entity_labels(:model, ids) do
    ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> then(fn ids ->
      from(m in Model, where: m.id in ^ids, select: {m.id, m.name})
      |> Repo.all(timeout: stats_timeout())
    end)
    |> Map.new()
  end

  defp finops_entity_labels(:provider, ids) do
    ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> then(fn ids ->
      from(p in Provider, where: p.id in ^ids, select: {p.id, p.name})
      |> Repo.all(timeout: stats_timeout())
    end)
    |> Map.new()
  end

  @doc """
  FinOps summary of ONE service: the same economics as `finops_overview/1`
  plus the three splits the service pages draw.

  Returns:

      %{
        overview:        the `finops_overview/1` `:overall` block,
        by_request_type: `finops_request_type_breakdown/1` scoped to the service,
        by_key:          [%{api_key_id, label, status, request_count, cost_usd,
                            prompt_tokens, completion_tokens, cache_read_tokens,
                            error_count, error_cost_usd, think_cost_usd}],
        by_model:        [%{model_name, request_count, cost_usd, prompt_tokens,
                            completion_tokens, cache_read_tokens, error_count,
                            error_cost_usd, think_cost_usd}]
      }

  `by_key` keeps a row for traffic whose `api_key_id` is NULL (logs written
  before the column existed, or before the key was known): `label` is `"—"` and
  `status` is `nil` for those, instead of hiding a real slice of the spend.

  ## Options

    * `:api_key_id` — `"all"` (default) or a key uuid
    * `:from` — REQUIRED; `:to` — optional
  """
  @spec service_finops_summary(binary(), keyword()) :: map()
  def service_finops_summary(service_id, opts \\ [])

  def service_finops_summary(nil, _opts) do
    %{
      overview: finops_zero_totals(),
      by_request_type: [],
      by_key: [],
      by_model: []
    }
  end

  def service_finops_summary(service_id, opts) when is_binary(service_id) do
    opts = Keyword.put(opts, :service_id, service_id)
    window = finops_window!(opts, "Rollup.service_finops_summary/2")

    by_key =
      window
      |> finops_service_key_rows(opts)
      |> Repo.all(timeout: stats_timeout())
      |> Enum.map(&finops_key_entry/1)

    by_model =
      window
      |> finops_service_model_rows(opts)
      |> Repo.all(timeout: stats_timeout())
      |> Enum.map(&finops_model_entry/1)

    %{
      overview: finops_overview(opts).overall,
      by_request_type: finops_request_type_breakdown(opts),
      by_key: by_key,
      by_model: by_model
    }
  end

  @doc """
  Daily (`:day`, default) or hourly (`:hour`, in `:timezone`) FinOps series for
  ONE service: `[%{date: Date.t() | DateTime.t(), request_count: integer,
  cost_usd: Decimal.t(), error_cost_usd: Decimal.t(),
  think_cost_usd: Decimal.t()}]`, ordered by `date`.

  Same `:api_key_id` option as `service_finops_summary/2` (`"all"` or a uuid),
  and `router_decision` rows are excluded like everywhere else in this section.
  """
  @spec service_finops_series(binary(), keyword()) :: [map()]
  def service_finops_series(service_id, opts \\ [])

  def service_finops_series(nil, _opts), do: []

  def service_finops_series(service_id, opts) when is_binary(service_id) do
    opts = Keyword.put(opts, :service_id, service_id)
    window = finops_window!(opts, "Rollup.service_finops_series/2")
    granularity = finops_granularity(opts)

    window
    |> finops_series_rows(opts, granularity)
    |> Enum.group_by(& &1.bucket)
    |> Enum.map(fn {bucket, rows} ->
      %{
        date: finops_bucket_date(bucket, granularity),
        request_count: rows |> Enum.map(& &1.request_count) |> Enum.sum(),
        cost_usd: rows |> Enum.map(& &1.cost_usd) |> Enum.reduce(Decimal.new(0), &Decimal.add/2),
        error_cost_usd:
          rows |> Enum.map(& &1.error_cost_usd) |> Enum.reduce(Decimal.new(0), &Decimal.add/2),
        think_cost_usd:
          rows |> Enum.map(& &1.think_cost_usd) |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
      }
    end)
    |> Enum.sort_by(fn entry -> finops_sort_key(entry.date) end)
  end

  # --- FinOps: query building ---------------------------------------------

  # `Logs.ensure_window!/2` is the retention contract: no `:from` is a loud
  # failure in dev/test and a labelled clamp in production — never "everything".
  defp finops_window!(opts, fun) do
    opts
    |> Map.new()
    |> Logs.ensure_window!(fun)
    |> then(fn window -> %{from: Map.fetch!(window, :from), to: Map.get(window, :to)} end)
  end

  # -----------------------------------------------------------------------
  # FinOps source: rollup + raw edge, as ONE measure-level row set
  # -----------------------------------------------------------------------
  #
  # Every FinOps aggregate below reads from `finops_source/2` instead of
  # touching `request_logs` directly. The source is a UNION ALL of
  #
  #   * the ROLLUP buckets for the closed part of the window
  #     (`request_metrics_hourly`), and
  #   * the RAW edge rows outside that part — the partial first hour, the
  #     last <= 3 h tail, and (when the rollup is not trusted) the whole
  #     window.
  #
  # Both branches project the SAME measure columns (counts as integers,
  # costs as integer micro-USD, `is_decision` already folded into them), so
  # the aggregates are plain additive SUMs and the totals Postgres computes
  # cannot differ between the two branches: the rollup-backed answer and the
  # raw answer are the same query over a different row supply. That is also
  # why the raw fallback needs no separate implementation — it is the same
  # source with an empty rollup half.
  #
  # The rollup half is only used when `finops_rollup_span/2` vouches for it
  # (see `finops_rollup_covered?/3`): the span is fully covered, reconciles
  # hour by hour with the raw side (the per-hour stamps the FinOps guard
  # shares with `StatsQueries`) and holds no bucket written before the FinOps
  # dimensions existed (`subject_type IS NULL`).

  # One closed, hour-aligned span the rollup may answer, or `nil` when the
  # window must be read raw. Mirrors `StatsQueries.rollup_window/1` +
  # `rollup_trusted?/3`: whole hours only, at least `@rollup_tail_hours`
  # behind the clock (the worker re-aggregates that tail every 60s), and
  # nothing the rollup cannot filter (`api_key_id` is not a rollup column).
  defp finops_rollup_span(%{from: from, to: to}, opts) do
    with true <- rollup_reads_enabled?(),
         %DateTime{} <- to,
         false <- api_key_scoped?(opts) do
      rollup_from = ceil_hour(from)
      rollup_to = min_dt(floor_hour(to), rollup_tail_floor())

      if DateTime.compare(rollup_to, rollup_from) == :gt and
           finops_rollup_covered?(opts, rollup_from, rollup_to) do
        %{from: rollup_from, to: rollup_to}
      end
    else
      _ -> nil
    end
  end

  defp rollup_reads_enabled? do
    Application.get_env(:tokengate, :stats_rollup, hybrid: true)[:hybrid] != false
  end

  defp api_key_scoped?(opts), do: Keyword.get(opts, :api_key_id) not in [nil, "all", :all]

  # Two conditions, cheapest first:
  #
  #   1. no bucket inside the span predates the FinOps dimensions (a NULL
  #      `subject_type` bucket cannot be attributed to a subject kind or a
  #      service, so it would silently under-report a user/service slice);
  #   2. the span reconciles BY HOUR against the raw logs, decided from the
  #      per-hour stamps in `rollup_watermarks` — the same reconciliation
  #      `StatsQueries.rollup_trusted?/3` uses, but over the FinOps guard's
  #      OWN stamp scope. A stamped disagreement answers `false` straight
  #      from the table; only hours with no stamp yet are counted, one hour
  #      at a time, with the served-rows predicate. The old whole-span
  #      count is gone: two hours drifting in opposite directions (+1/-1)
  #      used to cancel out and pass the span, while the per-hour verdict
  #      catches each of them and falls back to the raw window.
  #
  # The verdict is memoized for `@finops_guard_ttl_ms`: the span is closed
  # and hour-aligned, so the answer cannot change except by a repair run.
  defp finops_rollup_covered?(opts, from, to) do
    key = {:finops_rollup_guard, finops_guard_scope(opts), from, to}

    case cached_finops_verdict(key) do
      {:ok, verdict} ->
        verdict

      :miss ->
        verdict =
          rollup_stale_dimension_count(opts, from, to) == 0 and
            finops_span_reconciles?(opts, from, to)

        cache_finops_verdict(key, verdict)
        verdict
    end
  end

  # Per-hour reconciliation of the closed span, over the FinOps guard's OWN
  # stamp scope (the Stats guard keeps its own scope string, so neither guard
  # ever answers from the other's stamps):
  #
  #   * an hour stamped as a disagreement is a fact about a closed hour —
  #     `false` straight from the table, no recount;
  #   * hours with no stamp yet are counted ONE BY ONE — raw side under the
  #     FinOps filters and the served-rows predicate, rollup side under the
  #     FinOps rollup scope — and stamped, matching or not, so the next ask
  #     of the same span never counts `request_logs` again.
  defp finops_span_reconciles?(opts, from, to) do
    scope = finops_stamp_scope(opts)
    stamps = StatsQueries.span_stamps(scope, from, to)

    if Enum.any?(stamps, fn {_hour, matched?} -> not matched? end) do
      false
    else
      case StatsQueries.missing_hours(stamps, from, to) do
        [] ->
          true

        hours ->
          StatsQueries.verify_hours(
            scope,
            hours,
            fn first, last -> finops_raw_counts_by_hour(opts, first, last) end,
            fn first, last -> finops_rollup_counts_by_hour(opts, first, last) end
          )
      end
    end
  end

  # The stamps live under a scope string of the guard's own, distinct from
  # `StatsQueries.guard_scope_key/1`'s shape: FinOps carries the `service_id`
  # dimension the Stats guard does not filter, so the two scopes must never
  # collide even when every filter is unset.
  defp finops_stamp_scope(opts) do
    {service, user, model, provider, members, users} = finops_guard_scope(opts)

    [
      "service=" <> stamp_scope_value(service),
      "user=" <> stamp_scope_value(user),
      "model=" <> stamp_scope_value(model),
      "provider=" <> stamp_scope_value(provider),
      "member=" <> stamp_scope_ids(members),
      "users=" <> stamp_scope_ids(users)
    ]
    |> Enum.join("|")
  end

  defp stamp_scope_value(nil), do: "-"
  defp stamp_scope_value(value), do: to_string(value)

  defp stamp_scope_ids(nil), do: "-"

  defp stamp_scope_ids(ids) when is_list(ids),
    do: ids |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(",")

  defp stamp_scope_ids(id), do: stamp_scope_ids(List.wrap(id))

  # Per-hour raw counts in the FinOps scope, ONE grouped pass per contiguous
  # run of unverified hours. Same predicate `HourlyAggregate` applies: the
  # classifier's own billed call is not served traffic, so it does not enter
  # the reconciliation (this is what the old whole-span `raw_served_count/3`
  # counted; the predicate does not change, only its reach).
  defp finops_raw_counts_by_hour(opts, from, to) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
    |> where([rl], fragment("COALESCE(?, '') <> 'router_decision'", rl.request_type))
    |> finops_scope(opts)
    |> group_by([rl], fragment("date_trunc('hour', ?)", rl.inserted_at))
    |> select([rl], {fragment("date_trunc('hour', ?)", rl.inserted_at), count(rl.id)})
    |> Repo.all(timeout: stats_timeout())
    |> Map.new(fn {hour, n} -> {StatsQueries.hour_key(hour), n} end)
  end

  # Per-hour rollup counts in the FinOps rollup scope: SUM(request_count) per
  # hour, the same measure the old whole-span `rollup_served_count/3` summed.
  defp finops_rollup_counts_by_hour(opts, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> finops_rollup_scope(opts)
    |> group_by([m], m.hour_utc)
    |> select([m], {m.hour_utc, fragment("COALESCE(SUM(?), 0)::bigint", m.request_count)})
    |> Repo.all(timeout: stats_timeout())
    |> Map.new(fn {hour, n} -> {StatsQueries.hour_key(hour), n} end)
  end

  defp finops_guard_scope(opts) do
    {filter_or_all(opts, :service_id), filter_or_all(opts, :user_id),
     filter_or_all(opts, :model_id), filter_or_all(opts, :provider_id),
     filter_or_all(opts, :member_ids), filter_or_all(opts, :user_ids)}
  end

  defp filter_or_all(opts, key) do
    case Keyword.get(opts, key) do
      value when value in [nil, "all", :all] -> nil
      value -> value
    end
  end

  defp verdict_cache_enabled?,
    do: Application.get_env(:tokengate, :stats_structural_cache, enabled: true)[:enabled] != false

  defp cached_finops_verdict(key) do
    if verdict_cache_enabled?() and DashboardCache.available?() do
      case DashboardCache.fetch(key) do
        {:ok, verdict} -> {:ok, verdict}
        :miss -> :miss
      end
    else
      :miss
    end
  end

  defp cache_finops_verdict(key, verdict) do
    if verdict_cache_enabled?() and DashboardCache.available?() do
      DashboardCache.put(key, verdict, @finops_guard_ttl_ms)
    end

    verdict
  end

  defp rollup_stale_dimension_count(opts, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], is_nil(m.subject_type) or is_nil(m.billable_prompt_tokens))
    |> finops_rollup_scope(opts)
    |> Repo.aggregate(:count, :id, timeout: stats_timeout())
  end

  defp finops_source(%{from: from, to: to} = window, opts) do
    case finops_rollup_span(window, opts) do
      nil ->
        finops_raw_measure_rows(from, to, opts, nil)

      %{from: rollup_from, to: rollup_to} ->
        raw = finops_raw_measure_rows(from, to, opts, {rollup_from, rollup_to})
        rollup = finops_rollup_measure_rows(rollup_from, rollup_to, opts)

        union_all(raw, ^rollup)
    end
  end

  # Raw rows in measure shape. `edges: {rollup_from, rollup_to}` keeps only
  # the rows OUTSIDE the rollup span (the union's raw half); `nil` keeps the
  # whole `[from, to]` window (the rollup-less fallback).
  defp finops_raw_measure_rows(from, to, opts, edges) do
    base =
      RequestLog
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_finops_to(to)
      |> finops_outside_span(edges)
      |> finops_scope(opts)
      |> select([rl], %{
        inserted_at: rl.inserted_at,
        subject_type: rl.subject_type,
        user_id: rl.user_id,
        service_id: rl.service_id,
        model_id: rl.model_id,
        provider_id: rl.provider_id,
        request_type: fragment("COALESCE(?, 'chat')", rl.request_type),
        is_decision: fragment("COALESCE(?, '') = 'router_decision'", rl.request_type),
        status_code: rl.status_code,
        provider_status_code: rl.provider_status_code,
        prompt_tokens: fragment("COALESCE(?, 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(?, 0)::bigint", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(?, 0)::bigint", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(?, 0)::bigint", rl.cache_creation_tokens),
        prompt_tokens_saved_est: fragment("COALESCE(?, 0)::bigint", rl.prompt_tokens_saved_est),
        cost_micro: fragment("ROUND(COALESCE(?, 0) * 1000000)::bigint", rl.provider_cost_usd),
        router_decision_cost_micro:
          fragment("ROUND(COALESCE(?, 0) * 1000000)::bigint", rl.router_decision_cost_usd),
        think: fragment("COALESCE(?, false)", rl.think),
        effort_applied: rl.effort_applied,
        cache_hit: fragment("COALESCE(?, false)", rl.cache_hit),
        has_topup: fragment("(? IS NOT NULL)", rl.credit_topup_id)
      })
      |> subquery()

    from(b in base,
      select: %{
        inserted_at: b.inserted_at,
        subject_type: b.subject_type,
        user_id: b.user_id,
        service_id: b.service_id,
        model_id: b.model_id,
        provider_id: b.provider_id,
        request_type: b.request_type,
        request_count: fragment("CASE WHEN ? THEN 0 ELSE 1 END::bigint", b.is_decision),
        error_count:
          fragment(
            "CASE WHEN NOT ? AND ? >= 400 THEN 1 ELSE 0 END::bigint",
            b.is_decision,
            b.status_code
          ),
        billable_request_count:
          fragment(
            "CASE WHEN NOT ? AND ? > 0 THEN 1 ELSE 0 END::bigint",
            b.is_decision,
            b.cost_micro
          ),
        fallback_recovered_count:
          fragment(
            "CASE WHEN NOT ? AND ? = 200 AND ? IS NOT NULL AND ? <> 200 THEN 1 ELSE 0 END::bigint",
            b.is_decision,
            b.status_code,
            b.provider_status_code,
            b.provider_status_code
          ),
        think_count:
          fragment(
            "CASE WHEN NOT ? AND (? OR ? IS NOT NULL) THEN 1 ELSE 0 END::bigint",
            b.is_decision,
            b.think,
            b.effort_applied
          ),
        local_cache_hit_count:
          fragment("CASE WHEN NOT ? AND ? THEN 1 ELSE 0 END::bigint", b.is_decision, b.cache_hit),
        topup_count:
          fragment("CASE WHEN NOT ? AND ? THEN 1 ELSE 0 END::bigint", b.is_decision, b.has_topup),
        prompt_tokens:
          fragment("CASE WHEN ? THEN 0 ELSE ? END::bigint", b.is_decision, b.prompt_tokens),
        completion_tokens:
          fragment("CASE WHEN ? THEN 0 ELSE ? END::bigint", b.is_decision, b.completion_tokens),
        cache_read_tokens:
          fragment("CASE WHEN ? THEN 0 ELSE ? END::bigint", b.is_decision, b.cache_read_tokens),
        cache_creation_tokens:
          fragment(
            "CASE WHEN ? THEN 0 ELSE ? END::bigint",
            b.is_decision,
            b.cache_creation_tokens
          ),
        prompt_tokens_saved_est:
          fragment(
            "CASE WHEN ? THEN 0 ELSE ? END::bigint",
            b.is_decision,
            b.prompt_tokens_saved_est
          ),
        think_completion_tokens:
          fragment(
            "CASE WHEN NOT ? AND (? OR ? IS NOT NULL) THEN ? ELSE 0 END::bigint",
            b.is_decision,
            b.think,
            b.effort_applied,
            b.completion_tokens
          ),
        cost_micro:
          fragment("CASE WHEN ? THEN 0 ELSE ? END::bigint", b.is_decision, b.cost_micro),
        error_cost_micro:
          fragment(
            "CASE WHEN NOT ? AND ? >= 400 THEN ? ELSE 0 END::bigint",
            b.is_decision,
            b.status_code,
            b.cost_micro
          ),
        think_cost_micro:
          fragment(
            "CASE WHEN NOT ? AND (? OR ? IS NOT NULL) THEN ? ELSE 0 END::bigint",
            b.is_decision,
            b.think,
            b.effort_applied,
            b.cost_micro
          ),
        think_cost_ok_micro:
          fragment(
            "CASE WHEN NOT ? AND (? OR ? IS NOT NULL) AND (? < 400 OR ? IS NULL) THEN ? ELSE 0 END::bigint",
            b.is_decision,
            b.think,
            b.effort_applied,
            b.status_code,
            b.status_code,
            b.cost_micro
          ),
        topup_cost_micro:
          fragment(
            "CASE WHEN NOT ? AND ? THEN ? ELSE 0 END::bigint",
            b.is_decision,
            b.has_topup,
            b.cost_micro
          ),
        decision_count: fragment("CASE WHEN ? THEN 1 ELSE 0 END::bigint", b.is_decision),
        decision_cost_micro:
          fragment("CASE WHEN ? THEN ? ELSE 0 END::bigint", b.is_decision, b.cost_micro),
        router_decision_cost_micro:
          fragment(
            "CASE WHEN ? THEN 0 ELSE ? END::bigint",
            b.is_decision,
            b.router_decision_cost_micro
          )
      }
    )
  end

  defp maybe_finops_to(query, nil), do: query
  defp maybe_finops_to(query, %DateTime{} = to), do: where(query, [rl], rl.inserted_at <= ^to)

  defp finops_outside_span(query, nil), do: query

  defp finops_outside_span(query, {rollup_from, rollup_to}) do
    where(query, [rl], rl.inserted_at < ^rollup_from or rl.inserted_at >= ^rollup_to)
  end

  # Rollup buckets in measure shape: the measures are already filtered (the
  # decision bucket carries `request_count = 0`), so the projection is a
  # rename, not a computation.
  defp finops_rollup_measure_rows(from, to, opts) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> finops_rollup_scope(opts)
    |> select([m], %{
      inserted_at: m.hour_utc,
      subject_type: m.subject_type,
      user_id: m.user_id,
      service_id: m.service_id,
      model_id: m.model_id,
      provider_id: m.provider_id,
      request_type: fragment("COALESCE(?, 'chat')", m.request_type),
      request_count: m.request_count,
      error_count: m.error_count,
      billable_request_count: m.billable_request_count,
      fallback_recovered_count: m.fallback_recovered_count,
      think_count: m.think_count,
      local_cache_hit_count: m.local_cache_hit_count,
      topup_count: m.topup_count,
      prompt_tokens: m.prompt_tokens,
      completion_tokens: m.completion_tokens,
      cache_read_tokens: m.cache_read_tokens,
      cache_creation_tokens: m.cache_creation_tokens,
      prompt_tokens_saved_est: m.prompt_tokens_saved_est,
      think_completion_tokens: m.think_completion_tokens,
      cost_micro: m.cost_micro,
      error_cost_micro: m.error_cost_micro,
      think_cost_micro: m.think_cost_micro,
      think_cost_ok_micro: m.think_cost_ok_micro,
      topup_cost_micro: m.topup_cost_micro,
      decision_count: m.decision_count,
      decision_cost_micro: m.decision_cost_micro,
      router_decision_cost_micro: m.router_decision_cost_micro
    })
  end

  defp finops_rollup_scope(query, opts) do
    query
    |> finops_rollup_where(:service_id, filter_or_all(opts, :service_id))
    |> finops_rollup_where(:user_id, filter_or_all(opts, :user_id))
    |> finops_rollup_where(:model_id, filter_or_all(opts, :model_id))
    |> finops_rollup_where(:provider_id, filter_or_all(opts, :provider_id))
    |> finops_rollup_where(:group_member_id, normalize_ids(filter_or_all(opts, :member_ids)))
    |> finops_rollup_where(:user_id, normalize_ids(filter_or_all(opts, :user_ids)))
  end

  defp finops_rollup_where(query, _field, nil), do: query

  defp finops_rollup_where(query, field, value) when is_list(value),
    do: where(query, [m], field(m, ^field) in ^value)

  defp finops_rollup_where(query, field, value),
    do: where(query, [m], field(m, ^field) == ^value)

  defp normalize_ids(nil), do: nil
  defp normalize_ids(value), do: List.wrap(value)

  defp ceil_hour(%DateTime{} = dt) do
    floored = floor_hour(dt)

    if DateTime.compare(floored, dt) == :lt,
      do: DateTime.add(floored, 3600, :second),
      else: floored
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  # Same bound `StatsQueries` uses for its hybrid reads: buckets inside the
  # last `@rollup_tail_hours` are being rewritten by the worker, so they are
  # read raw until they close.
  defp rollup_tail_floor do
    DateTime.utc_now()
    |> DateTime.add(-@rollup_tail_hours * 3600, :second)
    |> floor_hour()
  end

  defp min_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  defp finops_scope(query, opts) do
    query
    |> finops_where(:service_id, Keyword.get(opts, :service_id))
    |> finops_where(:api_key_id, Keyword.get(opts, :api_key_id))
    |> finops_where(:model_id, Keyword.get(opts, :model_id))
    |> finops_where(:provider_id, Keyword.get(opts, :provider_id))
    |> finops_where(:user_id, Keyword.get(opts, :user_id))
  end

  defp finops_where(query, _field, nil), do: query
  defp finops_where(query, _field, "all"), do: query
  defp finops_where(query, _field, :all), do: query

  defp finops_where(query, :service_id, id),
    do: where(query, [rl], rl.service_id == ^id)

  defp finops_where(query, :api_key_id, id),
    do: where(query, [rl], rl.api_key_id == ^id)

  defp finops_where(query, :provider_id, id),
    do: where(query, [rl], rl.provider_id == ^id)

  defp finops_where(query, :user_id, id),
    do: where(query, [rl], rl.user_id == ^id)

  defp finops_where(query, :model_id, id),
    do: where(query, [rl], rl.model_id == ^id)

  # ONE pass, three scopes: `GROUPING SETS ((subject_type), ())` returns one row
  # per subject kind PLUS the grand total, all from the same scan (the total is
  # computed by Postgres, so `:overall` can never disagree with its parts by a
  # rounding or a filter applied in Elixir).
  #
  # Every measure arrives pre-filtered by the source (served-vs-decision is
  # already folded in), so this is plain addition — the same SQL shape serves
  # the rollup and the raw fallback, which is what makes the two agree.
  defp finops_overview_rows(window, opts) do
    from(b in subquery(finops_source(window, opts)),
      group_by: fragment("GROUPING SETS ((?), ())", b.subject_type),
      select: %{
        subject_type: b.subject_type,
        is_total: fragment("GROUPING(?)", b.subject_type),
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_creation_tokens),
        error_requests: fragment("COALESCE(SUM(?), 0)::bigint", b.error_count),
        error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro),
        fallback_recovered_count:
          fragment("COALESCE(SUM(?), 0)::bigint", b.fallback_recovered_count),
        think_requests: fragment("COALESCE(SUM(?), 0)::bigint", b.think_count),
        think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_micro),
        think_cost_ok_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_ok_micro),
        think_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", b.think_completion_tokens),
        local_cache_hits: fragment("COALESCE(SUM(?), 0)::bigint", b.local_cache_hit_count),
        # Decision spend: the classifier's own bucket plus the absorbed
        # `router_decision_cost_usd` of the served rows (the two modes raw
        # `finops_overview/1` reports as one number).
        router_decision_cost_micro:
          fragment(
            "COALESCE(SUM(? + ?), 0)::bigint",
            b.decision_cost_micro,
            b.router_decision_cost_micro
          ),
        prompt_tokens_saved_est:
          fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens_saved_est),
        topup_requests: fragment("COALESCE(SUM(?), 0)::bigint", b.topup_count),
        topup_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.topup_cost_micro),
        # A bucket whose only traffic was a decision carries
        # `request_count = 0`; it must not make its subject "active".
        active_users:
          fragment("COUNT(DISTINCT ?) FILTER (WHERE ? > 0)", b.user_id, b.request_count),
        active_services:
          fragment("COUNT(DISTINCT ?) FILTER (WHERE ? > 0)", b.service_id, b.request_count)
      }
    )
  end

  # Hour/day buckets of served traffic per subject kind. ONE shape for both
  # series readers: `finops_subject_series/1` charts it as-is and
  # `service_finops_series/2` folds the (single) service's rows together.
  defp finops_series_rows(window, opts, granularity) do
    timezone = finops_timezone(opts)
    base = subquery(finops_source(window, opts))

    case granularity do
      :hour ->
        # `GROUP BY 1, 2` (positions) instead of repeating the bucket fragment:
        # Ecto binds `$n` per occurrence, so the same expression written twice
        # is not the SAME expression to Postgres (param 1 vs param 5) and the
        # planner rejects it as "must appear in GROUP BY".
        from(b in base,
          where: b.request_type != "router_decision",
          group_by: [fragment("1"), fragment("2")],
          select: %{
            bucket:
              fragment(
                "date_trunc('hour', (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?) AT TIME ZONE ?",
                b.inserted_at,
                ^timezone,
                ^timezone
              ),
            subject_type: b.subject_type,
            request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
            cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
            error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro),
            think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_micro)
          }
        )
        |> Repo.all(timeout: stats_timeout())
        |> Enum.map(&finops_series_row/1)

      _ ->
        from(b in base,
          where: b.request_type != "router_decision",
          group_by: [fragment("1"), fragment("2")],
          select: %{
            bucket:
              fragment(
                "((? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?)::date",
                b.inserted_at,
                ^timezone
              ),
            subject_type: b.subject_type,
            request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
            cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
            error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro),
            think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_micro)
          }
        )
        |> Repo.all(timeout: stats_timeout())
        |> Enum.map(&finops_series_row/1)
    end
  end

  defp finops_series_row(row) do
    %{
      bucket: row.bucket,
      subject_type: row.subject_type,
      request_count: finops_int(row.request_count),
      cost_usd: finops_usd_from_micro(finops_int(row.cost_micro)),
      error_cost_usd: finops_usd_from_micro(finops_int(row.error_cost_micro)),
      think_cost_usd: finops_usd_from_micro(finops_int(row.think_cost_micro))
    }
  end

  defp finops_request_type_rows(window, opts) do
    from(b in subquery(finops_source(window, opts)),
      where: b.request_type != "router_decision",
      group_by: b.request_type,
      order_by: [desc: fragment("COALESCE(SUM(?), 0)", b.cost_micro)],
      select: %{
        request_type: b.request_type,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        user_requests:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'user'), 0)::bigint",
            b.request_count,
            b.subject_type
          ),
        service_requests:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'service'), 0)::bigint",
            b.request_count,
            b.subject_type
          ),
        cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
        user_cost_micro:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'user'), 0)::bigint",
            b.cost_micro,
            b.subject_type
          ),
        service_cost_micro:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'service'), 0)::bigint",
            b.cost_micro,
            b.subject_type
          ),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", b.error_count),
        error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro)
      }
    )
  end

  # Names joined onto the AGGREGATE (two dimension tables, one statement):
  # joining them into the aggregate itself would hash-join the whole window
  # before reducing it, the exact shape this module avoids elsewhere.
  defp finops_subject_scatter_rows(window, opts) do
    buckets =
      from(b in subquery(finops_source(window, opts)),
        where: b.request_type != "router_decision",
        where: b.subject_type in ["user", "service"],
        group_by: [b.subject_type, b.user_id, b.service_id],
        select: %{
          subject_type: b.subject_type,
          user_id: b.user_id,
          service_id: b.service_id,
          request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
          billable_requests: fragment("COALESCE(SUM(?), 0)::bigint", b.billable_request_count),
          local_cache_hits: fragment("COALESCE(SUM(?), 0)::bigint", b.local_cache_hit_count),
          cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
          cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens),
          error_count: fragment("COALESCE(SUM(?), 0)::bigint", b.error_count),
          error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.error_cost_micro),
          think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.think_cost_micro),
          topup_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.topup_cost_micro)
        }
      )
      |> subquery()

    from(b in buckets,
      left_join: u in User,
      on: b.user_id == u.id,
      left_join: s in Service,
      on: b.service_id == s.id,
      select: %{
        subject_type: b.subject_type,
        user_id: b.user_id,
        service_id: b.service_id,
        user_email: u.email,
        user_name: u.name,
        service_name: s.name,
        request_count: b.request_count,
        billable_requests: b.billable_requests,
        local_cache_hits: b.local_cache_hits,
        cost_micro: b.cost_micro,
        prompt_tokens: b.prompt_tokens,
        completion_tokens: b.completion_tokens,
        cache_read_tokens: b.cache_read_tokens,
        error_count: b.error_count,
        error_cost_micro: b.error_cost_micro,
        think_cost_micro: b.think_cost_micro,
        topup_cost_micro: b.topup_cost_micro
      }
    )
  end

  defp finops_service_key_rows(%{from: from, to: to}, opts) do
    base =
      RequestLog
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> finops_scope(opts)
      |> where([rl], fragment("COALESCE(?, '') <> 'router_decision'", rl.request_type))

    buckets =
      from(rl in base,
        group_by: rl.api_key_id,
        select: %{
          api_key_id: rl.api_key_id,
          request_count: count(rl.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
          cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
          error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
          error_cost_usd:
            fragment(
              "COALESCE(SUM(?) FILTER (WHERE ? >= 400), 0)",
              rl.provider_cost_usd,
              rl.status_code
            ),
          think_cost_usd:
            fragment(
              "COALESCE(SUM(?) FILTER (WHERE ? = true OR ? IS NOT NULL), 0)",
              rl.provider_cost_usd,
              rl.think,
              rl.effort_applied
            )
        }
      )
      |> subquery()

    from(b in buckets,
      left_join: k in ApiKey,
      on: b.api_key_id == k.id,
      order_by: [desc: b.cost_usd],
      select: %{
        api_key_id: b.api_key_id,
        label: k.label,
        key_prefix: k.key_prefix,
        status: k.status,
        request_count: b.request_count,
        cost_usd: b.cost_usd,
        prompt_tokens: b.prompt_tokens,
        completion_tokens: b.completion_tokens,
        cache_read_tokens: b.cache_read_tokens,
        error_count: b.error_count,
        error_cost_usd: b.error_cost_usd,
        think_cost_usd: b.think_cost_usd
      }
    )
  end

  defp finops_key_entry(row) do
    %{
      api_key_id: row.api_key_id,
      label: row.label || row.key_prefix || "—",
      status: row.status,
      request_count: finops_int(row.request_count),
      cost_usd: finops_usd(row.cost_usd),
      prompt_tokens: finops_int(row.prompt_tokens),
      completion_tokens: finops_int(row.completion_tokens),
      cache_read_tokens: finops_int(row.cache_read_tokens),
      error_count: finops_int(row.error_count),
      error_cost_usd: finops_usd(row.error_cost_usd),
      think_cost_usd: finops_usd(row.think_cost_usd)
    }
  end

  defp finops_service_model_rows(%{from: from, to: to}, opts) do
    base =
      RequestLog
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> finops_scope(opts)
      |> where([rl], fragment("COALESCE(?, '') <> 'router_decision'", rl.request_type))

    buckets =
      from(rl in base,
        group_by: rl.model_id,
        select: %{
          model_id: rl.model_id,
          request_count: count(rl.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
          cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
          error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
          error_cost_usd:
            fragment(
              "COALESCE(SUM(?) FILTER (WHERE ? >= 400), 0)",
              rl.provider_cost_usd,
              rl.status_code
            ),
          think_cost_usd:
            fragment(
              "COALESCE(SUM(?) FILTER (WHERE ? = true OR ? IS NOT NULL), 0)",
              rl.provider_cost_usd,
              rl.think,
              rl.effort_applied
            )
        }
      )
      |> subquery()

    from(b in buckets,
      left_join: ma in Model,
      on: b.model_id == ma.id,
      order_by: [desc: b.cost_usd],
      select: %{
        model_name: ma.name,
        model_requested: b.model_id,
        request_count: b.request_count,
        cost_usd: b.cost_usd,
        prompt_tokens: b.prompt_tokens,
        completion_tokens: b.completion_tokens,
        cache_read_tokens: b.cache_read_tokens,
        error_count: b.error_count,
        error_cost_usd: b.error_cost_usd,
        think_cost_usd: b.think_cost_usd
      }
    )
  end

  defp finops_model_entry(row) do
    %{
      model_name: row.model_name || "—",
      request_count: finops_int(row.request_count),
      cost_usd: finops_usd(row.cost_usd),
      prompt_tokens: finops_int(row.prompt_tokens),
      completion_tokens: finops_int(row.completion_tokens),
      cache_read_tokens: finops_int(row.cache_read_tokens),
      error_count: finops_int(row.error_count),
      error_cost_usd: finops_usd(row.error_cost_usd),
      think_cost_usd: finops_usd(row.think_cost_usd)
    }
  end

  # --- FinOps: mapping ----------------------------------------------------

  defp finops_scope_key(row) do
    cond do
      row.is_total == 1 -> :total
      row.subject_type in ["user", "service"] -> row.subject_type
      true -> :other
    end
  end

  defp finops_subject_totals(nil, _scope),
    do: finops_zero_totals() |> Map.put(:active_subjects, 0)

  defp finops_subject_totals(row, :users),
    do: row |> finops_totals() |> Map.put(:active_subjects, finops_int(row.active_users))

  defp finops_subject_totals(row, :services),
    do: row |> finops_totals() |> Map.put(:active_subjects, finops_int(row.active_services))

  defp finops_subject_totals(nil), do: finops_zero_totals()

  defp finops_subject_totals(row), do: finops_totals(row)

  defp finops_totals(row) do
    %{
      requests: finops_int(row.request_count),
      cost_usd: finops_usd_from_micro(finops_int(row.cost_micro)),
      prompt_tokens: finops_int(row.prompt_tokens),
      completion_tokens: finops_int(row.completion_tokens),
      cache_read_tokens: finops_int(row.cache_read_tokens),
      cache_creation_tokens: finops_int(row.cache_creation_tokens),
      error_requests: finops_int(row.error_requests),
      error_cost_usd: finops_usd_from_micro(finops_int(row.error_cost_micro)),
      fallback_recovered_count: finops_int(row.fallback_recovered_count),
      think_requests: finops_int(row.think_requests),
      think_cost_usd: finops_usd_from_micro(finops_int(row.think_cost_micro)),
      think_cost_ok_usd: finops_usd_from_micro(finops_int(row.think_cost_ok_micro)),
      think_completion_tokens: finops_int(row.think_completion_tokens),
      local_cache_hits: finops_int(row.local_cache_hits),
      router_decision_cost_usd: finops_usd_from_micro(finops_int(row.router_decision_cost_micro)),
      prompt_tokens_saved_est: finops_int(row.prompt_tokens_saved_est),
      topup_requests: finops_int(row.topup_requests),
      topup_cost_usd: finops_usd_from_micro(finops_int(row.topup_cost_micro))
    }
  end

  defp finops_zero_totals do
    %{
      requests: 0,
      cost_usd: Decimal.new(0),
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      error_requests: 0,
      error_cost_usd: Decimal.new(0),
      fallback_recovered_count: 0,
      think_requests: 0,
      think_cost_usd: Decimal.new(0),
      think_cost_ok_usd: Decimal.new(0),
      think_completion_tokens: 0,
      local_cache_hits: 0,
      router_decision_cost_usd: Decimal.new(0),
      prompt_tokens_saved_est: 0,
      topup_requests: 0,
      topup_cost_usd: Decimal.new(0)
    }
  end

  defp finops_series_entry(row, granularity) do
    %{
      date: finops_bucket_date(row.bucket, granularity),
      subject_type: row.subject_type,
      request_count: row.request_count,
      cost_usd: row.cost_usd,
      error_cost_usd: row.error_cost_usd,
      think_cost_usd: row.think_cost_usd
    }
  end

  defp finops_bucket_date(%Date{} = date, _granularity), do: date
  defp finops_bucket_date(%DateTime{} = dt, :day), do: DateTime.to_date(dt)
  defp finops_bucket_date(%NaiveDateTime{} = ndt, :day), do: NaiveDateTime.to_date(ndt)
  defp finops_bucket_date(%DateTime{} = dt, _), do: dt
  defp finops_bucket_date(%NaiveDateTime{} = ndt, _), do: to_utc_datetime(ndt)

  # One comparable key for both granularities (`Date` for :day, `DateTime` for
  # :hour) so a series is ordered by instant regardless of the shape.
  # Must be an integer (unix microseconds) — comparing `%DateTime{}` structs
  # directly uses Erlang term order (`:day` before `:month`/`:year`), which
  # inverts order across month boundaries (e.g. Nov 30 vs Dec 1).
  defp finops_sort_key(%Date{} = date) do
    date |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_unix(:microsecond)
  end

  defp finops_sort_key(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)

  defp finops_granularity(opts) do
    case Keyword.get(opts, :granularity, :day) do
      :hour -> :hour
      "hour" -> :hour
      :day -> :day
      "day" -> :day
      other -> raise ArgumentError, "unknown :granularity #{inspect(other)} (use :day or :hour)"
    end
  end

  defp finops_timezone(opts), do: Keyword.get(opts, :timezone, "Etc/UTC")

  defp finops_int(nil), do: 0
  defp finops_int(n) when is_integer(n), do: n
  defp finops_int(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_integer()

  defp finops_usd(nil), do: Decimal.new(0)
  defp finops_usd(%Decimal{} = d), do: d
  defp finops_usd(n) when is_integer(n) or is_float(n), do: Decimal.new(to_string(n))

  defp decimal_desc(a, b) do
    case Decimal.compare(a, b) do
      :gt -> true
      _ -> false
    end
  end

  # -----------------------------------------------------------------------
  # Model detail extras: services & agents using a model
  # -----------------------------------------------------------------------

  @doc "Per-service aggregate metrics for a specific model, ranked by cost desc."
  @spec breakdown_by_service_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_service_for_model(model_id, opts \\ [])
  def breakdown_by_service_for_model(nil, _opts), do: []

  def breakdown_by_service_for_model(model_id, opts) when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    RequestLog
    |> served_only()
    |> where([rl], rl.model_id == ^model_id)
    |> join(:inner, [rl], s in Tokengate.Accounts.Service, on: rl.service_id == s.id)
    |> maybe_from(from)
    |> maybe_to(to)
    |> group_by([rl, s], s.id)
    |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
    |> select([rl, s], %{
      service_id: s.id,
      service_name: s.name,
      request_count: count(rl.id),
      error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        service_name: row.service_name,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  @doc "Per-agent breakdown for a specific model (normalized in read via `Tokengate.Agents`)."
  @spec breakdown_by_agent_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_agent_for_model(model_id, opts \\ [])
  def breakdown_by_agent_for_model(nil, _opts), do: []

  def breakdown_by_agent_for_model(model_id, opts) when is_binary(model_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    RequestLog
    |> served_only()
    |> where([rl], rl.model_id == ^model_id)
    |> maybe_from(from)
    |> maybe_to(to)
    |> maybe_member_ids(Keyword.get(opts, :member_ids))
    |> group_by([rl], [rl.agent_type, rl.client_agent])
    |> select([rl], %{
      agent_type: rl.agent_type,
      client_agent: rl.client_agent,
      request_count: count(rl.id),
      error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens)
    })
    |> Repo.all(timeout: stats_timeout())
    |> merge_normalized_agent_rows()
  end

  defp merge_normalized_agent_rows(raw_rows) do
    raw_rows
    |> Enum.group_by(fn b -> Tokengate.Agents.identify(b.client_agent, b.agent_type).key end)
    |> Enum.map(fn {_key, [first | _] = buckets} ->
      id = Tokengate.Agents.identify(first.client_agent, first.agent_type)

      %{
        key: id.key,
        label: id.label,
        family: id.family,
        logo: id.logo,
        icon: id.icon,
        request_count: Enum.reduce(buckets, 0, &(&1.request_count + &2)),
        error_count: Enum.reduce(buckets, 0, &((&1.error_count || 0) + &2)),
        cost_usd:
          Enum.reduce(buckets, Decimal.new(0), fn b, acc ->
            Decimal.add(acc, Decimal.new(to_string(b.cost_usd || 0)))
          end),
        prompt_tokens: Enum.reduce(buckets, 0, &(&1.prompt_tokens + &2)),
        completion_tokens: Enum.reduce(buckets, 0, &(&1.completion_tokens + &2)),
        cache_read_tokens: Enum.reduce(buckets, 0, &((&1.cache_read_tokens || 0) + &2))
      }
    end)
    |> Enum.sort(fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.request_count >= b.request_count
        :gt -> true
        :lt -> false
      end
    end)
  end

  # -----------------------------------------------------------------------
  # Provider detail daily series
  # -----------------------------------------------------------------------

  @doc "Daily request & cost series by model for a single provider."
  @spec daily_series_by_model_for_provider(String.t() | nil, keyword()) :: [map()]
  def daily_series_by_model_for_provider(provider_id, opts \\ [])
  def daily_series_by_model_for_provider(nil, _opts), do: []

  def daily_series_by_model_for_provider(provider_id, opts) when is_binary(provider_id) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> where([rl], rl.provider_id == ^provider_id)
      |> maybe_member_ids(Keyword.get(opts, :member_ids))
      |> maybe_from(from)
      |> maybe_to(to)
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        label: rl.model_requested,
        id: rl.id,
        spend: rl.provider_cost_usd
      })
      |> subquery()

    from(b in bucketed,
      group_by: [b.bucket, b.label],
      order_by: [b.bucket, b.label],
      select: %{
        date: b.bucket,
        label: b.label,
        request_count: count(b.id),
        total_cost: fragment("COALESCE(SUM(?), 0)", b.spend)
      }
    )
    |> Repo.all(timeout: stats_timeout())
    |> Enum.map(fn row ->
      %{
        date: to_utc_datetime(row.date),
        label: row.label || "—",
        request_count: row.request_count,
        total_cost_usd: Decimal.new(to_string(row.total_cost))
      }
    end)
  end

  # -----------------------------------------------------------------------
  # Agent detail bundle (/stats/agents/:key)
  # -----------------------------------------------------------------------

  @doc """
  Detailed analytics for a single canonical coding agent (`Tokengate.Agents.identify/2`
  key) in the bounded period: summary + effort split, models used, consumers
  (users & services) and daily series.
  """
  @spec agent_detail(String.t() | nil, keyword()) :: map() | nil
  def agent_detail(nil, _opts), do: nil

  def agent_detail(agent_key, opts) when is_binary(agent_key) do
    opts_map = Map.new(opts) |> Logs.ensure_window!("Rollup.agent_detail/2")
    from = Map.get(opts_map, :from)
    to = Map.get(opts_map, :to)
    member_ids = Map.get(opts_map, :member_ids)
    timezone = Map.get(opts_map, :timezone, "Etc/UTC")

    base =
      RequestLog
      |> maybe_from(from)
      |> maybe_to(to)
      |> maybe_member_ids(member_ids)

    # 1) Raw identity × effort buckets → filter by agent_key → KPIs + effort breakdown
    identity_effort_rows =
      base
      |> group_by([rl], [rl.client_agent, rl.agent_type, rl.effort_applied, rl.think])
      |> select([rl], %{
        client_agent: rl.client_agent,
        agent_type: rl.agent_type,
        effort_applied: rl.effort_applied,
        think: rl.think,
        request_count: count(rl.id),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_creation_tokens),
        latency_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", rl.latency_ms),
        latency_count: fragment("COUNT(?)", rl.latency_ms)
      })
      |> Repo.all(timeout: stats_timeout())
      |> Enum.filter(fn r ->
        Tokengate.Agents.identify(r.client_agent, r.agent_type).key == agent_key
      end)

    case identity_effort_rows do
      [] ->
        nil

      [first | _] ->
        identity = Tokengate.Agents.identify(first.client_agent, first.agent_type)
        summary = summarize_agent_rows(identity_effort_rows)
        effort_breakdown = build_agent_effort_breakdown(identity_effort_rows)

        # 2) Models used by this agent
        model_rows =
          base
          |> group_by([rl], [rl.client_agent, rl.agent_type, rl.model_id])
          |> select([rl], %{
            client_agent: rl.client_agent,
            agent_type: rl.agent_type,
            model_id: rl.model_id,
            request_count: count(rl.id),
            error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
            cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens)
          })
          |> Repo.all(timeout: stats_timeout())
          |> Enum.filter(fn r ->
            Tokengate.Agents.identify(r.client_agent, r.agent_type).key == agent_key
          end)
          |> resolve_agent_models()

        # 3) Consumers (users + services) running this agent
        consumer_rows =
          base
          |> group_by([rl], [
            rl.client_agent,
            rl.agent_type,
            rl.subject_type,
            rl.user_id,
            rl.service_id
          ])
          |> select([rl], %{
            client_agent: rl.client_agent,
            agent_type: rl.agent_type,
            subject_type: rl.subject_type,
            user_id: rl.user_id,
            service_id: rl.service_id,
            request_count: count(rl.id),
            error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
            cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
            prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
            completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
            cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens)
          })
          |> Repo.all(timeout: stats_timeout())
          |> Enum.filter(fn r ->
            Tokengate.Agents.identify(r.client_agent, r.agent_type).key == agent_key
          end)
          |> resolve_agent_consumers()

        # 4) Daily series by model for this agent
        bucketed =
          base
          |> select([rl], %{
            bucket:
              fragment(
                "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
                rl.inserted_at,
                ^timezone,
                ^timezone
              ),
            client_agent: rl.client_agent,
            agent_type: rl.agent_type,
            model_requested: rl.model_requested,
            id: rl.id,
            spend: rl.provider_cost_usd
          })
          |> subquery()

        daily_series =
          from(b in bucketed,
            group_by: [b.bucket, b.client_agent, b.agent_type, b.model_requested],
            order_by: [b.bucket],
            select: %{
              date: b.bucket,
              client_agent: b.client_agent,
              agent_type: b.agent_type,
              label: b.model_requested,
              request_count: count(b.id),
              total_cost: fragment("COALESCE(SUM(?), 0)", b.spend)
            }
          )
          |> Repo.all(timeout: stats_timeout())
          |> Enum.filter(fn r ->
            Tokengate.Agents.identify(r.client_agent, r.agent_type).key == agent_key
          end)
          |> Enum.group_by(&{&1.date, &1.label || "—"})
          |> Enum.map(fn {{date, label}, rows} ->
            %{
              date: to_utc_datetime(date),
              label: label,
              request_count: Enum.reduce(rows, 0, &(&1.request_count + &2)),
              total_cost_usd:
                Enum.reduce(rows, Decimal.new(0), fn r, acc ->
                  Decimal.add(acc, Decimal.new(to_string(r.total_cost || 0)))
                end)
            }
          end)
          |> Enum.sort_by(&{&1.date, &1.label})

        %{
          identity: identity,
          summary: summary,
          effort_breakdown: effort_breakdown,
          models: model_rows,
          consumers: consumer_rows,
          daily_series: daily_series
        }
    end
  end

  defp summarize_agent_rows(rows) do
    reqs = Enum.reduce(rows, 0, &(&1.request_count + &2))
    errs = Enum.reduce(rows, 0, &((&1.error_count || 0) + &2))
    lat_sum = Enum.reduce(rows, 0, &((&1.latency_sum_ms || 0) + &2))
    lat_cnt = Enum.reduce(rows, 0, &((&1.latency_count || 0) + &2))
    prompt = Enum.reduce(rows, 0, &(&1.prompt_tokens + &2))
    completion = Enum.reduce(rows, 0, &(&1.completion_tokens + &2))
    cache_read = Enum.reduce(rows, 0, &(&1.cache_read_tokens + &2))
    cache_creation = Enum.reduce(rows, 0, &(&1.cache_creation_tokens + &2))

    cost =
      Enum.reduce(rows, Decimal.new(0), fn r, acc ->
        Decimal.add(acc, Decimal.new(to_string(r.cost_usd || 0)))
      end)

    %{
      request_count: reqs,
      error_count: errs,
      error_rate: if(reqs > 0, do: Float.round(errs / reqs, 4), else: 0.0),
      cost_usd: cost,
      prompt_tokens: prompt,
      completion_tokens: completion,
      cache_read_tokens: cache_read,
      cache_creation_tokens: cache_creation,
      avg_latency_ms: if(lat_cnt > 0, do: round(lat_sum / lat_cnt), else: nil),
      avg_tps: compute_tps(completion, lat_sum)
    }
  end

  defp build_agent_effort_breakdown(rows) do
    rows
    |> Enum.group_by(fn r ->
      cond do
        is_binary(r.effort_applied) and r.effort_applied != "" -> r.effort_applied
        r.think -> "think"
        true -> "standard"
      end
    end)
    |> Enum.map(fn {bucket, b_rows} ->
      %{
        effort: bucket,
        request_count: Enum.reduce(b_rows, 0, &(&1.request_count + &2)),
        completion_tokens: Enum.reduce(b_rows, 0, &(&1.completion_tokens + &2)),
        cost_usd:
          Enum.reduce(b_rows, Decimal.new(0), fn r, acc ->
            Decimal.add(acc, Decimal.new(to_string(r.cost_usd || 0)))
          end)
      }
    end)
    |> Enum.sort(fn a, b -> Decimal.compare(a.cost_usd, b.cost_usd) != :lt end)
  end

  defp resolve_agent_models(rows) do
    model_ids = rows |> Enum.map(& &1.model_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    names =
      if model_ids == [] do
        %{}
      else
        from(m in Model, where: m.id in ^model_ids, select: {m.id, m.name})
        |> Repo.all(timeout: stats_timeout())
        |> Map.new()
      end

    rows
    |> Enum.group_by(& &1.model_id)
    |> Enum.map(fn {model_id, m_rows} ->
      %{
        model_id: model_id,
        model_name: Map.get(names, model_id) || "—",
        request_count: Enum.reduce(m_rows, 0, &(&1.request_count + &2)),
        error_count: Enum.reduce(m_rows, 0, &((&1.error_count || 0) + &2)),
        cost_usd:
          Enum.reduce(m_rows, Decimal.new(0), fn r, acc ->
            Decimal.add(acc, Decimal.new(to_string(r.cost_usd || 0)))
          end),
        prompt_tokens: Enum.reduce(m_rows, 0, &(&1.prompt_tokens + &2)),
        completion_tokens: Enum.reduce(m_rows, 0, &(&1.completion_tokens + &2)),
        cache_read_tokens: Enum.reduce(m_rows, 0, &(&1.cache_read_tokens + &2))
      }
    end)
    |> Enum.sort(fn a, b -> Decimal.compare(a.cost_usd, b.cost_usd) != :lt end)
  end

  defp resolve_agent_consumers(rows) do
    user_ids = rows |> Enum.map(& &1.user_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    service_ids = rows |> Enum.map(& &1.service_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    users =
      if user_ids == [] do
        %{}
      else
        from(u in Tokengate.Accounts.User,
          where: u.id in ^user_ids,
          select: {u.id, u.email, u.name}
        )
        |> Repo.all(timeout: stats_timeout())
        |> Map.new(fn {id, email, name} -> {id, %{email: email, name: name}} end)
      end

    services =
      if service_ids == [] do
        %{}
      else
        from(s in Tokengate.Accounts.Service, where: s.id in ^service_ids, select: {s.id, s.name})
        |> Repo.all(timeout: stats_timeout())
        |> Map.new()
      end

    rows
    |> Enum.group_by(fn r ->
      cond do
        r.subject_type == "service" and r.service_id -> {:service, r.service_id}
        r.user_id -> {:user, r.user_id}
        true -> {:unknown, nil}
      end
    end)
    |> Enum.map(fn {{kind, id}, c_rows} ->
      label =
        case kind do
          :service -> Map.get(services, id, "—")
          :user -> ((u = Map.get(users, id)) && (u.name || u.email)) || "—"
          _ -> "—"
        end

      sublabel =
        case kind do
          :user -> (u = Map.get(users, id)) && u.email
          _ -> nil
        end

      %{
        subject_type: Atom.to_string(kind),
        subject_id: id,
        label: label,
        sublabel: sublabel,
        request_count: Enum.reduce(c_rows, 0, &(&1.request_count + &2)),
        error_count: Enum.reduce(c_rows, 0, &((&1.error_count || 0) + &2)),
        cost_usd:
          Enum.reduce(c_rows, Decimal.new(0), fn r, acc ->
            Decimal.add(acc, Decimal.new(to_string(r.cost_usd || 0)))
          end),
        prompt_tokens: Enum.reduce(c_rows, 0, &(&1.prompt_tokens + &2)),
        completion_tokens: Enum.reduce(c_rows, 0, &(&1.completion_tokens + &2)),
        cache_read_tokens: Enum.reduce(c_rows, 0, &(&1.cache_read_tokens + &2))
      }
    end)
    |> Enum.sort(fn a, b -> Decimal.compare(a.cost_usd, b.cost_usd) != :lt end)
  end
end
