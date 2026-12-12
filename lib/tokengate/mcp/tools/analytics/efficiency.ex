defmodule Tokengate.MCP.Tools.Analytics.Efficiency do
  @moduledoc """
  Efficiency of the spend: the single-pass waste split (errors, recovered
  fallbacks, cache hits, thinking tax, human vs service share) from
  `StatsQueries.efficiency_summary/1` — the hybrid read of
  `Rollup.efficiency_summary/1` (closed hours from the rollup, raw edges) — and
  the per-member usage tiers (`Rollup.member_usage_tiers/2`) the consumption
  ranking gives.

  Brokered by `Tokengate.Periods` for the window; the money travels with the
  window's `cost_coverage`, like every other cost figure in this family.
  """

  use Anubis.Server.Component, type: :tool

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
    field(:member_ids, {:list, :string})
    field(:limit, :integer, default: 50)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 50))

      efficiency = StatsQueries.efficiency_summary(Common.window_opts(window, [:member_ids]))

      tiers =
        Rollup.member_usage_tiers(
          Common.param(params, :group_id),
          Common.window_opts(window, [:member_ids])
        )

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          # El resumen del lector, tal cual sale (Decimals a string en el
          # serializer): reps, errores, fallbacks, caché, thinking tax y el
          # split humanos/servicios.
          spend: Common.serialize(efficiency),
          member_tiers: Common.serialize(Enum.take(tiers, limit)),
          cost_coverage: Common.serialize(Common.cost_coverage(window, [:member_ids]))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
