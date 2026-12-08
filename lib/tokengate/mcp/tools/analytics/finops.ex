defmodule Tokengate.MCP.Tools.Analytics.Finops do
  @moduledoc """
  Anatomy of the dollar for the period: useful spend vs thinking tax vs
  waste-on-errors (from `Rollup.efficiency_summary/1` — the waste split the
  dashboard FinOps tab renders), the per-day subject series and the request
  type breakdown (`finops_overview/1`, `finops_subject_series/1`,
  `finops_request_type_breakdown/1` — the exact three the page uses).

  The window and cost coverage ride the shared plumbing; nothing here adds a
  SUM the lay of the land does not already have.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup

  @period_labels Common.period_labels()
  @granularities ~w(day hour)

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:granularity, {:enum, @granularities}, default: "day")
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
    field(:model_id, :string)
  end

  # Lo que los tres lectores finops saben acotar (`finops_*_scope/1`).
  @scope_keys [:service_id, :user_ids, :member_ids, :model_id]

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      granularity = Common.param(params, :granularity) || "day"
      opts = Common.window_opts(window, @scope_keys)

      overview = Rollup.finops_overview(opts)

      subject_opts =
        if granularity == "hour" do
          opts ++ [granularity: :hour, timezone: window.timezone]
        else
          opts ++ [granularity: :day]
        end

      subject_series = Rollup.finops_subject_series(subject_opts)
      request_types = Rollup.finops_request_type_breakdown(opts)

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          granularity: granularity,
          overview: Common.serialize(overview),
          subject_series: Common.serialize(subject_series),
          request_types: Common.serialize(request_types),
          cost_coverage: Common.serialize(Common.cost_coverage(window, @scope_keys))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
