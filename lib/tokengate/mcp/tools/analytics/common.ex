defmodule Tokengate.MCP.Tools.Analytics.Common do
  @moduledoc """
  Shared plumbing for the `analytics` tool family: window resolution (via
  `Tokengate.Periods` — NO tool computes dates on its own), param access,
  JSON-safe serialization and reply helpers.

  Two shapes of param keys are tolerated on every read: the raw MCP request
  carries STRING keys, but Anubis hands `execute/2` the Peri-validated map,
  which comes back with ATOM keys and injected defaults. `param/2` answers
  either shape so a tool never depends on which path delivered it.
  """

  alias Anubis.MCP.Error
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods
  alias Tokengate.MCP.Tools.UUIDParam

  # The MCP is not an exporter (docs/mcp.md §4.2): a hard cap keeps any single
  # call from scanning a whole period to rank it.
  @max_limit 200

  # Etiquetas de período que `Periods.period_bounds/3` implementa. `custom`
  # viaja aparte: exige `from`/`to` explícitos.
  @period_labels Periods.canonical_periods() ++ ~w(7d month last_month custom)

  # ---------------------------------------------------------------------
  # Params
  # ---------------------------------------------------------------------

  def param(params, key) when is_atom(key) do
    Map.get(params, key) || Map.get(params, Atom.to_string(key))
  end

  def integer_param(params, key, default) do
    case param(params, key) do
      n when is_integer(n) ->
        n

      # Los schemas Peri refusen un límite no-entero (`invalid_params` en el
      # wire); esta rama hace de cinturón para llamadas por server directo.
      n when is_binary(n) ->
        case Integer.parse(n) do
          {int, ""} -> int
          _ -> default
        end

      _ ->
        default
    end
  end

  def clamp_limit(n), do: min(max(n, 1), @max_limit)

  def dimension_param(params, key, allowed) do
    value = param(params, key)

    cond do
      value == nil -> {:ok, nil}
      value in allowed -> {:ok, value}
      true -> {:error, "unknown #{key} `#{inspect(value)}`; expected one of #{inspect(allowed)}"}
    end
  end

  # ---------------------------------------------------------------------
  # Window
  # ---------------------------------------------------------------------

  @doc """
  Resolves the analysis window: explicit `from`/`to` (custom), otherwise a
  period label via `Periods.period_bounds/3`. Never invents date math —
  the label vocabulary is exactly the one `Periods` implements.

  A custom `from` older than `Logs.retention_cutoff/0` is an explicit error,
  never a silent clamp (docs/mcp.md §4.2): no data exists before the retention
  horizon, so the caller asked for a period that cannot be answered.
  """
  def resolve_window(params, default_period \\ "week") do
    with :ok <- validate_scope_uuids(params),
         {:ok, tz} <- timezone_param(params),
         {:ok, window} <- window_param(params, tz, default_period) do
      {:ok, window}
    end
  end

  # Scope filters travel to `:binary_id` columns; a present but malformed UUID
  # is a domain error here instead of an `Ecto.Query.CastError` inside a reader.
  @uuid_scope_keys [:group_id, :model_id, :service_id, :provider_id]
  @uuid_list_scope_keys [:user_ids, :member_ids]

  defp validate_scope_uuids(params) do
    with :ok <- validate_uuid_scopes(params),
         :ok <- validate_uuid_list_scopes(params) do
      :ok
    end
  end

  defp validate_uuid_scopes(params) do
    Enum.reduce_while(@uuid_scope_keys, :ok, fn key, :ok ->
      case UUIDParam.optional(params, key) do
        {:ok, _value} -> {:cont, :ok}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp validate_uuid_list_scopes(params) do
    Enum.reduce_while(@uuid_list_scope_keys, :ok, fn key, :ok ->
      case UUIDParam.list_optional(params, key) do
        {:ok, _value} -> {:cont, :ok}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  @doc "Subscriber-friendly period label set."
  def period_labels, do: @period_labels

  def timezone_param(params) do
    tz = param(params, :timezone) || Periods.default_timezone()

    case DateTime.now(tz) do
      {:ok, _} -> {:ok, tz}
      {:error, _} -> {:error, "unknown timezone `#{inspect(tz)}` (IANA name expected)"}
    end
  end

  defp window_param(params, tz, default_period) do
    from = parse_datetime(param(params, :from))
    to = parse_datetime(param(params, :to))

    period = param(params, :period)

    cond do
      from == {:error, :bad_format} or to == {:error, :bad_format} ->
        {:error, "invalid ISO-8601 datetime in `from`/`to`"}

      from != nil ->
        with :ok <- non_empty_window(from, to),
             :ok <- within_retention(from),
             do: {:ok, window("custom", from, to, tz, params)}

      is_binary(period) and period in @period_labels ->
        window_param_for_label(period, params, tz, default_period)

      period == nil or period == "" ->
        window_param_for_label(nil, params, tz, default_period)

      true ->
        {:error,
         "unknown period `#{inspect(period)}`; expected one of #{inspect(@period_labels)}"}
    end
  end

  defp window_param_for_label("custom", _params, _tz, _default) do
    {:error, "period `custom` requires explicit `from` (and optionally `to`)"}
  end

  defp window_param_for_label(label, params, tz, default_period) do
    # Un bookmark fuera del vocabulario degrada al default (misma regla de
    # `Periods.normalize_period/2`); la ventana que respondió viaja siempre
    # en `period_resolved`, en claro, para que el llamado no adivine.
    # El vocabulario aceptado es el que el tool ANUNCIA (`@period_labels`), no
    # el canónico de `Periods`: pedir `month`, `last_month` o `7d` devolvía la
    # ventana de `week` en silencio, que es la peor clase de error — un número
    # correcto de un período que nadie pidió. `custom` se excluye porque lo
    # resuelve la rama de `from`/`to`, no una etiqueta.
    label =
      if is_binary(label) and label in @period_labels and label != "custom",
        do: label,
        else: Periods.normalize_period(default_period)

    bounds = Periods.period_bounds(label, tz)
    {:ok, window(label, bounds.from, bounds.to, tz, params)}
  end

  defp non_empty_window(from, to) do
    if to != nil and DateTime.compare(to, from) == :lt do
      {:error, "`to` (#{to}) cannot be before `from` (#{from})"}
    else
      :ok
    end
  end

  # A custom window starting before the retention cutoff would read whatever
  # survived the purge presented as the requested period — the worst class of
  # answer. Caps are explicit errors, never silent clamps (docs/mcp.md §4.2,
  # same rule as the row cap), so the caller gets an error naming the oldest
  # instant that can still answer it. Period labels are untouched: their
  # bounds already live inside the retention.
  defp within_retention(from) do
    cutoff = Logs.retention_cutoff()

    if DateTime.compare(from, cutoff) == :lt do
      {:error,
       "`from` (#{from}) is older than the retention horizon: the oldest available " <>
         "instant is #{cutoff} — pass #{cutoff} (or later) as `from`, or use a period label"}
    else
      :ok
    end
  end

  defp window(label, from, to, tz, params) do
    %{
      period: label,
      from: from,
      to: to,
      timezone: tz,
      params: params
    }
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> {:error, :bad_format}
    end
  end

  defp parse_datetime(%DateTime{} = dt), do: dt

  # ---------------------------------------------------------------------
  # Reader plumbing
  # ---------------------------------------------------------------------

  @doc """
  Keyword window opts for the readers that take `:from`/`:to`.
  "`scopes`" es el second half: las llaves que los lectores reconocen para
  acotar por sujeto/modelo/proveedor.
  """
  def window_opts(window, scopes \\ []) when is_list(scopes) do
    window
    |> keyword_scopes(scopes)
    |> Keyword.merge(from: window.from, to: window.to)
  end

  # Los params pueden llegar atom-keyed (Peri) o string-keyed (raw): los dos
  # se leen del mismo lugar, la llave del lector es siempre atom.
  defp keyword_scopes(window, scopes) do
    Enum.reduce(scopes, [], fn key, acc ->
      case param(window.params, key) do
        nil -> acc
        value -> [{key, value} | acc]
      end
    end)
  end

  # ---------------------------------------------------------------------
  # Población: los scopes resueltos UNA vez por llamada
  # ---------------------------------------------------------------------

  # Los scopes de población que los schemas de los tools anuncian. Éste es el
  # vocabulario canónico: cada lector lo traduce después (:group_member_ids
  # para el summary, :member_ids para el resto), pero TODAS las piezas
  # derivan la suya de este único mapa.
  @population_scopes [:group_id, :user_ids, :member_ids, :model_id, :service_id, :provider_id]

  @doc "Vocabulario canónico de scopes de población de la familia."
  def population_scopes, do: @population_scopes

  @doc """
  Resolves the call's scope filters ONCE into one canonical atom-keyed map —
  the only place that knows how the population is built.

  `group_id` is translated to its live member ids (ONE `Accounts` read), and
  when explicit `member_ids` are also declared the population is their
  INTERSECTION: two declared scopes are an AND, never an OR. The series, the
  total, the rows and the coverage must all derive from THIS map — two lists
  resolved separately is exactly the bug that silently ships scoped-looking,
  unfiltered numbers. An unknown `group_id` is a domain error (a typo'd scope
  deserves a refusal, not an empty population).
  """
  def resolve_scopes(params) do
    with :ok <- validate_scope_uuids(params) do
      scopes = %{
        group_id: param(params, :group_id),
        user_ids: param(params, :user_ids),
        member_ids: param(params, :member_ids),
        model_id: param(params, :model_id),
        service_id: param(params, :service_id),
        provider_id: param(params, :provider_id)
      }

      with {:ok, member_ids} <- member_population(scopes.group_id, scopes.member_ids) do
        {:ok, scopes |> Map.put(:member_ids, member_ids) |> Map.take(@population_scopes)}
      end
    end
  end

  # Con `group_id` la población son los miembros VIVOS del grupo, el mismo
  # set que el filtro nativo `group_id` de `Logs` arma por subquery — leerla
  # una vez aquí es lo que hace que serie y cobertura no puedan divergir.
  defp member_population(nil, member_ids), do: {:ok, member_ids}

  defp member_population(group_id, explicit) when is_binary(group_id) do
    case Accounts.get_group(group_id) do
      nil ->
        {:error, "unknown group_id `#{group_id}`: no group exists with that id"}

      _group ->
        member_ids = Accounts.list_member_ids_for_group(group_id)

        {:ok,
         if(is_list(explicit),
           do: Enum.filter(explicit, &(&1 in member_ids)),
           else: member_ids
         )}
    end
  end

  @doc """
  The window carrying the RESOLVED scopes in its `params` (both atom and
  string shape, so `window_opts/2` and `Common.breakdown_rows/3` read the
  same population without a second resolution). `group_id` travels as-is:
  readers that honor it natively (`Rollup.hourly_series/2`,
  `Rollup.provider_ranking/2`, los desgloses posicionales) answer the same
  population as the translated member list.
  """
  def with_resolved_scopes(window, scopes) do
    params =
      Enum.reduce(scopes, window.params, fn {key, value}, acc ->
        acc
        |> Map.put(key, value)
        |> Map.put(Atom.to_string(key), value)
      end)

    %{window | params: params}
  end

  @doc """
  Refuses the scopes the caller CANNOT honor with an explicit error. Un
  filtro que el schema anuncia y el lector no aplica devuelve un número que
  parece filtrado y no lo está — peor que un error. `honored` es el set que
  TODAS las piezas de la respuesta (serie/filas, total, cobertura) describen;
  cualquier scope declarado fuera de él rompe la respuesta antes de leer.

  Lee los PARAMS crudos, no el mapa resuelto: la lista de membresías del
  mapa ya incluye la traducción de `group_id`, y una lista computada no es
  un scope que el caller haya declarado.
  """
  def assert_scopes_declared(params, honored, context) when is_list(honored) do
    # `[]` también es un scope declarado: población declarada y sin miembros
    # significa cero, nunca org-wide.
    ignored =
      @population_scopes
      |> Enum.filter(fn key -> param(params, key) != nil end)
      |> Enum.reject(&(&1 in honored))

    if ignored == [] do
      :ok
    else
      {:error,
       "the reader for #{context} cannot filter by #{key_names(ignored)}: it ignores " <>
         "those scopes entirely. Remove them or use a shape whose reader honors them — " <>
         "passing a filter the reader does not apply answers with numbers that look " <>
         "scoped and are not"}
    end
  end

  defp key_names(keys), do: keys |> Enum.map(&"`#{Atom.to_string(&1)}`") |> Enum.join(", ")

  @doc """
  Window bounds plus the chosen keys from the RESOLVED scope map — the opts
  vocabulary the series/breakdown readers share (`:member_ids`). Nunca lee
  params: por ahí entran los scopes crudos sin traducir.
  """
  def scope_opts(window, scopes, keys) when is_list(keys) do
    Keyword.merge(
      [from: window.from, to: window.to],
      Enum.flat_map(keys, &scope_entry(scopes, &1))
    )
  end

  # `[]` viaja igual: población vacía declarada no degrada a org-wide.
  defp scope_entry(scopes, key) do
    case Map.get(scopes, key) do
      nil -> []
      value -> [{key, value}]
    end
  end

  @doc """
  Summary opts over the RESOLVED scopes. La lista de membresías viaja como
  `:group_member_ids`: la mitad cruda del summary (`Logs.cost_summary/1`)
  sólo reconoce ese nombre y `:member_ids` lo ignora en silencio; la mitad
  rollup aplica el mismo id (`filters[:member_ids] || filters[:group_member_ids]`).
  """
  def summary_opts(window, scopes) do
    scope_opts(window, scopes, [:user_ids, :service_id, :model_id, :provider_id]) ++
      member_summary_entry(scopes.member_ids)
  end

  defp member_summary_entry(nil), do: []
  defp member_summary_entry(ids), do: [{:group_member_ids, ids}]

  @doc """
  Cost coverage over the SAME population as the series/total, from the
  resolved scope map. La cobertura no entiende `group_id` — llega ya
  traducido a member_ids, el único idioma en que ambas mitades de
  `Rollup.cost_coverage/1` lo aplican.
  """
  def population_coverage(window, scopes) do
    Rollup.cost_coverage(
      scope_opts(window, scopes, [:member_ids, :user_ids, :service_id, :model_id, :provider_id])
    )
  end

  @doc """
  Cost coverage for the window (`Rollup.cost_coverage/1`): EVERY response
  that reports money carries it — a cost figure without coverage is ambiguous.
  """
  def cost_coverage(window, extra \\ []) do
    Rollup.cost_coverage(window_opts(window, extra))
  end

  @doc """
  Cost-ranked rows per dimension — ONE reader each, the same one the
  equivalent dashboard page uses. Nada de agrupaciones nuevas: si un lector
  no soporta un scope, ese scope no se pasa.
  """
  def breakdown_rows("service", window, _params) do
    Rollup.breakdown_by_service(window_opts(window, [:provider_id]))
  end

  def breakdown_rows("user", window, _params) do
    StatsQueries.breakdown_by_user(window_opts(window, [:provider_id, :user_ids, :member_ids]))
  end

  def breakdown_rows("group", window, _params) do
    # El lector honra member_ids/user_ids (crudo y rollup); sin pasarlos,
    # filas y cobertura describirían poblaciones distintas cuando llega la
    # lista resuelta del scope.
    StatsQueries.breakdown_by_group(
      window_opts(window, [:provider_id, :model_id, :member_ids, :user_ids])
    )
  end

  def breakdown_rows("member", window, params) do
    StatsQueries.breakdown_by_member(
      param(window.params, :group_id) || param(params, :group_id),
      window_opts(window, [:provider_id, :model_id, :user_ids, :member_ids])
    )
  end

  def breakdown_rows("model", window, params) do
    StatsQueries.breakdown_by_model(
      param(window.params, :group_id) || param(params, :group_id),
      window_opts(window, [:service_id, :provider_id, :user_ids, :member_ids])
    )
  end

  def breakdown_rows("provider", window, params) do
    Rollup.provider_ranking(
      param(window.params, :group_id) || param(params, :group_id),
      window_opts(window, [])
    )
  end

  def breakdown_rows("agent", window, _params) do
    StatsQueries.agent_ranking(window_opts(window, [:member_ids]))
  end

  # Scopes que `StatsQueries.summary/1` (y el filtro de cobertura) reconocen.
  # La llave `group_id` del scope NO viaja al filtro: el summary escribe
  # `member_ids: desde el grupo`, como hace el lado híbrido del breakdown.
  @summary_scopes [:service_id, :user_ids, :member_ids, :model_id, :provider_id]

  @doc "Cost coverage de la ventana con los scopes listos para el lector."
  def dimension_coverage(window) do
    cost_coverage(window, @summary_scopes)
  end

  @doc """
  The window right before `window` — `Periods.previous_period_bounds/3` for
  period labels (previa de calendario; el borde es exclusivo), y el tramo de
  la misma duración inmediatamente anterior (via `Activity.previous_window/3`)
  para ventanas custom. Ningún tool arma fechas por su cuenta.
  """
  def previous_window(window) do
    to = window.to || Periods.now_utc()

    bounds =
      if window.period == "custom",
        do: Activity.previous_window([], window.from, to),
        else: Periods.previous_period_bounds(window.period, window.timezone)

    %{
      period: window.period,
      from: bounds.from,
      to: bounds.to,
      timezone: window.timezone,
      params: window.params
    }
  end

  # ---------------------------------------------------------------------
  # Replies
  # ---------------------------------------------------------------------

  def reply(payload, frame) do
    {:reply, Response.json(Response.tool(), payload), frame}
  end

  def error_reply(message, frame) do
    {:error, Error.protocol(:invalid_params, %{message: message}), frame}
  end

  # La ventana que realmente respondió, en claro: el llamado nunca adivina.
  def period_resolved(window) do
    %{
      period: window.period,
      from: window.from,
      to: window.to,
      timezone: window.timezone
    }
  end

  # ---------------------------------------------------------------------
  # Serialization
  # ---------------------------------------------------------------------

  @doc """
  Deep JSON-safe conversion: `Decimal` → string, `DateTime`/`Date`/`Time` →
  ISO-8601, structs → plain maps. Strips `email`/`user_email` keys on the way
  out: PII no sale por el MCP (docs/mcp.md §1), ningun tool de analytics la
  necesita.
  """
  def serialize(term)
  def serialize(%Decimal{} = d), do: Decimal.to_string(d)
  def serialize(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  def serialize(%Date{} = d), do: Date.to_iso8601(d)
  def serialize(%Time{} = t), do: Time.to_iso8601(t)
  # Los lectores sueltan la TUPLA ({0, 0} de microsegundos, pares de delta):
  # en JSON viajan como array, nunca derriban la respuesta.
  def serialize(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> serialize()

  def serialize(%_{} = struct), do: Map.from_struct(struct) |> serialize()

  def serialize(%{} = map) do
    map
    |> drop_email_keys()
    |> Map.new(fn {key, value} -> {key, serialize(value)} end)
  end

  def serialize(list) when is_list(list), do: Enum.map(list, &serialize/1)
  def serialize(other), do: other

  defp drop_email_keys(%{} = map),
    do: Map.drop(map, [:email, :user_email, "email", "user_email"])
end
