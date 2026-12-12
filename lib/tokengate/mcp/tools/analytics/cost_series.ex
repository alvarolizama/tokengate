defmodule Tokengate.MCP.Tools.Analytics.CostSeries do
  @moduledoc """
  Time series of the period: cost and requests bucketed by hour (the Overview
  chart) or by day split by provider (the daily stacked chart), plus the
  model x provider composition when `stack_by` is `model`.

  Population rides the shared resolution (`Common.resolve_scopes/1`): the
  series and its `cost_coverage` describe the SAME set. With `group_id` the
  hourly reader filters by the group's live memberships and the coverage
  receives exactly the translated member ids — one resolved map, two readers.

  Readers, one per shape — nothing aggregated here:

    * `granularity: "hour"` -> `StatsQueries.hourly_series/1` (local hour
      buckets in the asked timezone; the closed hours come from the hourly
      rollup behind the coverage guard and only the raw edges are aggregated,
      same row shape as the raw reader). Honors `group_id` ONLY: `member_ids`,
      `model_id`, `service_id` and `provider_id` are rejected with an explicit
      error — `group_id` already travels translated into the same member
      population, and the readers have no filters for the rest; a filter they
      silently dropped would answer with numbers that look scoped and are not.
    * `granularity: "day"` -> `StatsQueries.daily_series_by_provider/1` (one
      row per day x provider; the provider is the only stacking the readers
      have at day level). Honors `member_ids`/`user_ids` (`group_id` via
      translation into member ids); `model_id`, `service_id` and
      `provider_id` are rejected — neither half of the reader filters them.
    * `stack_by: "model"` -> `StatsQueries.usage_by_model_provider_stacked/1` — a
      period composition (one row per model, provider segments), because the
      readers have no per-bucket model x provider series; `granularity` does
      not apply to this shape and the response says so (`granularity_applies`).
      Honors `member_ids` (plus `group_id` translated); the rest is rejected.

  `stack_by: "provider"` with `granularity: "hour"` is a domain error: the
  reader for an hourly provider timeline does not exist, and this family does
  not invent aggregations.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.StatsQueries

  @granularities ~w(hour day)

  schema do
    field(:period, {:enum, Common.period_labels()}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:granularity, {:enum, @granularities}, default: "hour")
    field(:stack_by, {:enum, ["provider", "model"]})
    field(:group_id, :string)
    field(:member_ids, {:list, :string})
    field(:model_id, :string)
    field(:service_id, :string)
    field(:provider_id, :string)
  end

  # Scopes que cada lector honra — todo lo demás es error explícito antes de
  # leer. El lector horario no filtra más que por grupo (miembros vivos); la
  # serie diaria y la composición honran la lista de membresías ya resuelta
  # (`group_id` entra traducido a member ids), y la "day" también `user_ids`.
  @hour_honored [:group_id]
  @day_honored [:group_id, :member_ids, :user_ids]
  @composition_honored [:group_id, :member_ids]

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params),
         {:ok, stack_by} <- Common.dimension_param(params, :stack_by, ~w(provider model)),
         {:ok, scopes} <- Common.resolve_scopes(params) do
      case stack_by do
        "model" -> composition(params, window, scopes, frame)
        "provider" -> provider_series(params, window, scopes, frame)
        nil -> plain_series(params, window, scopes, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp plain_series(params, window, scopes, frame) do
    granularity = Common.param(params, :granularity) || "hour"

    {honored, shape} =
      if granularity == "day" do
        {@day_honored, "daily_by_provider"}
      else
        {@hour_honored, "hourly"}
      end

    with :ok <-
           Common.assert_scopes_declared(
             params,
             honored,
             "granularity \"#{granularity}\""
           ) do
      series =
        if granularity == "day" do
          daily_by_provider(window, scopes)
        else
          # Población traducida: la serie horaria híbrida sólo filtra por
          # `member_ids`/`user_ids`, así que `group_id` viaja como la MISMA
          # lista de membresías vivas que ya recibe la cobertura. La lista de
          # memberships explícita ya fue rechazada: no hay segunda población.
          StatsQueries.hourly_series(
            Common.scope_opts(window, scopes, [:member_ids]) ++ [timezone: window.timezone]
          )
        end

      %{
        period_resolved: Common.period_resolved(window),
        shape: shape,
        series: Common.serialize(series)
      }
      |> with_coverage(window, scopes)
      |> Common.reply(frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp provider_series(params, window, scopes, frame) do
    granularity = Common.param(window.params, :granularity) || "hour"

    if granularity == "hour" do
      Common.error_reply(
        "granularity \"hour\" cannot stack by provider: there is no reader for an hourly " <>
          "provider timeline. Use granularity \"day\", or the specific tools for the " <>
          "hour-shaped reads that already exist.",
        frame
      )
    else
      case Common.assert_scopes_declared(params, @day_honored, "granularity \"day\"") do
        :ok ->
          %{
            period_resolved: Common.period_resolved(window),
            shape: "daily_by_provider",
            stack_by: "provider",
            series: Common.serialize(daily_by_provider(window, scopes))
          }
          |> with_coverage(window, scopes)
          |> Common.reply(frame)

        {:error, message} ->
          Common.error_reply(message, frame)
      end
    end
  end

  # La serie diaria por proveedor (`StatsQueries.daily_series_by_provider/1`).
  # La población viaja con la lista de membresías RESUELTA; `service_id`,
  # `model_id` y `provider_id` no son honrables por ninguna de las dos mitades
  # del lector y la granularidad los rechaza, no los pasa.
  defp daily_by_provider(window, scopes) do
    StatsQueries.daily_series_by_provider(
      Common.scope_opts(window, scopes, [:member_ids, :user_ids])
    )
  end

  # Composición del período modelo × proveedor. La `granularity` no aplica y
  # la respuesta lo declara, para que el agente no lea filas por-bucket ajenas.
  defp composition(params, window, scopes, frame) do
    case Common.assert_scopes_declared(params, @composition_honored, "stack_by \"model\"") do
      :ok ->
        rows =
          StatsQueries.usage_by_model_provider_stacked(
            Common.scope_opts(window, scopes, [:member_ids])
            |> Keyword.put(:sort_by, :cost)
          )

        %{
          period_resolved: Common.period_resolved(window),
          shape: "model_provider_composition",
          granularity_applies: false,
          series: Common.serialize(rows)
        }
        |> with_coverage(window, scopes)
        |> Common.reply(frame)

      {:error, message} ->
        Common.error_reply(message, frame)
    end
  end

  # Dinero por bucket = dinero del período, sobre la MISMA población: el
  # único mapa de scopes resuelto alimenta a la serie y a la cobertura —
  # nunca dos listas construidas por caminos distintos.
  defp with_coverage(payload, window, scopes) do
    Map.put(
      payload,
      :cost_coverage,
      Common.population_coverage(window, scopes)
      |> Common.serialize()
    )
  end
end
