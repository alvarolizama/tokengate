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
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods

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
  """
  def resolve_window(params, default_period \\ "week") do
    with {:ok, tz} <- timezone_param(params),
         {:ok, window} <- window_param(params, tz, default_period) do
      {:ok, window}
    end
  end

  @doc "Subscriber-friendly period label set."
  def period_labels, do: @period_labels

  def default_timezone, do: Periods.default_timezone()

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
        with :ok <- non_empty_window(from, to), do: {:ok, window("custom", from, to, tz, params)}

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
    StatsQueries.breakdown_by_group(window_opts(window, [:provider_id, :model_id]))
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
  def summary_scopes, do: @summary_scopes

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
