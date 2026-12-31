defmodule Tokengate.AccountsAdminGuardsTest do
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Accounts.User
  alias Tokengate.Repo

  defp register(role) do
    register(role, nil)
  end

  defp register(role, email) do
    u = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: email || "guard-#{u}@example.com",
        name: "Guard #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    user
  end

  # Runs `fun` on its own unboxed (autocommit/real transaction) connection, so
  # concurrent Tasks get separate Postgres transactions and the advisory lock
  # actually serializes them. Used only by the race test, which cleans its rows.
  defp run_unboxed(fun) do
    Ecto.Adapters.SQL.Sandbox.checkout(Repo, sandbox: false)

    try do
      fun.()
    after
      Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    end
  end

  # Inserts an admin row directly (no Bcrypt) for the concurrency rounds.
  defp insert_admin do
    u = System.unique_integer([:positive])

    %User{}
    |> Ecto.Changeset.change(%{
      email: "race-admin-#{u}@example.com",
      name: "Race Admin #{u}",
      global_role: "admin",
      status: "active"
    })
    |> Repo.insert!()
  end

  describe "self-protection" do
    test "an actor cannot suspend itself or drop its own admin role" do
      admin = register("admin")
      other_admin = register("admin")

      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(admin, %{"status" => "suspended"}, actor: admin)

      assert Accounts.get_user!(admin.id).status == "active"

      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(admin, %{"global_role" => "user"}, actor: admin)

      assert Accounts.get_user!(admin.id).global_role == "admin"

      # Same guard through the explicit actor_id option.
      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(admin, %{"status" => "suspended"}, actor_id: admin.id)

      # A different active admin can still suspend it.
      assert {:ok, updated} =
               Accounts.admin_update_user(admin, %{"status" => "suspended"}, actor: other_admin)

      assert updated.status == "suspended"
    end

    test "without an actor non-access fields still update" do
      # `actor` is optional: legacy callers (no actor) keep working for
      # non-access fields, and self-suspension is only blocked when the actor is
      # identified.
      admin = register("admin")
      _backup = register("admin")

      assert {:ok, updated} =
               Accounts.admin_update_user(admin, %{"name" => "Renamed"})

      assert updated.name == "Renamed"
    end
  end

  describe "last active admin" do
    test "cannot suspend or demote the only active admin" do
      admin = register("admin")
      suspended_admin = register("admin")
      _regular = register("user")

      # A second admin exists but is suspended, so it does not count.
      assert {:ok, suspended} =
               Accounts.admin_update_user(suspended_admin, %{"status" => "suspended"},
                 actor: admin
               )

      assert suspended.status == "suspended"

      assert {:error, %Ecto.Changeset{errors: errors}} =
               Accounts.admin_update_user(admin, %{"status" => "suspended"}, actor: suspended)

      assert Enum.any?(errors, fn {field, {msg, _}} ->
               field == :status and msg =~ "last active admin"
             end)

      assert Accounts.get_user!(admin.id).status == "active"

      assert {:error, %Ecto.Changeset{errors: errors}} =
               Accounts.admin_update_user(admin, %{"global_role" => "user"}, actor: suspended)

      assert Enum.any?(errors, fn {field, {msg, _}} ->
               field == :global_role and msg =~ "last active admin"
             end)

      assert Accounts.get_user!(admin.id).global_role == "admin"
    end

    test "concurrent cross-suspensions always leave at least one active admin" do
      # `start_owner!(shared: true)` shares one connection/transaction across
      # processes, where the transaction-level advisory lock is reentrant. Switch
      # to manual and give each Task its own real connection/transaction so the
      # race is exercised like production; rows are cleaned up explicitly.
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)

      Ecto.Adapters.SQL.Sandbox.unboxed_run(Repo, fn ->
        try do
          for _round <- 1..20 do
            a = insert_admin()
            b = insert_admin()

            tasks = [
              Task.async(fn ->
                run_unboxed(fn ->
                  Accounts.admin_update_user(a, %{"status" => "suspended"}, actor: b)
                end)
              end),
              Task.async(fn ->
                run_unboxed(fn ->
                  Accounts.admin_update_user(b, %{"status" => "suspended"}, actor: a)
                end)
              end)
            ]

            results = Task.await_many(tasks, 15_000)

            assert Enum.any?(results, &match?({:ok, _}, &1))
            assert Enum.any?(results, &match?({:error, %Ecto.Changeset{}}, &1))

            active =
              Repo.aggregate(
                from(u in User,
                  where:
                    u.id in ^[a.id, b.id] and u.global_role == "admin" and
                      u.status == "active"
                ),
                :count,
                :id
              )

            assert active >= 1

            # Clean the pair so the next round starts with zero active admins
            # (the guard counts the whole table; leftover rows would mask it).
            Repo.delete_all(from(u in User, where: u.id in ^[a.id, b.id]))
          end
        after
          from(u in User, where: like(u.email, "race-admin-%"))
          |> Repo.delete_all()
        end
      end)
    end
  end

  describe "root admin" do
    test "cannot be suspended, demoted, or have its email changed" do
      root_email = System.get_env("TOKENGATE_ADMIN_EMAIL") || "admin@tokengate.local"
      root = register("admin", root_email)
      other_admin = register("admin")

      assert Accounts.root_admin?(root)

      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(root, %{"status" => "suspended"}, actor: other_admin)

      assert Accounts.get_user!(root.id).status == "active"

      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(
                 root,
                 %{"email" => "someone-else-#{System.unique_integer([:positive])}@example.com"},
                 actor: other_admin
               )

      reloaded = Accounts.get_user!(root.id)
      assert reloaded.email == String.downcase(root_email)

      assert {:error, %Ecto.Changeset{}} =
               Accounts.admin_update_user(root, %{"global_role" => "user"}, actor: other_admin)

      assert Accounts.get_user!(root.id).global_role == "admin"

      # Non-protected fields still update.
      assert {:ok, renamed} =
               Accounts.admin_update_user(root, %{"name" => "Root Renamed"}, actor: other_admin)

      assert renamed.name == "Root Renamed"
      assert renamed.status == "active"
      assert renamed.global_role == "admin"
    end
  end
end
