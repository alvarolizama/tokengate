defmodule Tokengate.MCP.Tools.Analytics.PeriodBundle do
  @moduledoc """
  The full Overview bundle in one call: totals split by subject with the
  change against the previous window, top consumers per dimension, provider
  rows with their breaker state and outages, what deserves attention, and the
  period's chart series.

  Thin adapter over `Tokengate.Metrics.Activity.period/1` (the same cached
  bundle the dashboard Overview renders — no new aggregation). It is the most
  expensive call of the family (~800 ms of DB): PREFER this ONE call to answer
  "what changed this period"; for a single specific number use the specific
  tools (`period_summary`, `cost_by_dimension`, ...) instead.

  The window comes from `Tokengate.Periods`; the cost coverage rides along
  because the totals carry money.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup

  @period_labels Common.period_labels()

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    # `Activity.period/1` scope: the durable user/member identity.
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
  end

  @scope_keys [:user_ids, :member_ids]

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      opts = Common.window_opts(window, @scope_keys)

      bundle = Activity.period(opts)
      coverage = Rollup.cost_coverage(Common.window_opts(window, @scope_keys))

      payload = %{
        period_resolved: Common.period_resolved(window),
        activity: Common.serialize(bundle),
        cost_coverage: Common.serialize(coverage)
      }

      Common.reply(payload, frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
