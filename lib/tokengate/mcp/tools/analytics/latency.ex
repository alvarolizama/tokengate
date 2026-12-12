defmodule Tokengate.MCP.Tools.Analytics.Latency do
  @moduledoc """
  Latency and throughput of the period: per-provider p95 latency, average TTFT
  and average latency (from `Rollup.provider_ranking/2`, whose p95 is the
  ordered-set percentile the stats screens use), per-model TPS and market
  prices (`StatsQueries.breakdown_by_model/2`), and the day's p95 so far
  (`Logs.today_p95_latency_ms/1` — a TODAY-scoped read by contract, which the
  response marks).

  Honest limits, stated here because the doc's "p50" does not exist as a
  reader: no p50 reader exists in the metrics modules, so this tool answers
  with the percentiles/averages the readers DO provide — none is invented in
  the tool.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries

  @period_labels Common.period_labels()

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:group_id, :string)
    field(:limit, :integer, default: 20)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      group_id = Common.param(params, :group_id)
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 20))
      opts = Common.window_opts(window) ++ [limit: limit]

      providers = Rollup.provider_ranking(group_id, opts)
      models = StatsQueries.breakdown_by_model(group_id, opts)

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          providers: Common.serialize(Enum.take(providers, limit)),
          models:
            models
            |> Enum.take(limit)
            |> Enum.map(&model_latency_row/1)
            |> Common.serialize(),
          # El p95 del día es una lectura de HOY por contrato del lector; se
          # etiqueta, para que nadie la lea como si fuera la del período.
          today: %{
            note: "scoped to the running UTC day, by reader contract",
            p95_latency_ms: Logs.today_p95_latency_ms(window.timezone)
          }
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp model_latency_row(row) do
    %{
      model_id: row.model_id,
      model_name: row.model_name,
      request_count: row.request_count,
      avg_tps: row.avg_tps,
      total_latency_ms: row.total_latency_ms,
      market_input_price_per_1m: row.market_input_price_per_1m,
      market_output_price_per_1m: row.market_output_price_per_1m
    }
  end
end
