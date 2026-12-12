defmodule Tokengate.MCP.Tools.Analytics.ErrorsTool do
  @moduledoc """
  Where the period's failures come from: top error codes with the wasted cost
  of each shell of traffic, recovered fallbacks, local cache hits, and the
  breaker opens per provider for the same window.

  Readers: `Rollup.top_errors/2` (top codes over the window),
  `StatsQueries.efficiency_summary/1` (the hybrid read of
  `Rollup.efficiency_summary/1`: `error_cost_usd` and
  `fallback_recovered_count` — the same waste figures the FinOps tab shows)
  and `Tokengate.Metrics.Activity.Providers.period/1` (breaker `outages` per
  provider). Every figure is the reader's own; the money travels with the
  window's cost coverage.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Activity.Providers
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
    field(:limit, :integer, default: 10)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      group_id = Common.param(params, :group_id)
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 10))

      top_errors =
        Rollup.top_errors(group_id, Common.window_opts(window, [:member_ids]) ++ [limit: limit])

      efficiency = StatsQueries.efficiency_summary(Common.window_opts(window, [:member_ids]))
      providers = Providers.period(from: window.from, to: window.to)

      interested =
        Enum.map(providers, fn p ->
          %{
            provider_id: p.id,
            provider_name: p.name,
            state: p.state,
            requests: p.requests,
            errors: p.errors,
            fallbacks: p.fallbacks,
            outages: p.outages
          }
        end)

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          # Los codes del lector; el costo desperdiciado de CADA code no llega
          # de la DB (el lector solo trae counts) — el total del error sí.
          top_errors: Common.serialize(top_errors),
          waste: %{
            error_requests: efficiency.error_requests,
            error_cost_usd: efficiency.error_cost_usd,
            fallback_recovered_count: efficiency.fallback_recovered_count,
            local_cache_hits: efficiency.local_cache_hits
          },
          providers: Common.serialize(interested),
          cost_coverage: Common.serialize(Common.cost_coverage(window, [:member_ids]))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
