defmodule TokengateWeb.UiPerfWaveTest do
  @moduledoc """
  Regression coverage for the UI/LiveView performance wave (WS6):

    * `StatsLive` "En vivo" loads the day bundle/p95 in an async task (mount
      returns before the aggregates land) and subscribes to `logs:new` /
      `metrics:updated` only on the tabs that consume them.
    * `MonitoringLive` coalesces in-flight start/done bursts and applies them
      in one pass (start+done inside the window cancels out).
    * `StatsLive` canonical-period prewarm does not run for drilldown filters.
    * Provider discovery, webhook test and Telegram test run off the socket
      and ignore a double submit while in flight.
    * Minimal `select`s / SQL counts keep option lists and nav counters lean.
    * `UserStatsLive` model filter is debounced and `.NavFilter` hook ships.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Notifications, Observability, Providers}
  alias Tokengate.Metrics.DashboardCache

  defmodule SlowPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      if pid = opts[:notify], do: send(pid, {:http_hit, System.monotonic_time(:millisecond)})
      if delay = opts[:delay], do: Process.sleep(delay)

      body = opts[:body] || "{}"
      conn |> put_resp_content_type("application/json") |> send_resp(200, body)
    end
  end

  defp unique, do: System.unique_integer([:positive])

  defp register(role \\ "admin") do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "uiperf-#{u}@example.com",
        name: "UiPerf #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp wait_until(view, fun, attempts \\ 300) when attempts > 0 do
    _ = :sys.get_state(view.pid)

    if fun.() do
      view
    else
      Process.sleep(10)
      wait_until(view, fun, attempts - 1)
    end
  end

  defp wait_until(_view, _fun, 0), do: raise("condition never met while waiting on the LiveView")

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp log_member do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "Perf #{u}"})
    %{user: user} = register("user")
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    member
  end

  defp today_log(cost) do
    member = log_member()

    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "live-perf-model",
        model_responded: "live-perf-model",
        subject_type: "user",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: cost,
        latency_ms: 50,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
  end

  defp start_plug(plug, opts) do
    port = Tokengate.TestPort.free_port()
    start_supervised!({Bandit, plug: {plug, opts}, scheme: :http, ip: :loopback, port: port})
    port
  end

  ## P-LV 1 — "En vivo" day aggregates are async -----------------------------

  test "StatsLive En vivo returns from mount before the day aggregates land", %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)
    today_log("0.0123")

    {:ok, view, _html} = live(conn, ~p"/stats")

    # The mount returned with the placeholder: the full-day scan runs in the
    # async task, never inline in the LiveView process.
    assigns = assigns(view)
    refute assigns.live_day_loaded
    assert assigns.today_metrics.requests_total == 0

    view =
      wait_until(view, fn -> assigns(view).live_day_loaded end)

    assigns = assigns(view)
    assert assigns.today_metrics.requests_total >= 1
    assert Decimal.equal?(assigns.today_metrics.cost_usd, Decimal.new("0.0123"))
    assert is_list(assigns.day_by_hour)
    assert has_element?(view, "#live-day-hour-chart")
  end

  ## P-LV 2 — PubSub subscriptions only where they are consumed --------------

  test "StatsLive subscribes to logs:new / metrics:updated only on the tabs that read them",
       %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    {:ok, live, _} = live(conn, ~p"/stats")
    assert assigns(live).logs_new_subscribed
    assert assigns(live).metrics_updated_subscribed

    # Overview coalesces counters from logs:new but has no live pulse.
    {:ok, overview, _} = live(conn, ~p"/stats/overview")
    assert assigns(overview).logs_new_subscribed
    refute assigns(overview).metrics_updated_subscribed

    # The rest of the read tabs consume neither topic.
    {:ok, models, _} = live(conn, ~p"/stats/models")
    refute assigns(models).logs_new_subscribed
    refute assigns(models).metrics_updated_subscribed
  end

  test "MonitoringLive coalesces in-flight events and cancels start+done in one window",
       %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

    entry = inflight_entry("one")
    entry2 = inflight_entry("two")

    send(view.pid, {:inflight_started, entry})
    _ = :sys.get_state(view.pid)

    # Buffered: nothing on screen yet, one flush scheduled.
    assert assigns(view).pending == []
    assert assigns(view).inflight_flush_scheduled

    send(view.pid, :flush_inflight_buffer)
    _ = :sys.get_state(view.pid)

    assert Enum.map(assigns(view).pending, & &1.id) == [entry.id]
    assert assigns(view).stream_rows == 1
    assert render(view) =~ "pending-#{entry.id}"

    # Started and finished inside the same window: never inserted, net zero.
    send(view.pid, {:inflight_started, entry2})
    send(view.pid, {:inflight_done, entry2.id})
    send(view.pid, :flush_inflight_buffer)
    _ = :sys.get_state(view.pid)

    assert Enum.map(assigns(view).pending, & &1.id) == [entry.id]
    assert assigns(view).stream_rows == 1

    send(view.pid, {:inflight_done, entry.id})
    send(view.pid, :flush_inflight_buffer)
    _ = :sys.get_state(view.pid)

    assert assigns(view).pending == []
    assert assigns(view).stream_rows == 0
  end

  defp inflight_entry(tag) do
    %{
      id: "perf-#{tag}-#{unique()}",
      started_at: DateTime.utc_now() |> DateTime.truncate(:second),
      model_requested: "live-model-#{tag}",
      subject_type: "user",
      service_name: nil,
      user_email: "live@example.com",
      group_name: "Ops",
      group_member_id: nil,
      agent_type: "api",
      group_id: nil,
      client_agent: "test",
      api_key_prefix: "tg_test",
      provider_name: "Test Provider",
      provider_key_suffix: nil,
      think: false,
      effort: nil,
      streaming: false
    }
  end

  ## P-LV 3 — prewarm skips drilldown filters --------------------------------

  test "canonical-period prewarm is skipped with a drilldown filter and runs on the clean tab",
       %{conn: conn} do
    prev_cache = Application.get_env(:tokengate, :stats_structural_cache)
    prev_prewarm = Application.get_env(:tokengate, :stats_period_prewarm)

    Application.put_env(:tokengate, :stats_structural_cache, enabled: true)
    Application.put_env(:tokengate, :stats_period_prewarm, enabled: true)

    on_exit(fn ->
      Application.put_env(:tokengate, :stats_structural_cache, prev_cache)
      Application.put_env(:tokengate, :stats_period_prewarm, prev_prewarm)
      DashboardCache.invalidate_all()
    end)

    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    # Drilldown: ?model_id= sets the model filter, so prewarm must not run.
    {:ok, drill, _html} = live(conn, ~p"/stats/models?model_id=#{Ecto.UUID.generate()}")
    wait_until(drill, fn -> assigns(drill).stats_loading == false end)
    refute prewarm_marker_present?()

    # Clean canonical tab: the marker is written and the siblings are warmed.
    DashboardCache.invalidate_all()
    {:ok, clean, _html} = live(conn, ~p"/stats/models")
    wait_until(clean, fn -> assigns(clean).stats_loading == false end)
    assert prewarm_marker_present?()
  end

  defp prewarm_marker_present? do
    :ets.tab2list(:tokengate_dashboard_cache)
    |> Enum.any?(fn
      {key, _data, _expires} when is_tuple(key) and tuple_size(key) > 1 ->
        elem(key, 0) == :stats_period_prewarm

      _other ->
        false
    end)
  end

  ## P-LV 4 — no synchronous HTTP inside handle_event -------------------------

  test "provider discovery runs off the socket and disables the button while loading",
       %{conn: conn} do
    # A listener that never answers: connecting succeeds (backlog) and the
    # request would hang until the adapter timeout if it ran in the socket.
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: :loopback, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)

    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Slow #{u}", base_url: "http://127.0.0.1:#{port}/v1"})

    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-slow-#{u}",
        status: "active"
      })

    {:ok, provider} = Providers.set_default_api_key(provider, key)

    {:ok, view, _html} = live(conn, ~p"/catalog/providers/#{provider.id}/models")

    started = System.monotonic_time(:millisecond)
    view |> element("#detail-new-model") |> render_click()
    elapsed = System.monotonic_time(:millisecond) - started

    assert elapsed < 1_000
    assert assigns(view).pm_discovery_status == :loading
    assert has_element?(view, "#discover-provider-models-btn[disabled]")
    assert has_element?(view, "#provider-model-form")
  end

  test "webhook test runs async and ignores a double click while in flight", %{conn: conn} do
    port = start_plug(SlowPlug, notify: self(), delay: 150, body: "{}")
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    u = unique()

    {:ok, destination} =
      Observability.create_destination(%{
        name: "Slow Hook #{u}",
        type: "otlp_webhook",
        url: "http://127.0.0.1:#{port}/otlp"
      })

    {:ok, view, _html} = live(conn, ~p"/operations/observability")

    started = System.monotonic_time(:millisecond)
    view |> element("#test-destination-#{destination.id}") |> render_click()
    elapsed = System.monotonic_time(:millisecond) - started

    assert elapsed < 1_000
    assert assigns(view).testing_destination_id == destination.id
    assert_receive {:http_hit, _first}

    # A second event while the first test is in flight is a no-op (the button
    # is disabled in the DOM; a forged socket event hits the same guard).
    render_click(view, "test_destination", %{"id" => destination.id})

    view =
      wait_until(view, fn -> is_nil(assigns(view).testing_destination_id) end)

    refute_receive {:http_hit, _second}, 100
    html = render(view)
    assert html =~ "Test webhook delivered"
    assert has_element?(view, "#test-destination-#{destination.id}")
  end

  test "Telegram test message runs async and ignores a double submit while in flight", %{
    conn: conn
  } do
    prev_base = Application.get_env(:tokengate, :telegram_api_base)
    prev_token = Application.get_env(:tokengate, :telegram_bot_token)

    port =
      start_plug(SlowPlug,
        notify: self(),
        delay: 150,
        body: ~s({"ok":true,"result":{"message_id":1}})
      )

    Application.put_env(:tokengate, :telegram_api_base, "http://127.0.0.1:#{port}")
    Application.put_env(:tokengate, :telegram_bot_token, "test-token")

    on_exit(fn ->
      if prev_base,
        do: Application.put_env(:tokengate, :telegram_api_base, prev_base),
        else: Application.delete_env(:tokengate, :telegram_api_base)

      if prev_token,
        do: Application.put_env(:tokengate, :telegram_bot_token, prev_token),
        else: Application.delete_env(:tokengate, :telegram_bot_token)
    end)

    {:ok, _link} = Notifications.create_link(%{"chat_id" => "555"})

    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/operations/notifications")

    started = System.monotonic_time(:millisecond)
    view |> element("#test-message-btn") |> render_click()
    elapsed = System.monotonic_time(:millisecond) - started

    assert elapsed < 1_000
    assert assigns(view).test_message_loading
    assert has_element?(view, "#test-message-btn[disabled]")
    assert_receive {:http_hit, _first}

    # A second event while the first send is in flight is a no-op (the button
    # is disabled in the DOM; a forged socket event hits the same guard).
    render_click(view, "test_message", %{})

    view =
      wait_until(view, fn -> assigns(view).test_message_loading == false end)

    refute_receive {:http_hit, _second}, 100
    assert render(view) =~ "Test message sent."
  end

  ## P-LV 5 — minimal selects and SQL counts ----------------------------------

  test "RouterLive model options carry the selected id/name and still list llm/decision models",
       %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    u = unique()

    {:ok, llm} =
      Providers.create_model(%{name: "perf-llm-#{u}", model_type: "llm", context_window: 128_000})

    {:ok, decision} =
      Providers.create_model(%{
        name: "perf-dec-#{u}",
        model_type: "decision",
        context_window: 128_000
      })

    {:ok, view, _html} = live(conn, ~p"/catalog/router")

    llm_options = assigns(view).llm_model_options
    decision_options = assigns(view).decision_model_options

    assert {llm.name, llm.id} in llm_options
    assert {"#{decision.name} (decision)", decision.id} in decision_options
    assert {llm.name, llm.id} in decision_options
    refute Enum.any?(decision_options, fn {_label, id} -> id == llm.id and id == decision.id end)
  end

  test "ProviderDetailLive nav counters come from SQL counts and match the rows", %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{
        name: "Counts #{u}",
        base_url: "https://counts-#{u}.example.com/v1"
      })

    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-counts-#{u}",
        status: "active"
      })

    {:ok, _} = Providers.set_default_api_key(provider, key)

    {:ok, _offer} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "counts-model-#{u}",
        model_type: "llm",
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: "1.0",
        output_cost_per_million: "2.0"
      })

    {:ok, view, _html} = live(conn, ~p"/catalog/providers/#{provider.id}/keys")

    assert assigns(view).key_count == 1
    assert assigns(view).model_count == 1
  end

  ## P-DB 6 / P-LV 6 — debounce and nav hook ----------------------------------

  test "UserStatsLive model filter is debounced", %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/users/#{admin.id}")

    assert has_element?(
             view,
             "#user-stats-filter-form input[name='filter[model_search]'][phx-debounce='400']"
           )
  end

  test "dashboard shell keeps the colocated NavFilter hook", %{conn: conn} do
    %{user: admin, password: password} = register()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/stats/overview")

    html = render(view)
    assert html =~ ~s(phx-hook="TokengateWeb.Layouts.NavFilter")
    refute html =~ "<script"
  end
end
