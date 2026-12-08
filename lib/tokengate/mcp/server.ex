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
    capabilities: [:tools, :resources, :prompts]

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

  alias Tokengate.MCP.Tools.Requests.{
    CompareYesterday,
    GetTool,
    ListTool,
    LiveTool,
    TopTool
  }

  alias Tokengate.MCP.Tools.Subjects.{
    ApiKeysList,
    ApiKeysRevoke,
    SetLimit,
    TopupsList
  }

  alias Tokengate.MCP.Tools.Subjects.GetTool, as: SubjectGetTool
  alias Tokengate.MCP.Tools.Subjects.ListTool, as: SubjectListTool

  alias Tokengate.MCP.Tools.Config.{
    CatalogState,
    ModelsGet,
    ModelsList,
    ProvidersGet,
    ProvidersList,
    ProvidersToggleKey,
    RouterAnalytics,
    RouterStatus
  }

  alias Tokengate.MCP.Tools.Maintenance.{
    FlushCache,
    PurgeLogs,
    RebuildRollup,
    RefreshCatalog,
    ResetCounters,
    ResetSticky,
    Status
  }

  alias Tokengate.MCP.Tools.Health.{AlertsList, AuditList, Queues, Traffic}
  alias Tokengate.MCP.Tools.Health.ProvidersTool, as: HealthProviders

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

  # The evidence family: the rows behind every number above, filtered with the
  # same loader the `/logs` screen uses.
  component(ListTool, name: "requests__list")
  component(GetTool, name: "requests__get")
  component(TopTool, name: "requests__top")
  component(LiveTool, name: "requests__live")
  component(CompareYesterday, name: "requests__compare_yesterday")

  # Subjects, caps and keys. The two write tools sit behind the `write` tag the
  # registry grants — the plug enforces it, these modules never check scope.
  component(SubjectListTool, name: "subjects__list")
  component(SubjectGetTool, name: "subjects__get")
  component(SetLimit, name: "subjects__set_limit")
  component(TopupsList, name: "topups__list")
  component(ApiKeysList, name: "apikeys__list")
  component(ApiKeysRevoke, name: "apikeys__revoke")

  # Configuration: the catalog, the models and the router.
  component(ProvidersList, name: "providers__list")
  component(ProvidersGet, name: "providers__get")
  component(ProvidersToggleKey, name: "providers__toggle_key")
  component(ModelsList, name: "models__list")
  component(ModelsGet, name: "models__get")
  component(RouterStatus, name: "router__status")
  component(RouterAnalytics, name: "router__analytics")
  component(CatalogState, name: "catalog__state")

  # Maintenance. The four destructive ones declare `confirm:` in the registry
  # and the plug refuses them without the phrase — the tool never sees the
  # unauthorized call.
  component(Status, name: "maintenance__status")
  component(RefreshCatalog, name: "maintenance__refresh_catalog")
  component(RebuildRollup, name: "maintenance__rebuild_rollup")
  component(PurgeLogs, name: "maintenance__purge_logs")
  component(ResetCounters, name: "maintenance__reset_counters")
  component(ResetSticky, name: "maintenance__reset_sticky")
  component(FlushCache, name: "maintenance__flush_cache")

  # Health, alerts and audit.
  component(HealthProviders, name: "health__providers")
  component(Queues, name: "health__queues")
  component(Traffic, name: "health__traffic")
  component(AlertsList, name: "alerts__list")
  component(AuditList, name: "audit__list")

  # Resources: orientation that costs no tool call. Each one declares its own
  # `uri:` (and mime type) in the module.
  component(Tokengate.MCP.Resources.MetricsGlossary)
  component(Tokengate.MCP.Resources.ModelsSnapshot)
  component(Tokengate.MCP.Resources.ConfigLimits)

  # Prompts: the correct tool SEQUENCE, so the model does not improvise
  # `requests__list` when someone asks «cuánto gastamos».
  component(Tokengate.MCP.Prompts.WeeklyCostReport)
  component(Tokengate.MCP.Prompts.BudgetRiskReview)
  component(Tokengate.MCP.Prompts.IncidentTriage)
  component(Tokengate.MCP.Prompts.ProviderOptimization)
end
