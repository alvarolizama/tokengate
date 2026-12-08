defmodule Tokengate.MCP.Tools.Analytics.CostCoverageTool do
  @moduledoc """
  What percentage of the period's spend has a known price (`upstream`/`manual`
  billable) versus `unpriced` versus honestly-free ($0 cache hits, errors,
  refusals) — split by token buckets too.

  Direct adapter over `Tokengate.Metrics.Rollup.cost_coverage/1`. This is the
  reader every other cost response in the family also carries: surfaced as its
  own tool so an agent can audit a suspicious `$0` answer without guessing.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup

  @period_labels Common.period_labels()

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
    field(:model_id, :string)
    field(:provider_id, :string)
  end

  # Llaves de scope que el lector de cobertura reconoce por rama cruda/rollup
  # (`coverage_raw_scope/2`); lo no reconocido el lector lo ignora.
  @scope_keys [:service_id, :user_ids, :member_ids, :model_id, :provider_id]

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      coverage = Rollup.cost_coverage(Common.window_opts(window, @scope_keys))

      payload = %{
        period_resolved: Common.period_resolved(window),
        cost_coverage: Common.serialize(coverage)
      }

      Common.reply(payload, frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
