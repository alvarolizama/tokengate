defmodule TokengateWeb.MCPLiveTest do
  @moduledoc """
  Access contract for `/operations/mcp`: admin only, the same two layers as the
  other five Operations screens (router `live_session :admin` + a mount check
  and a socket hook), and its own sidebar entry that is active there and
  nowhere else.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-live-#{u}@example.com",
        name: "MCP #{u}",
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

  describe "access (P1, P3)" do
    test "unauthenticated visitors are redirected to /login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/operations/mcp")
    end

    test "a non-admin is redirected on mount", %{conn: conn} do
      %{user: user, password: password} = register("member")

      # El redirect lo emite el `on_mount` de `UserAuth` (``:require_admin``),
      # que corre ANTES que `mount/3`: el mensaje es suyo, no de esta pantalla.
      # El chequeo de rol dentro de `mount/3` queda como segunda capa para el
      # caso en que alguien monte la vista por otra vía.
      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               conn
               |> login(user, password)
               |> live(~p"/operations/mcp")
    end

    test "an admin reaches the screen" do
      %{user: user, password: password} = register("admin")

      {:ok, view, html} =
        build_conn()
        |> login(user, password)
        |> live(~p"/operations/mcp")

      assert html =~ "MCP server"
      assert has_element?(view, "#mcp-tabs")
      assert has_element?(view, "#mcp-state")
    end
  end

  describe "sidebar (P2)" do
    test "MCP is active on its own route and not on a neighbour" do
      %{user: user, password: password} = register("admin")
      conn = build_conn() |> login(user, password)

      {:ok, mcp_view, _html} = live(conn, ~p"/operations/mcp")

      assert has_element?(mcp_view, ~s{a[href="/operations/mcp"][aria-current="page"]})
      refute has_element?(mcp_view, ~s{a[href="/operations/maintenance"][aria-current="page"]})

      {:ok, other_view, _html} = live(conn, ~p"/operations/maintenance")

      refute has_element?(other_view, ~s{a[href="/operations/mcp"][aria-current="page"]})
      assert has_element?(other_view, ~s{a[href="/operations/maintenance"][aria-current="page"]})
    end
  end
end
