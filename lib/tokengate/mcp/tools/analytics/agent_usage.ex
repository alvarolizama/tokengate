defmodule Tokengate.MCP.Tools.Analytics.AgentUsageTool do
  @moduledoc """
  Who is consuming through WHICH agent/client: per `agent_type` x
  `client_agent` rows over the window, with requests, errors, cost, tokens and
  average latency.

  Reader: `StatsQueries.agent_ranking/1` — the raw windowed read the Stats
  Agents card normalizes and merges by key (the same one, no re-grouping
  here). `Rollup.agent_breakdown/1` is NOT used for the breakdown: it reads
  over ALL history with no window bounds, and a period tool must not answer a
  period with an unbounded figure.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.StatsQueries

  @period_labels Common.period_labels()

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:member_ids, {:list, :string})
    field(:limit, :integer, default: 20)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 20))

      rows = StatsQueries.agent_ranking(Common.window_opts(window, [:member_ids]))

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          # La llave de merge (lector: `agent_type` + `client_agent`) viaja
          # con cada fila; el llamado puede unir por ella sin re-agregar.
          rows: rows |> Enum.take(limit) |> Common.serialize(),
          total_rows: length(rows),
          cost_coverage: Common.serialize(Common.cost_coverage(window, [:member_ids]))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
