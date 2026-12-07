defmodule TokengateWeb.DashboardLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Periods, Providers}
  alias Tokengate.Metrics.Collector

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "live-#{u}@example.com",
        name: "Live #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    # Este archivo afirma los textos en español del LiveView; el idioma por
    # defecto de la UI es inglés, así que el usuario arranca en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  # Builds org + group + member (+ api key) and returns the ids; optionally
  # inserts a request log for the member with the given cost.
  defp group_with_log(opts) do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Group #{u}"})

    owner =
      case Map.get(opts, :user) do
        nil ->
          {:ok, user} =
            Accounts.register_user(%{
              email: "owner-#{u}@example.com",
              name: "Owner #{u}",
              password: "password-secret-#{u}1"
            })

          user

        %{} = user ->
          user
      end

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    provider =
      if Map.get(opts, :cost) do
        {:ok, provider} =
          Providers.create_provider(%{
            name: "P #{u}",
            base_url: "http://localhost:1"
          })

        # The bundle's window is half-open — `[from, to)` with `to` taken when
        # the page loads — so a log written in the same second as the load
        # would fall outside it. The fixture stamps it a few seconds back, as a
        # real request would be by the time anyone opens the dashboard.
        inserted_at =
          Map.get(opts, :inserted_at) ||
            DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)

        {:ok, _log} =
          Logs.log_request(%{
            group_member_id: member.id,
            # The personal dashboard scopes by `request_logs.user_id` — the same
            # durable identity the credit engine debits — so the fixture carries
            # it, exactly like the proxy does on a real request.
            user_id: owner.id,
            provider_id: provider.id,
            model_id: nil,
            model_requested: "gpt-4o",
            model_responded: "gpt-4o",
            agent_type: "claude-code",
            status_code: 200,
            prompt_tokens: 100,
            completion_tokens: 50,
            provider_cost_usd: opts.cost,
            latency_ms: 42,
            streaming: false,
            inserted_at: inserted_at
          })

        provider
      end

    password =
      case Map.get(opts, :user) do
        nil -> "password-secret-#{u}1"
        _ -> nil
      end

    %{group: group, owner: owner, member: member, provider: provider, owner_password: password}
  end

  defp group_with_member(_opts \\ %{}) do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "owner-#{u}@example.com",
        name: "Owner #{u}",
        password: "password-secret-#{u}1"
      })

    # Igual que `register/1`: este archivo afirma textos en español y el idioma
    # por defecto de la UI es inglés.
    {:ok, owner} = Accounts.update_user_locale(owner, "es")

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, _api_key, token} = Accounts.replace_api_key(member)

    %{
      group: group,
      owner: owner,
      member: member,
      owner_password: "password-secret-#{u}1",
      token: token
    }
  end

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/dashboard")
  end

  test "mount paints the metrics skeleton before the async bundle lands", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)

    # The DEAD render is the shape of the first paint: mount no longer computes
    # the bundle (it is started from handle_params and lands in handle_async),
    # so the static HTML carries the skeleton, not data.
    html = conn |> get(~p"/dashboard") |> html_response(200)

    assert html =~ "metrics-skeleton"
    refute html =~ "kpi-requests"
  end

  test "admin sees the dashboard shell and empty state with no traffic", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # Mount is async: the bundle arrives through handle_async/3.
    html = render_async(view)

    assert html =~ "Dashboard"
    assert has_element?(view, "#empty-state")
    assert html =~ "Aún no hay requests"
    refute has_element?(view, "#metrics-skeleton")
  end

  test "admin sees the canonical period selector with all options", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#period-selector")
    assert has_element?(view, "#period-today")
    assert has_element?(view, "#period-yesterday")
    assert has_element?(view, "#period-week.btn-primary")
    assert has_element?(view, "#period-30d")

    # The retired windows are gone from the selector (and from the vocabulary):
    # the href proves the period travels in the URL.
    refute has_element?(view, "#period-7d")
    refute has_element?(view, "#period-last_month")
    assert has_element?(view, "#period-30d[href='/dashboard?period=30d']")
  end

  test "an out-of-set bookmark degrades to the default period", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)

    for bogus <- ["month", "last_month", "7d", "basura"] do
      {:ok, view, _html} = live(recycle(conn), ~p"/dashboard?period=#{bogus}")

      # `normalize_period/2` maps anything outside the canonical set to
      # `Periods.default_period/0` ("week") instead of raising or reading it as
      # another window.
      assert has_element?(view, "#period-week.btn-primary")

      render_async(view)
    end
  end

  test "the URL carries the active period on a direct visit", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard?period=30d")

    assert has_element?(view, "#period-30d.btn-primary")
    render_async(view)

    # The period reaches the bundle: a 30-day window is cut in days, a week in
    # hours (the chart says which step each bar covers).
    assert has_element?(view, "#personal-chart-hint", "1 barra = 1 día")
    assert has_element?(view, "#personal-consumption-window")
  end

  test "admin sees metric cards when there is traffic", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # Insert a log for the ADMIN's own membership (user-wide scope)
    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_async(view)

    refute has_element?(view, "#empty-state")
    assert has_element?(view, "#personal-totals")
    assert has_element?(view, "#personal-totals-requests")
    assert has_element?(view, "#personal-totals-cost")
    assert has_element?(view, "#personal-totals-tokens")
    _ = html
  end

  test "KPI cards show deltas vs the previous period", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # The delta compares the ACTIVE window with the one right before it. The
    # bundle's comparison window is the SAME LENGTH immediately before `from`
    # (`Period.previous_window/3`), not the previous calendar week, so the
    # baseline log is anchored an hour before the window opens: inside that
    # span whether the suite runs on a Monday or any other day.
    current = Periods.period_bounds("week", "Etc/UTC")
    previous_from = DateTime.add(current.from, -3600, :second)

    fixture =
      group_with_log(%{
        cost: "0.005",
        user: admin,
        inserted_at: current.from
      })

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: fixture.member.id,
        user_id: admin.id,
        provider_id: fixture.provider.id,
        model_id: nil,
        model_requested: "gpt-4o",
        model_responded: "gpt-4o",
        agent_type: "claude-code",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.004"),
        latency_ms: 42,
        streaming: false,
        inserted_at: previous_from
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_async(view)

    assert has_element?(view, "#personal-totals-cost")
    # Both windows have traffic → the band renders the change against the
    # previous one instead of "—".
    assert has_element?(view, "#personal-totals-cost-delta")
    assert has_element?(view, "#personal-totals-cost-delta", "%")
    assert html =~ "%"
  end

  test "admin does NOT see other members' traffic (user-wide)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # Log belongs to ANOTHER user's membership — admin must NOT see it
    group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_async(view)

    assert has_element?(view, "#empty-state")
    assert html =~ "Aún no hay requests"
  end

  test "admin with no memberships sees empty state", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)
    assert has_element?(view, "#empty-state")
  end

  test "scope label is Personal for admin (user-wide dashboard)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    conn = login(conn, admin, password)
    {:ok, _view, html} = live(conn, ~p"/dashboard")

    assert html =~ "Personal"
  end

  test "the page shows both breakdowns: by model and by key", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # The model breakdown is the shared consumers card on its models tab (no
    # tabs to switch: the personal page shows one dimension), and the per-key
    # consumption is a compact table next to it.
    assert has_element?(view, "#personal-models")
    assert has_element?(view, "#personal-models-panel[data-tab='models']")
    refute has_element?(view, "#personal-models-tabs")
    assert has_element?(view, "#personal-by-key-rows")
    # Nothing group-scoped is broken down on the personal page.
    refute has_element?(view, "#tab-group")
  end

  test "the metrics bundle is cached per subject and shared by its viewers", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # The entry is keyed by SUBJECT + WINDOW + TIMEZONE, not by the socket: it
    # is readable before a second viewer exists and never by another subject.
    assert {:ok, bundle} =
             Tokengate.Metrics.DashboardCache.fetch(
               Tokengate.Metrics.DashboardCache.build_key(
                 {:personal_activity, admin.id},
                 "week",
                 "Etc/UTC"
               )
             )

    assert bundle.totals.requests == 1
    assert bundle.subject == {:user, admin.id}

    # A second dashboard of the same subject renders from that entry WITHOUT
    # waiting on an async task (the assertion is in the mount reply).
    {:ok, second, _html} = live(login(build_conn(), admin, password), ~p"/dashboard")

    assert has_element?(second, "#personal-totals-requests")
  end

  test "the two breakdowns list the period's models and keys", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    _fixture = group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # A log without `api_key_id` groups under the unattributed bucket of the
    # per-key table; the model dimension only ranks real catalog models, so a
    # log without `model_id` leaves it empty instead of inventing a row.
    assert has_element?(view, "#personal-models-empty")
    assert has_element?(view, "#personal-by-key-rows #by-key-row-unattributed")
  end

  test "by API key breakdown shows truthful per-key stats for the active period", %{conn: conn} do
    %{user: owner, password: password} = register("user")
    Collector.reset()

    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "KeyGroup #{u}"})
    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, prov} =
      Providers.create_provider(%{name: "KP #{u}", base_url: "http://localhost:1"})

    {_, hash_a, prefix_a} = Accounts.generate_api_key_material()

    {:ok, key_a} =
      Accounts.create_api_key(%{
        "subject_type" => "member",
        "user_id" => owner.id,
        "group_member_id" => member.id,
        "label" => "laptop",
        "key_hash" => hash_a,
        "key_prefix" => prefix_a,
        "status" => "active"
      })

    {_, hash_b, prefix_b} = Accounts.generate_api_key_material()

    {:ok, key_b} =
      Accounts.create_api_key(%{
        "subject_type" => "member",
        "user_id" => owner.id,
        "group_member_id" => member.id,
        "label" => "ci-runner",
        "key_hash" => hash_b,
        "key_prefix" => prefix_b,
        "status" => "revoked"
      })

    now = DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)
    old = DateTime.add(now, -40 * 86_400, :second)

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        user_id: owner.id,
        api_key_id: key_a.id,
        api_key_prefix: key_a.key_prefix,
        provider_id: prov.id,
        model_requested: "gpt-4o",
        status_code: 200,
        prompt_tokens: 200,
        completion_tokens: 100,
        provider_cost_usd: Decimal.new("0.0200"),
        latency_ms: 500,
        inserted_at: now
      })

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        user_id: owner.id,
        api_key_id: key_b.id,
        api_key_prefix: key_b.key_prefix,
        provider_id: prov.id,
        model_requested: "gpt-4o",
        status_code: 200,
        prompt_tokens: 80,
        completion_tokens: 40,
        provider_cost_usd: Decimal.new("0.0050"),
        latency_ms: 200,
        inserted_at: now
      })

    # Outside active week period — must not inflate key_b's stats
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        user_id: owner.id,
        api_key_id: key_b.id,
        api_key_prefix: key_b.key_prefix,
        provider_id: prov.id,
        model_requested: "gpt-4o",
        status_code: 200,
        prompt_tokens: 999,
        completion_tokens: 999,
        provider_cost_usd: Decimal.new("9.9900"),
        latency_ms: 100,
        inserted_at: old
      })

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")
    render_async(view)

    # The per-key table of the period, straight out of the bundle's `keys`:
    # each row is the key's own traffic, and a log outside the window never
    # inflates it.
    assert has_element?(view, "#personal-by-key-rows #by-key-row-#{key_a.id}", "laptop")
    assert has_element?(view, "#personal-by-key-rows #by-key-row-#{key_a.id}", "$0.02")

    assert has_element?(view, "#personal-by-key-rows #by-key-row-#{key_b.id}", "ci-runner")
    assert has_element?(view, "#personal-by-key-rows #by-key-row-#{key_b.id}", "$0.005")
    refute has_element?(view, "#personal-by-key-rows #by-key-row-#{key_b.id}", "$9.99")

    # The keys panel behind «My keys» carries the mask and the retention spend
    # (the panel does not use the period bundle).
    view |> element("#dashboard-keys-button") |> render_click()
    assert has_element?(view, "#key-#{key_a.id}", "#{prefix_a}••••")
    assert has_element?(view, "#key-#{key_a.id}", "1 req · $0.02")
    refute has_element?(view, "#key-#{key_b.id}")
  end

  test "switching period reloads metrics", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # Default period is the canonical default (week) — the chart is cut in hours.
    html = render_async(view)
    assert html =~ "1 barra = 1 hora"

    # Switch to 30d: the patch replies instantly with the previous bundle
    # (dimmed) plus the header spinner; the new bundle lands async.
    html = view |> element("#period-30d") |> render_click()

    # Assert on the click's OWN reply: it is the render right after the
    # handler, so the spinner is guaranteed to still be armed there. A later
    # `has_element?/2` renders again and can race the async task, which may
    # have already cleared the flag.
    assert html =~ ~s(id="dashboard-loading")
    assert html =~ "opacity-60"

    # `render_async` waits for the bundle itself, so the loaded state below is
    # deterministic (no clock, no sleep).
    html = render_async(view)
    assert html =~ "1 barra = 1 día"
    refute has_element?(view, "#dashboard-loading")
    refute html =~ "opacity-60"
  end

  test "period switch keeps stale data visible while loading", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_async(view)
    assert html =~ "1 barra = 1 hora"

    # Mid-flight switch: the previous bundle stays on screen (dimmed), and the
    # titles still describe the displayed (week) period.
    html = view |> element("#period-30d") |> render_click()
    assert html =~ "opacity-60"
    assert html =~ "1 barra = 1 hora"

    # Once the async bundle lands, the chart step switches and the dim goes away.
    html = render_async(view)
    assert html =~ "1 barra = 1 día"
    refute html =~ "opacity-60"
  end

  test "today period excludes logs from the previous UTC day", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")
    Collector.reset()

    # 23:00 del día UTC anterior → NO cuenta en "Hoy", que mide el día UTC
    # (la ventana del kill-switch), no el día local del usuario.
    utc_start = Periods.start_of_day_utc("Etc/UTC")

    group_with_log(%{
      cost: "0.005",
      user: admin,
      inserted_at: DateTime.add(utc_start, -3600, :second)
    })

    conn = login(conn, admin, password)
    # "Hoy" is an explicit window now (the default is the week): the bookmark
    # carries it, which is also what the selector patches.
    {:ok, view, _html} = live(conn, ~p"/dashboard?period=today")

    render_async(view)
    assert has_element?(view, "#empty-state")
  end

  test "dashboard: el KPI de costo muestra solo el gasto del período", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")
    Collector.reset()

    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # El dashboard es la vista del usuario: el costo va uniforme con el resto
    # de la fila (gasto del período), sin la etiqueta UTC ni el contador del
    # tope global — esa ventana vive en /stats y Mantenimiento.
    assert has_element?(view, "#personal-totals-cost", "Costo")
    refute has_element?(view, "#personal-totals-cost", "UTC")
    refute has_element?(view, "#personal-totals-cost", "Reinicia en")
  end

  test "today period includes logs from the current UTC day", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    {:ok, admin} = Accounts.update_user_timezone(admin, "America/Mexico_City")
    Collector.reset()

    # "Hoy" = día UTC. Un log dentro de esa ventana cuenta; el fallback cubre
    # la primera hora del día UTC, donde `utc_start + 1h` aún está en el futuro.
    utc_start = Periods.start_of_day_utc("Etc/UTC")
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    candidate = DateTime.add(utc_start, 3600, :second)

    inserted_at =
      if DateTime.compare(candidate, now) == :lt do
        candidate
      else
        fallback = DateTime.add(now, -30, :second)

        if DateTime.compare(fallback, utc_start) == :lt,
          do: DateTime.add(utc_start, 1, :second),
          else: fallback
      end

    group_with_log(%{cost: "0.005", user: admin, inserted_at: inserted_at})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard?period=today")

    render_async(view)

    refute has_element?(view, "#empty-state")
    assert has_element?(view, "#personal-totals-requests")
  end

  test "admin sees the activity chart with traffic", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # Admin needs their own group + member + log to see personal data
    %{owner_password: _password} = group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # The page's single chart is the shared activity chart, with its metric
    # selector and one bar per bucket of the subject's series.
    assert has_element?(view, "#personal-chart")
    assert has_element?(view, "#personal-chart-metric-cost")
    assert has_element?(view, "#personal-chart-metric-requests")
    assert has_element?(view, "#personal-chart-metric-tokens")
    assert has_element?(view, "#personal-chart-bars")

    # The metric selector switches the chart in place (no query, no reload).
    view |> element("#personal-chart-metric-requests") |> render_click()
    assert has_element?(view, "#personal-chart-metric-requests[aria-pressed='true']")
    refute has_element?(view, "#personal-chart-bars #personal-chart-empty")
  end

  test "user scope: sees only their own consumption", %{conn: conn} do
    %{group: _group, owner: owner, member: member, owner_password: password} =
      group_with_log(%{cost: "0.005"})

    # Someone else's log in another group — must not leak into the user's scope
    group_with_log(%{cost: "99.99"})

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    refute has_element?(view, "#empty-state")
    assert has_element?(view, "#personal-totals-requests")
    # The user's cost card should show 0.005 (their own), not 99.99
    assert has_element?(view, "#personal-totals-cost", "0.005")
    refute has_element?(view, "#personal-totals-cost", "99.99")
    _ = member
  end

  ## Personal keys on dashboard --------------------------------------------

  test "user sees their own API key on dashboard", %{conn: conn} do
    %{group: group, owner: owner, member: member, owner_password: password} =
      group_with_member()

    conn = login(conn, owner, password)
    {:ok, view, html} = live(conn, ~p"/dashboard")

    # The group name now lives in the budget strip; the key itself is behind
    # the «My keys» button, not on the page.
    assert html =~ group.name
    assert has_element?(view, "#budget-strip-#{group.id}")

    view |> element("#dashboard-keys-button") |> render_click()
    assert has_element?(view, "#user-keys-modal")

    key_id = Accounts.get_group_member!(member.id, :with_assoc).api_key.id
    assert has_element?(view, "#key-#{key_id}")
    _ = member
  end

  test "revoking issues a new key and shows its token once", %{conn: conn} do
    %{owner: owner, member: member, owner_password: password, token: old_token} =
      group_with_member()

    loaded = Accounts.get_group_member!(member.id, :with_assoc)
    old_key_id = loaded.api_key.id

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    # The panel offers the lifecycle ONCE per key: revoke and delete, no
    # "regenerate".
    assert has_element?(view, "#revoke-key-#{old_key_id}")
    assert has_element?(view, "#hide-key-#{old_key_id}")

    html = view |> element("#revoke-key-#{old_key_id}") |> render_click()

    assert html =~ "Clave revocada. Se emitió una nueva"

    # The token of the replacement is shown once, in the panel's slot.
    assert has_element?(view, "#new-key-token")
    assert has_element?(view, "#new-key-token.alert-success")
    assert has_element?(view, "#new-key-token-value")

    # The old row is REVOKED (kept for attribution), the old token is dead and
    # a brand-new active row exists for the same user.
    assert Accounts.get_api_key!(old_key_id).status == "revoked"
    assert {:error, :not_found} = Accounts.get_group_member_by_api_key(old_token)

    active = Accounts.list_api_keys_for_user(owner.id)
    assert [replacement] = active
    assert replacement.id != old_key_id
    assert replacement.status == "active"

    # The surface audits the lifecycle action against the key that was voided.
    assert [audit] =
             Tokengate.Auditing.list_audit_logs(%{
               action: "api_key.revoke",
               entity_id: old_key_id
             })

    assert audit.changes["user_id"] == owner.id

    # The panel shows the NEW key and keeps both lifecycle actions.
    assert has_element?(view, "#revoke-key-#{replacement.id}")
    assert has_element?(view, "#hide-key-#{replacement.id}")

    assert has_element?(
             view,
             "#key-#{replacement.id}",
             replacement.key_prefix <> "••••"
           )
  end

  test "deleting a key soft-hides it from the card and every listing", %{conn: conn} do
    %{owner: owner, member: member, owner_password: password, token: token} =
      group_with_member()

    loaded = Accounts.get_group_member!(member.id, :with_assoc)
    key_id = loaded.api_key.id

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    assert has_element?(view, "#key-#{key_id}")

    html = view |> element("#hide-key-#{key_id}") |> render_click()

    assert html =~ "Clave borrada."

    # Soft-hide: the row still exists (attribution survives) but is invisible
    # everywhere and the token no longer authenticates.
    hidden = Accounts.get_api_key!(key_id)
    refute is_nil(hidden.hidden_at)
    assert hidden.status == "revoked"
    assert Accounts.list_api_keys_for_user(owner.id) == []
    assert {:error, :not_found} = Accounts.get_group_member_by_api_key(token)

    # The panel falls back to the "no key" state, with the creation row in place.
    refute has_element?(view, "#key-#{key_id}")
    assert has_element?(view, "#no-keys")
    assert has_element?(view, "#new-key-form")
  end

  test "dashboard explains the difference between revoking and deleting a key", %{conn: conn} do
    %{owner: owner, member: member, owner_password: password} = group_with_member()

    loaded = Accounts.get_group_member!(member.id, :with_assoc)
    key_id = loaded.api_key.id

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    help = view |> element("#keys-panel-help") |> render()
    assert help =~ "Revocar"
    assert help =~ "Borrar"

    # Revoking keeps the panel populated (with the replacement key): there is no
    # dead end.
    view |> element("#revoke-key-#{key_id}") |> render_click()
    refute has_element?(view, "#revoke-key-#{key_id}")
    assert has_element?(view, "#new-key-token")

    # Deleting removes the (replacement) key: only the creation row stays.
    replacement = owner.id |> Accounts.list_api_keys_for_user() |> List.first()
    view |> element("#hide-key-#{replacement.id}") |> render_click()
    refute has_element?(view, "#key-#{replacement.id}")
    assert has_element?(view, "#no-keys")
    assert has_element?(view, "#new-key-form")
  end

  test "the one-time token can be copied from the panel without losing the icon", %{conn: conn} do
    %{owner: owner, member: member, owner_password: password} = group_with_member()

    loaded = Accounts.get_group_member!(member.id, :with_assoc)
    key_id = loaded.api_key.id

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    refute has_element?(view, "#new-key-token")

    view |> element("#dashboard-keys-button") |> render_click()
    view |> element("#revoke-key-#{key_id}") |> render_click()

    # The copy button targets the VISIBLE token (never a mask) and uses the
    # global CopyToClipboard hook (text-only by design — the hook rewrites the
    # button's whole textContent and would eat an icon).
    assert has_element?(view, "#copy-new-key-token[data-target='new-key-token-value']")
    assert has_element?(view, "#new-key-token-value")
  end

  test "user cannot revoke another member's key from dashboard", %{conn: conn} do
    %{owner: owner, owner_password: password} = group_with_member()
    %{member: other_member} = group_with_member()

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_click(view, "revoke_key", %{"id" => other_member.id})
    assert html =~ "No autorizado."
  end

  test "user without groups sees empty state, no General auto-created", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, html} = live(conn, ~p"/dashboard")

    # No group assigned — should show empty state, not auto-create General
    assert has_element?(view, "#no-group-state")
    assert html =~ "No tienes ningún perfil de límites asignado"
    refute html =~ "General", "should not auto-create General group"
    refute html =~ "Endpoint de la API", "should not show endpoint info without group"
    refute has_element?(view, "#api-usage-info")
    refute has_element?(view, "#period-selector")
  end

  ## Groups & budgets on dashboard ------------------------------------------

  test "user sees their group budget with spend bars", %{conn: conn} do
    %{group: group, owner: owner, member: member, owner_password: password} =
      group_with_member()

    conn = login(conn, owner, password)
    {:ok, view, html} = live(conn, ~p"/dashboard")

    # The budget strip paints with the first render (personal data lands on
    # mount); the group name and the monthly spend live there now.
    assert has_element?(view, "#budget-strip-#{group.id}")
    assert html =~ "Gasto mensual"
    _ = member
  end

  ## Group card: no shortcut to /budget/profiles -----------------------------

  # El enlace al hub de subs se retiró: /budget/profiles vive en la
  # live_session :admin y un no-admin rebotaba a /dashboard al pulsarlo.
  # La tarjeta ya no lleva flecha para ningún rol.
  test "the group card never links to /budget/profiles", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    # Un usuario pertenece a UNA sola sub: una membresía por usuario basta
    # para poblar la tarjeta del dashboard.
    %{group: admin_group} = group_with_log(%{user: admin})

    admin_conn = login(conn, admin, admin_password)
    {:ok, admin_view, _html} = live(admin_conn, ~p"/dashboard")

    # Scoped to the strip: the sidebar DOES link to /budget/profiles for admins.
    refute has_element?(admin_view, "#budget-strip-#{admin_group.id} a[href='/budget/profiles']")

    %{user: user, password: user_password} = register("user")
    %{group: user_group} = group_with_log(%{user: user})

    user_conn = login(build_conn(), user, user_password)
    {:ok, user_view, _html} = live(user_conn, ~p"/dashboard")

    refute has_element?(user_view, "#budget-strip-#{user_group.id} a[href='/budget/profiles']")
  end

  test "the supervised-services card points at /services/supervised", %{conn: conn} do
    %{user: user, password: password} = register("user")
    _group = group_with_log(%{user: user})

    u = unique()
    {:ok, service} = Accounts.create_service(%{name: "Bot #{u}"})
    {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#supervised-services-card[href='/services/supervised']")
  end

  ## Panel row: the masked key, without a copy affordance --------------------

  # El panel solo conoce el PREFIJO (el token no se guarda en texto claro), así
  # que un botón de copiar ahí solo copiaría una máscara que no autentica —
  # el mentira "Copy API key" de F20. La affordance de copiar vive donde sí está
  # el token: el slot único (`#copy-new-key-token`), con su propio test.
  test "the API key row shows the masked prefix and offers no mask copy", %{conn: conn} do
    %{group: group, owner: owner, member: member, owner_password: password} =
      group_with_member()

    prefix = Accounts.get_group_member!(member.id, :with_assoc).api_key.key_prefix
    key_id = Accounts.list_api_keys_for_user(owner.id) |> List.first() |> Map.fetch!(:id)

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    assert has_element?(view, "#key-#{key_id}", "#{prefix}••••")
    # No hay botón que "copie" la máscara, ni hook en la fila.
    refute has_element?(view, "#copy-key-#{key_id}")
    refute has_element?(view, "#key-#{key_id} [phx-hook]")

    _ = group
  end

  ## Topbar: cuenta en modal (reemplaza a la página /profile) -----------------

  test "the topbar avatar opens the account modal instead of linking to /profile", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, html} = live(conn, ~p"/dashboard")

    # El botón de la página /profile se retiró junto con la página.
    refute has_element?(view, "#profile-button")

    assert has_element?(view, "#profile-avatar-button[phx-click='open_profile']")
    assert has_element?(view, "#profile-modal-dialog.modal")
    assert has_element?(view, "#profile-password-form")
    assert html =~ user.email
  end

  test "both avatars are true circles (matching width and height)", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # daisyUI solo dimensiona `.avatar > div`, así que el círculo no puede
    # depender de esa clase: necesita ancho Y alto explícitos e iguales.
    # `w-9` sin alto daba una píldora de 36×24 (y `w-12`, 48×24 en el modal).
    for {id, size} <- [{"#profile-avatar-button", "9"}, {"#profile-modal-dialog", "12"}] do
      css = "#{id} span.bg-primary.w-#{size}.h-#{size}.rounded-full"
      assert has_element?(view, css), "avatar no cuadrado en #{id}"
    end
  end

  test "the modal shows account data and the change-password form", %{conn: conn} do
    %{user: user, password: password} = register("admin")

    conn = login(conn, user, password)
    {:ok, view, html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#profile-modal-title", user.name)
    assert has_element?(view, "#profile-password-form input[name='profile[current_password]']")
    assert has_element?(view, "#profile-password-form input[name='profile[password]']")
    assert has_element?(view, "#save-password-btn")
    assert html =~ "Cambiar contraseña"
    assert html =~ "Administrador"
  end

  test "the modal opens and closes through the component state", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # Cerrado: el servidor lo dice y el hook .ProfileModal no lo abre.
    assert has_element?(view, "#profile-modal-dialog.modal[data-open='false']")

    view |> element("#profile-avatar-button") |> render_click()
    assert has_element?(view, "#profile-modal-dialog[data-open='true']")

    # El hook avisa del cierre nativo (Esc / backdrop / X).
    view |> with_target("#profile-modal") |> render_click("close_modal", %{})
    assert has_element?(view, "#profile-modal-dialog[data-open='false']")
  end

  test "reopening the modal clears the previous form state", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#profile-avatar-button") |> render_click()

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{
        "profile" => %{
          "current_password" => "no-es-la-mia-#{unique()}",
          "password" => "Password123456"
        }
      })

    assert html =~ "no es correcta"

    view |> with_target("#profile-modal") |> render_click("close_modal", %{})
    view |> element("#profile-avatar-button") |> render_click()

    refute render(view) =~ "no es correcta"
  end

  test "the modal changes the password with the right current one", %{conn: conn} do
    %{user: user, password: password} = register("user")
    new_password = "password-nueva-#{unique()}1"

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{
        "profile" => %{"current_password" => password, "password" => new_password}
      })

    assert html =~ "Contraseña actualizada."
    assert has_element?(view, "#profile-password-saved")

    assert {:ok, _} = Accounts.authenticate_user(user.email, new_password)
    assert {:error, :unauthorized} = Accounts.authenticate_user(user.email, password)
  end

  test "resubmitting password form after validation error preserves profile namespace", %{
    conn: conn
  } do
    %{user: user, password: password} = register("user")
    new_password = "password-nueva-#{unique()}2"

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#profile-avatar-button") |> render_click()

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{
        "profile" => %{
          "current_password" => "wrong-#{unique()}",
          "password" => new_password
        }
      })

    assert html =~ "no es correcta"
    assert has_element?(view, "#profile-password-form input[name='profile[current_password]']")

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{
        "profile" => %{
          "current_password" => password,
          "password" => new_password
        }
      })

    assert html =~ "Contraseña actualizada."
    assert {:ok, _} = Accounts.authenticate_user(user.email, new_password)
  end

  test "parent re-render after password update does not revert ProfileModal to stale user", %{
    conn: conn
  } do
    %{user: user, password: password} = register("user")
    next_a = "clave-nueva-#{unique()}3"
    next_b = "clave-nueva-#{unique()}4"

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#profile-avatar-button") |> render_click()

    form_a = %{"current_password" => password, "password" => next_a}

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{"profile" => form_a})

    assert html =~ "Contraseña actualizada."
    assert has_element?(view, "#profile-password-relogin a[href='/login']")
    assert has_element?(view, "#profile-modal-dialog[data-reset-key='2']")

    # Trigger a parent LiveView re-render with the stale @current_user assign.
    view |> render_patch(~p"/dashboard?period=7d")

    # Re-opening and submitting with the NEW password must succeed (component kept fresh user).
    view |> element("#profile-avatar-button") |> render_click()

    form_b = %{"current_password" => next_a, "password" => next_b}

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{"profile" => form_b})

    assert html =~ "Contraseña actualizada."
    assert {:ok, _} = Accounts.authenticate_user(user.email, next_b)
  end

  test "the modal rejects a wrong current password", %{conn: conn} do
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html =
      view
      |> element("#profile-password-form")
      |> render_submit(%{
        "profile" => %{
          "current_password" => "no-es-la-mia-#{unique()}",
          "password" => "Password123456"
        }
      })

    refute html =~ "Contraseña actualizada."
    assert html =~ "no es correcta"
    assert {:ok, _} = Accounts.authenticate_user(user.email, password)
  end

  ## Gestión de llaves propias (botón «My keys» + panel completo) ---------

  test "el dashboard abre el panel de llaves del usuario logueado", %{conn: conn} do
    %{owner: owner, member: member, owner_password: password} = group_with_member()

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # El panel vive detrás del botón «My keys» del header; está cerrado hasta
    # abrirlo.
    member = Accounts.get_group_member!(member.id, :with_assoc)
    key_id = member.api_key.id
    assert has_element?(view, "#dashboard-keys-button")
    refute has_element?(view, "#user-keys-modal")

    view |> element("#dashboard-keys-button") |> render_click()

    assert has_element?(view, "#user-keys-modal")
    assert has_element?(view, "#new-key-form")

    # La llave ya existente del usuario se lista en el panel, con las MISMAS
    # acciones que en servicios: renombrar, revocar (=emitir otra) y borrar.
    assert has_element?(view, "#key-#{key_id}")
    assert has_element?(view, "#rename-key-#{key_id}")
    assert has_element?(view, "#revoke-key-#{key_id}")
    assert has_element?(view, "#hide-key-#{key_id}")
  end

  test "el usuario crea y revoca sus llaves desde el dashboard", %{conn: conn} do
    %{owner: owner, owner_password: password} = group_with_member()

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    refute has_element?(view, "#new-key-token")

    # La fila de creación vive dentro del panel, detrás de «My keys».
    view |> element("#dashboard-keys-button") |> render_click()

    view
    |> element("#new-key-form")
    |> render_submit(%{"key" => %{"label" => "laptop"}})

    # El token se muestra UNA sola vez, y la clave nueva aparece en la lista.
    assert has_element?(view, "#new-key-token")

    created =
      owner.id
      |> Accounts.list_api_keys_for_user()
      |> Enum.find(&(&1.label == "laptop"))

    assert created
    assert has_element?(view, "#key-#{created.id}")

    view |> render_click("revoke_user_key", %{"key-id" => created.id})

    # Revocar = emitir otra: la fila vieja sale de la lista (queda revocada) y
    # el token de la nueva se muestra una vez en el panel.
    refute has_element?(view, "#key-#{created.id}")
    assert has_element?(view, "#new-key-token")
    assert Accounts.get_api_key(created.id).status == "revoked"

    replacement =
      owner.id
      |> Accounts.list_api_keys_for_user()
      |> Enum.find(&(&1.label == "laptop"))

    assert replacement
    assert replacement.id != created.id
    assert has_element?(view, "#key-#{replacement.id}")
  end

  test "el panel renombra y borra las llaves del usuario", %{conn: conn} do
    %{owner: owner, owner_password: password} = group_with_member()

    key =
      owner.id
      |> Accounts.list_api_keys_for_user()
      |> List.first()

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    # Rename: pencil opens the inline form, submit saves through the context
    # (which audits `api_key.rename` with the old/new label).
    view |> element("#rename-key-#{key.id}") |> render_click()
    assert has_element?(view, "#rename-key-form-#{key.id}")

    view
    |> form("#rename-key-inline-#{key.id}", %{"key-id" => key.id, key: %{label: "prod"}})
    |> render_submit()

    assert Accounts.get_api_key(key.id).label == "prod"
    assert has_element?(view, "#key-#{key.id}", "prod")

    # The context owns the audit: old/new label, same entry services produce.
    assert [audit] =
             Tokengate.Auditing.list_audit_logs(%{
               action: "api_key.rename",
               entity_id: key.id
             })

    assert audit.changes["old_label"] == key.label
    assert audit.changes["new_label"] == "prod"

    # Delete: soft-hide, the row leaves the panel and nothing is listed.
    view |> element("#hide-key-#{key.id}") |> render_click()

    refute has_element?(view, "#key-#{key.id}")
    assert Accounts.list_api_keys_for_user(owner.id) == []
    refute is_nil(Accounts.get_api_key(key.id).hidden_at)
  end

  test "un usuario no puede revocar la llave de otro desde el dashboard", %{conn: conn} do
    %{owner: owner, owner_password: password} = group_with_member()
    %{owner: other_owner} = group_with_member()

    other_key = Accounts.list_api_keys_for_user(other_owner.id) |> List.first()
    assert other_key

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    html = render_click(view, "revoke_user_key", %{"key-id" => other_key.id})

    assert html =~ "Clave no encontrada."
    # La llave ajena sigue activa.
    assert Accounts.get_api_key(other_key.id).status == "active"
  end

  ## El desglose por modelo sale del bundle, no de una query del template ---

  test "el desglose por modelo lista el modelo consumido en el período", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    u = unique()

    {:ok, lab} =
      Providers.create_custom_lab(%{
        "name" => "Lab #{u}",
        "key" => "lab-#{u}",
        "logo_url" => "https://logos.test/#{u}.svg"
      })

    {:ok, model} =
      Providers.create_model(%{
        name: "modelo-#{u}",
        context_window: 128_000,
        lab_key: lab.key
      })

    fixture = group_with_log(%{cost: "0.005", user: admin})

    # Un log con `model_id` real: el bundle resuelve el id contra el catálogo y
    # la fila del modelo lleva el nombre del catálogo.
    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: fixture.member.id,
        user_id: admin.id,
        provider_id: fixture.provider.id,
        model_id: model.id,
        model_requested: model.name,
        model_responded: model.name,
        agent_type: "claude-code",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.005"),
        latency_ms: 42,
        streaming: false,
        inserted_at: DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#personal-models", model.name)
    assert has_element?(view, "#personal-models-row-0-cost")
  end

  test "el desglose por modelo omite el modelo nulo", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # Sin `model_id`, el modelo es un desconocido sin identidad: la dimensión de
    # modelos sólo rankea modelos reales del catálogo, así que cae a su vacío en
    # vez de inventar una fila.
    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#personal-models-empty")
    refute has_element?(view, "#personal-models-row-0")
  end

  # Las tarjetas de presupuesto se re-leen en cada cambio de período y en cada
  # reload de pubsub. Antes se calculaban sólo al montar, así que mostraban el
  # gasto del instante del mount hasta recargar la página entera.
  test "la tarjeta de presupuesto se re-lee al cambiar de período", %{conn: conn} do
    u = unique()

    {:ok, group} =
      Accounts.create_group(%{name: "Budget #{u}", monthly_spend_limit_usd: "100.00"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "budget-owner-#{u}@example.com",
        name: "Budget Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        user_id: owner.id,
        model_requested: "gpt-4o",
        provider_cost_usd: Decimal.new("10.00")
      })

    conn = login(conn, owner, "password-secret-#{u}1")
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#budget-strip-#{group.id}", "10.0000 / 100.0000")

    # Gasto nuevo después del mount. La invalidación salta el TTL de 5 s del
    # DashboardCache para que la aserción mida el refresco de la franja, no el
    # vencimiento de la caché.
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        user_id: owner.id,
        model_requested: "gpt-4o",
        provider_cost_usd: Decimal.new("5.00")
      })

    Tokengate.Metrics.DashboardCache.invalidate_all()

    # Any period patch re-reads the strip: 30d is a different window than the
    # default (week), so `handle_params/3` reloads the personal data.
    view |> element("#period-30d") |> render_click()

    # El número se re-lee junto con la franja. `has_element?` normaliza el
    # `<span>` interno del componente compartido, que separa gasto de techo.
    assert has_element?(view, "#budget-strip-#{group.id}", "15.0000 / 100.0000")
  end

  ## S4: responsive grids and key card polish -------------------------------

  test "the skeleton and the loaded page never use a 4-column grid", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()
    group_with_log(%{cost: "0.005", user: admin})

    conn = login(conn, admin, password)

    dead_html = conn |> get(~p"/dashboard") |> html_response(200)
    doc = LazyHTML.from_document(dead_html)

    chart_skeleton_parents =
      LazyHTML.query(doc, "#metrics-skeleton > div:has([data-skeleton-chart])")

    assert [chart_grid] = Enum.to_list(chart_skeleton_parents)
    [chart_grid_class] = LazyHTML.attribute(chart_grid, "class")
    assert chart_grid_class =~ "lg:grid-cols-2"
    refute chart_grid_class =~ "lg:grid-cols-4"

    {:ok, view, _html} = live(conn, ~p"/dashboard")
    render_async(view)

    # The consumption block: the shared chart, the per-model list and the
    # per-key table, never a four-column grid.
    assert has_element?(view, "#personal-consumption")
    assert has_element?(view, "#personal-chart")
    refute has_element?(view, "#personal-consumption .grid.grid-cols-4")
  end

  test "the keys panel keeps revoke as a warning action, never the primary one", %{
    conn: conn
  } do
    %{owner: owner, member: member, owner_password: password} = group_with_member()

    key_id = Accounts.get_group_member!(member.id, :with_assoc).api_key.id

    conn = login(conn, owner, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    view |> element("#dashboard-keys-button") |> render_click()

    # Revocar es una acción de aviso (text-error), no la acción principal de la
    # fila (btn-primary). El estilo fino del panel compartido ya lo cubren los
    # tests de /users y /services.
    assert has_element?(view, "#revoke-key-#{key_id}.btn-ghost.text-error")
    refute has_element?(view, "#revoke-key-#{key_id}.btn-primary")
  end

  test "the supervised services shortcut renders when the user also supervises services", %{
    conn: conn
  } do
    %{user: user, password: password} = register("user")
    _group = group_with_log(%{user: user})

    u = unique()
    {:ok, service} = Accounts.create_service(%{name: "BotGrid #{u}"})
    {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # La tarjeta de grupo subió a la franja de presupuesto; abajo solo queda el
    # atajo de servicios supervisados.
    assert has_element?(view, "#groups-section")
    assert has_element?(view, "#supervised-services-card")
  end

  test "displays read-only accessible models with lab logo, API URL, and informational market prices",
       %{conn: conn} do
    u = unique()

    {:ok, lab} =
      Providers.create_custom_lab(%{
        "name" => "Lab #{u}",
        "key" => "lab-#{u}",
        "logo_url" => "https://logos.test/lab-#{u}.svg"
      })

    {:ok, chat_model} =
      Providers.create_model(%{
        name: "chat-model-#{u}",
        context_window: 128_000,
        model_type: "llm",
        lab_key: lab.key,
        market_input_price_per_1m: Decimal.new("2.5"),
        market_output_price_per_1m: Decimal.new("10.0"),
        market_cache_price_per_1m: Decimal.new("1.25"),
        market_price_source: "models.dev"
      })

    {:ok, embed_model} =
      Providers.create_model(%{
        name: "embed-model-#{u}",
        context_window: 8_192,
        model_type: "embedding"
      })

    {:ok, denied_model} =
      Providers.create_model(%{
        name: "denied-model-#{u}",
        context_window: 64_000,
        model_type: "llm"
      })

    {:ok, group} = Accounts.create_group(%{name: "Dev Group #{u}"})
    {:ok, _} = Providers.grant_model_to_group(group.id, chat_model.id)
    {:ok, _} = Providers.grant_model_to_group(group.id, denied_model.id)

    {:ok, user} =
      Accounts.register_user(%{
        email: "models-dash-#{u}@example.com",
        name: "Dash #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _} = Providers.grant_extra_model(member.id, embed_model.id)
    {:ok, _} = Providers.deny_model(member.id, denied_model.id)

    conn = login(conn, user, "password-secret-#{u}1")
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    assert has_element?(view, "#accessible-models-card")
    assert has_element?(view, "#accessible-models-count", "2")
    assert has_element?(view, "#dashboard-api-base-url", "/v1")

    assert has_element?(view, "#accessible-model-#{chat_model.id}", chat_model.name)

    assert has_element?(
             view,
             "#accessible-model-mark-#{chat_model.id} img[src='https://logos.test/lab-#{u}.svg']"
           )

    assert has_element?(
             view,
             "#accessible-model-url-#{chat_model.id}",
             "/v1/chat/completions"
           )

    assert has_element?(view, "#accessible-model-market-#{chat_model.id}", "$2.5")
    assert has_element?(view, "#accessible-model-market-#{chat_model.id}", "$10")
    assert has_element?(view, "#accessible-model-#{embed_model.id}", embed_model.name)
    assert has_element?(view, "#accessible-model-url-#{embed_model.id}", "/v1/embeddings")
    refute has_element?(view, "#accessible-model-#{denied_model.id}")
    refute has_element?(view, "#edit-model-#{chat_model.id}")

    # El catálogo de modelos accesibles vive al PIE del dashboard: después de
    # cualquier otro bloque de la página (es material de consulta, no lo
    # primero que el usuario viene a ver).
    html = render(view)
    at = fn marker -> elem(:binary.match(html, marker), 0) end
    models_at = at.(~s(id="accessible-models-card"))

    earlier = [
      ~s(id="groups-section"),
      ~s(id="personal-consumption"),
      ~s(id="personal-totals"),
      ~s(id="personal-chart"),
      ~s(id="personal-position"),
      ~s(id="personal-top"),
      ~s(id="metrics-skeleton")
    ]

    for marker <- earlier, :binary.match(html, marker) != :nomatch do
      assert at.(marker) < models_at, "#{marker} debe ir antes del catálogo de modelos"
    end
  end

  test "la posición sin consumo lo dice con palabras, no con un cero", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # Con perfil pero sin tráfico: el bundle no trae rangos (nil) y la tira no
    # debe imprimir un "0" ni un porcentaje que se lea como medición.
    group_with_log(%{user: admin})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#empty-state")
    assert has_element?(view, "#personal-position-requests-rank", "Sin consumo en este período")
    assert has_element?(view, "#personal-position-cost-rank", "Sin consumo en este período")
    refute has_element?(view, "#personal-position-requests-share")
    refute has_element?(view, "#personal-position-cost-share")
  end

  test "el ranking pinta «Tú» en la fila propia aunque no haya consumo", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    Collector.reset()

    # El admin tiene perfil pero ningún request; otro usuario sí tiene tráfico,
    # así que hay ranking y la fila propia llega sin etiqueta.
    group_with_log(%{user: admin})
    %{owner: other} = group_with_log(%{cost: "0.005"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    # La fila propia existe (label nil), se lee "Tú" y va resaltada; nunca una
    # celda vacía.
    assert has_element?(view, "#personal-top-row-#{admin.id}", "Tú")
    assert has_element?(view, "#personal-top-row-#{admin.id}[data-subject='true']")
    # Y la de los demás lleva su nombre.
    assert has_element?(view, "#personal-top-row-#{other.id}", other.name)
  end
end
