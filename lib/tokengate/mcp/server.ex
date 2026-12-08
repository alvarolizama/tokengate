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
  # `tokengate_familia__accion` convention is what groups entries in the
  # client's list.
  component(Tokengate.MCP.Tools.HealthStatus, name: "tokengate_health__status")

  # Cost and consumption by period — the reason this server exists. Each one is
  # a thin adapter over `StatsQueries`, `Rollup` or `Activity`; none of them
  # aggregates on its own.
  #
  # The name declared here must equal the one in `Tokengate.MCP.Registry`:
  # the registry decides what a key is *allowed to see* (the plug answers
  # `tools/list` from it), and this module decides what *can run*. If the two
  # drift, a tool shows up in the list and blows up when called.
  component(PeriodSummary, name: "tokengate_analytics__period_summary")
  component(PeriodBundle, name: "tokengate_analytics__period_bundle")
  component(CostByDimension, name: "tokengate_analytics__cost_by_dimension")
  component(CostSeries, name: "tokengate_analytics__cost_series")
  component(ComparePeriods, name: "tokengate_analytics__compare_periods")
  component(Finops, name: "tokengate_analytics__finops")
  component(CostCoverageTool, name: "tokengate_analytics__cost_coverage")
  component(TopSpenders, name: "tokengate_analytics__top_spenders")
  component(BudgetRisk, name: "tokengate_analytics__budget_risk")
  component(LoadProfile, name: "tokengate_analytics__load_profile")
  component(ErrorsTool, name: "tokengate_analytics__errors")
  component(Latency, name: "tokengate_analytics__latency")
  component(Efficiency, name: "tokengate_analytics__efficiency")
  component(AgentUsageTool, name: "tokengate_analytics__agent_usage")

  # The evidence family: the rows behind every number above, filtered with the
  # same loader the `/logs` screen uses.
  component(ListTool, name: "tokengate_requests__list")
  component(GetTool, name: "tokengate_requests__get")
  component(TopTool, name: "tokengate_requests__top")
  component(LiveTool, name: "tokengate_requests__live")
  component(CompareYesterday, name: "tokengate_requests__compare_yesterday")

  # Subjects, caps and keys. The two write tools sit behind the `write` tag the
  # registry grants — the plug enforces it, these modules never check scope.
  component(SubjectListTool, name: "tokengate_subjects__list")
  component(SubjectGetTool, name: "tokengate_subjects__get")
  component(SetLimit, name: "tokengate_subjects__set_limit")
  component(TopupsList, name: "tokengate_topups__list")
  component(ApiKeysList, name: "tokengate_apikeys__list")
  component(ApiKeysRevoke, name: "tokengate_apikeys__revoke")

  # Configuration: the catalog, the models and the router.
  component(ProvidersList, name: "tokengate_providers__list")
  component(ProvidersGet, name: "tokengate_providers__get")
  component(ProvidersToggleKey, name: "tokengate_providers__toggle_key")
  component(ModelsList, name: "tokengate_models__list")
  component(ModelsGet, name: "tokengate_models__get")
  component(RouterStatus, name: "tokengate_router__status")
  component(RouterAnalytics, name: "tokengate_router__analytics")
  component(CatalogState, name: "tokengate_catalog__state")

  # Maintenance. The four destructive ones declare `confirm:` in the registry
  # and the plug refuses them without the phrase — the tool never sees the
  # unauthorized call.
  component(Status, name: "tokengate_maintenance__status")
  component(RefreshCatalog, name: "tokengate_maintenance__refresh_catalog")
  component(RebuildRollup, name: "tokengate_maintenance__rebuild_rollup")
  component(PurgeLogs, name: "tokengate_maintenance__purge_logs")
  component(ResetCounters, name: "tokengate_maintenance__reset_counters")
  component(ResetSticky, name: "tokengate_maintenance__reset_sticky")
  component(FlushCache, name: "tokengate_maintenance__flush_cache")

  # Health, alerts and audit.
  component(HealthProviders, name: "tokengate_health__providers")
  component(Queues, name: "tokengate_health__queues")
  component(Traffic, name: "tokengate_health__traffic")
  component(AlertsList, name: "tokengate_alerts__list")
  component(AuditList, name: "tokengate_audit__list")

  # Resources: orientation that costs no tool call. Each one declares its own
  # `uri:` (and mime type) in the module.
  component(Tokengate.MCP.Resources.MetricsGlossary)
  component(Tokengate.MCP.Resources.ModelsSnapshot)
  component(Tokengate.MCP.Resources.ConfigLimits)

  # Prompts: the correct tool SEQUENCE, so the model does not improvise
  # `tokengate_requests__list` when someone asks «cuánto gastamos».
  component(Tokengate.MCP.Prompts.WeeklyCostReport)
  component(Tokengate.MCP.Prompts.BudgetRiskReview)
  component(Tokengate.MCP.Prompts.IncidentTriage)
  component(Tokengate.MCP.Prompts.ProviderOptimization)
end
