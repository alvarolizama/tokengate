# Demo seeds — un mes de uso sintético para probar toda la app.
#
# Run with:  mix ecto.demo      (alias de `mix run priv/repo/demo_seeds.exs`)
#
# Crea un universo autocontenido y **re-ejecutable**: todo lo que este script
# genera queda marcado (usuarios `@demo.tokengate`, grupos/servicios/labs con
# nombres fijos) y el primer paso borra la corrida anterior. Nunca toca datos
# ajenos: los modelos, proveedores y usuarios que ya existían se reutilizan
# como rutas reales sin modificarse.
#
# Alcance del dataset (31 días):
#
#   * 12 usuarios demo + membresía demo del admin real (dashboard personal).
#   * 4 perfiles de límites (grupos) con techo mensual: uno ilimitado (Data Lab)
#     y uno por debajo del consumo real (Contractors → agotado / 402).
#   * 3 servicios máquina con techo propio + supervisores.
#   * 2 proveedores custom de chat/embedding + credenciales nuevas sobre builtins, una de ellas
#     en `error` y otra `disabled` (para probar reactivación).
#   * 11 modelos nuevos (9 llm + 2 embedding) con precio manual,
#     `prompt_cache_enabled`, `pinned`, TTL sticky, `extra_body`
#     y rutas exclusivas de usuario / grupo / servicio.
#   * ~11k `request_logs` repartidos por hora local de cada sujeto, con
#     streaming, thinking, caché, fallbacks, errores de gate y de proveedor.
#   * Rollup horario (`request_metrics_hourly`) reconstruido para el rango.
#   * Presupuesto: techo mensual por perfil/servicio, límite propio de Sofía
#     y top-ups (activo, agotado, vencido).
#   * Webhooks de observabilidad, lab custom y audit logs del mes.
#
# Al terminar imprime un resumen y las API keys demo para pegarle al proxy.

defmodule Tokengate.DemoSeeds do
  @moduledoc false

  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Accounts.{ApiKey, Group, GroupMember, Service, User}
  alias Tokengate.Auditing.AuditLog
  alias Tokengate.Credits.{Topup, Topups}
  alias Tokengate.Logs
  alias Tokengate.Logs.{PartitionWorker, RequestLog}
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Observability
  alias Tokengate.Observability.Destination
  alias Tokengate.Providers

  alias Tokengate.Providers.{
    GroupMemberExtraModel,
    Model,
    ModelRoute,
    Provider,
    ProviderApiKey,
    ProviderModel,
    ServiceModel
  }

  alias Tokengate.Repo

  # ---------------------------------------------------------------------------
  # Constantes de la demo
  # ---------------------------------------------------------------------------

  @email_domain "demo.tokengate"
  @password "DemoPassw0rd!2026"
  @days 31
  @batch_size 1_000

  @group_names ["Platform Crew", "Growth Squad", "Data Lab", "Contractors"]
  @service_names ["ci-eval-bot", "docs-rag", "batch-reports"]
  @custom_providers ["Internal LiteLLM", "VLLM Cluster"]
  @custom_lab_key "acme"
  @custom_lab_name "Acme Research"

  @topup_labels [
    "Top-up · Ana",
    "Top-up · Luis (agotado)",
    "Top-up · Iván (vencido)",
    "Top-up · docs-rag"
  ]

  @demo_models [
    "claude-opus-4.7",
    "claude-sonnet-4.7",
    "gpt-5",
    "gpt-5-mini",
    "gemini-3-pro",
    "grok-4",
    "kimi-k2",
    "glm-5.2",
    "qwen3-coder",
    "bge-m3",
    "text-embedding-3-large"
  ]

  # API keys demo: clave del provider builtin → nombre de la key.
  @api_key_name_by_provider %{
    "zai" => "prod",
    "moonshotai" => "prod",
    "opencode" => "prod",
    "zai-coding-plan" => "plan",
    "openrouter" => "overflow"
  }

  # API keys extra (para probar `error` y `disabled`).
  @extra_api_keys [{"openrouter", "legacy-2024"}, {"zai", "overflow"}]

  @builtin_providers ["openrouter", "zai", "moonshotai", "opencode", "zai-coding-plan"]

  # Precio por 1M tokens (USD) por **provider_model**: es la tabla con la que se
  # calcula el `provider_cost_usd` de cada log (lo que el upstream "reporta"),
  # con una varianza ±12% para que el comparativo real vs estimado de la
  # calculadora no sea una línea plana.
  @pricing %{
    "anthropic/claude-opus-4.7" => {15.0, 75.0, 1.50},
    "anthropic/claude-sonnet-4.7" => {3.0, 15.0, 0.30},
    "openai/gpt-5" => {1.25, 10.0, 0.125},
    "gpt-5" => {1.20, 9.60, 0.12},
    "openai/gpt-5-mini" => {0.25, 2.0, 0.025},
    "gpt-5-mini" => {0.24, 1.90, 0.024},
    "google/gemini-3-pro" => {1.25, 10.0, 0.31},
    "x-ai/grok-4" => {3.0, 15.0, 0.75},
    "moonshotai/kimi-k2-0905" => {0.60, 2.50, 0.12},
    "z-ai/glm-5.2" => {0.58, 2.10, 0.11},
    "glm-5.2" => {0.60, 2.20, 0.11},
    "GLM-5.2-AWQ" => {0.05, 0.18, 0.01},
    "qwen3-coder" => {0.30, 1.20, 0.06},
    "Qwen3-Coder-480B" => {0.04, 0.16, 0.01},
    "openai/text-embedding-3-large" => {0.13, 0.0, 0.0},
    "/models/bge-m3" => {0.010, 0.0, 0.0},
    # Rutas preexistentes del operador — precio asumido para el demo.
    "deepseek/deepseek-v4-flash" => {0.28, 0.42, 0.028},
    "accounts/fireworks/models/gpt-oss-120b" => {0.15, 0.60, 0.06}
  }

  # Agentes cliente: {X-Agent-Type, X-Title/User-Agent, peso}. Pesos enteros:
  # `:rand.uniform/1` sólo acepta enteros.
  @agents [
    {"claude-code", "claude-code/2.1.4", 34},
    {"cursor", "Cursor/0.51.2 (darwin arm64)", 16},
    {"codex-cli", "codex-cli/0.48.0", 12},
    {"opencode", "opencode/1.2.3", 9},
    {"zed", "Zed/0.186.4", 7},
    {"roo-code", "Roo-Code/3.28.1", 5},
    {"cline", "Cline/3.4.0", 4},
    {"api", "python-requests/2.32.3", 8},
    {"unknown", nil, 5}
  ]

  @agent_weights Enum.map(@agents, fn {_a, _c, w} -> w end)
  @hour_weights [
    {7, 3},
    {8, 6},
    {9, 12},
    {10, 14},
    {11, 13},
    {12, 9},
    {13, 8},
    {14, 11},
    {15, 12},
    {16, 10},
    {17, 7},
    {18, 4},
    {20, 3},
    {22, 2}
  ]

  @night_hour_weights [{2, 14}, {3, 18}, {4, 14}, {5, 8}, {13, 10}, {14, 12}, {15, 10}, {22, 14}]

  # ---------------------------------------------------------------------------
  # Entrada
  # ---------------------------------------------------------------------------

  def run do
    :rand.seed(:exsss, {20_260_916, 7, 13})

    IO.puts("\n=== TokenGate · demo seeds (31 días de uso) ===\n")

    wipe!()
    ensure_partitions()

    providers = seed_providers()
    models = seed_models(providers)
    org = seed_org()
    credits = seed_credits(org)
    org = org |> Map.put(:services, credits.services) |> Map.put(:credits, credits)

    seed_exclusives(models, org)
    seed_observability(org)
    seed_misc(org)

    ctx = %{models: models, org: org}
    rows = build_rows(ctx)

    insert_logs(rows)
    calibrate_topups(credits)
    rebuild_rollup()
    invalidate_caches()

    print_report(ctx)
  end

  # ---------------------------------------------------------------------------
  # Wipe — borra la corrida anterior (y sólo esa)
  # ---------------------------------------------------------------------------

  # El orden importa: las FK sin ON DELETE CASCADE (join tables, model_routes, provider_models)
  # se limpian antes de borrar sus padres, y los logs antes que sus sujetos.
  defp wipe! do
    demo_user_ids =
      Repo.all(from u in User, where: like(u.email, ^"%#{@email_domain}"), select: u.id)

    demo_group_ids = Repo.all(from g in Group, where: g.name in ^@group_names, select: g.id)
    demo_service_ids = Repo.all(from s in Service, where: s.name in ^@service_names, select: s.id)

    demo_member_ids =
      Repo.all(
        from gm in GroupMember,
          where: gm.user_id in ^demo_user_ids or gm.group_id in ^demo_group_ids,
          select: gm.id
      )

    demo_model_ids = Repo.all(from m in Model, where: m.name in ^@demo_models, select: m.id)

    demo_provider_ids =
      Repo.all(from p in Provider, where: p.name in ^@custom_providers, select: p.id)

    demo_topup_ids =
      Repo.all(
        from t in Topup,
          where:
            t.label in ^@topup_labels or t.user_id in ^demo_user_ids or
              t.service_id in ^demo_service_ids,
          select: t.id
      )

    demo_api_key_ids = demo_api_key_ids()

    {logs, _} =
      from(rl in RequestLog,
        where: rl.group_member_id in ^demo_member_ids or rl.service_id in ^demo_service_ids
      )
      |> Repo.delete_all()

    # El rollup se reconstruye DESDE CERO al final desde request_logs: sin
    # el wipe completo, las filas de corridas anteriores anteriores al
    # `from` del dataset (p.ej. de cuando "hoy" era otra fecha) quedaban
    # huérfanas — sin logs que las respalden — e inflaban para siempre los
    # timeframes largos (90d) del Resumen híbrido.
    {rollup, _} = Repo.delete_all(RequestMetricsHourly)

    # La auditoría es **append-only** (trigger que rechaza UPDATE/DELETE), así
    # que el wipe no puede borrar sus filas: se cuentan y `seed_audit/1` las
    # siembra una sola vez (idempotente), marcadas con `"demo" => true`.
    audit =
      Repo.aggregate(
        from(a in AuditLog, where: fragment("? ->> 'demo' = 'true'", a.changes)),
        :count
      )

    # Los webhooks demo son globales: no cuelgan de ninguna sub, así que la
    # limpieza los borra por nombre y no por grupo.
    {destinations, _} =
      from(d in Destination,
        where: d.name in ["Datadog · producción", "Grafana Cloud · growth"]
      )
      |> Repo.delete_all()

    # Join tables sin cascade.
    {extras, _} =
      from(e in GroupMemberExtraModel, where: e.group_member_id in ^demo_member_ids)
      |> Repo.delete_all()

    {group_models, _} =
      from(gm in Providers.GroupModel, where: gm.group_id in ^demo_group_ids) |> Repo.delete_all()

    {service_models, _} =
      from(sm in ServiceModel, where: sm.service_id in ^demo_service_ids) |> Repo.delete_all()

    # Las OFERTAS que la demo montó: las de sus propios proveedores custom y las
    # que sus rutas montan. Se resuelven ANTES de borrar las rutas.
    demo_offer_ids =
      (Repo.all(
         from(r in ModelRoute, where: r.model_id in ^demo_model_ids, select: r.provider_model_id)
       ) ++
         Repo.all(
           from(pm in ProviderModel, where: pm.provider_id in ^demo_provider_ids, select: pm.id)
         ))
      |> Enum.uniq()

    {routes, _} =
      from(r in ModelRoute,
        where: r.model_id in ^demo_model_ids or r.provider_model_id in ^demo_offer_ids
      )
      |> Repo.delete_all()

    {offer_links, _} =
      from(k in Providers.ProviderModelApiKey,
        where: k.provider_model_id in ^demo_offer_ids
      )
      |> Repo.delete_all()

    {offers, _} =
      from(pm in ProviderModel, where: pm.id in ^demo_offer_ids) |> Repo.delete_all()

    {topups, _} =
      from(t in Topup, where: t.id in ^demo_topup_ids) |> Repo.delete_all()

    {models, _} = from(m in Model, where: m.id in ^demo_model_ids) |> Repo.delete_all()

    # La key por defecto cuelga de `providers` y los pools de las ofertas de
    # `provider_model_api_keys`: se sueltan antes del DELETE.
    from(p in Provider, where: p.default_api_key_id in ^demo_api_key_ids)
    |> Repo.update_all(set: [default_api_key_id: nil])

    from(k in Providers.ProviderModelApiKey, where: k.api_key_id in ^demo_api_key_ids)
    |> Repo.delete_all()

    {api_keys, _} =
      from(k in ProviderApiKey, where: k.id in ^demo_api_key_ids) |> Repo.delete_all()

    Enum.each(demo_provider_ids, fn id ->
      case Providers.get_provider(id) do
        nil -> :ok
        provider -> Providers.delete_provider(provider)
      end
    end)

    # Membresías demo (incluye la que la demo le crea al admin real).
    {memberships, _} =
      from(gm in GroupMember,
        where:
          gm.id in ^demo_member_ids or gm.user_id in ^demo_user_ids or
            gm.group_id in ^demo_group_ids
      )
      |> Repo.delete_all()

    {services, _} = from(s in Service, where: s.id in ^demo_service_ids) |> Repo.delete_all()
    {groups, _} = from(g in Group, where: g.id in ^demo_group_ids) |> Repo.delete_all()
    {users, _} = from(u in User, where: u.id in ^demo_user_ids) |> Repo.delete_all()

    from(l in Providers.Lab, where: l.key == ^@custom_lab_key) |> Repo.delete_all()

    IO.puts(
      "· wipe: #{logs} logs · #{rollup} buckets · #{audit} audit · " <>
        "#{destinations} webhooks · #{users} usuarios · #{groups} grupos · #{services} servicios · " <>
        "#{memberships} membresías · #{topups} top-ups · #{models} modelos · #{api_keys} API keys · " <>
        "#{routes + offers + offer_links + extras + group_models + service_models} enlaces"
    )
  end

  defp demo_api_key_ids do
    # Marcador `sk-demo-` en `api_key_encrypted`: es el único filtro que
    # distingue lo que creó la demo de una key del operador con el mismo
    # nombre.
    Repo.all(
      from(k in ProviderApiKey, where: like(k.api_key_encrypted, "sk-demo-%"), select: k.id)
    )
  end

  # ---------------------------------------------------------------------------
  # Particiones
  # ---------------------------------------------------------------------------

  # El rango arranca 31 días atrás: esos días deben vivir en particiones reales
  # (no en el default) para que el pruning sirva y el rollup sea barato.
  defp ensure_partitions do
    statuses =
      for offset <- -@days..0 do
        Date.utc_today() |> Date.add(offset) |> PartitionWorker.ensure_partition()
      end
      |> Enum.frequencies()

    IO.puts("· particiones: #{inspect(statuses)}")
  end

  # ---------------------------------------------------------------------------
  # Proveedores y credenciales
  # ---------------------------------------------------------------------------

  defp seed_providers do
    custom_specs = [
      %{
        name: "Internal LiteLLM",
        base_url: "http://litellm.internal:4000/v1",
        dialect: "openai",
        capabilities: ~w(llm embedding),
        source: "custom",
        billing_type: "pay_per_token",
        doc_url: "https://docs.litellm.internal",
        max_rpm: 300,
        max_concurrent: 32,
        max_concurrent_per_user: 8,
        receive_timeout_ms: 90_000,
        # El motor de transcripción vive en otro host: URL absoluta (tier 1
        # del modal Capacidades) para ejercitar los overrides del operador.
        path_overrides: %{"stt" => "http://asr.internal:8080/v1/audio/transcriptions"}
      },
      %{
        name: "VLLM Cluster",
        base_url: "http://vllm.internal:8000/v1",
        dialect: "openai",
        capabilities: ~w(llm),
        source: "custom",
        billing_type: "subscription",
        max_rpm: 120,
        max_concurrent: 16,
        receive_timeout_ms: 60_000
      }
    ]

    clients =
      for spec <- custom_specs do
        specs = Map.to_list(spec)

        case Repo.get_by(Provider, name: spec.name) do
          nil ->
            {:ok, provider} = Providers.create_provider(Map.new(specs))
            provider

          provider ->
            provider
        end
      end

    builtins =
      Repo.all(from p in Provider, where: p.key in ^@builtin_providers, order_by: [asc: p.key])

    with_api_keys =
      Enum.map(builtins ++ clients, fn provider ->
        Map.put(provider, :demo_api_key, ensure_api_key(provider))
      end)

    # API key en estado `error` (401 del upstream): para probar la
    # reactivación desde /catalog/providers.
    openrouter = Enum.find(with_api_keys, &(&1.key == "openrouter"))

    if openrouter do
      ensure_extra_api_key(openrouter, "legacy-2024", %{
        status: "error",
        error_reason: "auth_error",
        error_message: "401 invalid api key (rotada el 2025-11-02)",
        error_at:
          DateTime.add(DateTime.utc_now(), -3 * 86_400, :second) |> DateTime.truncate(:second)
      })
    end

    # API key deshabilitada a mano: excluida del routing, reactivable.
    zai = Enum.find(with_api_keys, &(&1.key == "zai"))

    if zai do
      ensure_extra_api_key(zai, "overflow", %{status: "disabled"})
    end

    IO.puts("· proveedores: #{length(with_api_keys)} superficies (#{length(clients)} custom)")

    with_api_keys
  end

  # La key demo de cada proveedor es además su key POR DEFECTO: una oferta que
  # hereda (`use_default_api_key: true`) se queda prendida sólo si el proveedor
  # tiene una.
  defp ensure_api_key(%Provider{} = provider) do
    api_key =
      case provider.key do
        nil -> ensure_extra_api_key(provider, "on-prem", %{})
        key -> ensure_extra_api_key(provider, Map.fetch!(@api_key_name_by_provider, key), %{})
      end

    {:ok, _provider} = Providers.set_default_api_key(provider, api_key)
    api_key
  end

  defp ensure_extra_api_key(%Provider{} = provider, name, extra) do
    marker = "sk-demo-#{provider.key || "custom"}-#{name}"

    case Repo.one(
           from k in ProviderApiKey,
             where:
               k.provider_id == ^provider.id and like(k.api_key_encrypted, ^"sk-demo-%") and
                 k.name == ^name
         ) do
      nil ->
        attrs =
          %{
            provider_id: provider.id,
            name: name,
            api_key_encrypted: marker,
            status: "active"
          }
          |> Map.merge(extra)

        {:ok, api_key} = Providers.create_api_key(attrs)
        api_key

      api_key ->
        api_key
    end
  end

  defp provider_by(providers, key), do: Enum.find(providers, &(&1.key == key))
  defp custom_provider(providers, name), do: Enum.find(providers, &(&1.name == name))

  # ---------------------------------------------------------------------------
  # Modelos y rutas
  # ---------------------------------------------------------------------------

  defp seed_models(providers) do
    openrouter = provider_by(providers, "openrouter")
    zai = provider_by(providers, "zai")
    zai_plan = provider_by(providers, "zai-coding-plan")
    moonshot = provider_by(providers, "moonshotai")
    opencode = provider_by(providers, "opencode")
    lite_llm = custom_provider(providers, "Internal LiteLLM")
    vllm = custom_provider(providers, "VLLM Cluster")

    specs = [
      %{
        name: "claude-opus-4.7",
        context_window: 200_000,
        prompt_cache_enabled: true,
        pinned: true,
        routes: [
          {openrouter, "anthropic/claude-opus-4.7", 0, {15.0, 75.0, 1.50}, []},
          {lite_llm, "anthropic/claude-opus-4.7", 1, nil, []}
        ]
      },
      %{
        name: "claude-sonnet-4.7",
        context_window: 200_000,
        prompt_cache_enabled: true,
        routes: [
          {openrouter, "anthropic/claude-sonnet-4.7", 0, {3.0, 15.0, 0.30}, []},
          {lite_llm, "anthropic/claude-sonnet-4.7", 1, nil, []}
        ]
      },
      %{
        name: "gpt-5",
        context_window: 400_000,
        prompt_cache_enabled: true,
        pinned: true,
        routes: [
          {openrouter, "openai/gpt-5", 0, {1.25, 10.0, 0.125}, []},
          {opencode, "gpt-5", 1, nil, []}
        ]
      },
      %{
        name: "gpt-5-mini",
        context_window: 400_000,
        prompt_cache_enabled: true,
        routes: [
          {openrouter, "openai/gpt-5-mini", 0, {0.25, 2.0, 0.025}, []},
          {opencode, "gpt-5-mini", 1, nil, []}
        ]
      },
      %{
        name: "gemini-3-pro",
        context_window: 1_000_000,
        prompt_cache_enabled: true,
        routes: [
          {openrouter, "google/gemini-3-pro", 0, {1.25, 10.0, 0.31}, []}
        ]
      },
      %{
        name: "grok-4",
        context_window: 256_000,
        prompt_cache_enabled: true,
        routes: [
          {openrouter, "x-ai/grok-4", 0, {3.0, 15.0, 0.75}, []}
        ]
      },
      %{
        name: "kimi-k2",
        context_window: 256_000,
        routes: [
          {moonshot, "moonshotai/kimi-k2-0905", 0, {0.60, 2.50, 0.12}, []},
          {openrouter, "moonshotai/kimi-k2-0905", 1, nil, []}
        ]
      },
      %{
        name: "glm-5.2",
        context_window: 200_000,
        prompt_cache_enabled: true,
        routes: [
          {zai, "glm-5.2", 0, {0.60, 2.20, 0.11}, []},
          {zai_plan, "glm-5.2", 1, nil, sticky_ttl_ms: 1_800_000},
          {openrouter, "z-ai/glm-5.2", 2, nil, []}
        ]
      },
      %{
        name: "qwen3-coder",
        context_window: 256_000,
        lazy_cleanup_enabled: true,
        routes: [
          {opencode, "qwen3-coder", 0, {0.30, 1.20, 0.06}, []},
          {vllm, "Qwen3-Coder-480B", 1, nil, []}
        ]
      },
      %{
        name: "bge-m3",
        context_window: 8_192,
        model_type: "embedding",
        routes: [
          {lite_llm, "/models/bge-m3", 0, {0.01, 0.0, 0.0}, []}
        ]
      },
      %{
        name: "text-embedding-3-large",
        context_window: 8_191,
        model_type: "embedding",
        routes: [
          {openrouter, "openai/text-embedding-3-large", 0, {0.13, 0.0, 0.0}, []}
        ]
      }
    ]

    models =
      Enum.map(specs, fn spec ->
        model = upsert_model(spec)

        routes =
          Enum.map(spec.routes, fn {provider, upstream_model, priority, pricing, extra} ->
            {inp, out, cache} = pricing || {nil, nil, nil}

            offer = upsert_offer(provider, model, upstream_model, inp, out, cache)

            {:ok, route} =
              Providers.create_route(
                Map.merge(
                  %{
                    model_id: model.id,
                    provider_model_id: offer.id,
                    priority: priority,
                    enabled: true
                  },
                  Map.new(extra)
                )
              )

            %{name: model.name, model: model, mp: route, pm: offer}
          end)

        {model, routes}
      end)

    # Rutas ya existentes del operador que la demo reutiliza.
    reused =
      Repo.all(from m in Model, where: m.name in ["deepseek-4-flash", "fw-gpt-oss-120b"])

    reused_routes =
      for model <- reused,
          route <-
            Repo.all(from r in ModelRoute, where: r.model_id == ^model.id and r.enabled == true),
          offer =
            Repo.preload(route,
              provider_model: [provider: :default_api_key, api_key_links: :api_key]
            ).provider_model do
        %{name: model.name, model: model, mp: route, pm: offer}
      end

    all_routes = Enum.flat_map(models, fn {_model, routes} -> routes end) ++ reused_routes

    IO.puts(
      "· modelos: #{length(models)} nuevos + #{length(reused)} reutilizados · #{length(all_routes)} rutas de proveedor"
    )

    %{models: models, routes: all_routes, reused: reused}
  end

  defp upsert_model(spec) do
    case Repo.get_by(Model, name: spec.name) do
      nil ->
        {:ok, model} =
          Providers.create_model(%{
            name: spec.name,
            context_window: spec.context_window,
            model_type: Map.get(spec, :model_type, "llm"),
            prompt_cache_enabled: Map.get(spec, :prompt_cache_enabled, false),
            lazy_cleanup_enabled: Map.get(spec, :lazy_cleanup_enabled, false),
            pinned: Map.get(spec, :pinned, false)
          })

        model

      model ->
        model
    end
  end

  # La OFERTA es el nombre real del modelo en el proveedor, con su tipo y su
  # tarifa manual. Una ruta sólo la MONTA. Se reutiliza por
  # (proveedor, upstream_model), que es única en la DB.
  defp upsert_offer(provider, model, upstream_model, inp, out, cache) do
    case Repo.get_by(ProviderModel,
           provider_id: provider.id,
           upstream_model: upstream_model
         ) do
      nil ->
        {:ok, offer} =
          Providers.create_provider_model(%{
            provider_id: provider.id,
            upstream_model: upstream_model,
            model_type: model.model_type || "llm",
            use_default_api_key: true,
            enabled: true,
            input_cost_per_million: price(inp),
            output_cost_per_million: price(out),
            cache_cost_per_million: price(cache)
          })

        offer

      offer ->
        offer
    end
  end

  # El precio por millón de tokens viaja como Decimal (money). Acepta las
  # formas que usan los specs: float, entero, o `nil` (sin precio manual).
  defp price(nil), do: nil
  defp price(float) when is_float(float), do: Decimal.from_float(float) |> Decimal.round(6)
  defp price(int) when is_integer(int), do: Decimal.new(int)

  defp max_decimal(a, b), do: if(Decimal.compare(a, b) == :lt, do: b, else: a)

  defp usd(%Decimal{} = d), do: "$#{d |> Decimal.round(2) |> Decimal.to_string(:normal)}"

  defp model_by_name(name), do: Repo.get_by(Model, name: name)

  # ---------------------------------------------------------------------------
  # Organización: grupos, usuarios, membresías, servicios
  # ---------------------------------------------------------------------------

  defp seed_org do
    groups = %{
      platform: create_group("Platform Crew", 10, 180),
      growth: create_group("Growth Squad", 6, 90),
      data_lab: create_group("Data Lab", 5, 60),
      contractors: create_group("Contractors", 3, 30)
    }

    people = [
      {"Marta Ríos", "marta", "America/Mexico_City", :heavy},
      {"Diego Salinas", "diego", "America/Merida", :heavy},
      {"Ana Beltrán", "ana", "Europe/Madrid", :regular},
      {"Luis Cárdenas", "luis", "America/Merida", :regular},
      {"Sofía Peralta", "sofia", "America/Bogota", :regular},
      {"Iván Ortega", "ivan", "America/Mexico_City", :light},
      {"Paulina Vega", "paulina", "Etc/UTC", :light},
      {"Tomás Ibarra", "tomas", "America/Argentina/Buenos_Aires", :light},
      {"Renata Cruz", "renata", "America/Merida", :regular},
      {"Bruno Kessler", "bruno", "Europe/Berlin", :regular},
      {"Camila Duarte", "camila", "America/Mexico_City", :heavy},
      {"Hugo Méndez", "hugo", "Etc/UTC", :light}
    ]

    users =
      Map.new(people, fn {name, slug, tz, profile} ->
        {:ok, user} =
          Accounts.register_user(%{
            email: "#{slug}@#{@email_domain}",
            name: name,
            password: @password,
            global_role: "user",
            timezone: tz
          })

        {slug, {user, profile}}
      end)

    placements = [
      {"marta", :platform, []},
      {"diego", :platform, []},
      {"ana", :growth, []},
      {"luis", :growth, []},
      {"sofia", :growth, [extra_rpm: 60, extra_concurrency: 4]},
      {"ivan", :platform, []},
      {"paulina", :data_lab, []},
      {"tomas", :data_lab, []},
      {"renata", :contractors, []},
      {"bruno", :contractors, [status: "suspended"]},
      {"camila", :data_lab, [extra_rpm: 120, extra_concurrency: 6]},
      {"hugo", :contractors, []}
    ]

    members =
      Enum.map(placements, fn {slug, group_key, extra} ->
        {user, profile} = Map.fetch!(users, slug)
        group = Map.fetch!(groups, group_key)

        {:ok, member} =
          Accounts.create_group_member(
            Map.merge(%{user_id: user.id, group_id: group.id}, Map.new(extra))
          )

        {:ok, _key, token} = Accounts.replace_api_key(member)

        %{
          member: member,
          user: user,
          group: group,
          profile: profile,
          token: token,
          key_prefix: String.slice(token, 0, 8)
        }
      end)

    # Membresía demo del admin real: su dashboard es siempre personal, así que
    # también necesita un mes de datos.
    admin_entry = demo_admin_membership(groups.platform)
    members = if admin_entry, do: members ++ [admin_entry], else: members

    services = seed_services()

    IO.puts(
      "· org: #{map_size(users)} usuarios · #{length(members)} membresías · #{map_size(groups)} grupos · #{length(services)} servicios"
    )

    %{groups: groups, members: members, services: services, admin: admin_entry}
  end

  defp demo_admin_membership(platform_group) do
    admin =
      Repo.one(
        from u in User,
          where: u.global_role == "admin",
          order_by: [asc: u.inserted_at],
          limit: 1
      )

    if admin do
      # Un usuario pertenece a un solo grupo (`group_members_user_id_unique_index`):
      # el admin real puede venir ya colocado — en el grupo demo de una corrida
      # anterior o en el suyo propio. En ese caso se reusa su membresía en vez de
      # intentar insertar una segunda, que siempre violaría el índice.
      case Repo.one(from gm in GroupMember, where: gm.user_id == ^admin.id) do
        nil ->
          {:ok, member} =
            Accounts.create_group_member(%{user_id: admin.id, group_id: platform_group.id})

          {:ok, _key, token} = Accounts.replace_api_key(member)

          %{
            member: member,
            user: admin,
            group: platform_group,
            profile: :regular,
            token: token,
            key_prefix: String.slice(token, 0, 8)
          }

        member ->
          prefix =
            Repo.one(
              from ak in ApiKey,
                where: ak.group_member_id == ^member.id and ak.status == "active",
                select: ak.key_prefix
            )

          %{
            member: member,
            user: admin,
            group: Repo.get!(Group, member.group_id),
            profile: :regular,
            token: nil,
            key_prefix: prefix || "tg-demo"
          }
      end
    end
  end

  defp create_group(name, concurrency, rpm) do
    {:ok, group} =
      Accounts.create_group(%{
        name: name,
        default_concurrency_limit: concurrency,
        default_rpm_limit: rpm
      })

    group
  end

  defp seed_services do
    specs = [
      %{name: "ci-eval-bot", concurrency_limit: 8, rpm_limit: 240},
      %{name: "docs-rag", concurrency_limit: 12, rpm_limit: 300},
      %{name: "batch-reports", concurrency_limit: 2, rpm_limit: 20}
    ]

    Enum.map(specs, fn spec ->
      {:ok, service} =
        Accounts.create_service(%{
          name: spec.name,
          concurrency_limit: spec.concurrency_limit,
          rpm_limit: spec.rpm_limit
        })

      {:ok, _key, token} = Accounts.generate_service_api_key(service)
      %{service: service, token: token, key_prefix: String.slice(token, 0, 8)}
    end)
  end

  # ---------------------------------------------------------------------------
  # Presupuesto (perfiles de límites + techo mensual + top-ups)
  # ---------------------------------------------------------------------------

  # El vocabulario del modelo actual: cada **perfil de límites** (grupo) aporta
  # el techo mensual que heredan sus miembros, y cada **servicio** el suyo. El
  # único camino a ilimitado es `unlimited_spend`. Los top-ups son crédito extra
  # de un solo uso, por usuario o servicio. Las suscripciones desaparecieron.
  defp seed_credits(org) do
    groups = org.groups

    # Techos mensuales (USD) de cada perfil de límites.
    {:ok, _} = Accounts.update_group(groups.platform, %{monthly_spend_limit_usd: price(500)})
    {:ok, _} = Accounts.update_group(groups.growth, %{monthly_spend_limit_usd: price(200)})

    # Data Lab es el perfil ilimitado (el único camino a ilimitado).
    {:ok, _} = Accounts.update_group(groups.data_lab, %{unlimited_spend: true})

    # Contractors queda por debajo del consumo real a propósito: así la UI de
    # presupuestos muestra el estado agotado / 402.
    {:ok, _} = Accounts.update_group(groups.contractors, %{monthly_spend_limit_usd: price(2)})

    # Servicios: techo mensual propio (docs-rag y ci-eval-bot limitados,
    # batch-reports ilimitado). El segundo camino de gasto de un servicio es su
    # top-up.
    services =
      Enum.map(org.services, fn entry ->
        attrs =
          case entry.service.name do
            "docs-rag" -> %{monthly_spend_limit_usd: price(80)}
            "ci-eval-bot" -> %{monthly_spend_limit_usd: price(40)}
            "batch-reports" -> %{unlimited_spend: true}
          end

        {:ok, service} = Accounts.update_service(entry.service, attrs)
        Map.put(entry, :service, service)
      end)

    ana = find_member(org, "ana")
    luis = find_member(org, "luis")
    ivan = find_member(org, "ivan")
    sofia = find_member(org, "sofia")

    # Sofía define su PROPIO techo mensual: su límite gana sobre el del perfil
    # de límites del que es miembro.
    {:ok, _sofia_user} = Accounts.update_user(sofia.user, %{monthly_spend_limit_usd: price(30)})

    docs_service = Enum.find(services, &(&1.service.name == "docs-rag"))

    ana_topup =
      create_topup(%{
        user_id: ana.user.id,
        label: "Top-up · Ana",
        amount_usd: price(25),
        expires_in_days: 14
      })

    luis_topup =
      create_topup(%{
        user_id: luis.user.id,
        label: "Top-up · Luis (agotado)",
        amount_usd: price(20),
        expires_in_days: 30
      })

    # Iván: vencido (expires_at en el pasado) — la página de top-ups lo archiva.
    ivan_topup =
      create_topup(%{
        user_id: ivan.user.id,
        label: "Top-up · Iván (vencido)",
        amount_usd: price(15),
        expires_at: DateTime.new!(Date.add(Date.utc_today(), -4), ~T[00:00:00], "Etc/UTC")
      })

    docs_topup =
      create_topup(%{
        service_id: docs_service.service.id,
        label: "Top-up · docs-rag",
        amount_usd: price(20),
        expires_in_days: 60
      })

    IO.puts(
      "· presupuesto: 4 perfiles (Data Lab ilimitado, Contractors agotado) · " <>
        "techo propio por servicio · 4 top-ups (Ana activo, Luis agotado, Iván vencido, docs-rag activo)"
    )

    %{
      services: services,
      topups: %{ana: ana_topup, luis: luis_topup, ivan: ivan_topup, docs: docs_topup},
      user_topups: %{
        ana.user.id => ana_topup.id,
        luis.user.id => luis_topup.id,
        ivan.user.id => ivan_topup.id
      },
      service_topups: %{docs_service.service.id => docs_topup.id}
    }
  end

  defp create_topup(attrs) do
    {:ok, topup} = Topups.create(attrs)
    topup
  end

  # Los montos de los top-ups se fijan **después** de generar los logs, con el
  # consumo real ya en la tabla: así el top-up de Luis queda agotado (consumido
  # ≥ otorgado ⇒ se archiva) y el de Ana parcialmente consumido, sin depender de
  # que el costo por request coincida con una cifra inventada.
  defp calibrate_topups(credits) do
    ana = credits.topups.ana
    luis = credits.topups.luis

    ana_consumed = Topups.consumed_usd(ana)
    luis_consumed = Topups.consumed_usd(luis)

    # Ana: ~1/3 consumido del otorgado (monto = 3× lo gastado, mínimo $1).
    ana_amount = max_decimal(Decimal.mult(ana_consumed, Decimal.new(3)), price(1))

    # Luis: agotado — el otorgado es exactamente lo gastado (remanente 0).
    luis_amount = max_decimal(luis_consumed, price(1))

    {:ok, _} = Topups.edit_topup(ana, %{amount_usd: ana_amount})
    {:ok, _} = Topups.edit_topup(luis, %{amount_usd: luis_amount})

    IO.puts(
      "· top-ups calibrados: Ana #{usd(ana_amount)} otorgado (#{usd(ana_consumed)} gastado) · " <>
        "Luis #{usd(luis_amount)} otorgado (agotado)"
    )
  end

  defp find_member(org, slug) do
    Enum.find(org.members, &(&1.user.email == "#{slug}@#{@email_domain}"))
  end

  # ---------------------------------------------------------------------------
  # Rutas exclusivas, observabilidad, extras
  # ---------------------------------------------------------------------------

  defp seed_exclusives(models, org) do
    create_exclusive(models, "gemini-3-pro", "google/gemini-3-pro", "openrouter",
      exclusive_to_group_member_id: find_member(org, "marta").member.id
    )

    create_exclusive(models, "kimi-k2", "moonshotai/kimi-k2-0905", "moonshotai",
      exclusive_to_group_id: org.groups.contractors.id
    )

    batch = Enum.find(org.services, &(&1.service.name == "batch-reports"))

    create_exclusive(models, "glm-5.2", "GLM-5.2-AWQ", "VLLM Cluster",
      exclusive_to_service_id: batch.service.id
    )

    IO.puts("· rutas exclusivas: 1 de usuario, 1 de grupo, 1 de servicio")
  end

  # Una ruta exclusiva es una ruta normal con un TARGET: la oferta es la misma
  # (una oferta es única por proveedor + upstream) y el scope decide a quién
  # sirve. `priority: 0` la pone delante de la global para ese target.
  defp create_exclusive(models, model_name, upstream_model, provider_ref, scope) do
    model = find_model(models, model_name)
    provider = provider_by_ref(provider_ref)

    if model && provider do
      offer = upsert_offer(provider, model, upstream_model, nil, nil, nil)

      {:ok, _} =
        Providers.create_route(
          Map.merge(
            %{
              model_id: model.id,
              provider_model_id: offer.id,
              priority: 0,
              enabled: true
            },
            Map.new(scope)
          )
        )
    end
  end

  defp find_model(models, name) do
    Enum.find_value(models.models, fn {model, _routes} ->
      if model.name == name, do: model
    end)
  end

  defp provider_by_ref(provider_ref) do
    case provider_ref do
      key when key in @builtin_providers -> Repo.get_by(Provider, key: key)
      name -> Repo.get_by(Provider, name: name)
    end
  end

  defp seed_observability(_org) do
    {:ok, _} =
      Observability.create_destination(%{
        name: "Datadog · producción",
        type: "otlp_webhook",
        url: "https://hooks.internal.example.com/otlp/tokengate",
        headers: %{"x-api-key" => "demo-datadog-key", "x-tenant" => "acme"}
      })

    {:ok, _} =
      Observability.create_destination(%{
        name: "Grafana Cloud · growth",
        type: "otlp_webhook",
        url: "https://otlp-gateway-prod.grafana.net/otlp/v1/logs",
        headers: %{"authorization" => "Bearer demo-grafana-token"}
      })

    IO.puts("· observabilidad: 2 webhooks OTLP (globales)")
  end

  defp seed_misc(org) do
    batch = Enum.find(org.services, &(&1.service.name == "batch-reports"))

    # Supervisores de servicios (vista read-only /services/supervised).
    docs_rag = Enum.find(org.services, &(&1.service.name == "docs-rag"))
    Accounts.add_service_supervisor(docs_rag.service.id, find_member(org, "diego").user.id)
    Accounts.add_service_supervisor(docs_rag.service.id, find_member(org, "paulina").user.id)

    # Lab custom (el resto del catálogo de labs es builtin, viene de models.dev).
    {:ok, _} =
      Providers.create_custom_lab(%{
        "key" => @custom_lab_key,
        "name" => @custom_lab_name,
        "icon" => "hero-beaker",
        "logo_url" => "https://cdn.internal.example.com/logos/acme.svg"
      })

    # Grants de modelos por grupo y por servicio.
    grant_models(org.groups.platform, [
      "claude-opus-4.7",
      "claude-sonnet-4.7",
      "gpt-5",
      "gpt-5-mini",
      "gemini-3-pro",
      "grok-4",
      "kimi-k2",
      "glm-5.2",
      "deepseek-4-flash",
      "bge-m3",
      "text-embedding-3-large"
    ])

    grant_models(org.groups.growth, [
      "gpt-5",
      "gpt-5-mini",
      "gemini-3-pro",
      "grok-4",
      "deepseek-4-flash",
      "text-embedding-3-large"
    ])

    grant_models(org.groups.data_lab, ["glm-5.2", "kimi-k2", "deepseek-4-flash", "bge-m3"])

    grant_models(org.groups.contractors, ["gpt-5-mini", "deepseek-4-flash", "fw-gpt-oss-120b"])

    # Modelo extra individual (grant puntual fuera del grupo).
    sofia = find_member(org, "sofia")
    opus = model_by_name("claude-opus-4.7")
    if opus, do: {:ok, _} = Providers.grant_extra_model(sofia.member.id, opus.id)

    ci_bot = Enum.find(org.services, &(&1.service.name == "ci-eval-bot"))

    grant_service_models(docs_rag, ["bge-m3", "text-embedding-3-large"])
    grant_service_models(ci_bot, ["gpt-5-mini", "deepseek-4-flash"])
    grant_service_models(batch, ["glm-5.2", "qwen3-coder"])

    seed_audit(org)
  end

  defp grant_models(group, names) do
    ids = Repo.all(from m in Model, where: m.name in ^names, select: m.id)
    Enum.each(ids, fn id -> {:ok, _} = Providers.grant_model_to_group(group.id, id) end)
    :ok
  end

  defp grant_service_models(%{service: service}, names) do
    ids = Repo.all(from m in Model, where: m.name in ^names, select: m.id)
    Enum.each(ids, fn id -> {:ok, _} = Providers.grant_model_to_service(service.id, id) end)
    :ok
  end

  # Acciones de administración repartidas por el mes (la lista de usuarios y
  # las tarjetas de mantenimiento leen esta tabla).
  defp seed_audit(org) do
    admin_id = org.admin && org.admin.user.id

    if Repo.exists?(from(a in AuditLog, where: fragment("? ->> 'demo' = 'true'", a.changes))) do
      IO.puts("· auditoría: entradas demo ya presentes (append-only) — se conservan")
    else
      insert_audit(admin_id, org)
    end
  end

  defp insert_audit(admin_id, org) do
    actions = [
      {"user.create", "user", "Alta de miembro", 29},
      {"provider_api_key.create", "provider_api_key", "API key de Z.AI (prod)", 28},
      {"provider_api_key.update", "provider_api_key", "Rotación de la API key de OpenRouter", 24},
      {"user.update", "user", "Cambio de zona horaria de Ana", 22},
      {"provider.update", "provider", "Límites RPM del proveedor interno", 21},
      {"settings.catalog_refresh", "catalog_providers", "Refresco manual del catálogo models.dev",
       20},
      {"user.create", "user", "Alta de miembro (Contractors)", 18},
      {"user.toggle_status", "user", "Suspensión de Bruno Kessler", 17},
      {"provider_api_key.create", "provider_api_key", "API key de VLLM Cluster (on-prem)", 16},
      {"settings.reset_sticky_sessions", "sticky_sessions", "Reset de sesiones sticky", 15},
      {"model.update", "model", "Precios de mercado de gemini-3-pro", 14},
      {"user.reset_password", "user", "Reset de contraseña de Hugo", 12},
      {"impersonate.start", "user", "Impersonación para soporte", 10},
      {"impersonate.stop", "user", "Fin de impersonación", 10},
      {"provider_api_key.toggle_status", "provider_api_key",
       "API key de Z.AI overflow deshabilitada", 9},
      {"settings.reset_member_extra", "group_member", "Reset de extras de membresía", 8},
      {"model_route.create", "model_route", "Ruta exclusiva para batch-reports", 7},
      {"user.create", "user", "Alta de miembro (Data Lab)", 6},
      {"provider_api_key.create", "provider_api_key", "API key de Moonshot AI (prod)", 5},
      {"settings.reset_logs", "request_logs", "Purga de logs de prueba", 4},
      {"user.delete", "user", "Baja de cuenta temporal", 3},
      {"provider_api_key.update", "provider_api_key", "Rotación de la API key de Fireworks", 1}
    ]

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    demo_member_ids = Enum.map(org.members, & &1.member.id)
    api_key_refs = Enum.map(@extra_api_keys, fn {key, name} -> "#{key}:#{name}" end)

    rows =
      actions
      |> Enum.with_index()
      |> Enum.map(fn {{action, entity_type, note, days_ago}, index} ->
        entity_id =
          case entity_type do
            "provider_api_key" -> Enum.random(api_key_refs)
            "user" -> Enum.random(demo_member_ids)
            _ -> Ecto.UUID.generate()
          end

        %{
          id: Ecto.UUID.generate(),
          user_id: admin_id,
          action: action,
          entity_type: entity_type,
          entity_id: entity_id,
          changes: %{"note" => note, "demo" => true},
          inserted_at:
            DateTime.add(now, -(days_ago * 86_400 + index * 1_337), :second)
            |> DateTime.truncate(:second)
        }
      end)

    {count, _} = Repo.insert_all(AuditLog, rows)
    IO.puts("· auditoría: #{count} entradas repartidas en el mes")
  end

  # ---------------------------------------------------------------------------
  # Generación de logs
  # ---------------------------------------------------------------------------

  defp build_rows(ctx) do
    today = Date.utc_today()
    subjects = subjects(ctx)

    rows =
      for offset <- @days..0//-1, reduce: [] do
        acc ->
          date = Date.add(today, -offset)
          acc ++ Enum.flat_map(subjects, &day_requests(&1, date, ctx))
      end

    # Tráfico de los últimos minutos: el panel "En vivo" (KPI de ventana
    # rodante, top modelos/usuarios del último minuto, in-flight) sólo tiene
    # datos si hay filas cerca de `now`. Se generan con timestamps hacia atrás
    # desde el instante actual, no desde la hora en punto.
    recent = recent_rows(subjects, ctx)
    rows = Enum.sort_by(rows ++ recent, & &1.inserted_at)

    IO.puts("· logs: #{length(rows)} filas generadas (31 días + últimos minutos)")
    rows
  end

  defp recent_rows(subjects, ctx) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    active = Enum.take_random(subjects, min(7, length(subjects)))

    Enum.flat_map(active, fn subject ->
      # Ventana corta (0–90 s) y varios requests por sujeto: la tira "En vivo"
      # muestra top modelos/usuarios del ÚLTIMO MINUTO, no de los últimos 5.
      count = 2 + :rand.uniform(4)

      for _ <- 1..count//1 do
        inserted_at = DateTime.add(now, -:rand.uniform(90), :second)
        request_row(subject, DateTime.to_date(inserted_at), ctx, inserted_at)
      end
    end)
  end

  defp subjects(ctx) do
    members =
      Enum.map(ctx.org.members, fn entry ->
        profile = profile_of(entry.profile)

        %{
          kind: :member,
          id: entry.member.id,
          prefix: entry.key_prefix,
          tz: entry.user.timezone,
          profile: entry.profile,
          daily: profile.daily,
          models: profile.models,
          streaming_ratio: profile.streaming,
          prompt: profile.prompt,
          completion: profile.completion,
          topup_id: Map.get(ctx.org.credits.user_topups, entry.user.id),
          slug: entry.user.email |> String.split("@") |> hd()
        }
      end)

    services =
      Enum.map(ctx.org.credits.services, fn entry ->
        {models, prompt, completion, daily} =
          case entry.service.name do
            "docs-rag" ->
              {[{"bge-m3", 6}, {"text-embedding-3-large", 4}, {"gpt-5-mini", 1}], 2_600, 40, 34}

            "ci-eval-bot" ->
              {[{"gpt-5-mini", 5}, {"deepseek-4-flash", 3}, {"gpt-5", 1}], 1_800, 400, 40}

            "batch-reports" ->
              {[{"glm-5.2", 4}, {"qwen3-coder", 3}, {"gpt-5-mini", 2}], 6_500, 1_400, 8}
          end

        %{
          kind: :service,
          id: entry.service.id,
          prefix: entry.key_prefix,
          tz: "Etc/UTC",
          profile: :service,
          daily: daily,
          models: models,
          streaming_ratio: 0.2,
          prompt: prompt,
          completion: completion,
          topup_id: Map.get(ctx.org.credits.service_topups, entry.service.id),
          slug: entry.service.name
        }
      end)

    members ++ services
  end

  defp profile_of(:heavy) do
    %{
      daily: 34,
      streaming: 0.76,
      prompt: 22_000,
      completion: 1_400,
      models: [
        {"claude-opus-4.7", 16},
        {"claude-sonnet-4.7", 20},
        {"gpt-5", 18},
        {"gemini-3-pro", 8},
        {"glm-5.2", 12},
        {"deepseek-4-flash", 10},
        {"kimi-k2", 6},
        {"grok-4", 4},
        {"text-embedding-3-large", 3},
        {"bge-m3", 3}
      ]
    }
  end

  defp profile_of(:regular) do
    %{
      daily: 16,
      streaming: 0.62,
      prompt: 11_000,
      completion: 900,
      models: [
        {"claude-sonnet-4.7", 14},
        {"gpt-5-mini", 18},
        {"gpt-5", 10},
        {"deepseek-4-flash", 14},
        {"glm-5.2", 10},
        {"qwen3-coder", 8},
        {"kimi-k2", 6},
        {"bge-m3", 8},
        {"text-embedding-3-large", 6},
        {"fw-gpt-oss-120b", 6}
      ]
    }
  end

  defp profile_of(_light) do
    %{
      daily: 6,
      streaming: 0.45,
      prompt: 5_500,
      completion: 600,
      models: [
        {"gpt-5-mini", 26},
        {"deepseek-4-flash", 20},
        {"glm-5.2", 14},
        {"qwen3-coder", 12},
        {"bge-m3", 12},
        {"fw-gpt-oss-120b", 8},
        {"claude-sonnet-4.7", 8}
      ]
    }
  end

  # Un día de tráfico de un sujeto: volumen → eventos.
  defp day_requests(subject, date, ctx) do
    weekday = Date.day_of_week(date)

    day_factor =
      cond do
        weekday in [6, 7] -> 0.32
        weekday == 1 -> 0.88
        true -> 1.0
      end

    # Hoy sólo transcurrió una fracción del día UTC.
    partial_factor =
      if date == Date.utc_today() do
        max(DateTime.utc_now().hour + 1, 3) / 24
      else
        1.0
      end

    count =
      subject.daily
      |> Kernel.*(day_factor * partial_factor * (0.75 + :rand.uniform() * 0.5))
      |> round()
      |> max(0)

    rows =
      for _ <- 1..count//1 do
        request_row(subject, date, ctx)
      end

    # Al convertir la hora local a UTC, un turno de las 22:00 en México cae en
    # el día siguiente: las horas ya pasadas del "hoy" local no deben producir
    # filas en el futuro (el dashboard y el kill-switch miden contra `now`).
    if date == Date.utc_today() do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      Enum.filter(rows, &(DateTime.compare(&1.inserted_at, now) != :gt))
    else
      rows
    end
  end

  defp request_row(subject, date, ctx) do
    hour = pick_hour(subject)
    {utc_date, utc_hour} = local_to_utc(date, hour, subject.tz)
    minute = :rand.uniform(60) - 1
    second = :rand.uniform(60) - 1

    inserted_at =
      DateTime.new!(utc_date, Time.new!(utc_hour, minute, second), "Etc/UTC")
      |> DateTime.truncate(:second)

    request_row(subject, date, ctx, inserted_at)
  end

  # Variante con timestamp explícito (tráfico reciente).
  defp request_row(subject, _date, ctx, inserted_at) do
    model_name = pick_weighted(subject.models)
    route = pick_route(model_name, ctx.models.routes)
    {agent_type, client_agent} = pick_agent(subject)
    outcome = pick_outcome(subject, DateTime.to_date(inserted_at))

    build_log(subject, model_name, route, agent_type, client_agent, inserted_at, outcome, ctx)
  end

  defp pick_hour(%{profile: :service}), do: pick_weighted(@night_hour_weights)

  defp pick_hour(%{profile: profile}) when profile in [:heavy, :regular, :light],
    do: pick_weighted(@hour_weights)

  # Hora local de `tz` → UTC. El offset se toma del propio día, así el cambio
  # de horario no descuadra los gráficos por hora.
  defp local_to_utc(date, hour, tz) do
    case DateTime.new(date, Time.new!(hour, 0, 0), tz) do
      {:ok, local} ->
        utc = DateTime.shift_zone!(local, "Etc/UTC")
        {DateTime.to_date(utc), utc.hour}

      {:error, _} ->
        {date, hour}
    end
  end

  defp pick_weighted(list) do
    total = Enum.reduce(list, 0, fn {_value, weight}, acc -> acc + weight end)
    do_pick(list, :rand.uniform(total))
  end

  defp do_pick([{value, weight} | rest], roll) do
    if roll <= weight, do: value, else: do_pick(rest, roll - weight)
  end

  defp do_pick([], _roll), do: nil

  # Ruta para un modelo: la de mayor prioridad (menor número) casi siempre,
  # con 22% de overflow a la siguiente para que el ranking de proveedores de
  # /stats no quede plano.
  defp pick_route(model_name, routes) do
    candidates =
      routes
      |> Enum.filter(&(&1.name == model_name))
      |> Enum.sort_by(& &1.mp.priority)

    case candidates do
      [] ->
        nil

      list ->
        index = if length(list) > 1 and :rand.uniform() < 0.22, do: 1, else: 0
        Enum.at(list, index)
    end
  end

  defp pick_agent(%{kind: :service, slug: "ci-eval-bot"}), do: {"codex-cli", "codex-cli/0.48.0"}
  defp pick_agent(%{kind: :service, slug: slug}), do: {"api", "#{slug}/1.0"}

  defp pick_agent(_subject) do
    {agent, client, _weight} = Enum.at(@agents, weighted_index(@agent_weights))
    {agent, client}
  end

  defp weighted_index(weights) do
    roll = :rand.uniform(Enum.sum(weights))
    do_weighted_index(weights, roll, 0)
  end

  defp do_weighted_index([weight | rest], roll, index) do
    if roll <= weight, do: index, else: do_weighted_index(rest, roll - weight, index + 1)
  end

  defp do_weighted_index([], _roll, index), do: index - 1

  # Resultado del request: ~92% éxito, resto errores repartidos entre gates,
  # cliente y proveedor. Dos días del mes tienen caída de proveedor (más 5xx)
  # para que los gráficos de errores tengan picos.
  defp pick_outcome(subject, date) do
    days_ago = Date.diff(Date.utc_today(), date)
    outage? = days_ago in [7, 18]
    error_rate = if outage?, do: 0.26, else: 0.08

    cond do
      :rand.uniform() < error_rate ->
        pick_weighted([
          {:gate_rate_limited, 16},
          {:gate_budget, 4},
          {:client_bad_request, 12},
          {:client_not_found, 4},
          {:provider_rate_limited, 22},
          {:provider_overloaded, 20},
          {:provider_timeout, 14},
          {:provider_auth, 6},
          {:no_available_provider, 8},
          {:all_providers_down, if(outage?, do: 14, else: 4)}
        ])

      subject.kind == :service and :rand.uniform() < 0.03 ->
        :fallback

      :rand.uniform() < 0.035 ->
        :fallback

      true ->
        :ok
    end
  end

  # ---------------------------------------------------------------------------
  # Construcción de la fila
  # ---------------------------------------------------------------------------

  defp build_log(subject, model_name, entry, agent_type, client_agent, inserted_at, outcome, _ctx) do
    model = entry && entry.model
    route = entry && entry.mp
    offer = entry && entry.pm
    api_key = offer && List.first(Providers.effective_api_keys(offer))
    is_embedding = model != nil and model.model_type == "embedding"

    {prompt, completion, cache_read, cache_creation} = tokens(subject, model, is_embedding)

    base = %{
      id: Ecto.UUID.generate(),
      inserted_at: inserted_at,
      group_member_id: if(subject.kind == :member, do: subject.id),
      service_id: if(subject.kind == :service, do: subject.id),
      subject_type: if(subject.kind == :member, do: "user", else: "service"),
      provider_id: offer && offer.provider_id,
      model_provider_id: route && route.id,
      provider_model_id: offer && offer.id,
      credential_id: api_key && api_key.id,
      model_id: model && model.id,
      model_requested: model_name,
      model_responded: offer && offer.upstream_model,
      agent_type: agent_type,
      client_agent: client_agent,
      status_code: 200,
      provider_status_code: nil,
      error_reason: nil,
      error_message: nil,
      prompt_tokens: prompt,
      completion_tokens: completion,
      cache_read_tokens: cache_read,
      cache_creation_tokens: cache_creation,
      provider_cost_usd: Decimal.new(0),
      latency_ms: nil,
      ttft_ms: nil,
      streaming: not is_embedding and :rand.uniform() < subject.streaming_ratio,
      request_type: if(is_embedding, do: "embedding", else: "chat"),
      think: false,
      effort: nil,
      api_key_prefix: subject.prefix,
      session_id: session_id(subject, inserted_at, is_embedding),
      credential_name: credential_name(api_key),
      provider_key_prefix: provider_key_prefix(api_key),
      credit_topup_id: credit_topup_for(subject, inserted_at)
    }

    {think, effort} = think_flags(model_name, is_embedding)
    base = %{base | think: think, effort: effort}

    case outcome do
      :ok -> success_row(base, offer, is_embedding)
      :fallback -> fallback_row(base, is_embedding)
      :gate_rate_limited -> gate_error(base, 429, "rate_limited", nil)
      :gate_budget -> gate_error(base, 402, "budget_exceeded", nil)
      :client_bad_request -> gate_error(base, 400, "bad_request", nil)
      :client_not_found -> gate_error(base, 404, "model_not_found", nil)
      :no_available_provider -> gate_error(base, 503, "no_available_provider", nil)
      :provider_rate_limited -> provider_error(base, 429, "provider_rate_limited", 429)
      :provider_overloaded -> provider_error(base, 503, "provider_overloaded", 503)
      :provider_timeout -> provider_error(base, 504, "timeout", nil)
      :provider_auth -> provider_error(base, 401, "provider_auth_error", 401)
      :all_providers_down -> provider_error(base, 503, "all_providers_down", 503)
    end
  end

  defp success_row(base, offer, is_embedding) do
    {latency, ttft} = latency_for(base, is_embedding)

    %{
      base
      | provider_cost_usd: cost_for(base, offer),
        latency_ms: latency,
        ttft_ms: ttft
    }
  end

  # Fallback: el cliente vio 200, pero el proveedor de la primera ruta falló y
  # el gateway reintentó contra otra credencial (la UI lo marca con el badge
  # "fallback" y conserva el status del upstream).
  defp fallback_row(base, is_embedding) do
    {latency, ttft} = latency_for(base, is_embedding)

    upstream = pick_weighted([{"rate limit", 3}, {"service overloaded", 2}])

    %{
      base
      | provider_cost_usd: Decimal.new(0),
        latency_ms: latency + 900,
        ttft_ms: ttft,
        provider_status_code: pick_weighted([{429, 3}, {503, 3}, {500, 2}, {502, 2}]),
        error_reason:
          pick_weighted([
            {"provider_rate_limited", 2},
            {"provider_overloaded", 3},
            {"provider_gateway_error", 2}
          ]),
        error_message: "upstream #{upstream} — recuperado por fallback"
    }
  end

  # Error de gate: nunca se contactó a un proveedor.
  defp gate_error(base, status, reason, provider_status) do
    base
    |> reset_tokens()
    |> Map.merge(%{
      status_code: status,
      provider_status_code: provider_status,
      error_reason: reason,
      error_message: error_message(reason),
      latency_ms: :rand.uniform(90),
      ttft_ms: nil,
      provider_cost_usd: Decimal.new(0)
    })
    |> clear_route(reason)
  end

  defp provider_error(base, status, reason, provider_status) do
    base
    |> reset_tokens()
    |> Map.merge(%{
      status_code: status,
      provider_status_code: provider_status,
      error_reason: reason,
      error_message: error_message(reason),
      latency_ms: :rand.uniform(4_000) + 400,
      ttft_ms: nil,
      provider_cost_usd: Decimal.new(0)
    })
  end

  defp reset_tokens(base) do
    %{
      base
      | prompt_tokens: 0,
        completion_tokens: 0,
        cache_read_tokens: 0,
        cache_creation_tokens: 0
    }
  end

  # Un fallo que no llegó a tocar proveedor no deja rastro de routing.
  defp clear_route(base, reason)
       when reason in ["no_available_provider", "model_not_found", "bad_request"] do
    %{
      base
      | provider_id: nil,
        model_provider_id: nil,
        credential_id: nil,
        credential_name: nil,
        provider_key_prefix: nil,
        model_responded: nil
    }
  end

  defp clear_route(base, _reason), do: base

  defp error_message("rate_limited"), do: "Rate limit exceeded, retry in 12ms"
  defp error_message("budget_exceeded"), do: "Credit exhausted"
  defp error_message("bad_request"), do: "missing required field 'messages'"
  defp error_message("model_not_found"), do: "Model not found or not accessible"
  defp error_message("provider_rate_limited"), do: "429 upstream: rate limit reached"
  defp error_message("provider_overloaded"), do: "503 upstream: model overloaded, try again later"
  defp error_message("timeout"), do: "provider read timeout after 60000ms"
  defp error_message("provider_auth_error"), do: "401 upstream: invalid api key"
  defp error_message("no_available_provider"), do: "All providers are currently unavailable"
  defp error_message("all_providers_down"), do: "All providers failed"
  defp error_message(_), do: nil

  # ---------------------------------------------------------------------------
  # Tokens, costo y latencia
  # ---------------------------------------------------------------------------

  defp tokens(subject, _model, true) do
    # Embeddings: prompt-only.
    prompt = max(80, round(subject.prompt * 0.12 * (0.4 + :rand.uniform())))
    {prompt, 0, 0, 0}
  end

  defp tokens(subject, model, false) do
    cache_enabled? = model != nil and model.prompt_cache_enabled

    prompt =
      subject.prompt
      |> Kernel.*(0.35 + :rand.uniform() * 1.5)
      |> round()
      |> max(120)

    completion =
      subject.completion
      |> Kernel.*(0.3 + :rand.uniform() * 2.2)
      |> round()
      |> max(20)

    # Turnos de agente (claude-code/cursor/codex) reenvían la conversación:
    # la tasa de aciertos de caché es alta.
    cache_read =
      if cache_enabled? and :rand.uniform() < 0.62 do
        round(prompt * (0.35 + :rand.uniform() * 0.5))
      else
        0
      end

    cache_creation =
      if cache_enabled? and :rand.uniform() < 0.22 do
        round(prompt * (0.2 + :rand.uniform() * 0.4))
      else
        0
      end

    {prompt, completion, cache_read, cache_creation}
  end

  defp think_flags(_model_name, true), do: {false, nil}

  defp think_flags(model_name, false) do
    reasoning? =
      String.contains?(model_name, [
        "opus",
        "sonnet",
        "gpt-5",
        "gemini",
        "grok",
        "glm",
        "kimi",
        "qwen3"
      ])

    cond do
      not reasoning? -> {false, nil}
      :rand.uniform() < 0.42 -> {true, pick_weighted([{"low", 4}, {"medium", 5}, {"high", 3}])}
      :rand.uniform() < 0.3 -> {false, pick_weighted([{"none", 2}, {"minimal", 1}])}
      true -> {false, nil}
    end
  end

  defp latency_for(_base, true) do
    {:rand.uniform(700) + 120, nil}
  end

  defp latency_for(base, false) do
    completion = max(base.completion_tokens, 1)

    # 25–90 tokens/s: throughput realista de un modelo grande detrás de una
    # gateway con cola.
    tps = 25 + :rand.uniform() * 65
    generation = round(completion / tps * 1_000)
    ttft = round(280 + :rand.uniform() * 1_400 + if(base.think, do: 2_200, else: 0))

    {ttft + generation, ttft}
  end

  # Costo "reportado por el upstream": fórmula de 3 términos sobre la tabla de
  # precios con una varianza de ±12%. ~0.2% de las filas quedan en $0 a
  # propósito, para poder probar el backfill de precios manuales.
  defp cost_for(_base, nil), do: Decimal.new(0)

  defp cost_for(base, offer) do
    with {input, output, cache} when not is_nil(input) <-
           Map.get(@pricing, offer.upstream_model),
         false <- :rand.uniform(1_000) <= 2 do
      non_cached = max(base.prompt_tokens - base.cache_read_tokens, 0)

      tokens_cost =
        non_cached * input + base.cache_read_tokens * cache + base.completion_tokens * output

      tokens_cost
      |> Kernel.*(0.88 + :rand.uniform() * 0.24)
      |> round()
      |> Decimal.new()
      |> Decimal.div(Decimal.new(1_000_000))
    else
      _ -> Decimal.new(0)
    end
  end

  # ---------------------------------------------------------------------------
  # Detalles
  # ---------------------------------------------------------------------------

  defp credential_name(nil), do: nil
  defp credential_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp credential_name(_credential), do: "default"

  defp provider_key_prefix(nil), do: nil

  defp provider_key_prefix(%{api_key_encrypted: key}) when is_binary(key) and byte_size(key) > 4,
    do: String.slice(key, -4, 4)

  defp provider_key_prefix(_credential), do: nil

  # Sesiones de conversación: pocas por sujeto y día (afinidad de caché), como
  # se ven en la vida real — una conversación larga son muchos turnos.
  defp session_id(_subject, _inserted_at, true), do: nil

  defp session_id(subject, inserted_at, false) do
    if :rand.uniform() < 0.78 do
      day = DateTime.to_date(inserted_at) |> Date.to_string()
      bucket = div(inserted_at.hour, 3)
      "conv-#{String.slice(to_string(subject.id), 0, 8)}-#{day}-#{bucket}"
    end
  end

  # Débito de crédito: el top-up del sujeto cubre parte del gasto (el límite
  # mensual agotado se drena primero contra él). Se atribuye a los logs para que
  # la página de top-ups muestre consumo real: Luis agotado, Ana parcial.
  defp credit_topup_for(subject, inserted_at) do
    today = Date.utc_today()
    in_current_month? = DateTime.compare(inserted_at, month_start()) != :lt

    cond do
      is_nil(subject.topup_id) ->
        nil

      subject.slug == "luis" ->
        if Date.diff(today, DateTime.to_date(inserted_at)) <= 9 do
          subject.topup_id
        else
          nil
        end

      subject.slug == "ana" and in_current_month? and :rand.uniform() < 0.35 ->
        subject.topup_id

      true ->
        nil
    end
  end

  defp month_start do
    today = Date.utc_today()
    DateTime.new!(Date.new!(today.year, today.month, 1), ~T[00:00:00], "Etc/UTC")
  end

  # ---------------------------------------------------------------------------
  # Inserción, rollup, cachés
  # ---------------------------------------------------------------------------

  defp insert_logs(rows) do
    count =
      rows
      |> Enum.chunk_every(@batch_size)
      |> Enum.reduce(0, fn chunk, acc ->
        {count, _} = Repo.insert_all(RequestLog, chunk)
        acc + count
      end)

    IO.puts("· insert: #{count} request_logs (lotes de #{@batch_size})")
  end

  defp rebuild_rollup do
    from = DateTime.new!(Date.add(Date.utc_today(), -@days), ~T[00:00:00], "Etc/UTC")
    to = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, %{days: days, rows: rows}} = HourlyAggregate.backfill(from, to)
    IO.puts("· rollup: #{rows} buckets en #{days} días (request_metrics_hourly)")
  end

  # Las cachés ETS guardan sujetos que el wipe acaba de borrar; sin esto las
  # primeras pantallas podrían resolver auth/límites contra datos viejos.
  defp invalidate_caches do
    Tokengate.Accounts.ApiKeyCache.invalidate_all()
    Tokengate.Routing.Cache.invalidate_all()
    :ok
  end

  # ---------------------------------------------------------------------------
  # Reporte
  # ---------------------------------------------------------------------------

  defp print_report(ctx) do
    summary = Logs.cost_summary()
    today = Logs.today_summary("America/Merida")

    top_models =
      Repo.all(
        from(rl in RequestLog,
          where:
            rl.inserted_at >=
              ^DateTime.new!(Date.add(Date.utc_today(), -30), ~T[00:00:00], "Etc/UTC"),
          group_by: rl.model_requested,
          order_by: [desc: count(rl.id)],
          limit: 5,
          select: {rl.model_requested, count(rl.id)}
        )
      )

    errors = Repo.one(from(rl in RequestLog, where: rl.status_code >= 400, select: count(rl.id)))

    IO.puts("""

    --- Resumen del dataset ---
    · requests: #{summary.request_count}
    · costo real: $#{Decimal.round(summary.total_cost_usd, 2)}
    · tokens: #{summary.total_prompt_tokens} prompt / #{summary.total_completion_tokens} completion
    · hoy (UTC): #{today.requests_total} requests · $#{Decimal.round(today.cost_usd, 2)}
    · top modelos: #{Enum.map_join(top_models, ", ", fn {m, c} -> "#{m} (#{c})" end)}
    · filas con error: #{errors}

    --- API keys demo ---
    """)

    Enum.each(ctx.org.members, fn entry ->
      if entry.token do
        IO.puts("· #{entry.user.email} · #{entry.group.name}: #{entry.token}")
      else
        IO.puts("· #{entry.user.email} · #{entry.group.name}: usa su key existente del dashboard")
      end
    end)

    Enum.each(ctx.org.services, fn entry ->
      IO.puts("· #{entry.service.name} (service): #{entry.token}")
    end)

    IO.puts("""

    --- Puntos de prueba ---
    · /dashboard                 → consumo personal del mes (la membresía demo del admin)
    · /stats/*                   → overview, modelos, perfiles, servicios, usuarios, proveedores
    · /operations/monitoring     → #{summary.request_count} logs con filtros de agente / estado / streaming / error
    · /budget/profiles           → perfiles de límites: techos, un ilimitado (Data Lab) y uno agotado (Contractors)
    · /budget/topups             → top-up activo (Ana, docs-rag), agotado (Luis) y vencido (Iván, archivado)
    · /calculator                → real vs estimado por modelo (hay logs con costo $0 para el backfill)
    · /catalog/providers         → 2 proveedores custom, API key en error y API key deshabilitada
    · /budget/profiles/:id       → membresías, extras, suspensión de Bruno y servicios supervisados
    · /operations/observability  → 2 webhooks OTLP (Datadog / Grafana)
    · /catalog/labs              → lab custom "Acme Research" sobre el catálogo de models.dev

    Contraseña de todos los usuarios demo: #{@password}
    Los webhooks apuntan a hosts internos de ejemplo: el envío real NO ocurre.
    """)
  end
end

Tokengate.DemoSeeds.run()
