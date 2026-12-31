defmodule TokengateWeb.StatsLiveTickWaveTest do
  @moduledoc """
  Regression: reaching `:live` via `push_patch` from another tab of `StatsLive`
  (same mounted LiveView process) arms the periodic `:live_tick` timer even
  though `mount` did not run on `:live`.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts

  test "patching from :index to :live arms :live_tick once", %{conn: _conn} do
    {:ok, user} =
      Accounts.register_user(%{
        "email" => "tick-#{System.unique_integer([:positive])}@example.com",
        "name" => "Tick User",
        "password" => "TickPassword123",
        "global_role" => "admin"
      })

    conn =
      build_conn()
      |> post(~p"/login", %{email: user.email, password: "TickPassword123"})
      |> recycle()

    {:ok, view, _} = live(conn, ~p"/stats/overview")
    assert is_nil(socket_assign(view, :live_tick_timer))

    _ = render_patch(view, ~p"/stats")
    assert socket_assign(view, :live_action) == :live
    refute is_nil(socket_assign(view, :live_tick_timer))

    # One explicit tick re-schedules and stores the timer ref (no stacking).
    send(view.pid, :live_tick)
    _ = :sys.get_state(view.pid)
    assert is_reference(socket_assign(view, :live_tick_timer))
  end

  defp socket_assign(view, key) do
    state = :sys.get_state(view.pid)
    socket = if match?(%Phoenix.LiveView.Socket{}, state), do: state, else: state.socket
    socket.assigns[key]
  end
end
