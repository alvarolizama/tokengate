defmodule TokengateWeb.UserSessionRevocationTest do
  @moduledoc """
  S5 (connected LiveView sockets are cut when the session is revoked) and S6
  (impersonation stays valid only while the impersonator is an active admin
  with the same session version).
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Accounts.User
  alias Tokengate.Repo

  defp register(role) do
    register(role, nil)
  end

  defp register(role, email) do
    u = System.unique_integer([:positive])
    password = "session-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        email: email || "sess-#{u}@example.com",
        name: "Sess #{u}",
        password: password,
        global_role: role
      })

    %{user: user, password: password}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  # Zeroes the handle_event revalidation throttle for tests that simulate a
  # revocation without the PubSub notice (e.g. a write on another node).
  defp zero_revalidate_window do
    Application.put_env(:tokengate, :session_guard_revalidate_ms, 0)
    on_exit(fn -> Application.delete_env(:tokengate, :session_guard_revalidate_ms) end)
  end

  describe "S5: connected LiveView revocation" do
    test "suspending an admin cuts an already-connected admin LiveView (PubSub)", %{conn: _conn} do
      %{user: a, password: a_password} = register("admin")
      %{user: b, password: b_password} = register("admin")

      conn = login(build_conn(), b, b_password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert {:ok, _} =
               Accounts.admin_update_user(b, %{"status" => "suspended"}, actor: a)

      assert_redirect(view, "/login")
      assert Accounts.get_user!(b.id).status == "suspended"
      assert Accounts.get_user!(a.id).status == "active"
      # Sanity: a_password only used to prove distinct fixtures.
      assert is_binary(a_password)
    end

    test "demoting an admin cuts the connected admin LiveView (redirect /dashboard)",
         %{conn: _conn} do
      %{user: a} = register("admin")
      %{user: b, password: b_password} = register("admin")

      conn = login(build_conn(), b, b_password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert {:ok, updated} =
               Accounts.admin_update_user(b, %{"global_role" => "user"}, actor: a)

      assert updated.global_role == "user"
      assert_redirect(view, "/dashboard")
    end

    test "an admin write event after suspension is blocked by the handle_event guard",
         %{conn: _conn} do
      zero_revalidate_window()

      %{user: _a} = register("admin")
      %{user: b, password: b_password} = register("admin")
      %{user: target} = register("user")

      conn = login(build_conn(), b, b_password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # Raw DB suspension (no broadcast) to exercise the throttled handle_event
      # revalidation path.
      Repo.update_all(
        from(u in User, where: u.id == ^b.id),
        set: [status: "suspended", session_version: (b.session_version || 0) + 1]
      )

      try do
        view |> element("#status-#{target.id}") |> render_click()
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end

      assert_redirect(view, "/login")
      assert Accounts.get_user!(target.id).status == "active"
    end

    test "an admin write event after demotion is blocked and redirects to /dashboard",
         %{conn: _conn} do
      zero_revalidate_window()

      %{user: a} = register("admin")
      %{user: b, password: b_password} = register("admin")
      %{user: target} = register("user")

      conn = login(build_conn(), b, b_password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      Repo.update_all(
        from(u in User, where: u.id == ^b.id),
        set: [global_role: "user"]
      )

      try do
        view |> element("#status-#{target.id}") |> render_click()
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end

      assert_redirect(view, "/dashboard")
      assert Accounts.get_user!(target.id).status == "active"
      assert Accounts.get_user!(a.id).global_role == "admin"
    end

    test "a password reset on another user cuts their connected dashboard socket",
         %{conn: _conn} do
      %{user: target, password: target_password} = register("user")

      conn = login(build_conn(), target, target_password)
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert {:ok, _user} =
               Accounts.reset_user_password(target, %{"password" => "new-password-123"})

      assert_redirect(view, "/login")
    end

    test "an active admin keeps using the screen normally (negative case)",
         %{conn: _conn} do
      zero_revalidate_window()

      %{user: admin, password: password} = register("admin")
      %{user: other} = register("user")
      _backup = register("admin")

      conn = login(build_conn(), admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # An unrelated user's session notice must not interfere with this socket.
      Phoenix.PubSub.broadcast(
        Tokengate.PubSub,
        Accounts.user_session_topic(other.id),
        {:user_session_changed, other.id}
      )

      _ = :sys.get_state(view.pid)

      html = view |> element("#search-form") |> render_change(%{"q" => ""})
      assert html =~ "access/users" or has_element?(view, "#user-#{admin.id}")
      assert has_element?(view, "#user-#{admin.id}")

      # A few more events still work after the database revalidation.
      view |> element("#filter-user-admin") |> render_click()
      assert has_element?(view, "#user-#{admin.id}")
    end
  end

  describe "S6: impersonator session validation" do
    test "HTTP impersonation works while the impersonator is valid and stop cleans claims",
         %{conn: _conn} do
      %{user: admin, password: admin_password} = register("admin")
      _backup = register("admin")
      %{user: target} = register("user")

      conn = login(build_conn(), admin, admin_password)
      conn = conn |> recycle() |> post(~p"/impersonate/#{target.id}")

      assert redirected_to(conn) == "/dashboard"
      assert get_session(conn, :user_id) == target.id
      assert get_session(conn, :impersonator_id) == admin.id
      assert get_session(conn, :impersonator_session_version) == admin.session_version || 0
      assert is_integer(get_session(conn, :impersonator_session_started_at))

      bounced = get(conn, ~p"/dashboard")
      assert bounced.status == 200

      stopped = conn |> recycle() |> delete(~p"/impersonate")
      assert redirected_to(stopped) == "/dashboard"
      assert get_session(stopped, :user_id) == admin.id
      assert get_session(stopped, :impersonator_id) == nil
      assert get_session(stopped, :impersonator_session_version) == nil
      assert get_session(stopped, :impersonator_session_started_at) == nil
    end

    test "suspending the impersonator invalidates the impersonation (HTTP + LiveView)",
         %{conn: _conn} do
      %{user: admin, password: admin_password} = register("admin")
      %{user: backup} = register("admin")
      %{user: target} = register("user")

      conn = login(build_conn(), admin, admin_password)
      conn = conn |> recycle() |> post(~p"/impersonate/#{target.id}")

      assert redirected_to(conn) == "/dashboard"
      assert get(conn, ~p"/dashboard").status == 200

      # The impersonated session has a socket open on the dashboard.
      {:ok, view, _html} = live(conn, ~p"/dashboard")

      assert {:ok, _} =
               Accounts.admin_update_user(admin, %{"status" => "suspended"}, actor: backup)

      assert_redirect(view, "/login")

      bounced = get(conn, ~p"/dashboard")
      assert redirected_to(bounced) == "/login"
      refute get_session(bounced, :user_id)

      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/dashboard")
    end

    test "changing the impersonator's session_version cuts the impersonation", %{conn: _conn} do
      %{user: admin, password: admin_password} = register("admin")
      %{user: target} = register("user")

      conn = login(build_conn(), admin, admin_password)
      conn = conn |> recycle() |> post(~p"/impersonate/#{target.id}")
      assert get(conn, ~p"/dashboard").status == 200

      assert {:ok, _} = Accounts.reset_user_password(admin, %{"password" => "new-password-123"})

      bounced = get(conn, ~p"/dashboard")
      assert redirected_to(bounced) == "/login"
      refute get_session(bounced, :user_id)
    end

    test "legacy impersonation cookies without impersonator_session_version are invalid",
         %{conn: _conn} do
      %{user: admin} = register("admin")
      %{user: target} = register("user")

      conn =
        build_conn()
        |> init_test_session(%{})
        |> put_session(:user_id, target.id)
        |> put_session(:session_version, target.session_version || 0)
        |> put_session(:session_started_at, System.system_time(:second))
        |> put_session(:impersonator_id, admin.id)

      bounced = get(conn, ~p"/dashboard")
      assert redirected_to(bounced) == "/login"
      assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/dashboard")
    end
  end

  describe "S8: UsersLive guards" do
    test "admin cannot suspend itself with a forged toggle_status event", %{conn: _conn} do
      %{user: admin, password: password} = register("admin")
      _backup = register("admin")

      conn = login(build_conn(), admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      html = render_click(view, "toggle_status", %{"id" => admin.id})

      assert html =~ "You cannot suspend or activate your own account."
      assert Accounts.get_user!(admin.id).status == "active"
      # Socket stays alive.
      assert has_element?(view, "#user-#{admin.id}")
    end

    test "admin cannot demote itself from the edit modal", %{conn: _conn} do
      %{user: admin, password: password} = register("admin")
      _backup = register("admin")

      conn = login(build_conn(), admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#edit-#{admin.id}") |> render_click()

      html =
        view
        |> form("#user-edit-form", %{
          user: %{name: admin.name, global_role: "user", status: "active"}
        })
        |> render_submit()

      assert html =~ "You cannot remove your own administrator role."
      assert Accounts.get_user!(admin.id).global_role == "admin"
      assert has_element?(view, "#user-#{admin.id}")
    end

    test "root admin cannot be suspended or have its email changed from the edit modal",
         %{conn: _conn} do
      root_email = System.get_env("TOKENGATE_ADMIN_EMAIL") || "admin@tokengate.local"
      %{user: root} = register("admin", root_email)
      %{user: admin, password: password} = register("admin")

      conn = login(build_conn(), admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#edit-#{root.id}") |> render_click()

      html =
        render_submit(view, "save_user", %{
          "user" => %{
            "name" => root.name,
            "global_role" => "admin",
            "status" => "suspended",
            "email" => "hacked-#{System.unique_integer([:positive])}@example.com"
          }
        })

      # The changeset errors render on the form; the user is untouched.
      assert html =~ "root administrator"
      reloaded = Accounts.get_user!(root.id)
      assert reloaded.status == "active"
      assert reloaded.email == String.downcase(root_email)
      assert reloaded.global_role == "admin"
      assert has_element?(view, "#user-edit-form")
    end
  end
end
