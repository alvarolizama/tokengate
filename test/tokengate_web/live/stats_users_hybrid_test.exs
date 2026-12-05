defmodule TokengateWeb.StatsUsersHybridTest do
  # `/stats/users` with the PRODUCTION defaults. The test config turns the
  # hybrid reads off (`stats_rollup: hybrid: false`), which hid a crash that
  # only shows when the rollup does not cover the window — period=today at the
  # start of a day: the per-user fallback answered raw rows without the
  # `groups` the Users table renders, and the LiveView died on `row.groups`.
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Providers}

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)

    on_exit(fn ->
      if original,
        do: Application.put_env(:tokengate, :stats_rollup, original),
        else: Application.delete_env(:tokengate, :stats_rollup)
    end)

    :ok
  end

  test "renders when the rollup does not cover the window", %{conn: conn} do
    u = System.unique_integer([:positive])
    password = "password-secret-#{u}1"

    {:ok, admin} =
      Accounts.register_user(%{
        email: "users-hybrid-#{u}@example.com",
        name: "Admin #{u}",
        password: password,
        global_role: "admin"
      })

    {:ok, group} = Accounts.create_group(%{name: "Hybrid Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "hybrid-owner-#{u}@example.com",
        name: "Owner #{u}",
        password: password
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, model} = Providers.create_model(%{name: "model-#{u}", context_window: 128_000})

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # A request inside the closed span (the rollup owns everything older than
    # the 3h tail) with no rollup bucket behind it: the trust check fails and
    # the hybrid falls back to the raw logs for the whole window — the same
    # path /stats/users?period=today takes while the rollup worker has not
    # aggregated today's hours yet.
    inserted_at = DateTime.add(now, -4 * 3600, :second)

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model.id,
        model_requested: "model-#{u}",
        model_responded: "model-#{u}",
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.005",
        latency_ms: 42,
        streaming: false,
        inserted_at: inserted_at
      })

    conn =
      conn
      |> post(~p"/login", %{email: admin.email, password: password})
      |> recycle()

    # 7d instead of today: the closed span is the same code path, and it does
    # not depend on the wall clock (before 04:00 "today" has no closed hour).
    {:ok, view, _html} = live(conn, ~p"/stats/users?period=7d")
    wait_stats_loaded(view)

    # The async result is applied on the next render: this is where the bare
    # raw rows used to crash the view.
    refute render(view) == ""
    assert Process.alive?(view.pid)
    assert has_element?(view, "#user-table")
    assert has_element?(view, "#bd-user-#{owner.id}")
    assert has_element?(view, "#user-group-#{owner.id}-#{group.id}")
  end

  # Same sync the stats tests use: `:sys.get_state/1` drains the LiveView
  # mailbox, so the supervised async load has landed when `stats_loading`
  # reads false.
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
end
