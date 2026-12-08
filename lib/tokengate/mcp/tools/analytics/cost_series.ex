defmodule Tokengate.MCP.Tools.Analytics.CostSeries do
  @moduledoc """
  Time series of the period: cost and requests bucketed by hour (the Overview
  chart) or by day split by provider (the daily stacked chart), plus the
  model x provider composition when `stack_by` is `model`.

  Readers, one per shape — nothing aggregated here:

    * `granularity: "hour"` -> `Rollup.hourly_series/2` (local hour buckets in
      the asked timezone)
    * `granularity: "day"` -> `StatsQueries.daily_series_by_provider/1` (one
      row per day x provider; the provider is the only stacking the readers
      have at day level)
    * `stack_by: "model"` -> `Rollup.usage_by_model_provider_stacked/1` — a
      period composition (one row per model, provider segments), because the
      readers have no per-bucket model x provider series; `granularity` does
      not apply to this shape and the response says so (`granularity_applies`).

  `stack_by: "provider"` with `granularity: "hour"` is a domain error: the
  reader for an hourly provider timeline does not exist, and this family does
  not invent aggregations.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup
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

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params),
         {:ok, stack_by} <- Common.dimension_param(params, :stack_by, ~w(provider model)) do
      case stack_by do
        "model" -> composition(params, window, frame)
        "provider" -> provider_series(params, window, frame)
        nil -> plain_series(params, window, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp plain_series(params, window, frame) do
    granularity = Common.param(params, :granularity) || "hour"

    series =
      if granularity == "day" do
        daily_by_provider(window)
      else
        Rollup.hourly_series(
          Common.param(params, :group_id),
          Common.window_opts(window) ++ [timezone: window.timezone]
        )
      end

    %{
      period_resolved: Common.period_resolved(window),
      shape: if(granularity == "day", do: "daily_by_provider", else: "hourly"),
      series: Common.serialize(series)
    }
    |> with_coverage(window)
    |> Common.reply(frame)
  end

  defp provider_series(_params, window, frame) do
    granularity = Common.param(window.params, :granularity) || "hour"

    if granularity == "hour" do
      Common.error_reply(
        "granularity \"hour\" cannot stack by provider: there is no reader for an hourly " <>
          "provider timeline. Use granularity \"day\", or the specific tools for the " <>
          "hour-shaped reads that already exist.",
        frame
      )
    else
      %{
        period_resolved: Common.period_resolved(window),
        shape: "daily_by_provider",
        stack_by: "provider",
        series: Common.serialize(daily_by_provider(window))
      }
      |> with_coverage(window)
      |> Common.reply(frame)
    end
  end

  # La serie diaria por proveedor (`StatsQueries.daily_series_by_provider/1`).
  defp daily_by_provider(window) do
    StatsQueries.daily_series_by_provider(
      Common.window_opts(window, [:service_id, :provider_id, :model_id, :member_ids])
    )
  end

  # Composición del período modelo × proveedor. La `granularity` no aplica y
  # la respuesta lo declara, para que el agente no lea filas por-bucket ajenas.
  defp composition(_params, window, frame) do
    rows =
      Rollup.usage_by_model_provider_stacked(
        Common.window_opts(window, [:member_ids, :service_id, :provider_id, :model_id])
        |> Keyword.put(:sort_by, :cost)
      )

    %{
      period_resolved: Common.period_resolved(window),
      shape: "model_provider_composition",
      granularity_applies: false,
      series: Common.serialize(rows)
    }
    |> with_coverage(window)
    |> Common.reply(frame)
  end

  # Dinero por bucket = dinero del período: la cobertura viaja siempre.
  defp with_coverage(payload, window) do
    Map.put(
      payload,
      :cost_coverage,
      Common.cost_coverage(window, [
        :service_id,
        :user_ids,
        :member_ids,
        :model_id,
        :provider_id
      ])
      |> Common.serialize()
    )
  end
end
