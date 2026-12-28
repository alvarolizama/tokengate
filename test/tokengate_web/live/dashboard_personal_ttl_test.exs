defmodule TokengateWeb.DashboardPersonalTtlTest do
  @moduledoc """
  The personal slice of the dashboard is STRUCTURAL.

  Memberships, credit summaries, keys and accessible models do not depend on
  the period on screen, so they are read on mount and on a period change only —
  never on the `metrics:updated` tick — and they keep a TTL above the 5 s
  reload cadence. The events that mutate the slice invalidate it explicitly, so
  a change never waits for that TTL.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts
  alias Tokengate.Metrics.DashboardCache

  defp unique, do: System.unique_integer([:positive])

  defp register do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "personal-ttl-#{u}@example.com",
        name: "TTL #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    {:ok, group} = Accounts.create_group(%{name: "Perfil #{u}"})
    {:ok, _member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})

    %{user: user, group: group, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  test "the metrics tick does not re-read the personal slice", %{conn: conn} do
    fixture = register()

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")
    render_async(view)

    assert has_element?(view, "#budget-strip-#{fixture.group.id}")

    # A change to the slice made AFTER the mount: the strip on screen was read
    # before it. (A second membership is impossible — `group_members` allows
    # one member per user — so the observable is the group's own name, which
    # the strip renders.)
    renamed = "Renombrado #{unique()}"
    {:ok, _group} = Accounts.update_group(fixture.group, %{name: renamed})

    # The tick a `metrics:updated` broadcast schedules — sent directly, because
    # the debounce is 5 s and a test must not sleep.
    send(view.pid, :reload_metrics)
    render_async(view)

    refute has_element?(view, "#budget-strip-#{fixture.group.id}", renamed)

    # The paths that DO own the slice still refresh it: an explicit
    # invalidation plus any period patch re-reads it.
    DashboardCache.invalidate({:dashboard_personal, fixture.user.id})

    view |> element("#period-30d") |> render_click()
    render_async(view)

    assert has_element?(view, "#budget-strip-#{fixture.group.id}", renamed)
  end

  test "the personal slice keeps a TTL above the reload cadence", %{conn: conn} do
    fixture = register()

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")
    render_async(view)

    # The entry is written with the structural TTL, so a 5 s tick can never
    # expire it: the time left on it is above the cache's own default TTL,
    # which is what made every tick a miss before.
    assert [{_key, _data, expires_at}] =
             :ets.lookup(:tokengate_dashboard_cache, {:dashboard_personal, fixture.user.id})

    assert expires_at - System.monotonic_time(:millisecond) > DashboardCache.ttl_ms()
  end
end
