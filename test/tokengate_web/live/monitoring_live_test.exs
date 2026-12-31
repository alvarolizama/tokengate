defmodule TokengateWeb.MonitoringLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Periods, Providers}
  alias Tokengate.Budgets.Manager
  alias Tokengate.Logs.Inflight
  alias Tokengate.Repo
  alias Tokengate.SmartRouter.Config, as: RouterConfig
  alias Tokengate.SmartRouter.ShadowEvaluation

  defp unique, do: System.unique_integer([:positive])

  # In-flight start/done events are coalesced in a 200 ms window; tests send
  # the flush directly (no clock wait) and sync with the LiveView process.
  defp flush_inflight(view) do
    send(view.pid, :flush_inflight_buffer)
    _ = :sys.get_state(view.pid)
    view
  end

  # Server-side renders of `view` while `fun` runs. A render emits
  # `[:phoenix, :live_view, :render, :start]` with the LiveView's socket, which
  # is the only way to see a render whose diff is empty: the client never hears
  # of it, but the server still paid for the whole template.
  defp renders_while(view, fun) do
    test_pid = self()
    handler_id = "monitoring-render-#{unique()}"

    :telemetry.attach(
      handler_id,
      [:phoenix, :live_view, :render, :start],
      fn _event, _measurements, meta, _config ->
        if meta.socket.id == view.id, do: send(test_pid, {:rendered, handler_id})
      end,
      nil
    )

    fun.()
    count = drain_renders(handler_id, 0)
    :telemetry.detach(handler_id)
    count
  end

  defp drain_renders(handler_id, count) do
    receive do
      {:rendered, ^handler_id} -> drain_renders(handler_id, count + 1)
    after
      100 -> count
    end
  end

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "logs-#{u}@example.com",
        name: "Logs #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    # Este archivo afirma textos en español del LiveView; el idioma por defecto
    # de la UI es inglés, así que el usuario arranca en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp member_with_log(opts \\ []) do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Logs Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "logs-owner-#{u}@example.com",
        name: "Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, model} =
      Providers.create_model(%{
        name: "model-#{u}",
        context_window: 128_000
      })

    {:ok, log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_requested: "model-#{u}",
        model_responded: "model-#{u}",
        agent_type: Keyword.get(opts, :agent_type, "api"),
        client_agent: Keyword.get(opts, :client_agent, "unknown"),
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.004",
        latency_ms: 42,
        streaming: false,
        think: Keyword.get(opts, :think, true),
        effort: Keyword.get(opts, :effort, "high"),
        effort_applied: Keyword.get(opts, :effort_applied),
        api_key_prefix: "sk-logs-",
        credential_name: "Staging",
        inserted_at:
          Keyword.get(opts, :inserted_at, DateTime.utc_now() |> DateTime.truncate(:second))
      })

    %{group: group, owner: owner, member: member, log: log, model: model}
  end

  setup do
    pid = Process.whereis(Inflight) || start_supervised!(Inflight)
    _ = :sys.get_state(pid)

    for entry <- Inflight.list() do
      Inflight.finish_request(entry.id)
    end

    budget_pid = Process.whereis(Manager) || start_supervised!(Manager)
    _ = :sys.get_state(budget_pid)

    :ok
  end

  ## Default vs Shadow fixtures ------------------------------------------------

  defp shadow_config(attrs) do
    attrs = Map.merge(%{name: "Shadow #{unique()}"}, attrs)

    {:ok, config} =
      %RouterConfig{}
      |> RouterConfig.changeset(attrs)
      |> Repo.insert()

    config
  end

  # A request the router served: the Default's decision is on the log row, which
  # is exactly what the row detail has to show.
  defp routed_log(opts \\ []) do
    %{member: member, model: model} = member_with_log()

    {:ok, log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: model.name,
        model_resolved: Keyword.get(opts, :model_resolved, model.name),
        model_responded: model.name,
        agent_type: "api",
        status_code: Keyword.get(opts, :status_code, 200),
        error_reason: Keyword.get(opts, :error_reason),
        error_message: Keyword.get(opts, :error_message),
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.004",
        latency_ms: 42,
        streaming: false,
        routed_via_router: true,
        router_use_case_key: "coding_implement",
        router_effort_tier: "high",
        router_decision_source: "classifier",
        router_decision_ms: 120,
        router_decision_cost_usd: "0.001",
        router_baseline_cost_usd: "0.010",
        prompt_tokens_saved_est: 40,
        inserted_at:
          Keyword.get(opts, :inserted_at, DateTime.utc_now() |> DateTime.truncate(:second))
      })

    log
  end

  defp shadow_eval_for(log, config, attrs) do
    base = %{
      request_log_id: log.id,
      request_inserted_at: log.inserted_at,
      shadow_config_id: config.id,
      shadow_config_name: config.name,
      default_use_case_key: "coding_implement",
      default_effort_tier: "high",
      default_model_name: log.model_resolved,
      default_served_cost_usd: Decimal.new("0.004000"),
      use_case_key: "coding_implement",
      effort_tier: "high",
      model_name: log.model_resolved,
      decision_source: "rule",
      decision_ms: 7,
      estimated_served_cost_usd: Decimal.new("0.002000"),
      matches_default_model: true,
      matches_default_tier: true
    }

    {:ok, eval} =
      %ShadowEvaluation{}
      |> ShadowEvaluation.changeset(Map.merge(base, attrs))
      |> Repo.insert()

    eval
  end

  ## Auth ---------------------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/operations/monitoring")
  end

  ## Empty feed ----------------------------------------------------------------

  test "empty feed renders the table empty state instead of a bare header", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # El feed es un stream y `.table` no puede deducir la vacuidad por sí solo:
    # el LiveView le pasa `empty?` desde `stream_rows`. Sin ese assign la tabla
    # pintaría solo el thead, sin mensaje.
    assert has_element?(view, "#logs-empty")
    assert has_element?(view, "#logs-empty", "No hay logs que coincidan con los filtros.")
    refute has_element?(view, "#logs")
  end

  ## User / group / think / effort columns ---------------------------------------

  test "shows user, group, think and effort for completed logs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{group: group, owner: owner} = member_with_log(think: true, effort: "high")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    html = render(view)
    assert html =~ owner.email
    assert html =~ group.name
    assert html =~ "high"
  end

  ## Effort rewrite badge ------------------------------------------------------

  test "shows the effort rewrite badge when the policy changed the applied value", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    _ = member_with_log(effort: "none", effort_applied: "low")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    html = render(view)
    # Intent and applied side by side: the operator's effort rewrite.
    assert html =~ "none → low"
  end

  test "no rewrite badge when the applied value equals the intent", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    _ = member_with_log(effort: "high", effort_applied: "high")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    refute render(view) =~ "high →"
  end

  ## Agent column ---------------------------------------------------------------

  test "agent column shows the identified agent, not the raw user agent", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    _ = member_with_log(client_agent: "opencode/2.1", agent_type: "unknown")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # La columna identifica en lectura: nombre normalizado, no el UA crudo.
    assert has_element?(view, "#logs", "opencode v2")
    refute has_element?(view, "#logs", "opencode/2.1")
    # El UA crudo queda como tooltip de la celda.
    assert render(view) =~ ~s(title="opencode/2.1")
  end

  ## Pending (in-flight) rows ---------------------------------------------------

  test "pending request appears live and disappears when done", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    entry =
      Inflight.start_request(%{
        group_member_id: member.id,
        user_email: "live@example.com",
        group_name: "Live Group",
        model_requested: "glm-5.2",
        agent_type: "api",
        streaming: true,
        think: true,
        effort: "high",
        provider_name: "Test Provider",
        api_key_prefix: "sk-live-",
        credential_name: "Producción"
      })

    html = render(flush_inflight(view))
    assert html =~ "pending-#{entry.id}"
    assert html =~ "En vuelo"
    assert html =~ "live@example.com"

    Inflight.finish_request(entry.id)
    html = render(flush_inflight(view))
    refute html =~ "pending-#{entry.id}"
  end

  test "pending respects model filter", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member, model: model} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # Filtrar por el modelo del test: el pending usa otro modelo y debe ocultarse
    view
    |> form("#logs-filter-form", filter: %{model_search: model.name})
    |> render_change()

    entry =
      Inflight.start_request(%{
        group_member_id: member.id,
        model_requested: "glm-5.2",
        streaming: true,
        think: false,
        effort: nil
      })

    html = render(flush_inflight(view))
    refute html =~ "pending-row-#{entry.id}"
  end

  # Regresión: con el filtro "Limit profile" puesto, una fila que NO tiene
  # miembro (request de servicio) o cuyo miembro no trae grupo llegaba por
  # `logs:new` y `group_id_match?/2` contestaba `nil` — no `false` — así que
  # reventaba al lado izquierdo del `and` de `log_matches_filters?/3`
  # (`BadBooleanError`) y el LiveView se caía a media sesión.
  test "a service row arriving live does not crash the feed with a limit-profile filter",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{group: group, log: log} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    view
    |> form("#logs-filter-form", filter: %{group_id: group.id})
    |> render_change()

    # `WriteWorker.feed_payload/1` shape: el servicio con nombre y SIN miembro.
    service_row = %{
      log
      | id: Ecto.UUID.generate(),
        subject_type: "service",
        group_member: nil,
        service: %{name: "Svc #{unique()}"},
        model_requested: "svc-only-model-#{unique()}"
    }

    send(view.pid, {:new_log, service_row})
    html = render(view)

    # La vista sigue viva con su filtro aplicado y la fila filtrada no entra.
    assert has_element?(view, "#logs-filter-form")
    refute html =~ service_row.model_requested

    # Mismo caso por el otro lado: miembro presente pero sin grupo preloaded.
    member_without_group = %{
      log
      | id: Ecto.UUID.generate(),
        group_member: %{user: %{email: "nogroup-#{unique()}@example.com"}, group: nil},
        model_requested: "nogroup-model-#{unique()}"
    }

    send(view.pid, {:new_log, member_without_group})
    html = render(view)

    assert has_element?(view, "#logs-filter-form")
    refute html =~ member_without_group.model_requested

    # ...y la fila que SÍ es de ese limit profile sigue pasando el filtro.
    in_filter = %{
      log
      | id: Ecto.UUID.generate(),
        group_member: %{
          user: %{email: "inflight-scope@example.com"},
          group: %{id: group.id, name: group.name}
        },
        model_requested: "imgroup-model-#{unique()}",
        api_key_prefix: "sk-in-filter"
    }

    send(view.pid, {:new_log, in_filter})
    assert render(view) =~ in_filter.model_requested
  end

  ## Model filter as select ------------------------------------------------------

  test "model filter is a select with models", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert has_element?(view, "#logs-filter-form select[name='filter[model_search]']")
  end

  ## Date filters and timezone ----------------------------------------------------

  test "date from/to filters respect the user's timezone", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")

    # 1 hora ANTES de la medianoche local (UTC-6) → "ayer" en tiempo local
    today_start = Periods.start_of_day_utc("America/Mexico_City")
    %{owner: owner} = member_with_log(inserted_at: DateTime.add(today_start, -3600, :second))

    # Ancla única: el email del owner solo aparece en la fila del log,
    # NO en los <option> del form (model_requested sí está en el select).
    anchor = owner.email

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/operations/monitoring")

    # Sin filtro el log aparece
    assert html =~ anchor

    # "desde hoy local": el log de ayer local desaparece
    today = Periods.local_today("America/Mexico_City") |> Date.to_iso8601()

    view
    |> form("#logs-filter-form", filter: %{from: today})
    |> render_change()

    html = render(view)
    refute html =~ anchor

    # "hasta ayer local": el log SÍ aparece (cae en ayer local)
    yesterday = Date.add(Periods.local_today("America/Mexico_City"), -1) |> Date.to_iso8601()

    view
    |> form("#logs-filter-form", filter: %{from: "", to: yesterday})
    |> render_change()

    html = render(view)
    assert html =~ anchor

    # "hasta anteayer local": el log desaparece
    anteayer = Date.add(Periods.local_today("America/Mexico_City"), -2) |> Date.to_iso8601()

    view
    |> form("#logs-filter-form", filter: %{from: "", to: anteayer})
    |> render_change()

    html = render(view)
    refute html =~ anchor
  end

  # F39: the feed had no default window, so every filter change walked the
  # ~90 retained partitions until it collected a page. The feed is now bounded
  # (2 days) unless the operator picks a date range — which then wins.
  test "the feed is windowed by default and an explicit from overrides it", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    five_days_ago =
      DateTime.utc_now() |> DateTime.add(-5 * 86_400, :second) |> DateTime.truncate(:second)

    %{owner: owner} = member_with_log(inserted_at: five_days_ago)

    anchor = owner.email

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/operations/monitoring")

    # Outside the default window: the row reaches neither the DOM nor the state.
    refute html =~ anchor

    from = Periods.local_today("Etc/UTC") |> Date.add(-6) |> Date.to_iso8601()

    view
    |> form("#logs-filter-form", filter: %{from: from})
    |> render_change()

    assert render(view) =~ anchor
  end

  # W1 dropped `last_month` from the canonical set: the export link can no longer
  # ask for a period the controller degrades to the default (a button that lies
  # about the window it downloads).
  test "CSV log links use the canonical period set", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert element(view, "#csv-logs-30d") |> render() =~ "period=30d"
    assert element(view, "#csv-logs-yesterday") |> render() =~ "period=yesterday"

    refute has_element?(view, "[href*='period=last_month']")
    refute has_element?(view, "[href*='period=month']")
  end

  # Anexo UI#12 (optional, local fix): the Top 3 cards ranked rows the table was
  # hiding because the filter map carried no status or subject type.
  test "top-model card respects the active status filter", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member, model: model} = member_with_log()

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "failing-model",
        model_responded: "failing-model",
        status_code: 500,
        agent_type: "api",
        prompt_tokens: 1,
        completion_tokens: 1,
        latency_ms: 5,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/operations/monitoring")

    assert html =~ "failing-model"

    view
    |> form("#logs-filter-form", filter: %{status_class: "5xx"})
    |> render_change()

    assert has_element?(view, "#top-models-list", "failing-model")
    refute has_element?(view, "#top-models-list", model.name)
  end

  ## Realtime KPI cards (rolling 5-minute window) ---------------------------------

  test "KPI cards show rolling-window metrics, not lifetime totals", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{log: log} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert has_element?(view, "#summary-req-per-min")
    assert has_element?(view, "#summary-latency")
    assert has_element?(view, "#summary-errors")
    refute has_element?(view, "#summary-cost")
    refute has_element?(view, "#summary-savings")

    # member_with_log's log was inserted now → inside the window, 42ms latency
    assert has_element?(view, "#summary-latency", "42")
    # 1 request, no errors
    assert has_element?(view, "#summary-errors", "0")
    assert log.latency_ms == 42
  end

  test "KPI cards refresh periodically even without new logs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # Simulate a periodic tick — the view must re-query and stay consistent
    send(view.pid, :refresh_summary)
    html = render(view)
    assert html =~ "summary-req-per-min"

    # El resumen vive en la entrada compartida de `RealtimeSummary`: el tick lee
    # la misma `{:realtime_summary, 300, _}` que el pulso de /stats y el detalle
    # de servicio, sin namespace propio del monitor.
    summary = :sys.get_state(view.pid).socket.assigns.summary

    assert Enum.any?(:ets.tab2list(:tokengate_dashboard_cache), fn
             {{:realtime_summary, 300, _key}, data, _expires_at} -> data == summary
             _other -> false
           end)
  end

  test "the summary tick is pinned to 5 seconds" do
    assert TokengateWeb.MonitoringLive.summary_refresh_interval_ms() == 5_000
  end

  ## Alerts --------------------------------------------------------------------

  # El badge de error de una fila abre un modal con el mensaje completo del
  # upstream (en la tabla va truncado a 220px) y el contexto de la petición.
  test "clicking the error badge opens a modal with the full upstream message", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member, model: model} = member_with_log()

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: model.name,
        model_responded: model.name,
        status_code: 404,
        provider_status_code: 404,
        error_reason: "client_error",
        error_message: "No available sellers for model 'deepseek-v3'",
        latency_ms: 120,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/operations/monitoring")

    # El mensaje truncado está en la tabla, el modal aún no existe.
    assert html =~ "client_error"
    refute html =~ "error-detail-modal"

    html =
      view
      |> element("td button.badge-error", "client_error")
      |> render_click()

    assert has_element?(view, "#error-detail-modal")
    assert html =~ "No available sellers for model &#39;deepseek-v3&#39;"
    # Las etiquetas "client/provider" van por gettext y la UI vive en español.
    assert html =~ "cliente 404"
    assert html =~ "proveedor 404"

    # Cierre: el modal desaparece.
    view |> element("#error-detail-modal .btn-circle") |> render_click()
    refute has_element?(view, "#error-detail-modal")
  end

  test "error_reason filter filters logs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member} = member_with_log()

    # Log with error
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "err-model",
        model_responded: "err-model",
        status_code: 429,
        error_reason: "rate_limited",
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/operations/monitoring")

    assert html =~ "err-model"

    view
    |> form("#logs-filter-form", filter: %{error_reason: "rate_limited"})
    |> render_change()

    html = render(view)
    assert html =~ "err-model"

    view
    |> form("#logs-filter-form", filter: %{error_reason: "timeout"})
    |> render_change()

    html = render(view)
    refute html =~ "err-model"
  end

  ## API key filter ------------------------------------------------------------

  defp api_key_for(owner, member, suffix) do
    u = unique()

    {:ok, key} =
      Accounts.create_api_key(%{
        subject_type: "member",
        user_id: owner.id,
        group_member_id: member.id,
        label: "Clave #{suffix} #{u}",
        key_hash: "hash-#{suffix}-#{u}",
        key_prefix: "sk-#{suffix}-#{u}-"
      })

    key
  end

  defp log_for_key(member, key, model_name) do
    {:ok, log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: model_name,
        model_responded: model_name,
        status_code: 200,
        api_key_id: key.id,
        api_key_prefix: key.key_prefix,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    log
  end

  test "filtering by an api key returns only that key's logs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{owner: owner, member: member} = member_with_log()
    u = unique()

    key_a = api_key_for(owner, member, "a")
    key_b = api_key_for(owner, member, "b")

    _log_a = log_for_key(member, key_a, "key-a-model-#{u}")
    log_b = log_for_key(member, key_b, "key-b-model-#{u}")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # Ambas keys aparecen en el selector con su label
    assert has_element?(view, "#logs-filter-form select[name='filter[api_key_id]']")

    assert has_element?(
             view,
             "#logs-filter-form select[name='filter[api_key_id]'] option",
             key_a.label
           )

    # La columna "API Key" muestra el label de la key viva, no el prefijo
    assert has_element?(view, "#logs td", key_a.label)
    assert has_element?(view, "#logs td", key_b.label)
    refute has_element?(view, "#logs td", key_a.key_prefix)

    view
    |> form("#logs-filter-form", filter: %{api_key_id: key_a.id})
    |> render_change()

    html = render(view)
    assert html =~ "key-a-model-#{u}"
    refute html =~ "key-b-model-#{u}"
    assert has_element?(view, "#logs td", key_a.label)
    refute has_element?(view, "#logs td", key_b.label)
    assert log_b.id
  end

  test "api key column falls back to the historical prefix without a live key", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{owner: owner} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert has_element?(view, "#logs td", owner.email)
    # Sin key viva, la celda cae al prefijo histórico
    assert has_element?(view, "#logs td", "sk-logs-")
  end

  test "revoked api key still shows its historical prefix instead of dash", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{owner: owner, member: member} = member_with_log()
    key = api_key_for(owner, member, "revoked")
    {:ok, _revoked} = Accounts.revoke_api_key(key)
    _log = log_for_key(member, key, "revoked-key-model-#{unique()}")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert has_element?(view, "#logs td", key.key_prefix)
  end

  test "inflight_done decrements stream_rows only when entry existed and DST dates do not crash",
       %{
         conn: conn
       } do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/New_York")
    %{member: member} = member_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    initial_rows = :sys.get_state(view.pid).socket.assigns.stream_rows

    # Unrelated inflight_done must not decrement stream_rows.
    assert renders_while(view, fn ->
             send(view.pid, {:inflight_done, "missing-id"})
             _ = :sys.get_state(view.pid)
           end) == 0

    assert :sys.get_state(view.pid).socket.assigns.stream_rows == initial_rows

    entry =
      Inflight.start_request(%{
        group_member_id: member.id,
        user_email: "dst@example.com",
        group_name: "DST Group",
        model_requested: "glm-5.2",
        agent_type: "api",
        streaming: false,
        think: false
      })

    _ = render(flush_inflight(view))
    assert :sys.get_state(view.pid).socket.assigns.stream_rows == initial_rows + 1

    # A visible entry still re-renders on completion: its pending row has to go.
    assert renders_while(view, fn ->
             Inflight.finish_request(entry.id)
             flush_inflight(view)
           end) >= 1

    _ = render(view)
    assert :sys.get_state(view.pid).socket.assigns.stream_rows == initial_rows

    # DST spring-forward date in America/New_York must not raise.
    view
    |> form("#logs-filter-form", filter: %{from: "2026-03-08", to: "2026-03-08"})
    |> render_change()

    assert has_element?(view, "#logs-filter-form")
  end

  ## System monitor section -------------------------------------------------

  test "non-admin is redirected away from the logs dashboard", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)

    # The whole /logs lives behind live_session :admin, so a plain
    # user never even mounts the view — they get bounced to /dashboard.
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/operations/monitoring")
  end

  test "error modal renders real upstream message, Limit profile label, agent filter and pause live",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{member: member, model: model} = member_with_log()

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: model.name,
        model_responded: model.name,
        status_code: 502,
        provider_status_code: 502,
        error_reason: "server_error",
        error_message: "Upstream gateway timeout on node 7",
        agent_type: "claude-code",
        latency_ms: 85,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # Error detail modal renders the real message (not literal template braces)
    view |> element("td button.badge-error", "server_error") |> render_click()
    assert has_element?(view, "#error-detail-message", "Upstream gateway timeout on node 7")
    assert has_element?(view, "#error-detail-modal", "Perfil de límites")
    view |> element("#error-detail-modal .btn-circle") |> render_click()

    # Agent filter + filtered CSV export link + clear filters
    view
    |> form("#logs-filter-form", filter: %{agent_type: "claude-code"})
    |> render_change()

    assert has_element?(view, "#monitoring-clear-filters")
    assert element(view, "#csv-logs-filtered") |> render() =~ "agent_type=claude-code"

    view |> element("#monitoring-clear-filters") |> render_click()
    refute has_element?(view, "#monitoring-clear-filters")

    # Pause live buffers incoming logs until resumed
    view |> element("#monitoring-pause-btn") |> render_click()

    {:ok, buffered_log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "paused-stream-model",
        model_responded: "paused-stream-model",
        status_code: 200,
        agent_type: "api",
        latency_ms: 10,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    send(view.pid, {:new_log, buffered_log})
    assert has_element?(view, "#monitoring-pause-btn", "+1")
    refute has_element?(view, "#logs", "paused-stream-model")

    view |> element("#monitoring-pause-btn") |> render_click()
    assert has_element?(view, "#logs", "paused-stream-model")
  end

  ## Default vs Shadow ---------------------------------------------------------

  test "a routed log shows the router pill and the shadow badge, and its detail opens Default vs Shadow",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    shadow = shadow_config(%{name: "Shadow risk", shadow_enabled: true})
    log = routed_log()

    _eval =
      shadow_eval_for(log, shadow, %{
        matches_default_model: false,
        matches_default_tier: false,
        effort_tier: "low",
        model_name: "cheaper-model"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # The Model column says who decided and what the Shadow thought of it.
    assert has_element?(view, "#log-router-#{log.id}")
    assert has_element?(view, "#log-shadow-#{log.id}", "shadow ≠")

    view |> element("#log-detail-#{log.id}") |> render_click()

    assert has_element?(view, "#router-detail-modal")
    # Default side: the real decision and its cost.
    assert has_element?(view, "#router-default-use-case", "coding_implement")
    assert has_element?(view, "#router-default-tier", "high")
    assert has_element?(view, "#router-default-source", "classifier")
    assert has_element?(view, "#router-default-cost", "$0.004")
    # Shadow side: what the version would have decided.
    assert has_element?(view, "#router-detail-shadow-table")
    assert has_element?(view, "#router-detail-shadow-#{shadow.id}", shadow.name)
    assert has_element?(view, "#router-detail-shadow-#{shadow.id}", "cheaper-model")
    assert has_element?(view, "#router-detail-shadow-#{shadow.id}", "low")
    assert has_element?(view, "#router-detail-shadow-#{shadow.id}", "Difiere")

    view |> element("#router-detail-modal .btn-circle") |> render_click()
    refute has_element?(view, "#router-detail-modal")
  end

  test "an agreeing Shadow version reads as a match", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    shadow = shadow_config(%{name: "Shadow twin"})
    log = routed_log()

    _eval = shadow_eval_for(log, shadow, %{})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    assert has_element?(view, "#log-shadow-#{log.id}", "shadow =")

    # The badge itself opens the detail.
    view |> element("#log-shadow-#{log.id}") |> render_click()

    assert has_element?(view, "#router-detail-shadow-#{shadow.id}", "Coincide")
  end

  test "a shadow_evaluated event updates the row in place without growing the feed",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    shadow = shadow_config(%{name: "Shadow late"})
    log = routed_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    # The row is routed but no version has evaluated it yet: no verdict.
    assert has_element?(view, "#log-router-#{log.id}")
    refute has_element?(view, "#log-shadow-#{log.id}")

    rows_before = :sys.get_state(view.pid).socket.assigns.stream_rows

    eval = shadow_eval_for(log, shadow, %{matches_default_tier: false, effort_tier: "low"})
    send(view.pid, {:shadow_evaluated, log.id, [eval]})

    assert has_element?(view, "#log-shadow-#{log.id}", "shadow ≠")
    # Re-inserted under the same id: the feed did not gain a row.
    assert :sys.get_state(view.pid).socket.assigns.stream_rows == rows_before
  end

  test "the error modal also shows the Default vs Shadow block for a routed failure",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    shadow = shadow_config(%{name: "Shadow failure"})

    log =
      routed_log(
        status_code: 502,
        error_reason: "server_error",
        error_message: "Upstream gateway timeout on node 9"
      )

    _eval =
      shadow_eval_for(log, shadow, %{matches_default_model: false, model_name: "backup-model"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    view |> element("td button.badge-error", "server_error") |> render_click()

    # The error detail is untouched...
    assert has_element?(view, "#error-detail-message", "Upstream gateway timeout on node 9")
    # ...and now also carries what the Shadow would have done.
    assert has_element?(view, "#error-detail-router")
    assert has_element?(view, "#error-router-detail-shadow-#{shadow.id}", "backup-model")
  end
end
