defmodule TokengateWeb.UserDeleteAuditTest do
  @moduledoc """
  S7: deleting a user who has audit rows succeeds (the FK does SET NULL on
  `audit_logs.user_id`), the rest of the append-only guarantee stays intact,
  and the delete copy in UsersLive does not promise more than happens.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Accounts.User
  alias Tokengate.Auditing
  alias Tokengate.Auditing.AuditLog
  alias Tokengate.Repo

  defp register(role \\ "user") do
    u = System.unique_integer([:positive])
    password = "delete-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        email: "delete-#{u}@example.com",
        name: "Delete #{u}",
        password: password,
        global_role: role
      })

    %{user: user, password: password}
  end

  defp login_conn(user, password) do
    build_conn()
    |> post(~p"/login", %{email: user.email, password: password})
  end

  defp login_row(user) do
    Repo.one(
      from a in AuditLog,
        where: a.user_id == ^user.id and a.action == "auth.login",
        limit: 1
    )
  end

  describe "Accounts.delete_user/1" do
    test "deletes a user with audit logs and keeps the rows with user_id nil" do
      %{user: user, password: password} = register()
      conn = login_conn(user, password)
      assert redirected_to(conn) == "/dashboard"

      audit = login_row(user)
      assert audit
      assert audit.user_id == user.id
      assert audit.actor_email == user.email

      assert {:ok, _deleted} = Accounts.delete_user(user)

      assert Repo.get(User, user.id) == nil

      kept = Repo.one(from a in AuditLog, where: a.id == ^audit.id, limit: 1)
      assert kept
      assert kept.user_id == nil
      assert kept.actor_email == user.email
      assert kept.action == "auth.login"
    end
  end

  describe "audit_logs stays append-only" do
    test "DELETE still raises audit_logs is append-only" do
      %{user: user} = register()
      {:ok, log} = Auditing.audit(user, "test.append_only", "user", user.id, %{})

      assert_raise Postgrex.Error, ~r/audit_logs is append-only \(op: DELETE\)/, fn ->
        Repo.transaction(fn ->
          Repo.query!("DELETE FROM audit_logs WHERE id = $1", [Ecto.UUID.dump!(log.id)])
        end)
      end
    end

    test "UPDATE of action/actor_email still raises audit_logs is append-only" do
      %{user: user} = register()
      {:ok, log} = Auditing.audit(user, "test.append_only_update", "user", user.id, %{})

      assert_raise Postgrex.Error, ~r/audit_logs is append-only \(op: UPDATE\)/, fn ->
        Repo.transaction(fn ->
          Repo.query!(
            "UPDATE audit_logs SET action = 'tampered' WHERE id = $1",
            [Ecto.UUID.dump!(log.id)]
          )
        end)
      end
    end
  end

  describe "UsersLive delete" do
    test "confirming delete on a user with audit logs does not crash and keeps the audit trail",
         %{conn: _conn} do
      %{user: admin, password: admin_password} = register("admin")
      %{user: target, password: target_password} = register("user")

      # Real login so an audit row with user_id exists.
      assert redirected_to(login_conn(target, target_password)) == "/dashboard"
      audit = login_row(target)
      assert audit

      conn = login_conn(admin, admin_password) |> recycle()
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#delete-#{target.id}") |> render_click()
      assert has_element?(view, "#delete-user-modal")
      modal_html = render(view)
      assert modal_html =~ "Audit log entries are kept for security with no user link"

      html = view |> element("#confirm-delete-user") |> render_click()

      assert html =~ "Audit log entries are kept without user attribution"
      assert Accounts.get_user(target.id) == nil
      # The LiveView socket is still alive.
      assert has_element?(view, "#user-#{admin.id}")

      kept = Repo.one(from a in AuditLog, where: a.id == ^audit.id, limit: 1)
      assert kept
      assert kept.user_id == nil
      assert kept.actor_email == target.email
    end
  end
end
