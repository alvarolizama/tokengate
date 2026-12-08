defmodule Tokengate.MCP.Tools.Analytics.PeriodSummary do
  @moduledoc """
  Period KPI summary: request count, cost, tokens, errors, average latency,
  TTFT and TPS — the dashboard Overview's card numbers — plus the same figures
  for the previous period (the deltas) and the cost coverage of the window.

  Thin adapter over `Tokengate.Metrics.StatsQueries.summary/1` (hybrid read:
  hourly rollup when trustworthy, raw logs for the fresh tail — no new
  aggregation here) and `Tokengate.Periods.previous_period_bounds/3`.

  Every cost-bearing response carries `cost_coverage` (`Rollup.cost_coverage/1`):
  a `$0` without a stated coverage is the easiest lie to read.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.StatsQueries

  @period_labels Common.period_labels()

  # Llaves de scope que `StatsQueries.summary/1` reconoce en sus filtros.
  @scope_keys [:service_id, :user_ids, :group_id, :model_id, :provider_id]

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:group_id, :string)
    field(:model_id, :string)
    field(:provider_id, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      filters = Common.window_opts(window, @scope_keys)

      summary = StatsQueries.summary(filters)
      prev_window = Common.previous_window(window)
      # Los MISMOS scopes en las dos ventanas: sin esto, filtrar por usuario o
      # servicio comparaba ese subconjunto contra el total global del período
      # anterior y el delta salía inflado.
      previous = StatsQueries.summary(Common.window_opts(prev_window, @scope_keys))

      payload = %{
        period_resolved: Common.period_resolved(window),
        previous_window: %{from: prev_window.from, to: prev_window.to},
        summary: Common.serialize(summary),
        deltas: deltas(summary, previous),
        # Two readers, one verdict: la cobertura se mide sobre la MISMA
        # ventana y scopes que respondió el summary.
        cost_coverage: Common.serialize(Common.cost_coverage(window, @scope_keys))
      }

      Common.reply(payload, frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # El delta es aritmética de presentación sobre DOS lecturas ya hechas
  # (`Activity.delta_pct/2` es el mismo porcentaje que dibuja el bundle de
  # actividad): ningun agregado nuevo, solo la comparación que el KPI ofrece.
  defp deltas(summary, previous) do
    %{
      cost_usd: Activity.delta_pct(summary.total_cost_usd, previous.total_cost_usd),
      requests: Activity.delta_pct(summary.request_count, previous.request_count),
      errors: Activity.delta_pct(summary.error_count, previous.error_count),
      prompt_tokens:
        Activity.delta_pct(summary.total_prompt_tokens, previous.total_prompt_tokens),
      completion_tokens:
        Activity.delta_pct(summary.total_completion_tokens, previous.total_completion_tokens)
    }
    |> Common.serialize()
  end
end
