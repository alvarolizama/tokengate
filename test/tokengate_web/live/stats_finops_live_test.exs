defmodule TokengateWeb.StatsFinopsLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "finops-#{u}@example.com",
        name: "Finops #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp seed_finops_fixture do
    u = unique()
    %{user: user_a} = register("user")
    %{user: user_b} = register("user")

    {:ok, group} = Accounts.create_group(%{name: "finops-grp-#{u}"})
    {:ok, member_a} = Accounts.create_group_member(%{user_id: user_a.id, group_id: group.id})
    {:ok, member_b} = Accounts.create_group_member(%{user_id: user_b.id, group_id: group.id})

    {:ok, service} = Accounts.create_service(%{name: "finops-svc-#{u}"})

    {:ok, provider} =
      Providers.create_provider(%{
        name: "finops-prov-#{u}",
        base_url: "http://localhost:1"
      })

    {:ok, model_chat} =
      Providers.create_model(%{
        name: "finops-chat-#{u}",
        context_window: 128_000
      })

    {:ok, model_embed} =
      Providers.create_model(%{
        name: "finops-embed-#{u}",
        context_window: 8_192
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # User A: chat with thinking + cache read
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: user_a.id,
        group_member_id: member_a.id,
        provider_id: provider.id,
        model_id: model_chat.id,
        model_requested: model_chat.name,
        model_responded: model_chat.name,
        request_type: "chat",
        status_code: 200,
        prompt_tokens: 1000,
        completion_tokens: 500,
        cache_read_tokens: 400,
        think: true,
        effort_applied: "high",
        provider_cost_usd: Decimal.new("1.2000"),
        latency_ms: 800,
        inserted_at: now
      })

    # User B: cheap local cache hit ($0)
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: user_b.id,
        group_member_id: member_b.id,
        provider_id: provider.id,
        model_id: model_chat.id,
        model_requested: model_chat.name,
        request_type: "chat",
        status_code: 200,
        cache_hit: true,
        prompt_tokens: 0,
        completion_tokens: 0,
        provider_cost_usd: Decimal.new("0"),
        latency_ms: 0,
        inserted_at: now
      })

    # Service: embeddings + 1 failed chat error
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
        model_id: model_embed.id,
        model_requested: model_embed.name,
        request_type: "embeddings",
        status_code: 200,
        prompt_tokens: 2000,
        completion_tokens: 0,
        provider_cost_usd: Decimal.new("0.0500"),
        latency_ms: 60,
        inserted_at: now
      })

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
        model_id: model_chat.id,
        model_requested: model_chat.name,
        request_type: "chat",
        status_code: 502,
        prompt_tokens: 300,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.1500"),
        latency_ms: 150,
        inserted_at: now
      })

    %{user_a: user_a, user_b: user_b, service: service, group: group, model_chat: model_chat}
  end

  test "non-admin cannot access /stats/finops", %{conn: conn} do
    %{user: plain, password: password} = register("user")
    conn = login(conn, plain, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats/finops")
  end

  test "FinOps separa Usuarios vs Servicios, anatomía, capacidades, scatter y toggles", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")

    %{user_a: user_a, user_b: user_b, service: service, model_chat: model} =
      seed_finops_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week")
    _ = render_async(view)

    assert has_element?(view, "#nav-finops.btn-primary")
    assert has_element?(view, "#finops-stats")
    assert has_element?(view, "#csv-finops")

    # Twin scorecards & proportion bars
    assert has_element?(view, "#finops-proportion-spend")
    assert has_element?(view, "#finops-proportion-requests")
    assert has_element?(view, "#finops-users-card", "$1.2000")
    assert has_element?(view, "#finops-services-card", "$0.2000")

    # Trend chart & metric toggles
    assert has_element?(view, "#finops-trend-chart")
    assert has_element?(view, "#finops-trend-chart-metric-toggle")

    view
    |> element("#finops-trend-chart-metric-toggle button[phx-value-metric='cpr']")
    |> render_click()

    assert has_element?(
             view,
             "#finops-trend-chart-metric-toggle button.btn-primary[phx-value-metric='cpr']"
           )

    # Spend & waste anatomy + local cache + capability breakdown
    assert has_element?(view, "#finops-anatomy-bar")
    assert has_element?(view, "#finops-anatomy-pill-local", "1")
    assert has_element?(view, "#finops-capabilities-chat")
    assert has_element?(view, "#finops-capabilities-embeddings")

    # Scatter plot Y toggle (cpr -> cache) & Top 5 Users/Services tables
    assert has_element?(view, "#finops-scatter-plot")

    # Cruz centrada en el área dibujada, esquina sombreada anclada al centro y
    # marquitas en los ejes para la mediana de cada grupo (sin líneas cruzando).
    assert has_element?(view, "#finops-scatter-cross-x")
    assert has_element?(view, "#finops-scatter-cross-y")
    assert has_element?(view, "#finops-scatter-quadrant")
    assert has_element?(view, "#finops-scatter-tick-x-user")
    assert has_element?(view, "#finops-scatter-tick-y-user")
    assert has_element?(view, "#finops-scatter-tick-x-service")
    assert has_element?(view, "#finops-scatter-tick-y-service")
    assert has_element?(view, "#finops-scatter-cheapest-empty")

    # Una sola tarjeta al pie: cómo leer los mapas, sin tabla ni párrafos.
    assert has_element?(view, "#finops-legend")
    assert has_element?(view, "#finops-legend", "Mediana")

    # La leyenda va al final de la página, después de las tablas y capacidades.
    html = render(view)
    {capabilities_pos, _} = :binary.match(html, ~s(id="finops-capabilities"))
    {legend_pos, _} = :binary.match(html, ~s(id="finops-legend"))
    assert legend_pos > capabilities_pos
    # El sujeto 100% caché local ($0) no desaparece: baja a la tira de no
    # facturables con sus requests ahorradas.
    assert has_element?(view, "#finops-scatter-cache-only")

    # Mapa de modelos/proveedores: mismo componente, con su propio toggle de
    # entidad y el eje de razonamiento (costo unitario ↔ % de thinking tax).
    assert has_element?(view, "#finops-entity-scatter-plot")
    assert has_element?(view, "#finops-entity-scatter-entity-toggle")
    assert has_element?(view, "#finops-entity-scatter-metric-toggle")

    view
    |> element("#finops-entity-scatter-entity-toggle button[phx-value-entity='providers']")
    |> render_click()

    assert has_element?(
             view,
             "#finops-entity-scatter-entity-toggle button.btn-primary[phx-value-entity='providers']"
           )

    view
    |> element("#finops-entity-scatter-metric-toggle button[phx-value-metric='think']")
    |> render_click()

    assert has_element?(
             view,
             "#finops-entity-scatter-metric-toggle button.btn-primary[phx-value-metric='think']"
           )

    # El eje de razonamiento se rotula en %, no en dólares.
    assert has_element?(view, "#finops-entity-scatter-plot text", "100%")
    refute has_element?(view, "#finops-entity-scatter-plot text", "$100")

    # Filtros: la URL manda. Al filtrar por modelo/uso, la página se recarga
    # sólo con ese recorte y el chip lo declara.
    view
    |> element("#finops-filter-form")
    |> render_change(%{"model_id" => model.id})

    assert_patch(view, ~p"/stats/finops?period=week&model_id=#{model.id}")
    _ = render_async(view)

    # El selector de período tiene que conservar el filtro y seguir siendo una
    # URL válida: antes armaba `/stats/finops&model_id=…?period=…` (404).
    assert has_element?(
             view,
             "#period-today[href='/stats/finops?period=today&model_id=#{model.id}']"
           )

    assert has_element?(view, "#finops-filter-active")
    assert has_element?(view, "#finops-chip-model", model.name)
    assert has_element?(view, "#finops-filter-clear")

    # Reconciliación explícita: servido ≠ real cuando hubo clasificador.
    assert has_element?(view, "#finops-real-spend", "router")

    # Sin filtros: la página vuelve al agregado del período.
    view |> element("#finops-filter-clear") |> render_click()
    assert_patch(view, ~p"/stats/finops?period=week")

    view
    |> element("#finops-scatter-metric-toggle button[phx-value-metric='cache']")
    |> render_click()

    assert has_element?(
             view,
             "#finops-scatter-metric-toggle button.btn-primary[phx-value-metric='cache']"
           )

    assert has_element?(view, "#finops-top-users", user_a.email)
    assert has_element?(view, "#finops-top-users", user_b.email)
    assert has_element?(view, "#finops-top-services", service.name)

    # Period selector stays on /stats/finops (does not jump to /stats/overview)
    view
    |> element("#period-30d")
    |> render_click()

    assert_patch(view, ~p"/stats/finops?period=30d")
  end

  test "FinOps compara Usuarios vs Servicios métrica por métrica, con su diferencia", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    seed_finops_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week")
    _ = render_async(view)

    assert has_element?(view, "#finops-compare-table")

    # Usuarios: $1.20 en 2 requests ($0.60 c/u) · Servicios: $0.20 en 2
    # ($0.10 c/u). La diferencia va con signo (usuarios − servicios) y las dos
    # frases dicen quién gasta cuántas veces el otro, sin comparar de memoria.
    assert has_element?(view, "#finops-compare-cost", "$1.2000")
    assert has_element?(view, "#finops-compare-cost", "$0.2000")
    assert has_element?(view, "#finops-compare-cost", "+$1.0000")
    assert has_element?(view, "#finops-compare-cpr", "+$0.5000")

    assert has_element?(
             view,
             "#finops-compare-gap",
             "Los usuarios gastan 6.0× lo que los servicios."
           )

    assert has_element?(
             view,
             "#finops-compare-gap",
             "Los usuarios cuestan 6.0× más por request."
           )
  end

  test "FinOps abre con la vista del CEO: gasto, su cambio y dónde se reparte", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    %{service: service, model_chat: model} = seed_finops_fixture()

    # El periodo anterior tuvo un solo gasto, de un servicio: es la base de
    # los deltas (hoy $1.40 contra $0.70).
    prev = Tokengate.Periods.previous_period_bounds("week", "UTC")
    mid = DateTime.from_unix!(div(DateTime.to_unix(prev.from) + DateTime.to_unix(prev.to), 2))

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        model_id: model.id,
        model_requested: model.name,
        request_type: "chat",
        status_code: 200,
        prompt_tokens: 500,
        completion_tokens: 100,
        provider_cost_usd: Decimal.new("0.7000"),
        inserted_at: mid
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week")
    _ = render_async(view)

    assert has_element?(view, "#finops-kpi-spend", "$1.4000")
    assert has_element?(view, "#finops-kpi-spend", "+100.0%")
    # $0.70 por request antes, $0.35 ahora.
    assert has_element?(view, "#finops-kpi-cpr", "-50.0%")
    # Los usuarios pagan el 85.7% del gasto, contra 0% en el periodo anterior.
    assert has_element?(view, "#finops-kpi-users-share", "+85.7 pp")

    assert has_element?(view, "#finops-takeaway-spend", "$1.4000")
    assert has_element?(view, "#finops-takeaway-where", model.name)
    assert has_element?(view, "#finops-by-model-row-1", model.name)
    assert has_element?(view, "#finops-top-services-row-1", service.name)

    # Cada barra lleva su cambio: el modelo pasó de $0.70 a $1.35 (+$0.65).
    assert has_element?(view, "#finops-by-model-row-1", "+92.9%")
    assert has_element?(view, "#finops-movers-row-1", "+$0.6500")
    assert has_element?(view, "#finops-takeaway-growth", model.name)

    # El nombre filtra la página dentro de FinOps; el ícono abre el detalle.
    assert has_element?(
             view,
             "#finops-by-model-row-1 a[href='/stats/finops?period=week&model_id=#{model.id}']"
           )

    assert has_element?(
             view,
             "#finops-by-model-row-1 a[href='/stats/models/#{model.id}?period=week']"
           )

    # Sin un servicio seleccionado no hay reparto por API key.
    refute has_element?(view, "#finops-service-keys")
  end

  test "FinOps reparte el gasto de un servicio entre sus API keys", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{service: service, model_chat: model} = seed_finops_fixture()

    {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    {:ok, key} =
      Accounts.create_api_key(%{
        "subject_type" => "service",
        "service_id" => service.id,
        "key_hash" => key_hash,
        "key_prefix" => key_prefix,
        "status" => "active"
      })

    # El fixture deja $0.20 del servicio sin API key; esta key agrega $0.30.
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        api_key_id: key.id,
        model_id: model.id,
        model_requested: model.name,
        request_type: "chat",
        status_code: 200,
        prompt_tokens: 500,
        completion_tokens: 100,
        provider_cost_usd: Decimal.new("0.3000")
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week&service_id=#{service.id}")
    _ = render_async(view)

    assert has_element?(view, "#finops-service-keys")
    assert has_element?(view, "#finops-service-keys-row-1", "$0.3000")
    assert has_element?(view, "#finops-service-keys-row-2", "$0.2000")
    # El CSV se lleva los filtros de la página.
    assert has_element?(
             view,
             "#csv-finops[href='/stats/export?type=finops&period=week&service_id=#{service.id}']"
           )
  end

  test "listado Users mantiene Share del periodo real al filtrar por búsqueda", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{user_a: user_a, user_b: user_b} = seed_finops_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/users?period=week")
    _ = render_async(view)

    assert has_element?(view, "#user-table")
    assert has_element?(view, "#bd-user-#{user_a.id}")
    assert has_element?(view, "#bd-user-#{user_b.id}")

    # Filter to user_b ($0.00 cost out of $1.2000 total) — Share must remain 0%, not 100%
    view
    |> element("#user-list-search-form")
    |> render_change(%{"value" => user_b.email})

    assert has_element?(view, "#bd-user-#{user_b.id}")
    refute has_element?(view, "#bd-user-#{user_a.id}")
    assert has_element?(view, "#bd-user-#{user_b.id}", "0%")
  end

  # ── Exposición sin precio (cobertura de coste) ──────────────────────────

  # Los mismos cubos que el hub: 1 de pago + 1 gratis + 2 sin precio +
  # 1 legado $0 (que entra en gratis) = 5 requests del período.
  defp coverage_log(member, provider, model, opts) do
    {:ok, _} =
      Logs.log_request(
        Map.merge(
          %{
            group_member_id: member.id,
            provider_id: provider.id,
            model_id: model.id,
            model_requested: model.name,
            model_responded: model.name,
            status_code: 200,
            prompt_tokens: Map.get(opts, :prompt_tokens, 10),
            completion_tokens: Map.get(opts, :completion_tokens, 5),
            provider_cost_usd: Map.get(opts, :cost, "0"),
            cost_source: Map.get(opts, :cost_source),
            latency_ms: 15,
            streaming: false,
            inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
          },
          Map.drop(opts, [:prompt_tokens, :completion_tokens, :cost, :cost_source])
        )
      )

    :ok
  end

  describe "bloque de exposición sin precio en FinOps" do
    test "la misma cobertura que el hub, con la proporción a la vista", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      {:ok, group} = Accounts.create_group(%{name: "finops-cov-#{unique()}"})

      {:ok, owner} =
        Accounts.register_user(%{
          email: "finops-cov-#{unique()}@example.com",
          name: "FinOps Cov #{unique()}",
          password: "ValidPassword123"
        })

      {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

      {:ok, provider} =
        Providers.create_provider(%{
          name: "finops-cov-prov-#{unique()}",
          base_url: "http://localhost:1"
        })

      {:ok, model} =
        Providers.create_model(%{name: "finops-cov-#{unique()}", context_window: 128_000})

      coverage_log(member, provider, model, %{cost: "0.005", cost_source: "upstream"})
      coverage_log(member, provider, model, %{cost: "0", cost_source: "manual"})
      coverage_log(member, provider, model, %{cost: "0", cost_source: "unpriced"})
      coverage_log(member, provider, model, %{cost: "0", cost_source: "unpriced"})
      # Legado: fila $0 sin `cost_source` — entra en gratis.
      coverage_log(member, provider, model, %{cost: "0"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week")
      _ = render_async(view)

      assert has_element?(view, "#finops-cost-exposure")
      assert has_element?(view, "#finops-cost-exposure", "Cobertura de coste")

      # Con precio conocido (de pago o gratis —el legado cuenta como gratis—)
      # = 3 de 5 · 60.0%
      assert has_element?(view, "#finops-cost-exposure", "Con precio conocido (de pago o gratis)")
      assert has_element?(view, "#finops-cost-exposure", "3 de 5 · 60.0%")
      assert has_element?(view, "#finops-coverage-blind")

      # El desglose a mano: 2 sin precio, y la leyenda compra/venta:
      # 1 de pago, 2 gratis (el legado entra en gratis).
      assert has_element?(view, "#finops-cost-exposure", "2 sin precio")
      assert has_element?(view, "#finops-cost-exposure", "1 de pago")
      assert has_element?(view, "#finops-cost-exposure", "2 gratis")

      # Concreta: 40.0% del período corrió sin precio.
      assert has_element?(
               view,
               "#finops-cost-exposure",
               "40.0% de los requests del período corrió sin precio para facturar."
             )

      assert has_element?(view, "#finops-coverage-tokens", "75 tokens totales")
      assert has_element?(view, "#finops-coverage-tokens-paid", "15 de pago (20.0%)")
      assert has_element?(view, "#finops-coverage-tokens-free", "30 gratis (40.0%)")
      assert has_element?(view, "#finops-coverage-tokens-unpriced", "30 sin precio (40.0%)")
    end

    test "sin exposición muestra que todo tiene precio conocido", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      {:ok, group} = Accounts.create_group(%{name: "finops-clean-#{unique()}"})

      {:ok, owner} =
        Accounts.register_user(%{
          email: "finops-clean-#{unique()}@example.com",
          name: "FinOps Clean #{unique()}",
          password: "ValidPassword123"
        })

      {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

      {:ok, provider} =
        Providers.create_provider(%{
          name: "finops-clean-prov-#{unique()}",
          base_url: "http://localhost:1"
        })

      {:ok, model} =
        Providers.create_model(%{name: "finops-clean-#{unique()}", context_window: 128_000})

      coverage_log(member, provider, model, %{cost: "0.005", cost_source: "upstream"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/finops?period=week")
      _ = render_async(view)

      assert has_element?(view, "#finops-cost-exposure")

      assert has_element?(
               view,
               "#finops-cost-exposure",
               "Todo request de pago o gratis llevaba un precio conocido."
             )
    end
  end
end
