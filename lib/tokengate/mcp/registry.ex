defmodule Tokengate.MCP.Registry do
  @moduledoc """
  The ONLY source of truth for which MCP tools exist, with what family and
  tags. `Anubis`'s server handles the protocol; this module decides what the
  catalog contains and what a scope grants, so tool permissions never need to
  be re-implemented inside each new tool module.

  ## Catalog

  `docs/mcp.md` §4 declares the full catalog and says "Total: 44 tools", but
  the tables it sums to actually list **46** rows (14 analytics + 5 requests
  + 6 subjects + 8 providers/models/router/catalog + 7 maintenance + 6
  health/alerts/audit) — the delta is the doc's arithmetic, not a decision
  made here: this registry carries all 46.

  ## Announcement rule

  A tool is only announced (`tools/list`) or callable (`tools/call`) when its
  module exists and compiles (`Code.ensure_loaded?/1`). Today that is exactly
  `tokengate_health__status`; every other entry has `module: nil` and stays invisible.
  Adding a tool = add its module, fill this registry entry, and the gate in
  `TokengateWeb.Plugs.MCPAuth` starts enforcing scope/allowlist for it
  automatically — a new tool cannot forget to check permissions because the
  check lives in the plug, keyed off this registry.
  """

  defstruct [
    :name,
    :module,
    :family,
    :tags,
    :title,
    :description,
    # Frase de confirmación exigida en `arguments.confirm` para los tools
    # :destructive (la misma réplica de frase del panel de mantenimiento).
    :confirm
  ]

  @type t :: %__MODULE__{
          name: binary(),
          module: module() | nil,
          family: atom(),
          tags: [atom()],
          title: binary(),
          description: binary(),
          confirm: binary() | nil
        }

  @families ~w(analytics requests subjects providers models router catalog
    maintenance health alerts audit)a

  # Catálogo completo de docs/mcp.md §4 en tuplas crudas: los attributes del
  # módulo no pueden llamar funciones propias del módulo (scope del
  # compilador), así que el armado de %Tool{} vive en un Enum.map sobre
  # estas tuplas, abajo.
  #
  # El contrato dice "44 tools"; las tablas del doc suman 46 filas — el
  # registro carga las 46 y reporta el delta.
  @raw [
    # -- 4.1 Análisis --------------------------------------------------------
    {"tokengate_analytics__period_summary", :analytics, [:read], "Resumen de costos del período",
     module: Tokengate.MCP.Tools.Analytics.PeriodSummary},
    {"tokengate_analytics__period_bundle", :analytics, [:read],
     "Paquete completo del overview del período",
     module: Tokengate.MCP.Tools.Analytics.PeriodBundle},
    {"tokengate_analytics__cost_by_dimension", :analytics, [:read],
     "Breakdown del costo por dimensión", module: Tokengate.MCP.Tools.Analytics.CostByDimension},
    {"tokengate_analytics__cost_series", :analytics, [:read],
     "Serie temporal de costo/requests/tokens", module: Tokengate.MCP.Tools.Analytics.CostSeries},
    {"tokengate_analytics__compare_periods", :analytics, [:read],
     "Comparación A/B entre dos ventanas", module: Tokengate.MCP.Tools.Analytics.ComparePeriods},
    {"tokengate_analytics__finops", :analytics, [:read],
     "Anatomía del dólar: útil, desperdicio, overhead",
     module: Tokengate.MCP.Tools.Analytics.Finops},
    {"tokengate_analytics__cost_coverage", :analytics, [:read], "Cobertura de precio del gasto",
     module: Tokengate.MCP.Tools.Analytics.CostCoverageTool},
    {"tokengate_analytics__top_spenders", :analytics, [:read], "Top N consumidores con variación",
     module: Tokengate.MCP.Tools.Analytics.TopSpenders},
    {"tokengate_analytics__budget_risk", :analytics, [:read], "Sujetos por toparse con su límite",
     module: Tokengate.MCP.Tools.Analytics.BudgetRisk},
    {"tokengate_analytics__load_profile", :analytics, [:read],
     "Concurrencia pico y horas cargadas", module: Tokengate.MCP.Tools.Analytics.LoadProfile},
    {"tokengate_analytics__errors", :analytics, [:read], "Top errores y costo desperdiciado",
     module: Tokengate.MCP.Tools.Analytics.ErrorsTool},
    {"tokengate_analytics__latency", :analytics, [:read], "p50/p95 de latencia, TTFT y tokens/s",
     module: Tokengate.MCP.Tools.Analytics.Latency},
    {"tokengate_analytics__efficiency", :analytics, [:read],
     "Costo por 1k tokens y tiers de consumo", module: Tokengate.MCP.Tools.Analytics.Efficiency},
    {"tokengate_analytics__agent_usage", :analytics, [:read], "Uso por agente/cliente",
     module: Tokengate.MCP.Tools.Analytics.AgentUsageTool},
    # -- 4.2 Requests --------------------------------------------------------
    {"tokengate_requests__list", :requests, [:read], "Lista filtrada de requests",
     module: Tokengate.MCP.Tools.Requests.ListTool},
    {"tokengate_requests__get", :requests, [:read], "Detalle de una request",
     module: Tokengate.MCP.Tools.Requests.GetTool},
    {"tokengate_requests__top", :requests, [:read], "Las más caras o fallidas de la ventana",
     module: Tokengate.MCP.Tools.Requests.TopTool},
    {"tokengate_requests__live", :requests, [:read], "Resumen en vivo de los últimos minutos",
     module: Tokengate.MCP.Tools.Requests.LiveTool},
    {"tokengate_requests__compare_yesterday", :requests, [:read], "Hoy vs mismo tramo de ayer",
     module: Tokengate.MCP.Tools.Requests.CompareYesterday},
    # -- 4.3 Sujetos, límites y créditos --------------------------------------
    {"tokengate_subjects__list", :subjects, [:read], "Servicios/usuarios con gasto y límite",
     module: Tokengate.MCP.Tools.Subjects.ListTool},
    {"tokengate_subjects__get", :subjects, [:read], "Un sujeto con sus límites efectivos y keys",
     module: Tokengate.MCP.Tools.Subjects.GetTool},
    {"tokengate_subjects__set_limit", :subjects, [:write], "Fija límite mensual de gasto",
     module: Tokengate.MCP.Tools.Subjects.SetLimit},
    {"tokengate_topups__list", :subjects, [:read], "Top-ups del período con saldo",
     module: Tokengate.MCP.Tools.Subjects.TopupsList},
    {"tokengate_apikeys__list", :subjects, [:read], "Keys del proxy de un sujeto",
     module: Tokengate.MCP.Tools.Subjects.ApiKeysList},
    {"tokengate_apikeys__revoke", :subjects, [:write],
     "Revoca la key del proxy (sin emitir reemplazo; llaves nuevas se emiten en la web)",
     module: Tokengate.MCP.Tools.Subjects.ApiKeysRevoke},
    # -- 4.4 Configuración ----------------------------------------------------
    {"tokengate_providers__list", :providers, [:read], "Proveedores con salud y límites",
     module: Tokengate.MCP.Tools.Config.ProvidersList},
    {"tokengate_providers__get", :providers, [:read],
     "Un proveedor: modelos, rutas, credenciales",
     module: Tokengate.MCP.Tools.Config.ProvidersGet},
    {"tokengate_providers__toggle_key", :providers, [:write],
     "Habilita/deshabilita una credencial",
     module: Tokengate.MCP.Tools.Config.ProvidersToggleKey},
    {"tokengate_models__list", :models, [:read], "Modelos con precio de mercado",
     module: Tokengate.MCP.Tools.Config.ModelsList},
    {"tokengate_models__get", :models, [:read], "Un modelo: rutas, targets, breakdown",
     module: Tokengate.MCP.Tools.Config.ModelsGet},
    {"tokengate_router__status", :router, [:read], "Config activa del SmartRouter",
     module: Tokengate.MCP.Tools.Config.RouterStatus},
    {"tokengate_router__analytics", :router, [:read], "Ahorro del router vs directo",
     module: Tokengate.MCP.Tools.Config.RouterAnalytics},
    {"tokengate_catalog__state", :catalog, [:read],
     "Estado de la última sincronización del catálogo",
     module: Tokengate.MCP.Tools.Config.CatalogState},
    # -- 4.5 Mantenimiento ----------------------------------------------------
    {"tokengate_maintenance__status", :maintenance, [:read],
     "Cobertura del rollup y retención vigente", module: Tokengate.MCP.Tools.Maintenance.Status},
    {"tokengate_maintenance__refresh_catalog", :maintenance, [:write],
     "Dispara el refresco del catálogo", module: Tokengate.MCP.Tools.Maintenance.RefreshCatalog},
    {"tokengate_maintenance__rebuild_rollup", :maintenance, [:destructive],
     "Re-agrega una ventana del rollup",
     confirm: "REBUILD", module: Tokengate.MCP.Tools.Maintenance.RebuildRollup},
    {"tokengate_maintenance__purge_logs", :maintenance, [:destructive],
     "Purga la retención vencida",
     confirm: "PURGE", module: Tokengate.MCP.Tools.Maintenance.PurgeLogs},
    {"tokengate_maintenance__reset_counters", :maintenance, [:destructive],
     "Reinicia contadores mensuales",
     confirm: "RESET", module: Tokengate.MCP.Tools.Maintenance.ResetCounters},
    {"tokengate_maintenance__reset_sticky", :maintenance, [:destructive],
     "Limpia sesiones sticky del router",
     confirm: "RESET", module: Tokengate.MCP.Tools.Maintenance.ResetSticky},
    {"tokengate_maintenance__flush_cache", :maintenance, [:write], "Invalida cachés internas",
     module: Tokengate.MCP.Tools.Maintenance.FlushCache},
    # -- 4.6 Monitoreo y salud -------------------------------------------------
    {"tokengate_health__status", :health, [:read],
     "Salud del deployment: DB, Oban, versión, uptime", module: Tokengate.MCP.Tools.HealthStatus},
    {"tokengate_health__providers", :health, [:read],
     "Credenciales degradadas y breakers abiertos",
     module: Tokengate.MCP.Tools.Health.ProvidersTool},
    {"tokengate_health__queues", :health, [:read],
     "Colas de Oban: en ejecución, pendientes, fallidas",
     module: Tokengate.MCP.Tools.Health.Queues},
    {"tokengate_health__traffic", :health, [:read], "Requests/min, tasa de error e inflight",
     module: Tokengate.MCP.Tools.Health.Traffic},
    {"tokengate_alerts__list", :alerts, [:read], "Notificaciones recientes y su entrega",
     module: Tokengate.MCP.Tools.Health.AlertsList},
    {"tokengate_audit__list", :audit, [:read], "Quién cambió qué (incluye origin: mcp)",
     module: Tokengate.MCP.Tools.Health.AuditList}
  ]

  # Qué tags concede cada scope, en la jerarquía read ⊂ write ⊂ admin.
  # `pii` es ortogonal: "se suma a read" (docs/mcp.md §2.3) — por sí misma ya
  # concede lectura, no un cuarto tag aislado.
  @scope_tags %{
    "read" => [:read],
    "write" => [:read, :write],
    "admin" => [:read, :write, :destructive, :pii],
    "pii" => [:read, :pii]
  }

  # El armado de %Tool{} vive en la FUNCIÓN all/0 (no en un attribute):
  # `%__MODULE__{}` no puede evaluarse mientras el struct del propio módulo
  # se define. Con 46 entradas de granularidad pequeña, remapear por llamada
  # es barato; si algún día doliera, el propio `Enum.map` cachea al primer
  # uso vía un attribute construido con literals.
  @doc "Every catalog entry, regardless of implementation."
  @spec all() :: [t()]
  def all do
    Enum.map(@raw, fn
      {name, family, tags, title} ->
        %__MODULE__{name: name, family: family, tags: tags, title: title, description: title}

      {name, family, tags, title, opts} ->
        %__MODULE__{
          name: name,
          family: family,
          tags: tags,
          title: title,
          description: Keyword.get(opts, :description, title),
          module: Keyword.get(opts, :module),
          confirm: Keyword.get(opts, :confirm)
        }
    end)
  end

  @doc "Available families."
  @spec families() :: [atom()]
  def families, do: @families

  @doc "Catalog lookup by name. Unknown names return nil (never raise)."
  @spec get(binary()) :: t() | nil
  def get(name) when is_binary(name),
    do: Enum.find(all(), &(&1.name == name))

  def get(_), do: nil

  @doc "Entries with a registered module that is loaded in this node."
  @spec implemented() :: [t()]
  def implemented do
    Enum.filter(all(), &implemented?/1)
  end

  @doc """
  Whether `tool` is callable/announceable right now: needs a module AND that
  module to be loaded (a half-migrated deployment must not advertise a tool
  whose beam is missing).
  """
  @spec implemented?(t() | nil) :: boolean()
  def implemented?(%__MODULE__{module: module}) when is_atom(module) and not is_nil(module),
    do: Code.ensure_loaded?(module)

  def implemented?(_), do: false

  @doc "Tags granted when the key carries `scope`."
  @spec scope_tags(binary()) :: [atom()]
  def scope_tags(scope), do: Map.fetch!(@scope_tags, scope)

  @doc "Union of tags granted by a key's list of scopes."
  @spec grants([binary()]) :: MapSet.t(atom())
  def grants(scopes) when is_list(scopes) do
    scopes
    |> Enum.flat_map(fn scope -> Map.get(@scope_tags, scope, []) end)
    |> MapSet.new()
  end

  @doc "Destructive tools demand a confirmation phrase in their arguments."
  def destructive?(%__MODULE__{tags: tags}), do: :destructive in tags
end
