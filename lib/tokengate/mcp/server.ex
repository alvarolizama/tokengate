defmodule Tokengate.MCP.Server do
  @moduledoc """
  The MCP server TokenGate exposes to agents.

  It is mounted at `/mcp` over Streamable HTTP and speaks the Model Context
  Protocol: an agent lists the tools it is allowed to see and calls them. The
  server process itself owns no authorization — the bearer gate in front of it
  decides who is asking, and this module decides what exists.

  Every tool registered here is a thin adapter over a reader the dashboard
  already uses; none of them re-implements an aggregation. See `docs/mcp.md`
  for the catalog and its rationale.
  """

  # Una sola versión: la del proyecto. Si el handshake `initialize` anunciara
  # otra distinta a la de `mix.exs`, un cliente no tendría forma de saber cuál
  # de las dos es la real.
  @version Mix.Project.config()[:version]

  use Anubis.Server,
    name: "tokengate",
    version: @version,
    capabilities: [:tools]

  alias Tokengate.MCP.Tools.Analytics.{
    AgentUsageTool,
    BudgetRisk,
    ComparePeriods,
    CostByDimension,
    CostCoverageTool,
    CostSeries,
    Efficiency,
    ErrorsTool,
    Finops,
    Latency,
    LoadProfile,
    PeriodBundle,
    PeriodSummary,
    TopSpenders
  }

  # The tool name is the catalog name, not the module's derived name: the
  # `familia__accion` convention is what groups entries in the client's list.
  component(Tokengate.MCP.Tools.HealthStatus, name: "health__status")

  # Cost and consumption by period — the reason this server exists. Each one is
  # a thin adapter over `StatsQueries`, `Rollup` or `Activity`; none of them
  # aggregates on its own.
  #
  # The name declared here must equal the one in `Tokengate.MCP.Registry`:
  # the registry decides what a key is *allowed to see* (the plug answers
  # `tools/list` from it), and this module decides what *can run*. If the two
  # drift, a tool shows up in the list and blows up when called.
  component(PeriodSummary, name: "analytics__period_summary")
  component(PeriodBundle, name: "analytics__period_bundle")
  component(CostByDimension, name: "analytics__cost_by_dimension")
  component(CostSeries, name: "analytics__cost_series")
  component(ComparePeriods, name: "analytics__compare_periods")
  component(Finops, name: "analytics__finops")
  component(CostCoverageTool, name: "analytics__cost_coverage")
  component(TopSpenders, name: "analytics__top_spenders")
  component(BudgetRisk, name: "analytics__budget_risk")
  component(LoadProfile, name: "analytics__load_profile")
  component(ErrorsTool, name: "analytics__errors")
  component(Latency, name: "analytics__latency")
  component(Efficiency, name: "analytics__efficiency")
  component(AgentUsageTool, name: "analytics__agent_usage")
end
