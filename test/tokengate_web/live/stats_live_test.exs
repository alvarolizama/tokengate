defmodule TokengateWeb.StatsLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Periods, Providers}
  alias Tokengate.Logs.Inflight
  alias TokengateWeb.StatsHelpers, as: Stats

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "stats-#{u}@example.com",
        name: "Stats #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    # Este archivo afirma textos en español; el idioma por defecto de la UI es
    # inglés, así que el usuario arranca en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  # Stats data now loads in an async task (assign_async), so tests must wait
  # for the async result to land before asserting on data-driven markup.
  # `:sys.get_state/1` syncs with the LiveView process (it processes all
  # pending messages first), so one call after `render/1` is usually enough;
  # the tiny sleep gives the supervised async task a chance to finish when
  # the DB is under load.
  defp wait_stats_loaded(view, attempts \\ 200)

  defp wait_stats_loaded(view, attempts) when attempts > 0 do
    state = :sys.get_state(view.pid)

    case get_in(state, [Access.key(:socket), Access.key(:assigns), Access.key(:stats_loading)]) do
      false ->
        view

      _other ->
        Process.sleep(10)
        wait_stats_loaded(view, attempts - 1)
    end
  end

  defp wait_stats_loaded(_view, 0), do: raise("stats async data never loaded")

  # El Resumen recarga sus contadores en una tarea async propia (`:stats_counters`),
  # independiente de la parte estructural: espera a que el costo del período
  # deje de ser el anterior y devuelve los assigns ya actualizados.
  defp wait_counters_changed(view, previous_cost, attempts \\ 400)

  defp wait_counters_changed(view, previous_cost, attempts) when attempts > 0 do
    assigns = :sys.get_state(view.pid).socket.assigns

    if Decimal.equal?(assigns.metrics.cost_usd, previous_cost) do
      Process.sleep(10)
      wait_counters_changed(view, previous_cost, attempts - 1)
    else
      assigns
    end
  end

  defp wait_counters_changed(_view, _previous_cost, 0),
    do: raise("stats counters never reloaded")

  # El Resumen carga sus contadores (KPIs y deltas) en una tarea async propia.
  # `prev_metrics` sólo existe cuando esa mitad llegó — el wipe de la parte
  # estructural lo conserva — así que es la señal para sincronizar los tests
  # que miran `metrics`.
  defp wait_counters_loaded(view, attempts \\ 400)

  defp wait_counters_loaded(view, attempts) when attempts > 0 do
    assigns = :sys.get_state(view.pid).socket.assigns

    if assigns[:prev_metrics] do
      view
    else
      Process.sleep(10)
      wait_counters_loaded(view, attempts - 1)
    end
  end

  defp wait_counters_loaded(_view, 0), do: raise("stats counters never loaded")

  # Suma `n` requests extra al sujeto del fixture. `latency_ms` decides the
  # provider/model ranking (score = reliability + speed), which needs at least
  # 10 requests to be scored at all; the cost of each extra log also feeds the
  # consumption-ordered tables.
  defp log_extra(fixture, n, latency_ms \\ 42)

  defp log_extra(%{member: member, provider: provider, model: model}, n, latency_ms)
       when n > 0 do
    Enum.each(1..n//1, fn _ ->
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: model.id,
          model_requested: model.name,
          agent_type: "api",
          status_code: 200,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: "0.005",
          latency_ms: latency_ms,
          streaming: false,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })
    end)

    :ok
  end

  defp log_extra(_fixture, _n, _latency_ms), do: :ok

  # Suma `n` filas al desglose del detalle de un proveedor o de un modelo:
  # `:models` crea modelos nuevos servidos por el MISMO proveedor del fixture,
  # `:providers` despliegues nuevos (proveedor + credencial + modelo del
  # proveedor) sirviendo el MISMO modelo — el desglose agrupa por despliegue,
  # no por proveedor. Sirve para llenar una tabla del detalle más allá de la
  # primera página.
  defp extra_breakdown_rows(%{member: member, provider: provider}, :models, n) do
    Enum.each(1..n//1, fn _ ->
      {:ok, model} =
        Providers.create_model(%{name: "model-extra-#{unique()}", context_window: 128_000})

      log_serving(member, provider, model)
    end)

    :ok
  end

  defp extra_breakdown_rows(%{provider: provider, model: model}, :users, n) do
    Enum.each(1..n//1, fn _ ->
      u = unique()

      {:ok, user} =
        Accounts.register_user(%{
          email: "stats-extra-#{u}@example.com",
          name: "Extra #{u}",
          password: "password-secret-#{u}1"
        })

      # Cada usuario extra necesita su PROPIA sub: un usuario vive en una sola.
      {:ok, group} = Accounts.create_group(%{name: "User Sub #{u}"})

      {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
      log_serving(member, provider, model)
    end)

    :ok
  end

  defp extra_breakdown_rows(%{provider: provider, model: model}, :groups, n) do
    Enum.each(1..n//1, fn _ ->
      u = unique()
      {:ok, group} = Accounts.create_group(%{name: "Stats Extra #{u}"})

      {:ok, user} =
        Accounts.register_user(%{
          email: "stats-group-owner-#{u}@example.com",
          name: "Group Owner #{u}",
          password: "password-secret-#{u}1"
        })

      {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
      log_serving(member, provider, model)
    end)

    :ok
  end

  defp extra_breakdown_rows(%{provider: provider, model: model}, :services, n) do
    Enum.each(1..n//1, fn _ ->
      {:ok, service} = Accounts.create_service(%{name: "svc-extra-#{unique()}"})
      log_for_service(service, provider, model)
    end)

    :ok
  end

  defp extra_breakdown_rows(%{provider: provider, service: service}, :service_models, n) do
    Enum.each(1..n//1, fn _ ->
      {:ok, model} =
        Providers.create_model(%{name: "model-extra-#{unique()}", context_window: 128_000})

      log_for_service(service, provider, model)
    end)

    :ok
  end

  defp extra_breakdown_rows(%{member: member, model: model}, :providers, n) do
    Enum.each(1..n//1, fn _ ->
      u = unique()

      {:ok, provider} =
        Providers.create_provider(%{name: "Prov Extra #{u}", base_url: "http://localhost:1"})

      {:ok, api_key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          api_key_encrypted: "sk-#{u}",
          status: "active"
        })

      {:ok, offer} =
        Providers.create_provider_model(
          %{
            provider_id: provider.id,
            upstream_model: "model-extra-#{u}",
            pricing_unit: "per_1m_tokens",
            use_default_api_key: false
          },
          [api_key.id]
        )

      {:ok, route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: offer.id,
          priority: 1,
          enabled: true
        })

      log_serving(member, provider, model, route.id)
    end)

    :ok
  end

  defp log_serving(member, provider, model, model_provider_id \\ nil) do
    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_provider_id: model_provider_id,
        model_id: model.id,
        model_requested: model.name,
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: "0.005",
        latency_ms: 42,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  # Log de un agente con su identidad CRUDA (client_agent/agent_type): la
  # identidad canónica (key/label) sale de `Tokengate.Agents.identify/2` al
  # leer, no se guarda en la fila.
  defp log_agent(%{member: member, provider: provider, model: model}, client_agent, opts) do
    opts = Map.new(opts)

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model.id,
        model_requested: model.name,
        agent_type: Map.get(opts, :agent_type, "unknown"),
        client_agent: client_agent,
        status_code: Map.get(opts, :status_code, 200),
        prompt_tokens: Map.get(opts, :prompt_tokens, 10),
        completion_tokens: Map.get(opts, :completion_tokens, 5),
        provider_cost_usd: Map.get(opts, :cost, "0.005"),
        latency_ms: Map.get(opts, :latency_ms, 42),
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  # Igual que `log_serving/4` pero por servicio (`subject_type: "service"`):
  # sirve el detalle de servicio, que agrupa por modelo igual que el de modelo.
  defp log_for_service(service, provider, model) do
    {:ok, _log} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
        model_id: model.id,
        model_requested: model.name,
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: "0.005",
        latency_ms: 42,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  # Cuenta las filas que el navegador ve con ese selector (la tabla puede estar
  # desplegada en parte): se lee del HTML renderizado, no del assign.
  defp count_rows(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.count()
  end

  defp group_with_log(opts) do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Stats Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "stats-owner-#{u}@example.com",
        name: "Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, ma} =
      Providers.create_model(%{
        name: "model-#{u}",
        context_window: 128_000
      })

    # Key del cliente que hizo la request (para el chip junto al sujeto). Con
    # `key_label: nil` imita una key creada sin nombre.
    key =
      if Map.get(opts, :with_api_key) do
        {:ok, key} =
          Accounts.create_api_key(%{
            group_member_id: member.id,
            key_hash: Accounts.hash_api_key("tg-#{u}-secret"),
            key_prefix: Map.get(opts, :key_prefix) || "tg-#{u}",
            label: Map.get(opts, :key_label)
          })

        key
      end

    log =
      if cost = Map.get(opts, :cost) do
        inserted_at =
          Map.get(opts, :inserted_at) || DateTime.utc_now() |> DateTime.truncate(:second)

        {:ok, log} =
          Logs.log_request(%{
            group_member_id: member.id,
            provider_id: provider.id,
            model_id: ma.id,
            model_requested: "model-#{u}",
            model_responded: "model-#{u}",
            agent_type: "api",
            status_code: Map.get(opts, :status_code, 200),
            provider_status_code: Map.get(opts, :provider_status_code),
            error_reason: Map.get(opts, :error_reason),
            error_message: Map.get(opts, :error_message),
            prompt_tokens: Map.get(opts, :prompt_tokens, 100),
            completion_tokens: Map.get(opts, :completion_tokens, 50),
            cache_read_tokens: Map.get(opts, :cache_read_tokens, 0),
            cache_creation_tokens: Map.get(opts, :cache_creation_tokens, 0),
            provider_cost_usd: cost,
            latency_ms: Map.get(opts, :latency_ms, 42),
            streaming: false,
            api_key_id: key && key.id,
            api_key_prefix: key && key.key_prefix,
            inserted_at: inserted_at
          })

        log
      end

    %{
      group: group,
      owner: owner,
      member: member,
      model: ma,
      provider: provider,
      api_key: key,
      log: log
    }
  end

  ## Auth -------------------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/stats/overview")
  end

  ## Index view -------------------------------------------------------------

  test "admin sees stats index with KPIs and nav tabs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/stats/overview")

    assert html =~ "Estadísticas"
    assert has_element?(view, "#stats-nav")
    assert has_element?(view, "#nav-live")
    assert has_element?(view, "#nav-overview")
    assert has_element?(view, "#nav-models")
    assert has_element?(view, "#nav-groups")
    assert has_element?(view, "#period-selector")
    assert has_element?(view, "#period-today")
    assert has_element?(view, "#period-yesterday")
    assert has_element?(view, "#period-week")
    assert has_element?(view, "#period-30d")
    # El set canónico es exactamente esos cuatro: los botones de las ventanas
    # mensuales ya no existen (los bookmarks degradan, ver el test de abajo).
    refute has_element?(view, "#period-month")
    refute has_element?(view, "#period-last_month")
    refute has_element?(view, "#period-7d")
  end

  test "admin sees KPI cards on index (no tops/rankings anymore)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    assert has_element?(view, "#kpi-requests")
    assert has_element?(view, "#kpi-cost")
    assert has_element?(view, "#kpi-tokens")
    assert has_element?(view, "#kpi-tps")
    # Los tops/rankings/tiers se movieron fuera del Resumen.
    refute has_element?(view, "#model-ranking")
    refute has_element?(view, "#provider-ranking")
    refute has_element?(view, "#member-usage-tiers")
  end

  test "tokens KPI shows cache (read + creation) with hit rate", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    group_with_log(%{
      cost: "0.005",
      prompt_tokens: 1000,
      cache_read_tokens: 800,
      cache_creation_tokens: 200
    })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    html = render(view)

    # Canonical format: hit rate first in the sub-line, values in the title
    assert html =~ "80.0% hit"
    assert html =~ "1,000 in / 50 out"
  end

  test "provider ranking lives in /stats/providers now", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{provider: provider} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/providers")
    wait_stats_loaded(view)

    assert has_element?(view, "#nav-providers")
    assert has_element?(view, "#provider-ranking")
    assert has_element?(view, "#provider-ranking-row-#{provider.id}")
    # La tabla de proveedores también baja su CSV (type=providers).
    assert has_element?(view, "#csv-providers[href='/stats/export?type=providers&period=today']")
  end

  test "model ranking lives in /stats/models now", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{model: ma} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models")
    wait_stats_loaded(view)

    assert has_element?(view, "#model-ranking")
    assert has_element?(view, "#model-ranking-row-#{ma.id}")
  end

  test "member usage tiers live in /stats/profiles now", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{group: group} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/profiles")
    wait_stats_loaded(view)

    assert has_element?(view, "#group-table")
    assert has_element?(view, "#group-list-search")
    assert has_element?(view, "#bd-group-#{group.id}")

    assert has_element?(
             view,
             "#group-link-#{group.id}[href='/stats/profiles/#{group.id}?period=today']"
           )

    assert has_element?(view, "#bd-group-#{group.id} span[aria-label='Puesto 1']")
    # El listado tiene UNA sola tabla: el card de tiers de uso por miembro salió
    # de la pestaña (el mismo agregado sigue en /budget/profiles/:id/members).
    refute has_element?(view, "#member-usage-tiers")
  end

  test "top members live in /stats/users now", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{owner: owner} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/users")
    wait_stats_loaded(view)

    assert has_element?(view, "#user-table")
    assert has_element?(view, "#user-list-search")
    assert has_element?(view, "#bd-user-#{owner.id}")
    # El card "Top 5 Miembros" se fue: la pestaña es una sola tabla.
    refute has_element?(view, "#top-members")
  end

  test "regular user is redirected from stats to dashboard", %{conn: conn} do
    %{owner: owner} = group_with_log(%{cost: "0.005"})

    conn = login(conn, owner, owner.password)
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats/overview")
  end

  test "admin sees the activity dashboard on index", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    # El Resumen monta el MISMO tablero que En vivo, sobre el período: banda,
    # lo que más cambió, gráfica, pestañas de consumidores, proveedores y la
    # tabla de requests. Los bloques sueltos de antes ya no están.
    assert has_element?(view, "#overview-totals")
    assert has_element?(view, "#overview-changes")
    assert has_element?(view, "#overview-chart")
    assert has_element?(view, "#overview-consumers")
    assert has_element?(view, "#overview-providers")
    assert has_element?(view, "#overview-requests")
    assert has_element?(view, "#peak-concurrency")

    refute has_element?(view, "#usage-patterns")
    refute has_element?(view, "#provider-breakdown")
    refute has_element?(view, "#model-breakdown")
    refute has_element?(view, "#busiest-hours")
    refute has_element?(view, "#busiest-minutes")
    refute has_element?(view, "#hour-distribution")
    refute has_element?(view, "#overview-daily-chart")

    # La banda reparte usuarios/servicios del período y la serie se dibuja por
    # hora en "Hoy" (una barra por hora transcurrida del día UTC).
    assert has_element?(view, "#overview-totals-cost-share-user")
    assert has_element?(view, "#overview-totals-cost-share-service")
    assert has_element?(view, "#overview-totals-requests-value")
    assert has_element?(view, "#overview-chart-bars #overview-chart-bar-0")

    # Con una ventana más larga que una semana la serie cambia a un punto por
    # día (Q1 del diseño), y el periodo anterior va encima.
    {:ok, long, _html} = live(conn, ~p"/stats/overview?period=30d")
    wait_stats_loaded(long)

    assert :sys.get_state(long.pid).socket.assigns.activity.series
           |> hd()
           |> Map.fetch!(:interval) ==
             :day

    assert has_element?(long, "#overview-chart-legend-previous")
  end

  test "overview: volver a un periodo cacheado no deja el spinner colgado (HIT)", %{conn: conn} do
    # El cache estructural está off en test; se habilita SOLO aquí para ejercitar
    # el camino HIT (bundle ya calculado). Con el bug, start_data_load ponía
    # stats_loading=true en el HIT sin lanzar :stats_data que lo apagara, y el
    # Resumen se quedaba "pensando" para siempre al volver a un periodo cacheado.
    prev = Application.get_env(:tokengate, :stats_structural_cache)
    Application.put_env(:tokengate, :stats_structural_cache, enabled: true)
    cache = Tokengate.Metrics.DashboardCache
    cache.invalidate_all()

    on_exit(fn ->
      if prev,
        do: Application.put_env(:tokengate, :stats_structural_cache, prev),
        else: Application.delete_env(:tokengate, :stats_structural_cache)

      cache.invalidate_all()
    end)

    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    wait_stats_loaded(view)
    refute has_element?(view, "#stats-loading")

    # week (MISS la primera vez) y de vuelta a today (HIT: el bundle de today
    # sigue en el cache). El HIT aplica los datos síncronos: el spinner debe
    # apagarse en el propio HIT, no quedar colgado.
    view |> element("#period-week") |> render_click()
    wait_stats_loaded(view)

    view |> element("#period-today") |> render_click()
    _ = :sys.get_state(view.pid)

    refute has_element?(view, "#stats-loading"),
           "el spinner quedó colgado al volver a un periodo cacheado (HIT)"
  end

  test "regular user is redirected from stats (usage patterns)", %{conn: conn} do
    %{owner: owner} = group_with_log(%{cost: "0.005"})

    conn = login(conn, owner, owner.password)
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats/overview")
  end

  ## Models view ------------------------------------------------------------

  test "admin sees models table with all models", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models")
    wait_stats_loaded(view)

    assert has_element?(view, "#csv-models")
    assert has_element?(view, "table")
  end

  test "selecting a model shows drill-down with provider breakdown", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{model: ma} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models?model_id=#{ma.id}")
    wait_stats_loaded(view)

    assert has_element?(view, "#model-kpi-requests")
    # Since the 2026-07-30 refactor there's only one cost KPI: #model-kpi-cost.
    assert has_element?(view, "#model-kpi-cost")
    # Provider breakdown
    assert has_element?(view, "#model-providers")
    # El drill-down ?model_id= es el ALIAS del detalle: la ruta propia
    # (/stats/models/:id) pinta la MISMA vista, con el botón de vuelta a la tabla.
    assert has_element?(view, "#model-back")
    assert has_element?(view, "#model-detail-header")

    # Cambiar de periodo DESDE el drill-down por query param conserva el
    # detalle: el target del selector apunta a la ruta canónica del modelo,
    # no al listado (regresión: tiraba el drilldown en silencio).
    assert has_element?(
             view,
             "#period-yesterday[href='/stats/models/#{ma.id}?period=yesterday']"
           )

    {:ok, detail, _html} = live(conn, ~p"/stats/models/#{ma.id}?period=today")
    detail = wait_stats_loaded(detail)

    assert has_element?(detail, "#model-detail-header", ma.name)
    assert has_element?(detail, "#model-kpi-cost")
    assert has_element?(detail, "#nav-models.btn-primary")
  end

  test "detalle del modelo: las tablas largas se despliegan con Ver más", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    fixture = group_with_log(%{cost: "0.005"})
    # 10 proveedores extra sirviendo el MISMO modelo → 11 filas en su tabla,
    # una más que la primera página.
    extra_breakdown_rows(fixture, :providers, 10)

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models/#{fixture.model.id}?period=today")
    view = wait_stats_loaded(view)

    # La tabla llega de a 10 filas y el pie sigue midiendo el período completo.
    assert count_rows(view, "#model-providers tr") == 10
    assert has_element?(view, "#model-providers-more")

    view |> element("#model-providers-more") |> render_click()

    assert count_rows(view, "#model-providers tr") == 11
    refute has_element?(view, "#model-providers-more")

    # Cada tabla lleva su propio conteo: las que caben enteras no ganan botón.
    refute has_element?(view, "#model-groups-more")
    refute has_element?(view, "#model-members-more")
  end

  test "detalle del modelo: un id que no existe avisa en vez de romper", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models/#{Ecto.UUID.generate()}")
    view = wait_stats_loaded(view)

    assert has_element?(view, "#model-not-found")
    refute has_element?(view, "#model-kpi-cost")
  end

  ## Groups view -------------------------------------------------------------

  test "admin sees groups table with all groups", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/profiles")
    wait_stats_loaded(view)

    assert has_element?(view, "#csv-groups")
    assert has_element?(view, "table")
  end

  test "selecting a group shows drill-down with members and models", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{group: group, model: model} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/profiles?group_id=#{group.id}")
    wait_stats_loaded(view)

    assert has_element?(view, "#group-kpi-requests")
    # Since the 2026-07-30 refactor there's only one cost KPI: #group-kpi-cost.
    assert has_element?(view, "#group-kpi-cost")
    assert has_element?(view, "#group-models")
    assert has_element?(view, "#group-members")
    assert has_element?(view, "#group-back")
    assert has_element?(view, "#group-detail-header", group.name)
    assert has_element?(view, "#group-models a[href='/stats/models/#{model.id}?period=today']")

    # Cambiar de periodo DESDE el alias ?group_id= conserva el detalle en la
    # ruta canónica /stats/profiles/:id.
    assert has_element?(
             view,
             "#period-yesterday[href='/stats/profiles/#{group.id}?period=yesterday']"
           )

    {:ok, detail, _html} = live(conn, ~p"/stats/profiles/#{group.id}?period=today")
    detail = wait_stats_loaded(detail)

    assert has_element?(detail, "#group-detail-header", group.name)
    assert has_element?(detail, "#group-kpi-cost")
    assert has_element?(detail, "#nav-groups.btn-primary")
    assert has_element?(detail, "#group-daily-chart-metric-toggle")
  end

  test "detalle del perfil de límites: un id que no existe avisa en vez de romper", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/profiles/#{Ecto.UUID.generate()}")
    view = wait_stats_loaded(view)

    assert has_element?(view, "#group-not-found")
    refute has_element?(view, "#group-kpi-cost")
  end

  ## Period switching --------------------------------------------------------

  test "switching period updates data", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")

    view |> element("#period-30d") |> render_click()

    # Period should change and data should reload
    assert has_element?(view, "#period-30d.btn-primary")
    refute has_element?(view, "#period-today.btn-primary")
  end

  ## Sorting -------------------------------------------------------------------

  test "clicking a sort header re-orders the breakdown table rows", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    # Same group/member, two different models with different costs so
    # the model breakdown has two sortable rows.
    %{member: member, model: cheap, provider: provider} =
      group_with_log(%{cost: "0.001"})

    u = unique()

    {:ok, expensive} =
      Providers.create_model(%{
        name: "model-expensive-#{u}",
        context_window: 128_000
      })

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: expensive.id,
        model_requested: expensive.name,
        model_responded: expensive.name,
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.500",
        latency_ms: 42,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models")
    html = render(wait_stats_loaded(view))

    # Row order = order of appearance of the model-ranking-row-<id> rows in the HTML.
    row_order = fn view ->
      Regex.scan(~r/<tr[^>]+id="(model-ranking-row-[^"]+)"/, render(view))
      |> Enum.map(fn [_full, id] -> id end)
    end

    expensive_row = "model-ranking-row-#{expensive.id}"
    cheap_row = "model-ranking-row-#{cheap.id}"

    assert html =~ expensive_row
    assert html =~ cheap_row

    # Default sort is cost_usd desc → expensive first.
    assert row_order.(view) == [expensive_row, cheap_row]

    # Click the Costo header → toggles to asc, cheap first.
    view
    |> element("button[phx-click='sort'][phx-value-field='cost_usd']")
    |> render_click()

    assert row_order.(view) == [cheap_row, expensive_row]

    # Click again → back to desc, expensive first.
    view
    |> element("button[phx-click='sort'][phx-value-field='cost_usd']")
    |> render_click()

    assert row_order.(view) == [expensive_row, cheap_row]
  end

  ## User scope --------------------------------------------------------------

  test "regular user is redirected from stats (own consumption)", %{conn: conn} do
    %{owner: owner, member: _member} = group_with_log(%{cost: "0.005"})
    # Another group's log that must not leak
    group_with_log(%{cost: "99.99"})

    password = owner.password
    conn = login(conn, owner, password)
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats/overview")
  end

  ## CSV export --------------------------------------------------------------

  test "CSV export returns downloadable file for models", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    conn = get(conn, "/stats/export?type=models&period=7d")

    assert conn.status == 200

    assert ["attachment; filename=\"estadisticas_models_" <> _] =
             get_resp_header(conn, "content-disposition")

    assert ["text/csv; charset=utf-8"] = get_resp_header(conn, "content-type")
  end

  test "CSV export returns downloadable file for groups", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    conn = get(conn, "/stats/export?type=groups&period=7d")

    assert conn.status == 200

    assert ["attachment; filename=\"estadisticas_perfiles_" <> _] =
             get_resp_header(conn, "content-disposition")
  end

  test "unauthenticated CSV export redirects to login", %{conn: conn} do
    conn = get(conn, "/stats/export?type=models&period=7d")
    assert redirected_to(conn, 302) =~ "/login"
  end

  test "the period series is drawn by hour for a day and by day beyond a week", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")

    today_start = Periods.start_of_day_utc("America/Mexico_City")
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    candidate = DateTime.add(today_start, 3600, :second)

    inserted_at =
      if DateTime.compare(candidate, now) == :lt,
        do: candidate,
        else: DateTime.add(now, -60, :second)

    group_with_log(%{cost: "0.005", inserted_at: inserted_at})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    view = wait_stats_loaded(view)

    # "Hoy" (≤ 7 días) → una barra por hora del día UTC: la serie del paquete
    # lleva su propio paso y la gráfica lo dibuja tal cual.
    today = :sys.get_state(view.pid).socket.assigns.activity

    assert Enum.all?(today.series, &(&1.interval == :hour))
    assert has_element?(view, "#overview-chart-hint")
    # "Hoy" nunca pasa de 24 barras: una por hora transcurrida del día UTC.
    refute has_element?(view, "#overview-chart-bar-24")

    # 30 días (> 7 días) → un punto por día, con el periodo anterior encima.
    {:ok, long, _html} = live(conn, ~p"/stats/overview?period=30d")
    long = wait_stats_loaded(long)
    series = :sys.get_state(long.pid).socket.assigns.activity.series

    assert Enum.all?(series, &(&1.interval == :day))
    assert has_element?(long, "#overview-chart-legend-previous")
    # 30 días nunca caben en 24 barras: la serie es de un punto por día.
    assert has_element?(long, "#overview-chart-bar-24")
  end

  test "overview excludes the previous UTC day from today's window", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")

    # 23:00 del día UTC anterior → fuera de "Hoy", que mide el día UTC
    # (la ventana del día calendario), no el día local.
    utc_start = Periods.start_of_day_utc("Etc/UTC")
    group_with_log(%{cost: "0.005", inserted_at: DateTime.add(utc_start, -3600, :second)})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    view = wait_stats_loaded(view) |> wait_counters_loaded()

    # El log de ayer UTC queda fuera de "Hoy": ni en los contadores del período
    # ni en el paquete de actividad que dibuja la banda.
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.metrics.requests_total == 0
    assert assigns.activity.totals.requests == 0
    assert has_element?(view, "#overview-totals-requests-value", "0")
  end

  ## Live ("En vivo") tab ---------------------------------------------------

  test "En vivo: KPIs de hoy van antes que el pulso, como en el Resumen", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    html = render(view)

    # Orden de filas: presupuesto (si existe) → KPIs principales de hoy →
    # pulso (KPIs secundarios) → gráficas
    assert order_before?(html, "live-today-cost", "live-rpm")
    assert order_before?(html, "live-today-requests", "live-errors")
    # Dentro de la fila de hoy: Costo · Tokens · Requests, con la latencia
    # debajo del valor de requests (3 columnas, no 4).
    assert order_before?(html, "live-today-cost", "live-today-tokens")
    assert order_before?(html, "live-today-tokens", "live-today-requests")
    assert order_before?(html, "live-today-requests", "live-today-latency")
    # La latencia ya no es tarjeta propia: vive dentro de la de requests.
    assert has_element?(view, "#live-today-requests #live-today-latency", "latencia")
    assert has_element?(view, "#live-today-requests", "p95:")
    refute has_element?(view, "#live-today-latency.card")
  end

  test "En vivo: no muestra el selector de período (ventana fija)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    refute has_element?(view, "#period-selector")
    refute has_element?(view, "#period-yesterday")

    # Sigue presente en las tabs de datos.
    {:ok, overview, _html} = live(conn, ~p"/stats/overview")
    assert has_element?(overview, "#period-selector")
    assert has_element?(overview, "#period-yesterday")
  end

  test "En vivo: el estado de auto-refresh vive en el header, no en el contenido", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # Ocupa el lugar que los timeframes dejan vacío en el header.
    assert has_element?(view, "#live-status")
    assert has_element?(view, "#live-status #live-last-sync")
    assert has_element?(view, "#live-status", "En vivo · actualización automática")

    # Ya no está dentro del contenido.
    refute has_element?(view, "#stats-content #live-status")

    # Las tabs de datos no lo muestran (ahí el header es el selector de período).
    {:ok, overview, _html} = live(conn, ~p"/stats/overview")
    refute has_element?(overview, "#live-status")
  end

  test "En vivo: el KPI de costo declara el día UTC, sin reinicio", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El número mide el día UTC (Periods.period_bounds), así que el KPI lo
    # declara. Ya no hay tope diario: no hay reinicio que anunciar.
    assert has_element?(view, "#live-today-cost", "Hoy · costo (UTC)")
    refute has_element?(view, "#live-today-cost", "Reinicia en")
    refute has_element?(view, "#live-today-cost", "en tu hora local")
    # El número incluye servicios Y al clasificador: lo declara, porque FinOps
    # muestra el costo servido y sin la nota los dos números del día no cuadran.
    assert has_element?(view, "#live-today-cost", "SmartRouter")
  end

  test "Resumen: el KPI de costo declara la ventana UTC, sin reinicio", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    # Con "Hoy" el KPI declara la ventana UTC del día, igual que En vivo.
    assert has_element?(view, "#kpi-cost", "Costo (UTC)")

    # El tope diario global se retiró: ninguna ventana anuncia un reinicio.
    refute has_element?(view, "#kpi-cost", "Reinicia en")

    # En una ventana más larga vuelve al label corto.
    view |> element("#period-30d") |> render_click()
    wait_stats_loaded(view)

    assert has_element?(view, "#kpi-cost", "Costo")
    refute has_element?(view, "#kpi-cost", "Reinicia en")

    # "Ayer" es una ventana CERRADA y sin tope asociado: label corto.
    view |> element("#period-yesterday") |> render_click()
    wait_stats_loaded(view)

    assert has_element?(view, "#kpi-cost", "Costo")
    refute has_element?(view, "#kpi-cost", "mes UTC")
    refute has_element?(view, "#kpi-cost", "Reinicia en")

    # Un bookmark viejo (?period=month) degrada al default canónico: ni la
    # ventana mensual ni el label del techo mensual vuelven por la URL.
    {:ok, legacy, _html} = live(conn, ~p"/stats/overview?period=month")
    wait_stats_loaded(legacy)

    assert has_element?(legacy, "#period-week.btn-primary")
    assert has_element?(legacy, "#kpi-cost", "Costo")
    refute has_element?(legacy, "#kpi-cost", "mes UTC")
  end

  test "Resumen: el número del KPI de costo mide el día UTC, no el local",
       %{conn: conn} do
    tz = "America/Merida"
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, tz)
    conn = login(conn, admin, password)

    # El Resumen es `assign_async`: su número no se puede verificar por HTTP
    # (llega por el socket), así que se pina con un log colocado en la
    # DIFERENCIA de las dos ventanas — el discriminante que separa "día UTC" de
    # "día local".
    #
    # Cuál es esa diferencia depende de dónde caiga la medianoche local respecto
    # de la UTC. Con Merida (UTC-6) hay dos casos:
    #   * antes de las 00:00 UTC, la medianoche local es HOY 06:00 UTC, así que
    #     el hueco [00:00 UTC, medianoche local) existe: un log ahí lo cuenta el
    #     día UTC y no el local.
    #   * entre 00:00 y 06:00 UTC (o sea 18:00–24:00 en Merida) la medianoche
    #     local ya quedó ANTES del inicio del día UTC: el hueco se invierte y el
    #     discriminante es el espejo — un log del día local que el día UTC no
    #     cuenta. Elegir el de arriba a ciegas dejaba el instante fuera de la
    #     ventana y la guarda reventaba por reloj.
    utc_start = Periods.start_of_day_utc("Etc/UTC")
    local_start = Periods.start_of_day_utc(tz)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {edge, utc_kpi_cost} =
      if DateTime.compare(local_start, utc_start) == :gt do
        # Dentro del hueco: 00:00:01 UTC, que el día local (06:00 UTC) no ve.
        {DateTime.add(utc_start, 1, :second), "$0.7500"}
      else
        # Espejo: 00:00:01 local, que el día UTC (00:00 UTC) no ve.
        {DateTime.add(local_start, 1, :second), "$0.00"}
      end

    # Guarda: el instante elegido cae en la diferencia de las dos ventanas, del
    # lado que toque — y en el pasado, o la query del período no lo vería.
    assert DateTime.compare(edge, now) != :gt

    if utc_kpi_cost == "$0.7500" do
      assert DateTime.compare(edge, utc_start) != :lt
      assert DateTime.compare(edge, local_start) == :lt
    else
      assert DateTime.compare(edge, utc_start) == :lt
      assert DateTime.compare(edge, local_start) != :lt
    end

    group_with_log(%{cost: "0.7500", inserted_at: edge})

    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    html = view |> element("#kpi-cost") |> render()

    # El KPI mide el día UTC: cuenta el log del hueco y no ve el del día local.
    assert html =~ utc_kpi_cost
  end

  test "En vivo: el card de gasto declara el día UTC, no el local", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El card duplicado `#live-org-budget` se consolidó en `#live-today-cost`
    # (S3: un solo card de gasto UTC del día).
    refute has_element?(view, "#live-org-budget")
    assert has_element?(view, "#live-today-cost", "Hoy · costo (UTC)")
    refute has_element?(view, "#live-today-cost", "día local")

    # Sin tope diario: ni barra, ni %, ni exentos, ni countdown en el card.
    refute has_element?(view, "#live-org-budget-exempt")
    refute has_element?(view, "#live-budget-reset-countdown")
    refute has_element?(view, "#live-budget-reset-at")

    # El número queda como dato simple: el gasto del día, sin límite a la vista.
    assert has_element?(view, "#live-org-budget-spend")
    refute has_element?(view, "#live-today-cost", "en tu hora local")
  end

  test "En vivo: el card de gasto mide el día UTC, la misma ventana que Mantenimiento",
       %{conn: conn} do
    tz = "America/Merida"

    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, tz)
    conn = login(conn, admin, password)

    # Un log en un instante que cae dentro de UNA sola de las dos ventanas
    # "hoy" (la UTC o la local del usuario): así el gasto del día UTC y el del
    # día local difieren por construcción, sin importar a qué hora corra el
    # test. Este es el bug que trajo el comentario: el card sumaba el día
    # local del usuario mientras el resto de la página mide el día UTC.
    utc_start = Periods.start_of_day_utc("Etc/UTC")
    local_start = Periods.start_of_day_utc(tz)

    edge =
      if DateTime.compare(local_start, utc_start) == :lt do
        DateTime.add(local_start, 1800, :second)
      else
        DateTime.add(utc_start, 1800, :second)
      end

    group_with_log(%{cost: "0.7500", inserted_at: edge})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assigns = :sys.get_state(view.pid).socket.assigns
    card_spend = assigns.org_budget.daily_spend_usd

    # El card reporta la ventana del día UTC (lo que muestra Mantenimiento) y
    # difiere del día local.
    assert Decimal.equal?(
             card_spend,
             Logs.cost_summary(%{from: utc_start}).total_cost_usd
           )

    refute Decimal.equal?(card_spend, Logs.today_summary(tz).cost_usd)

    en_utc? = DateTime.compare(edge, utc_start) != :lt
    esperado = if en_utc?, do: Decimal.new("0.7500"), else: Decimal.new("0.0000")
    assert Decimal.equal?(card_spend, esperado)

    # El Resumen mide la misma ventana: su KPI de costo (período "hoy" = día
    # UTC) tiene que dar el mismo número que el card de En vivo. Si los dos
    # caminos divergen, este assert lo caza.
    {:ok, overview, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(overview)

    ov = :sys.get_state(overview.pid).socket.assigns
    assert Decimal.equal?(ov.metrics.cost_usd, card_spend)
  end

  test "Resumen: un logs:new sólo recalcula los contadores, no los agregados", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    group_with_log(%{cost: "0.005"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/overview")
    wait_stats_loaded(view)

    antes = :sys.get_state(view.pid).socket.assigns

    # Tráfico nuevo con otro costo: mueve los contadores del período.
    group_with_log(%{cost: "0.2500"})
    send(view.pid, {:new_log, nil})
    despues = wait_counters_changed(view, antes.metrics.cost_usd)

    refute Decimal.equal?(despues.metrics.cost_usd, antes.metrics.cost_usd)

    # Y los agregados estructurales siguen siendo los mismos: el broadcast no
    # re-ejecuta el paquete del período ni el sweep de concurrencia. Con el
    # reload completo de antes, el log nuevo aparecía en estas listas.
    assert despues.activity == antes.activity
    assert despues.previous_activity == antes.previous_activity
    assert despues.peak_concurrency == antes.peak_concurrency
  end

  test "En vivo: una sola gráfica de la última hora con su selector de métrica", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # La gráfica única reemplaza a las tres por minuto (requests/tokens/costo).
    assert has_element?(view, "#live-chart")
    refute has_element?(view, "#live-minute-chart")
    refute has_element?(view, "#live-tokens-minute-chart")
    refute has_element?(view, "#live-cost-minute-chart")

    # Sin tráfico dibuja la hora completa (60 barras de base) y lo dice: el eje
    # no se sustituye por texto.
    assert has_element?(view, "#live-chart-bars #live-chart-bar-0")
    assert has_element?(view, "#live-chart-bar-59")
    assert has_element?(view, "#live-chart-empty", "sin tráfico en la última hora")

    # El selector ofrece las tres métricas por el evento `chart_metric`.
    for metric <- ~w(requests tokens cost) do
      assert has_element?(view, "#live-chart-metric-#{metric}")
    end

    assert has_element?(view, "#live-chart-metric-requests.btn-primary")
    assert has_element?(view, "#live-chart-metric-tokens.btn-ghost")

    # Orden del tablero: banda → atención → gráfica → consumidores → proveedores.
    html = render(view)
    assert order_before?(html, "live-totals", "live-attention")
    assert order_before?(html, "live-attention", "live-chart")
    assert order_before?(html, "live-chart", "live-consumers")
    assert order_before?(html, "live-consumers", "live-providers")
    assert order_before?(html, "live-providers", "live-feed-card")

    # Las Tarjetas "Hoy" no son parte del rediseño y siguen ahí.
    assert has_element?(view, "#live-today-cost")

    # El "en vuelo" ya vive en la banda: su KPI no se repite arriba.
    refute has_element?(view, "#live-inflight")
  end

  test "En vivo: el selector de la gráfica cambia la métrica sin consultar", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    for i <- 1..3 do
      group_with_log(%{
        cost: Decimal.new("0.001#{i}"),
        prompt_tokens: 100 * i,
        completion_tokens: 40 * i,
        inserted_at: DateTime.add(now, -10, :second)
      })
    end

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # La serie es la misma; el clic sólo cambia con qué métrica se dibujan las
    # barras. Los datos del paquete no se recargan (ni hay consulta).
    antes = :sys.get_state(view.pid).socket.assigns

    view |> element("#live-chart-metric-tokens") |> render_click()

    despues = :sys.get_state(view.pid).socket.assigns

    assert despues.activity_metric == :tokens
    assert despues.activity == antes.activity
    assert has_element?(view, "#live-chart-metric-tokens.btn-primary")
    assert has_element?(view, "#live-chart-metric-requests.btn-ghost")

    # Con tokens seleccionados, el tooltip del minuto poblado los declara.
    assert has_element?(view, "#live-chart-bars [title*='tok']")

    # Y el costo sigue disponible en el mismo selector.
    view |> element("#live-chart-metric-cost") |> render_click()

    assert :sys.get_state(view.pid).socket.assigns.activity_metric == :cost
    assert has_element?(view, "#live-chart-bars [title*='$']")
  end

  test "En vivo: las pestañas de consumidores cambian sin consultar", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    fixture = group_with_log(%{cost: "0.0500", inserted_at: DateTime.add(now, -5, :second)})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # Todas las listas llegan con el paquete: Usuarios es la pestaña inicial.
    assert has_element?(view, "#live-consumers")
    assert has_element?(view, "#live-consumers-tab-users.btn-primary")
    assert has_element?(view, "#live-consumers-panel[data-tab='users']")
    assert has_element?(view, "#live-consumers-panel", fixture.owner.email)

    antes = :sys.get_state(view.pid).socket.assigns

    for tab <- ~w(services models providers) do
      view |> element("#live-consumers-tab-#{tab}") |> render_click()

      despues = :sys.get_state(view.pid).socket.assigns

      assert despues.activity_consumer_tab == String.to_existing_atom(tab)
      assert has_element?(view, "#live-consumers-tab-#{tab}.btn-primary")
      assert has_element?(view, "#live-consumers-panel[data-tab='#{tab}']")

      # El cambio de pestaña sólo mueve un assign: ni las filas ni las listas
      # se volvieron a consultar.
      assert despues.activity == antes.activity
      assert despues.activity_models == antes.activity_models
    end

    # Modelos trae su fila ya cargada (el ranking vive en su propio assign) y
    # servicios, sin tráfico de servicios, declara que no hay consumo.
    view |> element("#live-consumers-tab-models") |> render_click()
    assert has_element?(view, "#live-consumers-panel", fixture.model.name)

    view |> element("#live-consumers-tab-services") |> render_click()
    assert has_element?(view, "#live-consumers-empty")
  end

  test "En vivo: la tabla de proveedores trae breaker, en vuelo y tasa de error", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    fixture = group_with_log(%{cost: "0.0100", status_code: 502})

    # Solo los proveedores con una llave habilitada entran a la tabla en vivo.
    {:ok, _key} =
      Providers.create_api_key(%{
        provider_id: fixture.provider.id,
        name: "Live key",
        api_key_encrypted: "***"
      })

    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assert has_element?(view, "#live-providers")
    assert has_element?(view, "#live-providers-table")

    assigns = :sys.get_state(view.pid).socket.assigns
    index = Enum.find_index(assigns.activity.providers, &(&1.id == fixture.provider.id))
    provider = assigns.activity.providers |> Enum.at(index)

    # El proveedor del fixture está en la tabla con su estado, sus requests y
    # su tasa de error del momento.
    assert has_element?(view, "#live-providers-provider-#{index}", fixture.provider.name)
    assert has_element?(view, "#live-providers-provider-#{index}-state")
    assert has_element?(view, "#live-providers-provider-#{index}-requests")
    assert has_element?(view, "#live-providers-provider-#{index}-error-rate")

    # Cada credencial del proveedor dibuja su fila con breaker y en vuelo —
    # ambos leídos de la memoria, no de la ventana.
    for {_credential, key_index} <- Enum.with_index(provider.credentials) do
      assert has_element?(
               view,
               "#live-providers-provider-#{index}-credential-#{key_index}-breaker"
             )

      assert has_element?(
               view,
               "#live-providers-provider-#{index}-credential-#{key_index}-inflight"
             )
    end
  end

  test "requests_per_minute/1 llena la ventana con todas las métricas en cero", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    login(conn, admin, password)

    series = Logs.requests_per_minute(60)

    assert length(series) == 60

    # Cada bucket trae el juego completo de métricas, sin filas para tráfico
    # inexistente (rango vacío → todo cero, nunca nil).
    assert Enum.all?(series, fn row ->
             row.request_count == 0 and row.prompt_tokens == 0 and
               row.completion_tokens == 0 and Decimal.equal?(row.cost_usd, Decimal.new(0))
           end)

    assert Enum.all?(series, &match?(%{bucket: %NaiveDateTime{second: 0}}, &1))
  end

  test "requests_per_minute/1 agrega requests, tokens y costo del minuto actual", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    login(conn, admin, password)

    group_with_log(%{
      cost: Decimal.new("0.0125"),
      prompt_tokens: 300,
      completion_tokens: 120,
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })

    series = Logs.requests_per_minute(60)
    current = List.last(series)

    assert current.request_count == 1
    assert current.prompt_tokens == 300
    assert current.completion_tokens == 120

    # El costo se agrega tal cual, preservando la precisión decimal.
    assert Decimal.equal?(current.cost_usd, Decimal.new("0.0125"))

    # Y el bucket realmente poblado es el del minuto actual — el zero-fill
    # debe alinear la llave con el `date_trunc` de Postgres (segundos y
    # microsegundos en cero), no dejar la serie entera en cero.
    assert Enum.count(series, &(&1.request_count > 0)) == 1
  end

  test "En vivo: con tráfico real las barras de la gráfica toman altura", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    for i <- 1..3 do
      group_with_log(%{
        cost: Decimal.new("0.001#{i}"),
        prompt_tokens: 100 * i,
        completion_tokens: 40 * i,
        inserted_at: DateTime.add(now, -10, :second)
      })
    end

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # Las tres requests caen en el mismo minuto: su barra es el pico de la hora
    # (100%) y el reparto usuarios/servicios se apila dentro de ella.
    assert has_element?(view, "#live-chart [style*='height: 100.0%']")
    assert has_element?(view, "#live-chart-bars [id$='-users']")

    # El pie de "sin tráfico" desaparece cuando sí hay datos.
    refute has_element?(view, "#live-chart-empty")
  end

  test "En vivo: la gráfica declara tipo y unidad (barras · 1 barra = 1 min)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assert has_element?(view, "#live-chart-hint", "barras · 1 barra = 1 min · últimos 60 min")
  end

  test "En vivo: la gráfica del día cruza hora × proveedor sobre el día UTC", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # Proveedor A con 2 requests ($0.0100 + $0.0050) y proveedor B con 1
    # ($0.0025), todos en la hora UTC en curso.
    fixture = group_with_log(%{cost: "0.0100", inserted_at: now})
    log_extra(fixture, 1)
    %{provider: provider_b} = group_with_log(%{cost: "0.0025", inserted_at: now})

    hour = DateTime.utc_now().hour

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # Cabecera: el total del día (requests y costo), en el día UTC.
    assert has_element?(view, "#live-day-hour-chart-total", "3 req · $0.0175")

    # Leyenda: reparto del día por proveedor, ordenado por requests.
    assert has_element?(view, "#live-day-hour-chart-legend", fixture.provider.name)
    assert has_element?(view, "#live-day-hour-chart-legend", provider_b.name)

    # La barra de la hora en curso lleva el desglose: su tooltip nombra hora,
    # total, costo y cada proveedor con su conteo.
    assert has_element?(view, "#live-day-hour-chart-hour-#{hour}[title*='3 req']")
    assert has_element?(view, "#live-day-hour-chart-hour-#{hour}[title*='$0.0175']")

    assert has_element?(
             view,
             "#live-day-hour-chart-hour-#{hour}[title*='#{fixture.provider.name} 2']"
           )

    assert has_element?(view, "#live-day-hour-chart-hour-#{hour}[title*='#{provider_b.name} 1']")

    # Las 24 horas del día se dibujan siempre (el eje no desaparece) y una
    # hora sin tráfico queda en cero — sin piso, no se inventa tráfico.
    for h <- 0..23 do
      assert has_element?(view, "#live-day-hour-chart-hour-#{h}")
    end

    empty_hour = if hour == 0, do: 1, else: 0
    assert has_element?(view, "#live-day-hour-chart-hour-#{empty_hour} div[style*='height: 0%']")
    assert has_element?(view, "#live-day-hour-chart-hour-#{empty_hour}[title*='sin tráfico']")

    # La unidad y la ventana van declaradas, como en las gráficas por minuto.
    assert has_element?(
             view,
             "#live-day-hour-chart-hint",
             "barras apiladas · 1 barra = 1 hora del día UTC"
           )
  end

  test "En vivo: la gráfica del día ignora el día UTC anterior", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    # 23:00 del día UTC anterior → fuera de "Hoy", que mide el día UTC (la
    # ventana del día calendario), no el día local.
    utc_start = Periods.start_of_day_utc("Etc/UTC")
    group_with_log(%{cost: "0.005", inserted_at: DateTime.add(utc_start, -3600, :second)})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assert has_element?(view, "#live-day-hour-chart-total", "0 req")
    assert has_element?(view, "#live-day-hour-chart", "sin tráfico en el día UTC todavía")
    refute has_element?(view, "#live-day-hour-chart-legend")
  end

  test "En vivo: el tick de 3s refresca el conteo en vuelo sin tocar la tarjeta del día", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El tick de 3s sólo reasigna el conteo en curso (registry ETS): la
    # tarjeta del día se refresca por el bundle cacheado, no por el tick.
    before = Inflight.count()
    entry = Inflight.start_request(%{model_requested: "modelo-tick"})

    send(view.pid, :live_tick)
    assert render(view) =~ "live-day-hour-chart"

    assigns = :sys.get_state(view.pid).socket.assigns
    # El tick releyó el registry (no reusó el valor del mount) y ve la
    # request que acabamos de registrar. Se compara contra el conteo actual
    # y no contra `before + 1` porque la tabla ETS es global al BEAM: otras
    # suites pueden registrar/cerrar entries mientras corre ésta.
    assert assigns.inflight_count == Inflight.count()
    assert assigns.inflight_count >= before + 1
    # El desglose por modelo (y su assign) ya no existe en esta tab.
    refute Map.has_key?(assigns, :inflight_by_model)

    Inflight.finish_request(entry.id)
  end

  test "today_usage_by_hour_provider/0 zero-fillea 24 horas y agrupa por proveedor" do
    rows = Logs.today_usage_by_hour_provider()

    assert Enum.map(rows, & &1.hour) == Enum.to_list(0..23)
    assert Enum.all?(rows, &(&1.total_requests == 0 and &1.providers == []))
    assert Enum.all?(rows, &Decimal.equal?(&1.total_cost_usd, Decimal.new(0)))

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    hour = now.hour

    fixture = group_with_log(%{cost: "0.0100", inserted_at: now})
    log_extra(fixture, 1)
    %{provider: other} = group_with_log(%{cost: "0.0025", inserted_at: now})

    rows = Logs.today_usage_by_hour_provider()
    row = Enum.find(rows, &(&1.hour == hour))

    assert row.total_requests == 3
    assert Decimal.equal?(row.total_cost_usd, Decimal.new("0.0175"))

    # Desglose ordenado por requests desc; el total de la hora es su suma.
    assert [
             %{provider_name: first, requests: 2, cost_usd: first_cost},
             %{provider_name: second, requests: 1}
           ] = row.providers

    assert first == fixture.provider.name
    assert second == other.name
    assert Decimal.equal?(first_cost, Decimal.new("0.0150"))

    # Las demás horas del día siguen vacías.
    assert Enum.all?(rows, fn r -> r.hour == hour or r.total_requests == 0 end)
  end

  test "En vivo: el feed no estira la fila, toma el alto de la gráfica", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # La igualdad de alturas es un resultado de CSS: se midió en un navegador
    # real (misma altura exacta que #live-day-hour-chart en el rango de dos
    # columnas; en una sola columna cada tarjeta conserva su alto natural).
    # Aquí se pinnea el mecanismo que la produce: la tarjeta del feed no
    # aporta alto propio (cuerpo posicionado absoluto) y su lista se desplaza
    # por dentro.
    assert has_element?(view, "#live-feed-card.lg\\:relative")
    assert has_element?(view, "#live-feed-card > .card-body.lg\\:absolute.lg\\:inset-0")
    assert has_element?(view, "#live-feed.lg\\:flex-1.lg\\:min-h-0.overflow-y-auto")
  end

  test "En vivo: el status del feed es el del cliente y no oculta la causa del proveedor", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    # Fallback: el proveedor devolvió 429 pero el cliente recibió 200.
    group_with_log(%{cost: "0.002", status_code: 200, provider_status_code: 429})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El número visible sigue siendo el del cliente…
    assert has_element?(view, "#live-feed-card", "200")
    # …y la causa del upstream se muestra aparte, a la izquierda.
    assert has_element?(view, "#live-feed-card", "prov 429")
  end

  test "En vivo: sin mismatch de proveedor no se agrega causa al status", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    # 200 limpio: el proveedor también respondió 200 → sin causa extra.
    group_with_log(%{cost: "0.002", status_code: 200, provider_status_code: 200})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assert has_element?(view, "#live-feed-card", "200")
    refute has_element?(view, "#live-feed-card", "prov 200")
  end

  test "En vivo: el feed muestra la razón del error cuando existe", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    group_with_log(%{
      cost: "0.002",
      status_code: 502,
      provider_status_code: 401,
      error_reason: "all_providers_down",
      error_message: "todos los proveedores fallaron"
    })

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El badge del proveedor sigue ahí…
    assert has_element?(view, "#live-feed-card", "prov 401")
    # …y la razón del error se muestra junto a él, con el mensaje en el title.
    assert has_element?(view, "#live-feed-card .badge-error", "all_providers_down")
    assert has_element?(view, "#live-feed-card [title='todos los proveedores fallaron']")
  end

  test "En vivo: sin razón de error no se agrega badge", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    group_with_log(%{cost: "0.002", status_code: 200, provider_status_code: 200})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    refute has_element?(view, "#live-feed-card .badge-error")
  end

  test "En vivo: el feed dice qué key del sujeto consumió", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    %{log: log} =
      group_with_log(%{cost: "0.002", with_api_key: true, key_label: "Laptop de Mario"})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El sujeto sigue ahí y, a un lado, el nombre de la key que consumió.
    assert has_element?(view, "#live-feed-key-#{log.id}", "Laptop de Mario")
  end

  test "En vivo: sin nombre de key el chip cae al prefijo guardado", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    %{log: log} =
      group_with_log(%{cost: "0.002", with_api_key: true, key_prefix: "tg-ab12cd34"})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # El token sólo existe hasheado: lo que la base guarda es el prefijo.
    assert has_element?(view, "#live-feed-key-#{log.id}", "tg-ab12cd34")
  end

  test "En vivo: una request sin key no inventa chip", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    group_with_log(%{cost: "0.002"})

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    assert has_element?(view, "#live-feed-card", "200")
    refute has_element?(view, "#live-feed-card [id^='live-feed-key-']")
  end

  test "En vivo: el log trae columna de sujeto, pausa y filtro", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    fixture = group_with_log(%{cost: "0.002"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    # La columna de sujeto es nueva: la cabecera la nombra y cada fila la trae.
    assert has_element?(view, "#live-feed-header-subject", "Sujeto")
    assert has_element?(view, "#live-feed .live-feed-subject", fixture.owner.email)

    # Pausa y filtro viven en la tarjeta del log.
    assert has_element?(view, "#live-feed-pause", "Pausar")
    assert has_element?(view, "#live-feed-pause[aria-pressed='false']")
    assert has_element?(view, "#live-feed-filter[phx-hook]")

    # El filtro es un hook colocado: no se escribe ningún <script> crudo en la
    # plantilla (el compilador lo extrae al bundle).
    refute render(view) =~ "<script"
  end

  test "En vivo: logs:new inserta una fila sin recargar la lista", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    fixture = group_with_log(%{cost: "0.002"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    filas_antes = feed_rows(view)

    send(view.pid, {:new_log, feed_log("fresh-model")})
    _ = :sys.get_state(view.pid)

    # La fila nueva entra al stream, una sola vez, y la lista no se recargó:
    # el feed inicial se monta UNA vez por proceso.
    assert has_element?(view, "#live-feed .live-feed-subject", "svc · svc-fresh-model")
    assert feed_rows(view) == filas_antes + 1
    assert :sys.get_state(view.pid).socket.assigns.live_feed_loaded
    assert has_element?(view, "#live-feed-card", fixture.owner.email)
  end

  test "En vivo: la pausa detiene el log y al reanudar entra lo que llegó", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    view |> element("#live-feed-pause") |> render_click()

    assert has_element?(view, "#live-feed-pause[aria-pressed='true']")
    assert :sys.get_state(view.pid).socket.assigns.log_paused

    send(view.pid, {:new_log, feed_log("paused-model")})
    _ = :sys.get_state(view.pid)

    # Pausado: la fila se cuenta pero no entra al stream.
    refute has_element?(view, "#live-feed", "paused-model")
    assert has_element?(view, "#live-feed-paused", "1 nuevos")

    view |> element("#live-feed-pause") |> render_click()

    # Reanudar inserta lo que llegó; nunca recarga la lista.
    assert has_element?(view, "#live-feed", "paused-model")
    refute has_element?(view, "#live-feed-paused")
    refute :sys.get_state(view.pid).socket.assigns.log_paused
  end

  test "En vivo: el refresco en vivo actualiza los números de la banda", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats")
    # La banda (paquete de actividad + ranking de modelos) llega en una tarea
    # async propia: se espera antes de afirmar sobre la markup de la banda.
    _ = render_async(view, 2_000)

    antes = :sys.get_state(view.pid).socket.assigns.activity.totals.requests

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    group_with_log(%{
      cost: "0.0100",
      prompt_tokens: 1_000,
      completion_tokens: 500,
      inserted_at: DateTime.add(now, -5, :second)
    })

    # El camino real del refresco: `metrics:updated` coalesce en :reload_live,
    # que vuelve a lanzar la tarea de la banda. La banda vive ahora en UNA
    # entrada compartida de 3s (un cómputo por ventana, no uno por visor), así
    # que el refresco dentro de la misma ventana devuelve la entrada: el test
    # la invalida para ejercitar el recálculo de verdad.
    Tokengate.Metrics.DashboardCache.invalidate({:stats_live_activity})
    send(view.pid, :reload_live)
    _ = :sys.get_state(view.pid)
    _ = render_async(view, 2_000)

    despues = :sys.get_state(view.pid).socket.assigns.activity.totals.requests

    assert despues > antes
    assert has_element?(view, "#live-totals-requests-value", Stats.format_number(despues))
  end

  defp feed_rows(view) do
    view
    |> element("#live-feed")
    |> render()
    |> then(
      &length(Regex.scan(~r/class="flex items-center justify-between gap-2 text-xs py-1/, &1))
    )
  end

  # A log row the realtime broadcast would carry: only the fields the feed
  # paints, so no database is needed to exercise the insert path.
  defp feed_log(model) do
    %{
      id: Ecto.UUID.generate(),
      model_requested: model,
      model_responded: model,
      subject_type: "service",
      service: %{name: "svc-#{model}"},
      group_member: nil,
      group_member_id: nil,
      provider: nil,
      provider_status_code: nil,
      error_reason: nil,
      error_message: nil,
      status_code: 200,
      latency_ms: 12,
      prompt_tokens: 10,
      completion_tokens: 5,
      provider_cost_usd: Decimal.new("0.000100")
    }
  end

  defp order_before?(html, first, second) do
    with {first_pos, _len} <- :binary.match(html, first),
         {second_pos, _len} <- :binary.match(html, second) do
      first_pos < second_pos
    else
      _ -> false
    end
  end

  describe "hour_usage_bar_height/2 (sqrt scale)" do
    alias TokengateWeb.StatsHelpers, as: StatsLive

    test "the max value gets 100%" do
      assert StatsLive.hour_usage_bar_height(10_000, 10_000) == 100.0
    end

    test "sqrt scale lifts small values above the linear equivalent" do
      # lineal sería 1% (invisible); sqrt(0.01) = 10%
      assert StatsLive.hour_usage_bar_height(100, 10_000) == 10.0
    end

    test "enforces a visible minimum height" do
      assert StatsLive.hour_usage_bar_height(1, 1_000_000) == 8.0
    end

    test "zero max returns 0" do
      assert StatsLive.hour_usage_bar_height(0, 0) == 0
    end
  end

  describe "y_axis_ticks/2" do
    alias TokengateWeb.StatsHelpers, as: StatsLive

    test "returns ascending ticks up to a nice ceiling" do
      assert [_, _, _] = ticks = StatsLive.y_axis_ticks(950)
      assert ticks == Enum.sort(ticks)
      assert List.last(ticks) >= 950
    end

    test "ticks are nice round numbers for powers of ten" do
      assert StatsLive.y_axis_ticks(1000) == [333, 667, 1000]
    end

    test "handles tiny maxima" do
      assert [_, _, _] = StatsLive.y_axis_ticks(5)
    end
  end

  describe "listados rankeados (rango + buscador en vivo)" do
    # Los rankings de Users, Models y Providers se muestran como listado
    # rankeado (no tabla) con buscador que filtra en vivo. El puesto sale de la
    # clasificación COMPLETA, así que filtrar no renumera.

    test "providers: tabla única con medallas en el podio y liga al detalle", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      # Reliability/speed score ranking: the score only exists from 10 requests
      # per provider on, and its speed half is the period's min latency over the
      # provider's average. Below that floor every score is nil and the order
      # falls back to the provider NAME, which is what made the podium depend on
      # where the suite's unique counter sat. 11 requests at a distinct latency
      # each → 100 / 80 / 65, a strict order on the tested dimension.
      [a, b, c] =
        for latency <- [10, 20, 80], do: group_with_log(%{cost: "0.005", latency_ms: latency})

      for {fixture, latency} <- [{a, 10}, {b, 20}, {c, 80}], do: log_extra(fixture, 10, latency)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers")
      view = wait_stats_loaded(view)

      # The podium IS the score order: assert the scores themselves are
      # strictly decreasing and tie-free, not merely that three rows rendered.
      scores =
        :sys.get_state(view.pid).socket.assigns.provider_ranking
        |> Enum.map(& &1.score)

      assert length(scores) == 3
      assert scores == Enum.sort(scores, :desc)
      assert length(Enum.uniq(scores)) == 3

      # Tabla única (no listado), con buscador y la información básica en columnas.
      assert has_element?(view, "table #provider-table")
      assert has_element?(view, "#provider-table tr")
      assert has_element?(view, "#provider-list-search")
      assert has_element?(view, "#provider-ranking table thead th", "Requests")
      assert has_element?(view, "#provider-ranking table thead th", "Latencia")

      # Podium: icon medal for 1st/2nd/3rd with its color; the best score leads.
      assert has_element?(
               view,
               "#provider-ranking-row-#{a.provider.id} span[aria-label='Puesto 1'][class*='warning'] .hero-trophy"
             )

      assert has_element?(
               view,
               "#provider-ranking-row-#{b.provider.id} span[aria-label='Puesto 2'][class*='base-300'] .hero-trophy"
             )

      assert has_element?(
               view,
               "#provider-ranking-row-#{c.provider.id} span[aria-label='Puesto 3'][class*='secondary'] .hero-trophy"
             )

      # El nombre abre el interior del proveedor arrastrando el período.
      assert has_element?(
               view,
               "#provider-link-#{a.provider.id}[href*='/stats/providers/#{a.provider.id}'][href*='period=today']"
             )
    end

    test "providers: el buscador filtra en vivo sin renumerar los puestos", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      [a, b, c] =
        for latency <- [10, 20, 80], do: group_with_log(%{cost: "0.005", latency_ms: latency})

      log_extra(a, 2)
      log_extra(b, 1)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers")
      view = wait_stats_loaded(view)

      # Compare the exact rank before/after the search: ranks depend on the
      # provider scoring policy, not on the arbitrary fixture order.
      original_rank =
        :sys.get_state(view.pid).socket.assigns.provider_ranking
        |> Enum.find_index(&(&1.provider_id == c.provider.id))
        |> Kernel.+(1)

      # Filtering keeps the original ranking position instead of renumbering.
      view
      |> element("#provider-list-search-form")
      |> render_change(%{"value" => c.provider.name})

      assert has_element?(view, "#provider-ranking-row-#{c.provider.id}")
      refute has_element?(view, "#provider-ranking-row-#{a.provider.id}")
      refute has_element?(view, "#provider-ranking-row-#{b.provider.id}")

      assert has_element?(
               view,
               "#provider-ranking-row-#{c.provider.id} span[aria-label='Puesto #{original_rank}']"
             )
    end

    test "providers: sin coincidencias muestra el estado vacío", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers")
      view = wait_stats_loaded(view)

      view
      |> element("#provider-list-search-form")
      |> render_change(%{"value" => "no-existe-este-proveedor"})

      assert has_element?(view, "#provider-list-empty")
      refute has_element?(view, "#provider-table tr")
    end

    test "detalle del proveedor: métricas, modelos y quién lo usa", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      fixture = group_with_log(%{cost: "0.005"})
      log_extra(fixture, 1)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers/#{fixture.provider.id}?period=today")
      view = wait_stats_loaded(view)

      # Sigue siendo la pestaña Proveedores, con vuelta a la tabla.
      assert has_element?(view, "#nav-providers.btn-primary")
      assert has_element?(view, "#provider-back[href*='/stats/providers']")
      assert has_element?(view, "#provider-detail-header", fixture.provider.name)

      # Sus métricas: costo (2 × 0.005), requests y latencia del período.
      assert has_element?(view, "#provider-kpi-cost")
      assert has_element?(view, "#provider-kpi-requests")
      assert has_element?(view, "#provider-kpi-tokens")
      assert has_element?(view, "#provider-kpi-latency")
      assert view |> element("#provider-kpi-cost") |> render() =~ "0.01"

      # Los modelos que sirve y los usuarios/servicios/perfiles de límites que lo usan.
      assert has_element?(view, "#provider-models #provider-model-#{fixture.model.id}")
      assert has_element?(view, "#provider-users #provider-user-#{fixture.owner.id}")
      assert has_element?(view, "#provider-groups #provider-group-#{fixture.group.id}")

      # El período del detalle es el que trae la URL.
      view |> element("#period-week") |> render_click()
      assert has_element?(view, "#provider-metrics-period", "Esta semana")
    end

    test "detalle del proveedor: las tablas largas se despliegan con Ver más", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      fixture = group_with_log(%{cost: "0.005"})
      # 10 modelos extra que sirve el MISMO proveedor → 11 filas en su tabla.
      extra_breakdown_rows(fixture, :models, 10)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers/#{fixture.provider.id}?period=today")
      view = wait_stats_loaded(view)

      # Primera página: 10 filas y el botón para lo que falta. El pie sigue
      # midiendo el período completo, no lo desplegado.
      assert count_rows(view, "#provider-models tr") == 10
      assert has_element?(view, "#provider-models-more")

      view |> element("#provider-models-more") |> render_click()

      assert count_rows(view, "#provider-models tr") == 11
      refute has_element?(view, "#provider-models-more")

      # Cada tabla lleva su propia clave: desplegar una no despliega las otras.
      refute has_element?(view, "#provider-users-more")
      refute has_element?(view, "#provider-services-more")
      refute has_element?(view, "#provider-groups-more")
    end

    test "listados: las tablas se despliegan con Ver más", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      fixture = group_with_log(%{cost: "0.005"})
      # Filas extra por listado → 11 filas en cada tabla, una más que la página.
      # Servicios pide 11: el log del fixture es por miembro, así que ese
      # listado sólo ve los servicios extra.
      extra_breakdown_rows(fixture, :providers, 10)
      extra_breakdown_rows(fixture, :models, 10)
      extra_breakdown_rows(fixture, :groups, 10)
      # Sin filas extra de `:users`: cada perfil de límites extra trae su propio dueño (un
      # usuario vive en UNA sola sub), así que esa tabla ya llega a 11 filas.
      extra_breakdown_rows(fixture, :services, 11)

      conn = login(conn, admin, password)

      for {path, rows_selector, more_id} <- [
            {~p"/stats/providers", "#provider-table tr", "#provider-list-more"},
            {~p"/stats/models", "#model-table tr", "#model-list-more"},
            {~p"/stats/profiles", "#group-table tr", "#group-list-more"},
            {~p"/stats/users", "#user-table tr", "#user-list-more"},
            {~p"/stats/services", "#service-table tr", "#service-list-more"}
          ] do
        {:ok, list_view, _html} = live(conn, path)
        list_view = wait_stats_loaded(list_view)

        # Primera página de 10 y el resto detrás del botón...
        assert count_rows(list_view, rows_selector) == 10
        assert has_element?(list_view, more_id)

        # ...que al pulsarlo suelta la fila que faltaba y desaparece.
        list_view |> element(more_id) |> render_click()

        assert count_rows(list_view, rows_selector) == 11
        refute has_element?(list_view, more_id)
      end
    end

    test "detalle de grupo y de servicio: las tablas largas se despliegan con Ver más", %{
      conn: conn
    } do
      %{user: admin, password: password} = register("admin")

      fixture = group_with_log(%{cost: "0.005"})
      # 10 modelos extra servidos al mismo perfil de límites → 11 filas en su tabla.
      extra_breakdown_rows(fixture, :models, 10)

      {:ok, service} = Accounts.create_service(%{name: "svc-#{unique()}"})
      log_for_service(service, fixture.provider, fixture.model)
      extra_breakdown_rows(%{provider: fixture.provider, service: service}, :service_models, 10)

      conn = login(conn, admin, password)

      {:ok, group_view, _html} = live(conn, ~p"/stats/profiles/#{fixture.group.id}?period=today")
      group_view = wait_stats_loaded(group_view)

      assert count_rows(group_view, "#group-models tr") == 10
      assert has_element?(group_view, "#group-detail-models-more")

      group_view |> element("#group-detail-models-more") |> render_click()

      assert count_rows(group_view, "#group-models tr") == 11
      refute has_element?(group_view, "#group-detail-models-more")

      # Los miembros del perfil de límites caben enteros: esa tabla no gana botón.
      refute has_element?(group_view, "#group-detail-members-more")

      # La vista ligera del drilldown ya no existe: la fila del tab Servicios
      # navega al detalle completo (/stats/services/:id).
      {:ok, services_view, _html} = live(conn, ~p"/stats/services?period=today")
      services_view = wait_stats_loaded(services_view)

      assert has_element?(services_view, "#service-link-#{service.id}")
      refute has_element?(services_view, "#service-kpi-cost")
    end

    test "detalle del proveedor: un id que no existe avisa en vez de romper", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers/#{Ecto.UUID.generate()}")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#provider-not-found")
      refute has_element?(view, "#provider-kpi-cost")
    end

    test "models: la pestaña es la tabla de consumo con buscador", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      # The model tab ranks the breakdown by request_count in the period (see
      # stats/models.ex), so the fixture must make the counts DISTINCT: a tie is
      # resolved by the arbitrary order the aggregate returns. 11 vs 10 requests.
      [a, b] = for latency <- [10, 20], do: group_with_log(%{cost: "0.005", latency_ms: latency})
      log_extra(a, 10, 10)
      log_extra(b, 9, 20)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/models")
      view = wait_stats_loaded(view)

      assert has_element?(view, "table #model-table")
      assert has_element?(view, "#model-list-search")
      assert has_element?(view, "#model-ranking table thead th", "Costo")
      # Una sola tabla: el listado rankeado ya no existe.
      refute has_element?(view, "#model-list")

      # Rank = position by request_count: `a` has one request more than `b`, so
      # it takes first place with the gold medal.
      assert has_element?(
               view,
               "#model-ranking-row-#{a.model.id} span[aria-label='Puesto 1'][class*='warning'] .hero-trophy"
             )

      # El nombre enlaza al detalle propio del modelo.
      assert has_element?(view, "#model-link-#{a.model.id}")

      # Filtra por nombre de modelo: queda sólo la fila que coincide, y
      # conserva su puesto (filtrar no renumera).
      view |> element("#model-list-search-form") |> render_change(%{"value" => b.model.name})

      assert has_element?(view, "#model-ranking-row-#{b.model.id}")
      refute has_element?(view, "#model-ranking-row-#{a.model.id}")

      assert has_element?(
               view,
               "#model-ranking-row-#{b.model.id} span[aria-label='Puesto 2']"
             )
    end

    test "users: el buscador filtra la tabla por correo o por nombre", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      [a, b] = for _ <- 1..2, do: group_with_log(%{cost: "0.005"})
      log_extra(a, 1)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/users")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#user-table")
      assert has_element?(view, "#bd-user-#{a.owner.id}")
      assert has_element?(view, "#bd-user-#{b.owner.id}")

      # Por correo: queda sólo el que coincide.
      view |> element("#user-list-search-form") |> render_change(%{"value" => b.owner.email})

      refute has_element?(view, "#bd-user-#{a.owner.id}")
      assert has_element?(view, "#bd-user-#{b.owner.id}")

      # Y se puede buscar por NOMBRE (no sólo por correo).
      view |> element("#user-list-search-form") |> render_change(%{"value" => b.owner.name})

      assert has_element?(view, "#bd-user-#{b.owner.id}")

      # Sin coincidencias avisa en vez de dejar la tabla vacía sin explicación.
      view
      |> element("#user-list-search-form")
      |> render_change(%{"value" => "nadie-coincide-aca"})

      assert has_element?(view, "#user-list-empty")
      refute has_element?(view, "#user-table")
    end

    test "las tablas analíticas usan el componente .table (sortable + tooltip)", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/users")
      view = wait_stats_loaded(view)

      # El id del componente vive en el <tbody>: ya no hay un <table id="…">.
      assert has_element?(view, "table tbody#user-table")
      refute has_element?(view, "#user-table tbody")

      # Headers ordenables los dibuja el componente (button + phx-value-field).
      assert has_element?(
               view,
               "#user-ranking table thead th button[phx-click='sort'][phx-value-field='user_email']"
             )

      # Y la flecha ▲/▼ la pinta el componente en el campo activo (cost_usd desc).
      assert has_element?(
               view,
               "#user-ranking table thead th button[phx-value-field='cost_usd'] span",
               "▼"
             )

      # Tooltip del componente (data-tip) en la columna de crédito.
      assert has_element?(view, "#user-ranking table thead th span[data-tip]")

      # Los totales del pie se conservan como resumen bajo la tabla.
      assert has_element?(view, "#user-table-totals")
    end

    test "groups y services: buscador en vivo sobre su tabla", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      [a, b] = for _ <- 1..2, do: group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)

      # Perfiles de límites: el buscador filtra por nombre de perfil de límites.
      {:ok, groups, _html} = live(conn, ~p"/stats/profiles")
      groups = wait_stats_loaded(groups)

      assert has_element?(groups, "#bd-group-#{a.group.id}")
      assert has_element?(groups, "#bd-group-#{b.group.id}")

      groups |> element("#group-list-search-form") |> render_change(%{"value" => b.group.name})

      refute has_element?(groups, "#bd-group-#{a.group.id}")
      assert has_element?(groups, "#bd-group-#{b.group.id}")

      # Servicios: mismo contrato (una tabla + buscador). El desglose existe en
      # cuanto hay logs de servicio en el período.
      {:ok, service} = Accounts.create_service(%{name: "svc-#{unique()}"})

      {:ok, _log} =
        Logs.log_request(%{
          subject_type: "service",
          service_id: service.id,
          provider_id: b.provider.id,
          model_requested: b.model.name,
          model_id: b.model.id,
          status_code: 200,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: "0.005",
          latency_ms: 42,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      {:ok, services, _html} = live(conn, ~p"/stats/services")
      services = wait_stats_loaded(services)

      assert has_element?(services, "#service-table")
      assert has_element?(services, "#service-list-search")
      assert has_element?(services, "#bd-service-#{service.id}")
      assert has_element?(services, "#service-link-#{service.id}")
    end

    test "el filtro se limpia al cambiar de sección", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers")
      view = wait_stats_loaded(view)

      view
      |> element("#provider-list-search-form")
      |> render_change(%{"value" => "algo-que-no-coincide"})

      assert has_element?(view, "#provider-list-empty")

      # Navegar a otra sección no arrastra el filtro (escondería filas sin
      # motivo visible).
      {:ok, view, _html} = live(conn, ~p"/stats/models")

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.list_search == ""
    end
  end

  # El perfil de límites de una fila de usuario/miembro es SIEMPRE navegable a su detalle.
  # El desglose por usuario traía los ids de perfil de límites bajo el campo `group_names` y
  # los tiraba al resolver el nombre, así que la columna quedaba como texto
  # muerto; el de miembros ni siquiera seleccionaba el id del perfil de límites.
  #
  # Un usuario ahora vive en UNA sola sub, así que la fila lleva un único
  # vínculo: el caso multi-perfil de límites dejó de existir por invariante de la DB.
  describe "vínculos al grupo desde listados de usuarios y miembros" do
    test "users: el grupo de la fila enlaza a su detalle", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/users?period=today")
      view = wait_stats_loaded(view)

      assert has_element?(
               view,
               "#user-group-#{fixture.owner.id}-#{fixture.group.id}[href*='/stats/profiles/#{fixture.group.id}'][href*='period=today']",
               fixture.group.name
             )
    end

    test "detalle del proveedor: el grupo de cada usuario enlaza a su detalle", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = group_with_log(%{cost: "0.005"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers/#{fixture.provider.id}?period=today")
      view = wait_stats_loaded(view)

      assert has_element?(
               view,
               "#provider-user-group-#{fixture.owner.id}-#{fixture.group.id}[href*='/stats/profiles/#{fixture.group.id}']",
               fixture.group.name
             )
    end

    test "detalle del modelo: el grupo de cada miembro y de cada grupo enlaza", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = group_with_log(%{cost: "0.005"})
      member = hd(Accounts.list_group_members_for_group(fixture.group.id))

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/models/#{fixture.model.id}?period=today")
      view = wait_stats_loaded(view)

      # La tabla de miembros lleva el perfil de límites de cada fila enlazado...
      assert has_element?(
               view,
               "#bd-model-member-group-#{member.id}[href*='/stats/profiles/#{fixture.group.id}']",
               fixture.group.name
             )

      # ...y la de perfiles de límites también, igual que en el detalle de proveedor (antes
      # era texto plano aunque la fila ya traía el id del perfil de límites).
      assert has_element?(
               view,
               "#bd-model-group-link-#{fixture.group.id}[href*='/stats/profiles/#{fixture.group.id}']",
               fixture.group.name
             )
    end
  end

  # La pestaña Agents agrupa por identidad NORMALIZADA en lectura: los buckets
  # crudos (agent_type, client_agent) se identifican con Tokengate.Agents y se
  # mergean por key. Dos versiones patch de opencode colapsan en "opencode v2"
  # y claude-cli se lee como "Claude Code", nunca el User-Agent crudo.
  describe "pestaña agents (identidad normalizada en lectura)" do
    test "una fila por agente identificado, con sus totales y su reparto", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = group_with_log(%{})

      log_agent(fixture, "opencode/2.1.4",
        cost: "0.010",
        latency_ms: 100,
        prompt_tokens: 100,
        completion_tokens: 20
      )

      log_agent(fixture, "opencode/2.0.9",
        cost: "0.010",
        latency_ms: 200,
        prompt_tokens: 50,
        completion_tokens: 10
      )

      log_agent(fixture, "claude-cli/2.0.1 (external, cli)",
        cost: "0.005",
        latency_ms: 400,
        prompt_tokens: 30,
        completion_tokens: 5,
        status_code: 429
      )

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/agents?period=today")
      view = wait_stats_loaded(view)

      # El nav lleva a la pestaña y la marca activa.
      assert has_element?(view, "#nav-agents[href*='/stats/agents']")
      assert has_element?(view, "#nav-agents.btn-primary")
      assert has_element?(view, "#agent-ranking table thead th", "Agente")

      # UNA fila por agente canónico: los dos buckets de opencode se mergean.
      assert count_rows(view, "#agents-table tr") == 2

      assert has_element?(view, ~s([id="agent-row-opencode|2"]), "opencode v2")
      assert has_element?(view, ~s([id="agent-row-Claude Code"]), "Claude Code")

      # Merge por key: requests/costo/tokens sumados, latencia ponderada.
      assigns = :sys.get_state(view.pid).socket.assigns
      assert [opencode_row, claude_row] = assigns.agent_ranking
      assert opencode_row.key == "opencode|2"
      assert opencode_row.label == "opencode v2"
      assert opencode_row.request_count == 2
      assert Decimal.equal?(opencode_row.cost_usd, Decimal.new("0.02"))
      assert opencode_row.prompt_tokens == 150
      assert opencode_row.completion_tokens == 30
      assert opencode_row.avg_latency_ms == 150
      assert opencode_row.error_count == 0
      assert opencode_row.share == 0.8

      assert claude_row.key == "Claude Code"
      assert claude_row.request_count == 1
      assert claude_row.error_count == 1
      assert claude_row.error_rate == 1.0
      assert claude_row.share == 0.2

      # Orden por gasto desc (el ranking entra así, no por volumen).
      assert Decimal.compare(opencode_row.cost_usd, claude_row.cost_usd) == :gt

      # Costo y errores pintados en la fila del agente.
      assert has_element?(view, ~s([id="agent-row-opencode|2"]), "$0.02")
      assert has_element?(view, ~s([id="agent-row-Claude Code"]), "100.0%")

      # Totales del período (todas las filas, no sólo las visibles).
      assert has_element?(view, "#agents-table-totals", "Total · 2 agentes")
      assert has_element?(view, "#agents-table-totals", "$0.025")
      assert has_element?(view, "#agents-table-totals", "180")
      assert has_element?(view, "#csv-agents[href='/stats/export?type=agents&period=today']")

      # Filtrar por agente actualiza los totales y mantiene la medalla del podio.
      view |> element("#agent-list-search-form") |> render_change(%{"value" => "Claude"})
      assert has_element?(view, ~s([id="agent-row-Claude Code"]))
      refute has_element?(view, ~s([id="agent-row-opencode|2"]))
      assert has_element?(view, "#agents-table-totals", "Total · 1 agentes")
      assert has_element?(view, "#agents-table-totals", "$0.005")
    end

    test "sin tráfico de agentes muestra el estado vacío", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      group_with_log(%{})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/agents?period=today")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#agents-table-empty")
      assert has_element?(view, "#agent-empty")
      refute has_element?(view, "#agents-table tr")
      assert has_element?(view, "#agents-table-totals", "Total · 0 agentes")
    end

    test "providers: columnas ordenables y barra de totales filtrada", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      a = group_with_log(%{cost: "0.005", latency_ms: 10})
      b = group_with_log(%{cost: "0.005", latency_ms: 80})
      log_extra(a, 10, 10)
      log_extra(b, 12, 80)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/providers?period=today")
      view = wait_stats_loaded(view)

      assert has_element?(
               view,
               "#provider-ranking table thead th button[phx-click='sort'][phx-value-field='request_count']"
             )

      assert has_element?(
               view,
               "#provider-ranking table thead th button[phx-click='sort'][phx-value-field='score']"
             )

      assert has_element?(view, "#provider-table-totals", "Total · 2 proveedores")
      assert has_element?(view, "#provider-table-totals", "24")

      # Ordenar por requests desc coloca b (13 req) antes que a (11 req).
      view
      |> element("button[phx-click='sort'][phx-value-field='request_count']")
      |> render_click()

      html = render(view)

      assert order_before?(
               html,
               "provider-ranking-row-#{b.provider.id}",
               "provider-ranking-row-#{a.provider.id}"
             )

      # Filtrar recalcula el pie.
      view
      |> element("#provider-list-search-form")
      |> render_change(%{"value" => a.provider.name})

      assert has_element?(view, "#provider-table-totals", "Total · 1 proveedores")
      assert has_element?(view, "#provider-table-totals", "11")
    end

    test "services y users: CSV href interpola periodo y totales reflejan el filtro", %{
      conn: conn
    } do
      %{user: admin, password: password} = register("admin")
      [a, b] = for _ <- 1..2, do: group_with_log(%{cost: "0.005"})

      {:ok, svc1} = Accounts.create_service(%{name: "svc-alpha-#{unique()}"})
      {:ok, svc2} = Accounts.create_service(%{name: "svc-beta-#{unique()}"})
      log_for_service(svc1, a.provider, a.model)
      log_for_service(svc2, b.provider, b.model)

      conn = login(conn, admin, password)

      {:ok, services_view, _html} = live(conn, ~p"/stats/services?period=week")
      services_view = wait_stats_loaded(services_view)

      assert has_element?(
               services_view,
               "#csv-services[href='/stats/export?type=services&period=week']"
             )

      services_view
      |> element("#service-list-search-form")
      |> render_change(%{"value" => svc1.name})

      assert has_element?(services_view, "#service-table-totals", "Total · 1 servicios")

      {:ok, users_view, _html} = live(conn, ~p"/stats/users?period=week")
      users_view = wait_stats_loaded(users_view)

      assert has_element?(users_view, "#csv-users[href='/stats/export?type=users&period=week']")

      users_view
      |> element("#user-list-search-form")
      |> render_change(%{"value" => b.owner.email})

      assert has_element?(users_view, "#user-table-totals", "Total · 1 usuarios")
    end
  end

  test "invalid sort field and malformed UUID params never crash StatsLive", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/models?period=today&model_id=not-a-uuid")
    view = wait_stats_loaded(view)

    # Forged sort field must be ignored cleanly (no String.to_existing_atom crash).
    render_hook(view, "sort", %{"field" => "never_existed_atom_xyz_999"})
    assert has_element?(view, "#stats-content")

    {:ok, group_view, _html} = live(conn, ~p"/stats/profiles/not-a-uuid")
    _ = wait_stats_loaded(group_view)
    assert has_element?(group_view, "#stats-content")

    {:ok, prov_view, _html} = live(conn, ~p"/stats/providers/not-a-uuid")
    _ = wait_stats_loaded(prov_view)
    assert has_element?(prov_view, "#stats-content")
  end

  # ── Cobertura de coste ──────────────────────────────────────────────────

  # Dos modelos servidos por un proveedor con las cuatro procedencias:
  # A (mixto: 1 de pago + 1 gratis), B (2 sin precio), C (2 legado $0 sin
  # `cost_source`, que entran en gratis). La identidad del total: 6 requests
  # = 1 pago + 3 gratis + 2 sin precio.
  defp coverage_with_models do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Coverage Group #{u}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "coverage-#{u}@example.com",
        name: "Coverage #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Coverage Prov #{u}", base_url: "http://localhost:1"})

    models =
      for suffix <- ["mixto", "exuesto", "legado"] do
        {:ok, model} =
          Providers.create_model(%{name: "coverage-#{suffix}-#{u}", context_window: 128_000})

        model
      end

    [model_mixed, model_unpriced, model_legacy] = models
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # A: 1 de pago (upstream, $0.005) + 1 gratis (manual, $0)
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model_mixed.id,
        model_requested: model_mixed.name,
        model_responded: model_mixed.name,
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.005",
        cost_source: "upstream",
        latency_ms: 42,
        streaming: false,
        inserted_at: now
      })

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model_mixed.id,
        model_requested: model_mixed.name,
        model_responded: model_mixed.name,
        status_code: 200,
        prompt_tokens: 30,
        completion_tokens: 20,
        provider_cost_usd: "0",
        cost_source: "manual",
        latency_ms: 20,
        streaming: false,
        inserted_at: now
      })

    # B: 2 sin precio (unpriced, $0) — 10 in / 5 out cada una
    for _ <- 1..2 do
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: model_unpriced.id,
          model_requested: model_unpriced.name,
          model_responded: model_unpriced.name,
          status_code: 200,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: "0",
          cost_source: "unpriced",
          latency_ms: 15,
          streaming: false,
          inserted_at: now
        })
    end

    # C: 2 legado $0 (entran en gratis)
    for _ <- 1..2 do
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: model_legacy.id,
          model_requested: model_legacy.name,
          model_responded: model_legacy.name,
          status_code: 200,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: "0",
          latency_ms: 15,
          streaming: false,
          inserted_at: now
        })
    end

    %{
      member: member,
      provider: provider,
      model_mixed: model_mixed,
      model_unpriced: model_unpriced,
      model_legacy: model_legacy
    }
  end

  describe "cobertura de coste en el hub (/stats/overview)" do
    test "la card muestra la identidad: pago, gratis y sin precio", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      _fixture = coverage_with_models()

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/overview")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#cost-coverage")
      assert has_element?(view, "#cost-coverage-paid", "De pago")
      assert has_element?(view, "#cost-coverage-free", "Gratis")
      assert has_element?(view, "#cost-coverage-unpriced", "Sin precio")
      refute has_element?(view, "#cost-coverage-unclassified")

      # La identidad se lee en los porcentajes: 1+3+2 = 6 requests (el
      # legado $0 entra en gratis).
      assert has_element?(view, "#cost-coverage-paid", "16.7%")
      assert has_element?(view, "#cost-coverage-free", "50.0%")
      assert has_element?(view, "#cost-coverage-unpriced", "33.3%")

      # Tokens gratis (30+20) + sin precio (2×15) = 80 del período.
      assert has_element?(
               view,
               "#cost-coverage",
               "80 tokens corrieron gratis o sin precio conocido"
             )
    end

    test "sin tráfico la card dice No data", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/overview?period=yesterday")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#cost-coverage")
      assert has_element?(view, "#cost-coverage", "Sin datos")
    end
  end

  describe "pestaña models: columna Tarifa y filtro por estado de precio" do
    test "badge por fila y etiqueta del estado dominante", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = coverage_with_models()

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/models?period=today")
      view = wait_stats_loaded(view)

      assert has_element?(view, "#model-price-filter")
      assert has_element?(view, "#price-filter-all")
      assert has_element?(view, "#price-filter-unpriced")
      # Ya no existe el filtro "sin clasificar": el resto $0 entra en gratis.
      refute has_element?(view, "#price-filter-unclassified")

      assert has_element?(view, "#model-price-status-#{fixture.model_mixed.id}", "Mixto")
      assert has_element?(view, "#model-price-status-#{fixture.model_unpriced.id}", "Sin precio")

      # El legado ($0 sin `cost_source`) ya no se etiqueta "Sin clasificar":
      # entra en el cubo gratis.
      assert has_element?(
               view,
               "#model-price-status-#{fixture.model_legacy.id}",
               "Gratis"
             )
    end

    test "el filtro por URL oculta lo demás sin recargar datos", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      fixture = coverage_with_models()

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/stats/models?period=today")
      view = wait_stats_loaded(view)

      render_patch(view, ~p"/stats/models?period=today&price_status=unpriced")

      assert has_element?(view, "#model-ranking-row-#{fixture.model_unpriced.id}")

      refute has_element?(view, "#model-ranking-row-#{fixture.model_mixed.id}")
      refute has_element?(view, "#model-ranking-row-#{fixture.model_legacy.id}")

      # Un valor forjado se ignora: la tabla completa de vuelta.
      render_patch(view, ~p"/stats/models?period=today&price_status=sandbox")

      assert has_element?(view, "#model-ranking-row-#{fixture.model_unpriced.id}")
      assert has_element?(view, "#model-ranking-row-#{fixture.model_mixed.id}")
    end
  end
end
