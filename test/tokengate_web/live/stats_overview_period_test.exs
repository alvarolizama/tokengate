defmodule TokengateWeb.StatsOverviewPeriodTest do
  @moduledoc """
  The Overview tab over a period: the same dashboard as Live, drawn from
  `Tokengate.Metrics.Activity.period/1` and compared with the period before it.

  These tests drive the page, not the components: every block is asserted by
  its DOM id, the switches (consumer tab, chart metric, requests search) are
  clicked and must not re-read data, and a 30-day window must come out of the
  package already cut in days.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "overview-#{u}@example.com",
        name: "Overview #{u}",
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

  # A user and a service spending in the period, one of them with an error, so
  # every block has something to rank: the band splits by subject, "what
  # changed" has movements, the consumer tabs have rows and the requests table
  # has both a pricy row and a failed one.
  defp seed_fixture do
    u = unique()
    %{user: owner} = register("user")

    {:ok, group} = Accounts.create_group(%{name: "ovw-grp-#{u}"})
    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})
    {:ok, service} = Accounts.create_service(%{name: "ovw-svc-#{u}"})

    {:ok, provider} =
      Providers.create_provider(%{name: "ovw-prov-#{u}", base_url: "http://localhost:1"})

    {:ok, model_expensive} =
      Providers.create_model(%{
        name: "ovw-opus-#{u}",
        context_window: 200_000,
        market_input_price_per_1m: Decimal.new("15.00"),
        market_output_price_per_1m: Decimal.new("75.00")
      })

    {:ok, model_cheap} =
      Providers.create_model(%{
        name: "ovw-mini-#{u}",
        context_window: 128_000,
        market_input_price_per_1m: Decimal.new("0.15"),
        market_output_price_per_1m: Decimal.new("0.60")
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model_expensive.id,
        model_requested: model_expensive.name,
        model_responded: model_expensive.name,
        agent_type: "claude-code",
        client_agent: "claude-code/2.1.0",
        status_code: 200,
        prompt_tokens: 1000,
        completion_tokens: 500,
        provider_cost_usd: Decimal.new("1.2500"),
        latency_ms: 850,
        streaming: true,
        inserted_at: now
      })

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
        model_id: model_cheap.id,
        model_requested: model_cheap.name,
        model_responded: model_cheap.name,
        agent_type: "api",
        client_agent: "python-sdk/1.0",
        status_code: 502,
        prompt_tokens: 200,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.0100"),
        latency_ms: 120,
        streaming: false,
        inserted_at: now
      })

    %{
      owner: owner,
      service: service,
      provider: provider,
      model_expensive: model_expensive,
      model_cheap: model_cheap
    }
  end

  defp wait_stats_loaded(view) do
    _ = render_async(view)
    view
  end

  test "every block of the dashboard is on the page", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{owner: owner, service: service, model_expensive: expensive} = seed_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    view = wait_stats_loaded(view)

    # Banda del período, cambios, gráfica, consumidores, proveedores y
    # requests: el mismo tablero que En vivo, en el orden del diseño.
    for id <- [
          "#overview-totals",
          "#overview-changes",
          "#overview-chart",
          "#overview-consumers",
          "#overview-providers",
          "#overview-requests"
        ] do
      assert has_element?(view, id), "missing #{id}"
    end

    # La banda del período declara la ventana y desglosa por sujeto.
    assert has_element?(view, "#overview-totals-window")
    assert has_element?(view, "#overview-totals-cost-value")
    assert has_element?(view, "#overview-totals-cost-share-user", "Usuarios")
    assert has_element?(view, "#overview-totals-cost-share-service", "Servicios")
    assert has_element?(view, "#overview-totals-error-rate")

    # Lo que más cambió: cuatro dimensiones, costo y tasa de error cada una.
    for dim <- ~w(users services models providers) do
      assert has_element?(view, "#overview-changes-#{dim}")
      assert has_element?(view, "#overview-changes-#{dim}-cost")
      assert has_element?(view, "#overview-changes-#{dim}-errors")
    end

    assert has_element?(view, "#overview-changes-models-cost-row-0", expensive.name)

    # La gráfica del período avisa que el período anterior va encima.
    assert has_element?(view, "#overview-chart-hint")
    assert has_element?(view, "#overview-chart-legend-previous")

    # Proveedores: la tabla del período, con latencia y aperturas del breaker.
    assert has_element?(view, "#overview-providers-table")
    assert has_element?(view, "#overview-providers-provider-0-avg-latency")
    assert has_element?(view, "#overview-providers-provider-0-opens")

    # Requests del período: la más cara primero y la que falló en su lista.
    assert has_element?(view, "#overview-requests-table")
    assert has_element?(view, "#overview-requests-row-0", expensive.name)

    # El usuario dueño del gasto aparece en la pestaña de usuarios.
    assert has_element?(view, "#overview-consumers-panel", owner.name)
    refute has_element?(view, "#overview-consumers-panel", service.name)
  end

  test "the consumer tab and the chart metric switch without re-reading", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{service: service} = seed_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    view = wait_stats_loaded(view)

    before = :sys.get_state(view.pid).socket.assigns.activity

    view |> element("#overview-consumers-tab-services") |> render_click()

    assert has_element?(view, "#overview-consumers-panel[data-tab='services']")
    assert has_element?(view, "#overview-consumers-panel", service.name)

    view |> element("#overview-chart-metric-cost") |> render_click()

    assert has_element?(view, "#overview-chart-metric-cost.btn-primary")
    assert :sys.get_state(view.pid).socket.assigns.activity_metric == :cost

    # Nada de lo anterior relee el paquete del período.
    assert :sys.get_state(view.pid).socket.assigns.activity == before
  end

  test "a 30-day window is drawn one bar per day", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=30d")
    view = wait_stats_loaded(view)

    series = :sys.get_state(view.pid).socket.assigns.activity.series

    # Un punto por día: treinta días no caben en las 24 horas de un día.
    assert Enum.all?(series, &(&1.interval == :day))
    assert length(series) > 24
    assert has_element?(view, "#overview-chart-bar-24")

    # Y el período anterior se superpone: la leyenda lo declara y la primera
    # barra trae su marca.
    assert has_element?(view, "#overview-chart-legend-previous")
  end

  test "the requests table filters with the search box and never reloads", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{model_expensive: expensive} = seed_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    view = wait_stats_loaded(view)

    assert has_element?(view, "#overview-requests-row-1")
    before = :sys.get_state(view.pid).socket.assigns.activity

    view
    |> element("#overview-requests-search-form")
    |> render_change(%{"requests" => %{"q" => expensive.name}})

    # Una sola fila sobrevive al filtro y el resto desaparece.
    assert has_element?(view, "#overview-requests-row-0", expensive.name)
    refute has_element?(view, "#overview-requests-row-1")

    assert :sys.get_state(view.pid).socket.assigns.requests_search == expensive.name
    # El `?q=` es una asignación: el paquete del período no se vuelve a leer.
    assert :sys.get_state(view.pid).socket.assigns.activity == before
  end

  test "overview_requests excludes router_decision before SQL LIMIT", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{provider: provider, model_cheap: model} = seed_fixture()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    owner = register("user")
    {:ok, group} = Accounts.create_group(%{name: "ovw-dec-grp-#{unique()}"})
    {:ok, member} = Accounts.create_group_member(%{user_id: owner.user.id, group_id: group.id})

    # More decision rows than the failed-list SQL LIMIT (20): they must not
    # consume the LIMIT slots before the in-memory reject.
    for i <- 1..25 do
      {:ok, _} =
        Logs.log_request(%{
          subject_type: "user",
          user_id: owner.user.id,
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: model.id,
          model_requested: "router",
          model_responded: model.name,
          status_code: 200,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: Decimal.new("0.010000"),
          latency_ms: 0,
          request_type: "router_decision",
          inserted_at: DateTime.add(now, i, :second)
        })
    end

    for i <- 0..6 do
      {:ok, _} =
        Logs.log_request(%{
          subject_type: "user",
          user_id: owner.user.id,
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: model.id,
          model_requested: model.name,
          model_responded: model.name,
          status_code: 503,
          prompt_tokens: 10,
          completion_tokens: 5,
          provider_cost_usd: Decimal.new("0.010000"),
          latency_ms: 10,
          inserted_at: DateTime.add(now, -i, :second)
        })
    end

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=30d")
    view = wait_stats_loaded(view)
    assigns = :sys.get_state(view.pid).socket.assigns

    assert Enum.count(assigns.requests_failed_rows, &(&1.status_code == 503)) == 7
    refute Enum.any?(assigns.requests_rows, &(&1.request_type == "router_decision"))
    refute Enum.any?(assigns.requests_failed_rows, &(&1.request_type == "router_decision"))
  end

  test "the failed list of the requests table switches without a query", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{model_cheap: cheap} = seed_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    view = wait_stats_loaded(view)

    before = :sys.get_state(view.pid).socket.assigns

    # The hint tells how many newest rows each ranking really looks at.
    assert has_element?(view, "#overview-requests-hint", "500")

    view |> element("#overview-requests-mode-errors") |> render_click()

    assert has_element?(view, "#overview-requests-mode-errors.btn-primary")
    assert has_element?(view, "#overview-requests-hint", "20")
    refute has_element?(view, "#overview-requests-hint", "500")
    assert has_element?(view, "#overview-requests-row-0", cheap.name)
    assert :sys.get_state(view.pid).socket.assigns.requests_mode == :errors

    redes = :sys.get_state(view.pid).socket.assigns
    assert redes.activity == before.activity
    assert redes.requests_failed_rows == before.requests_failed_rows
  end

  test "a second render of the same period reuses the cached previous summary", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_fixture()

    conn = login(conn, admin, password)
    {:ok, first, _html} = live(conn, ~p"/stats/overview?period=today")
    first = wait_stats_loaded(first)
    first_assigns = :sys.get_state(first.pid).socket.assigns

    # Segunda vista del MISMO período sobre otra conexión: el resumen anterior
    # sale del cache, así que los KPI y sus deltas son los mismos.
    {:ok, second, _html} = live(conn, ~p"/stats/overview?period=today")
    second = wait_stats_loaded(second)
    second_assigns = :sys.get_state(second.pid).socket.assigns

    assert Decimal.equal?(
             first_assigns.metrics.cost_usd,
             second_assigns.metrics.cost_usd
           )

    assert is_map(second_assigns.metrics.deltas)
    assert has_element?(second, "#kpi-cost")
    assert has_element?(second, "#overview-totals")
  end

  test "Overview cost coverage card shows total, paid, free, and unpriced tokens", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    %{owner: owner, model_cheap: cheap, provider: provider} = seed_fixture()
    member = Tokengate.Repo.get_by!(Tokengate.Accounts.GroupMember, user_id: owner.id)

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # Add a free manual request (200 tokens) and an unpriced request (100 tokens)
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: cheap.id,
        model_requested: cheap.name,
        model_responded: cheap.name,
        status_code: 200,
        prompt_tokens: 150,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0"),
        cost_source: "manual",
        latency_ms: 40,
        streaming: false,
        inserted_at: DateTime.add(now, -20, :second)
      })

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: cheap.id,
        model_requested: cheap.name,
        model_responded: cheap.name,
        status_code: 200,
        prompt_tokens: 80,
        completion_tokens: 20,
        provider_cost_usd: Decimal.new("0"),
        cost_source: "unpriced",
        latency_ms: 40,
        streaming: false,
        inserted_at: DateTime.add(now, -10, :second)
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    view = wait_stats_loaded(view)

    assert has_element?(view, "#cost-coverage-paid-tokens")
    assert has_element?(view, "#cost-coverage-free-tokens", "200")
    assert has_element?(view, "#cost-coverage-unpriced-tokens", "100")
    assert has_element?(view, "#overview-cost-coverage-tokens")
  end
end
