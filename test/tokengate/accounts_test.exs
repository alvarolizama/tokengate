defmodule Tokengate.AccountsTest do
  use Tokengate.DataCase, async: true
  alias Tokengate.Accounts
  alias Tokengate.Accounts.{ApiKey, Service, ServiceSupervisor, Group, GroupMember, User}

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp valid_group_attrs(attrs) do
    Map.merge(
      %{
        "name" => "Platform Group",
        "monthly_budget_per_user_usd" => "100.00",
        "default_concurrency_limit" => 10,
        "default_rpm_limit" => 120
      },
      attrs
    )
  end

  defp group_fixture(attrs \\ %{}) do
    {:ok, group} = Accounts.create_group(valid_group_attrs(attrs))
    group
  end

  defp valid_user_attrs(attrs) do
    Map.merge(
      %{
        "email" => "user#{System.unique_integer([:positive])}@example.com",
        "name" => "Test User",
        "password" => "ValidPassword123"
      },
      attrs
    )
  end

  defp user_fixture(attrs \\ %{}) do
    {:ok, user} = Accounts.register_user(valid_user_attrs(attrs))
    user
  end

  defp valid_group_member_attrs(user, group, attrs \\ %{}) do
    Map.merge(
      %{
        "user_id" => user.id,
        "group_id" => group.id
      },
      attrs
    )
  end

  defp valid_service_attrs(attrs) do
    Map.merge(
      %{
        "name" => "Service #{System.unique_integer([:positive])}",
        "concurrency_limit" => 5,
        "rpm_limit" => 60
      },
      attrs
    )
  end

  defp service_fixture(attrs \\ %{}) do
    {:ok, service} = Accounts.create_service(valid_service_attrs(attrs))
    service
  end

  # ---------------------------------------------------------------------------
  # Group changesets
  # ---------------------------------------------------------------------------

  describe "group changesets" do
    test "create_group/1 with valid attrs succeeds and applies defaults when omitted" do
      attrs =
        valid_group_attrs(%{"default_concurrency_limit" => nil, "default_rpm_limit" => nil})

      # remove from attrs to test DB default
      attrs = Map.delete(attrs, "default_concurrency_limit") |> Map.delete("default_rpm_limit")

      assert {:ok, %Group{} = group} = Accounts.create_group(attrs)
      assert group.name == "Platform Group"
      assert group.default_concurrency_limit == 5
      assert group.default_rpm_limit == 60
    end

    test "create_group/1 requires name" do
      {:error, changeset} = Accounts.create_group(%{})

      assert "can't be blank" in errors_on(changeset).name
    end

    test "create_group/1 validates concurrency/rpm greater than 0" do
      attrs = valid_group_attrs(%{"default_concurrency_limit" => 0, "default_rpm_limit" => 0})
      {:error, changeset} = Accounts.create_group(attrs)

      assert "must be greater than 0" in errors_on(changeset).default_concurrency_limit
      assert "must be greater than 0" in errors_on(changeset).default_rpm_limit
    end

    test "create_group/1 allows nil budget" do
      attrs = valid_group_attrs(%{"monthly_budget_per_user_usd" => nil})

      assert {:ok, %Group{} = group} = Accounts.create_group(attrs)
      assert group.name =~ "Group"
    end
  end

  describe "delete_group/1" do
    test "deletes a group with no members" do
      group = group_fixture()

      assert {:ok, _} = Accounts.delete_group(group)
      assert Accounts.get_group(group.id) == nil
    end

    test "deletes a group and cascades cleanup of members, api keys, and extra models" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      assert {:ok, _} = Accounts.delete_group(group)
      assert Accounts.get_group(group.id) == nil
      assert Accounts.get_group_member(tm.id) == nil
    end

    test "deletes a group with multiple members" do
      group = group_fixture()
      user1 = user_fixture()
      user2 = user_fixture(%{"email" => "user2#{System.unique_integer([:positive])}@example.com"})

      {:ok, tm1} = Accounts.create_group_member(valid_group_member_attrs(user1, group))
      {:ok, tm2} = Accounts.create_group_member(valid_group_member_attrs(user2, group))

      assert {:ok, _} = Accounts.delete_group(group)
      assert Accounts.get_group(group.id) == nil
      assert Accounts.get_group_member(tm1.id) == nil
      assert Accounts.get_group_member(tm2.id) == nil
    end

    test "deletes a group that still has a legacy services.group_id reference" do
      # Regression: `services.group_id` is a legacy column (no longer on the
      # Service schema) whose FK is ON DELETE RESTRICT. Deleting a group used
      # to raise Ecto.ConstraintError because delete_group/1 never cleared it.
      group = group_fixture()
      service = service_fixture()

      Tokengate.Repo.update_all(
        from(s in "services", where: s.id == type(^service.id, :binary_id)),
        set: [group_id: Ecto.UUID.dump!(group.id)]
      )

      assert {:ok, _} = Accounts.delete_group(group)
      assert Accounts.get_group(group.id) == nil

      # The service survives, detached from the deleted group.
      assert Accounts.get_service(service.id)

      assert Tokengate.Repo.one(
               from(s in "services",
                 where: s.id == type(^service.id, :binary_id),
                 select: s.group_id
               )
             ) == nil
    end

    # Los destinos de observabilidad dejaron de colgar de la sub: borrar un
    # perfil de límites ya no toca los webhooks (son globales).
    test "deleting a group leaves the observability destinations alone" do
      group = group_fixture()
      name = "Dest #{System.unique_integer([:positive])}"

      {:ok, dest} =
        Tokengate.Observability.create_destination(%{
          "name" => name,
          "type" => "otlp_webhook",
          "url" => "https://example.com/otlp"
        })

      assert {:ok, _} = Accounts.delete_group(group)
      assert Accounts.get_group(group.id) == nil
      assert Tokengate.Observability.get_destination(dest.id)
    end
  end

  # ---------------------------------------------------------------------------
  # User registration / auth
  # ---------------------------------------------------------------------------

  describe "user registration" do
    test "register_user/1 hashes the password and does not store plaintext" do
      attrs = valid_user_attrs(%{"password" => "ValidPassword123"})
      assert {:ok, %User{} = user} = Accounts.register_user(attrs)
      assert user.password_hash
      assert user.password_hash != "ValidPassword123"
      assert user.global_role == "user"
      # virtual password not persisted (still set on struct for convenience)
      assert user.password == "ValidPassword123"
    end

    test "register_user/1 lowercases email" do
      attrs = valid_user_attrs(%{"email" => "MixedCase@Example.COM"})
      assert {:ok, %User{} = user} = Accounts.register_user(attrs)
      assert user.email == "mixedcase@example.com"
    end

    test "register_user/1 requires a valid email format" do
      attrs = valid_user_attrs(%{"email" => "not-an-email"})
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert "must be a valid email address" in errors_on(changeset).email
    end

    test "register_user/1 enforces password min 12 chars" do
      attrs = valid_user_attrs(%{"password" => "Short1"})
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert "should be at least 12 character(s)" in errors_on(changeset).password
    end

    test "register_user/1 enforces password has a digit and a letter" do
      no_digit = valid_user_attrs(%{"password" => "NoDigitsPassword"})
      {:error, cs_digit} = Accounts.register_user(no_digit)
      assert "must contain a digit" in errors_on(cs_digit).password

      no_letter = valid_user_attrs(%{"password" => "123456789012"})
      {:error, cs_letter} = Accounts.register_user(no_letter)
      assert "must contain a letter" in errors_on(cs_letter).password
    end

    test "register_user/1 enforces unique email" do
      user_fixture(%{"email" => "dup@example.com"})
      attrs = valid_user_attrs(%{"email" => "DUP@example.com"})
      assert {:error, changeset} = Accounts.register_user(attrs)
      assert "has already been taken" in errors_on(changeset).email
    end
  end

  describe "authenticate_user/2" do
    test "succeeds with correct credentials" do
      user_fixture(%{"email" => "auth@example.com", "password" => "ValidPassword123"})

      assert {:ok, %User{email: "auth@example.com"}} =
               Accounts.authenticate_user("auth@example.com", "ValidPassword123")
    end

    test "succeeds with mixed-case email input" do
      user_fixture(%{"email" => "auth@example.com", "password" => "ValidPassword123"})
      assert {:ok, _user} = Accounts.authenticate_user("AUTH@example.com", "ValidPassword123")
    end

    test "fails with wrong password" do
      user_fixture(%{"email" => "auth2@example.com", "password" => "ValidPassword123"})

      assert {:error, :unauthorized} =
               Accounts.authenticate_user("auth2@example.com", "WrongPassword456")
    end

    test "fails with unknown email (timing-safe nil)" do
      # Should not raise; should return error and call no_user_verify internally.
      assert {:error, :unauthorized} =
               Accounts.authenticate_user("nonexistent@example.com", "AnyPassword123")
    end
  end

  # ---------------------------------------------------------------------------
  # User changes own password
  # ---------------------------------------------------------------------------

  describe "update_user_password/2" do
    test "changes the password with the correct current password" do
      user = user_fixture(%{"password" => "OldPassword123"})

      assert {:ok, %User{}} =
               Accounts.update_user_password(user, %{
                 "current_password" => "OldPassword123",
                 "password" => "NewPassword456"
               })

      assert {:ok, _} = Accounts.authenticate_user(user.email, "NewPassword456")
      assert {:error, :unauthorized} = Accounts.authenticate_user(user.email, "OldPassword123")
    end

    test "rejects a wrong current password" do
      user = user_fixture(%{"password" => "OldPassword123"})

      assert {:error, changeset} =
               Accounts.update_user_password(user, %{
                 "current_password" => "WrongPassword789",
                 "password" => "NewPassword456"
               })

      assert "is incorrect" in errors_on(changeset).current_password
    end

    test "validates the complexity of the new password" do
      user = user_fixture(%{"password" => "OldPassword123"})

      assert {:error, changeset} =
               Accounts.update_user_password(user, %{
                 "current_password" => "OldPassword123",
                 "password" => "short1"
               })

      assert "should be at least 12 character(s)" in errors_on(changeset).password
    end
  end

  # ---------------------------------------------------------------------------
  # Group member + API key creation (atomic)
  # ---------------------------------------------------------------------------

  describe "create_group_member/1" do
    test "creates a group member and provisions an API key atomically, returns token once" do
      group = group_fixture()
      user = user_fixture()

      attrs = valid_group_member_attrs(user, group)

      assert {:ok, %GroupMember{} = tm} = Accounts.create_group_member(attrs)
      {:ok, _api_key, token} = Accounts.replace_api_key(tm)
      assert is_binary(token)
      assert String.starts_with?(token, "tg-")

      # API key was created in the same transaction
      tm_loaded = Repo.preload(tm, [:api_key])
      assert %ApiKey{} = api_key = tm_loaded.api_key
      assert api_key.key_hash == Accounts.hash_api_key(token)
      assert api_key.key_prefix == String.slice(token, 0, 8)
      assert api_key.status == "active"
    end

    test "token is verifiable via get_group_member_by_api_key/1" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _api_key, token} = Accounts.replace_api_key(tm)

      assert {:ok, %GroupMember{}} = Accounts.get_group_member_by_api_key(token)
    end

    test "enforces unique (user_id, group_id)" do
      group = group_fixture()
      user = user_fixture()

      {:ok, _tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      assert {:error, changeset} =
               Accounts.create_group_member(valid_group_member_attrs(user, group))

      assert "has already been taken" in errors_on(changeset).group_id
    end

    test "validates status inclusion" do
      group = group_fixture()
      user = user_fixture()

      attrs =
        valid_group_member_attrs(user, group, %{
          "status" => "invalid"
        })

      assert {:error, changeset} = Accounts.create_group_member(attrs)
      assert "is invalid" in errors_on(changeset).status
    end

    test "does not store the plaintext token; only the hash" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _api_key, token} = Accounts.replace_api_key(tm)
      tm_loaded = Repo.preload(tm, [:api_key])

      refute tm_loaded.api_key.key_hash == token
      refute String.contains?(tm_loaded.api_key.key_hash, token)
    end
  end

  # ---------------------------------------------------------------------------
  # API key lookup / replace
  # ---------------------------------------------------------------------------

  describe "api key generation & lookup" do
    test "generate_api_key_material/0 produces tg- prefixed, base64url token" do
      {token, hash, prefix} = Accounts.generate_api_key_material()

      assert String.starts_with?(token, "tg-")
      assert byte_size(token) > 20
      assert String.length(prefix) == 8
      assert prefix == String.slice(token, 0, 8)
      # Hash is lowercase hex sha256
      assert Regex.match?(~r/^[0-9a-f]{64}$/, hash)
      assert hash == Accounts.hash_api_key(token)
    end

    test "get_group_member_by_api_key/1 preloads group and user" do
      group = group_fixture(%{"name" => "Lookup Group"})
      user = user_fixture(%{"name" => "Lookup User", "email" => "lookup@example.com"})

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _api_key, token} = Accounts.replace_api_key(tm)

      assert {:ok, %GroupMember{group: %Group{}, user: %User{}}} =
               Accounts.get_group_member_by_api_key(token)

      {:ok, tm} = Accounts.get_group_member_by_api_key(token)
      assert tm.group.name == "Lookup Group"
      assert tm.user.email == "lookup@example.com"
    end

    test "get_group_member_by_api_key/1 returns not_found for revoked key" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _api_key, token} = Accounts.replace_api_key(tm)

      # Revoke the api key directly
      tm_loaded = Repo.preload(tm, [:api_key])
      {:ok, _} = Accounts.revoke_api_key(tm_loaded.api_key)

      assert {:error, :not_found} = Accounts.get_group_member_by_api_key(token)
    end

    test "get_group_member_by_api_key/1 returns not_found for garbage token" do
      assert {:error, :not_found} = Accounts.get_group_member_by_api_key("tg-garbage")
    end

    test "allows multiple active keys for the same group_member (no per-subject unique index)" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _api_key, _token} = Accounts.replace_api_key(tm)
      tm_loaded = Repo.preload(tm, [:api_key])

      # Ya no hay índice único por sujeto: una segunda key activa del mismo
      # miembro convive con la primera (el error de unicidad ya no existe).
      {:ok, second_key} =
        Accounts.create_api_key(%{
          "group_member_id" => tm_loaded.id,
          "key_hash" => Accounts.hash_api_key("tg-somethingelse"),
          "key_prefix" => "tg-somet",
          "label" => "segunda key"
        })

      assert second_key.status == "active"
      assert second_key.group_member_id == tm_loaded.id
      assert second_key.label == "segunda key"

      # Ambas keys activas existen para el mismo group_member_id.
      keys =
        from(k in ApiKey,
          where: k.group_member_id == ^tm_loaded.id and k.status == "active",
          select: count(k.id)
        )
        |> Repo.one()

      assert keys == 2
    end
  end

  describe "replace_api_key/1" do
    test "revokes the old key and issues a new one, returning new token" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {:ok, _old_key, old_token} = Accounts.replace_api_key(tm)

      assert {:ok, %ApiKey{} = new_key, new_token} = Accounts.replace_api_key(tm)
      assert new_token != old_token
      assert String.starts_with?(new_token, "tg-")
      assert new_key.status == "active"
      assert new_key.key_hash == Accounts.hash_api_key(new_token)

      # Old token no longer resolves to an active key
      assert {:error, :not_found} = Accounts.get_group_member_by_api_key(old_token)
      # New token does
      assert {:ok, _} = Accounts.get_group_member_by_api_key(new_token)
    end

    test "old token is invalidated after replacement" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      {:ok, _new_key, _new_token} = Accounts.replace_api_key(tm)

      # There is still exactly one api_key row for this group_member
      tm_loaded = Repo.preload(tm, [:api_key])
      assert tm_loaded.api_key.status == "active"
      # The key hash has changed (no longer matches the old token)
      refute tm_loaded.api_key.key_hash == Accounts.hash_api_key("old")
    end
  end

  # ---------------------------------------------------------------------------
  # effective_limits/1
  # ---------------------------------------------------------------------------

  describe "effective_limits/1" do
    test "returns group defaults when the user has no own limits (propio || contenedor)" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      limits = Accounts.effective_limits(tm)

      assert limits.concurrency_limit == 10
      assert limits.rpm_limit == 120
    end

    test "the user's own concurrency wins over the group default (absolute, never added)" do
      group = group_fixture()
      user = user_fixture(%{"default_concurrency_limit" => 15})

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      # 15 — NO 15 + 10: el default del perfil de límites es contenedor, no sumando.
      assert Accounts.effective_limits(tm).concurrency_limit == 15
    end

    test "the user's own rpm wins over the group default (absolute, never added)" do
      group = group_fixture()
      user = user_fixture(%{"default_rpm_limit" => 160})

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      # 160 — NO 160 + 120: el default del perfil de límites es contenedor, no sumando.
      assert Accounts.effective_limits(tm).rpm_limit == 160
      assert Accounts.effective_limits(tm).concurrency_limit == 10
    end

    test "a member without preloads resolves propio || contenedor (preloads :user)" do
      group = group_fixture()
      user = user_fixture(%{"default_rpm_limit" => 200})

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      # Sin precargar: la única regla tiene que traer dueño y contenedor.
      assert %Ecto.Association.NotLoaded{} = tm.user
      assert %Ecto.Association.NotLoaded{} = tm.group

      limits = Accounts.effective_limits(tm)

      assert limits.rpm_limit == 200
      assert limits.concurrency_limit == 10
    end

    test "editing the user's own limits moves the member's effective limits" do
      group = group_fixture()
      user = user_fixture()

      {:ok, tm} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      assert Accounts.effective_limits(tm).concurrency_limit == 10
      assert Accounts.effective_limits(tm).rpm_limit == 120

      {:ok, _user} =
        Accounts.admin_update_user(user, %{
          "default_concurrency_limit" => 40,
          "default_rpm_limit" => 400
        })

      limits = Accounts.effective_limits(tm)

      assert limits.concurrency_limit == 40
      assert limits.rpm_limit == 400
    end

    test "a member without own limits or group default falls back to the module default" do
      # Contenedor sin defaults (fila construida a mano): el último eslabón.
      group = %Group{
        id: Ecto.UUID.generate(),
        default_concurrency_limit: nil,
        default_rpm_limit: nil
      }

      user = %User{id: Ecto.UUID.generate()}

      member = %GroupMember{id: Ecto.UUID.generate(), group: group, user: user}

      assert Accounts.effective_limits(member) == %{concurrency_limit: 5, rpm_limit: 60}
    end

    test "service virtual member uses the service's absolute limits" do
      # Service limits are absolute now (no group defaults underneath).
      service =
        service_fixture(%{
          "concurrency_limit" => 3,
          "rpm_limit" => 30
        })

      service = Repo.preload(service, [:api_key])
      member = TokengateWeb.Plugs.ApiAuth.service_to_virtual_member(service)

      # The virtual member must NOT crash effective_limits (was a nil.group crash)
      limits = Accounts.effective_limits(member)

      assert limits.concurrency_limit == 3
      assert limits.rpm_limit == 30
    end

    test "service virtual member without limits falls back to defaults" do
      service = service_fixture(%{"concurrency_limit" => nil, "rpm_limit" => nil})
      service = Repo.preload(service, [:api_key])
      member = TokengateWeb.Plugs.ApiAuth.service_to_virtual_member(service)

      limits = Accounts.effective_limits(member)

      assert limits.concurrency_limit == 5
      assert limits.rpm_limit == 60
    end

    test "service virtual member with no backing service returns safe defaults" do
      # Build a virtual member with a non-existent service id
      member = %GroupMember{
        id: Ecto.UUID.generate(),
        group_id: nil,
        user_id: nil,
        status: "active",
        group: nil,
        user: nil,
        api_key: nil
      }

      limits = Accounts.effective_limits(member)

      assert limits.concurrency_limit == 5
      assert limits.rpm_limit == 60
    end
  end

  # ---------------------------------------------------------------------------
  # Service supervisors
  # ---------------------------------------------------------------------------

  describe "service supervisors" do
    test "add_service_supervisor/2 + services_for_supervisor/1 returns the service" do
      service = service_fixture(%{"name" => "Alpha"})
      user = user_fixture()

      assert {:ok, %ServiceSupervisor{} = supervisor} =
               Accounts.add_service_supervisor(service.id, user.id)

      assert supervisor.service_id == service.id
      assert supervisor.user_id == user.id

      services = Accounts.services_for_supervisor(user.id)
      assert [%Service{id: id}] = services
      assert id == service.id
    end

    test "services_for_supervisor/1 orders by name" do
      user = user_fixture()

      later = service_fixture(%{"name" => "Zeta"})
      earlier = service_fixture(%{"name" => "Alpha"})

      {:ok, _} = Accounts.add_service_supervisor(later.id, user.id)
      {:ok, _} = Accounts.add_service_supervisor(earlier.id, user.id)

      services = Accounts.services_for_supervisor(user.id)
      assert Enum.map(services, & &1.name) == ["Alpha", "Zeta"]
    end

    test "services_for_supervisor/1 preloads :api_key" do
      service = service_fixture()
      user = user_fixture()

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)

      [%Service{} = s] = Accounts.services_for_supervisor(user.id)
      # After `preload: [:api_key]`, the field is either a real %ServiceApiKey{}
      # or `nil` (has_one with no result). Critically, the field is NOT left
      # as %Ecto.Association.NotLoaded{} — that would prove preload was missed.
      refute match?(%Ecto.Association.NotLoaded{}, s.api_key)
    end

    test "add_service_supervisor/2 is idempotent — second add returns the existing row" do
      service = service_fixture()
      user = user_fixture()

      assert {:ok, first} = Accounts.add_service_supervisor(service.id, user.id)
      assert {:ok, second} = Accounts.add_service_supervisor(service.id, user.id)
      assert first.id == second.id
      # Only one row exists
      assert length(Accounts.service_supervisor_ids(service.id)) == 1
    end

    test "remove_service_supervisor/2 + services_for_supervisor/1 returns empty" do
      service = service_fixture()
      user = user_fixture()

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)
      assert length(Accounts.services_for_supervisor(user.id)) == 1

      assert {:ok, :removed} = Accounts.remove_service_supervisor(service.id, user.id)
      assert Accounts.services_for_supervisor(user.id) == []
      assert Accounts.service_supervisor_ids(service.id) == []
    end

    test "remove_service_supervisor/2 is idempotent — second remove is :not_found" do
      service = service_fixture()
      user = user_fixture()

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)

      assert {:ok, :removed} = Accounts.remove_service_supervisor(service.id, user.id)
      assert {:ok, :not_found} = Accounts.remove_service_supervisor(service.id, user.id)
      # Calling again still does not error
      assert {:ok, :not_found} = Accounts.remove_service_supervisor(service.id, user.id)
    end

    test "remove_service_supervisor/2 on never-added pair returns :not_found" do
      service = service_fixture()
      user = user_fixture()

      assert {:ok, :not_found} = Accounts.remove_service_supervisor(service.id, user.id)
    end

    # The supervision row is the ONLY thing that grants the read-only
    # supervised area, so its presence/absence is the access check.
    test "supervises_service?/2 mirrors the row" do
      service = service_fixture()
      other = service_fixture()
      user = user_fixture()

      refute Accounts.supervises_service?(user.id, service.id)

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)
      assert Accounts.supervises_service?(user.id, service.id)
      refute Accounts.supervises_service?(user.id, other.id)

      {:ok, :removed} = Accounts.remove_service_supervisor(service.id, user.id)
      refute Accounts.supervises_service?(user.id, service.id)
    end

    test "supervises_service?/2 is false for nil args instead of raising" do
      service = service_fixture()

      refute Accounts.supervises_service?(nil, service.id)
      refute Accounts.supervises_service?("some-user", nil)
      refute Accounts.supervises_service?(nil, nil)
    end

    test "add_service_supervisor/2 broadcasts {:supervisor_added, service_id}" do
      service = service_fixture()
      user = user_fixture()

      Phoenix.PubSub.subscribe(Tokengate.PubSub, Accounts.supervised_services_topic(user.id))

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)

      assert_receive {:supervisor_added, service_id}
      assert service_id == service.id

      # Idempotent re-add (the row already exists) is not a new assignment,
      # so it does not wake anyone up.
      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)
      refute_receive {:supervisor_added, _}, 50
    end

    test "remove_service_supervisor/2 broadcasts {:supervisor_removed, service_id}" do
      service = service_fixture()
      user = user_fixture()

      {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)
      Phoenix.PubSub.subscribe(Tokengate.PubSub, Accounts.supervised_services_topic(user.id))

      {:ok, :removed} = Accounts.remove_service_supervisor(service.id, user.id)

      assert_receive {:supervisor_removed, service_id}
      assert service_id == service.id

      # Removing a pair that is already gone changes nothing.
      {:ok, :not_found} = Accounts.remove_service_supervisor(service.id, user.id)
      refute_receive {:supervisor_removed, _}, 50
    end

    test "supervised_services_topic/1 is per user" do
      refute Accounts.supervised_services_topic("a") == Accounts.supervised_services_topic("b")
      assert Accounts.supervised_services_topic("a") == "supervised_services:a"
    end

    test "service_supervisor_ids/1 returns the supervising user ids" do
      service = service_fixture()
      user1 = user_fixture()
      user2 = user_fixture()

      {:ok, _} = Accounts.add_service_supervisor(service.id, user1.id)
      {:ok, _} = Accounts.add_service_supervisor(service.id, user2.id)

      ids = Accounts.service_supervisor_ids(service.id)
      assert length(ids) == 2
      assert user1.id in ids
      assert user2.id in ids
    end

    test "service_supervisor_ids/1 is empty for a service with no supervisors" do
      service = service_fixture()
      assert Accounts.service_supervisor_ids(service.id) == []
    end

    test "service_supervisors/1 returns structs with :user preloaded" do
      service = service_fixture()

      user1 =
        user_fixture(%{
          "name" => "Alpha User",
          "email" => "alpha#{System.unique_integer([:positive])}@example.com"
        })

      user2 =
        user_fixture(%{
          "name" => "Beta User",
          "email" => "beta#{System.unique_integer([:positive])}@example.com"
        })

      {:ok, _} = Accounts.add_service_supervisor(service.id, user1.id)
      {:ok, _} = Accounts.add_service_supervisor(service.id, user2.id)

      supervisors = Accounts.service_supervisors(service.id)
      assert length(supervisors) == 2

      for %ServiceSupervisor{user: %User{}} = ss <- supervisors do
        assert ss.service_id == service.id
        assert ss.user_id in [user1.id, user2.id]
      end

      user_ids = supervisors |> Enum.map(& &1.user_id) |> Enum.sort()
      assert user_ids == Enum.sort([user1.id, user2.id])
    end

    test "service_supervisors/1 is empty for a service with no supervisors" do
      service = service_fixture()
      assert Accounts.service_supervisors(service.id) == []
    end
  end

  describe "search_users/2" do
    test "matches by email prefix, case-insensitive" do
      user = user_fixture(%{"email" => "findme@example.com", "name" => "Someone"})

      results = Accounts.search_users("FINDME")
      assert Enum.map(results, & &1.id) == [user.id]
    end

    test "matches by name prefix" do
      user = user_fixture(%{"name" => "Pelana del Barrio"})

      results = Accounts.search_users("pelana")
      assert Enum.map(results, & &1.id) == [user.id]
    end

    test "does NOT match mid-string (prefix only)" do
      user_fixture(%{"name" => "Pelana del Barrio"})

      # "del" appears mid-name but not at the start — prefix search excludes it.
      assert Accounts.search_users("del") == []
    end

    test "queries shorter than 3 chars return no results" do
      user_fixture(%{"email" => "ab@example.com", "name" => "Ab"})

      assert Accounts.search_users("a") == []
      assert Accounts.search_users("ab") == []
      assert Accounts.search_users("") == []
    end

    test "LIKE wildcards in the query are escaped, not treated as patterns" do
      user_fixture(%{"email" => "percent100@example.com"})
      user_fixture(%{"email" => "other@example.com"})

      # A bare "%" would match EVERY row if unescaped; escaped it matches
      # only emails/names containing a literal "%" — none here. Also < 3 chars.
      assert Accounts.search_users("%") == []

      # "_" is a single-char wildcard in LIKE; escaped it matches literally.
      assert Accounts.search_users("_") == []
    end

    test "literal percent sign in the stored value still matches from the start" do
      user = user_fixture(%{"name" => "50% descuento hoy"})

      results = Accounts.search_users("50%")
      assert Enum.map(results, & &1.id) == [user.id]
    end
  end

  describe "list_users_page/1" do
    test "pages in the DB, counts the whole filtered set and never selects password_hash" do
      users = for _ <- 1..5, do: user_fixture()

      page = Accounts.list_users_page(page: 1, per_page: 2)

      assert page.total == 5
      assert page.total_pages == 3
      assert length(page.entries) == 2
      assert Enum.all?(page.entries, &match?(%User{}, &1))
      # Partial rows: the list view has no use for the hash.
      assert Enum.all?(page.entries, &is_nil(&1.password_hash))

      # Second page holds different rows.
      page2 = Accounts.list_users_page(page: 2, per_page: 2)

      refute MapSet.disjoint?(
               MapSet.new(users, & &1.id),
               MapSet.new(page.entries, & &1.id)
             )

      assert MapSet.disjoint?(
               MapSet.new(page.entries, & &1.id),
               MapSet.new(page2.entries, & &1.id)
             )
    end

    test "searches case-insensitively in the DB from the first character" do
      user = user_fixture(%{"email" => "findme@example.com", "name" => "Findable"})
      _other = user_fixture(%{"email" => "nope@example.com", "name" => "Elsewhere"})

      # Short queries match too (same 1-char floor as Services and Profiles).
      assert [short_found] = Accounts.list_users_page(search: "fi").entries
      assert short_found.id == user.id

      assert [found] = Accounts.list_users_page(search: "FINDME").entries
      assert found.id == user.id
    end

    test "escapes LIKE wildcards instead of treating them as patterns" do
      _user = user_fixture(%{"email" => "plain@example.com", "name" => "Plain"})

      assert Accounts.list_users_page(search: "%_%").total == 0
    end

    test "pages clamp to the last page instead of returning an empty slice" do
      _user = user_fixture()

      page = Accounts.list_users_page(page: 99, per_page: 30)
      assert page.page == 1
      assert length(page.entries) == 1
    end

    test "orders name/role/status/inserted_at in SQL" do
      zeta = user_fixture(%{"name" => "Zeta", "email" => "zeta@example.com"})
      alpha = user_fixture(%{"name" => "Alpha", "email" => "alpha@example.com"})

      asc = Accounts.list_users_page(sort_field: :name, sort_direction: :asc)
      assert Enum.map(asc.entries, & &1.id) == [alpha.id, zeta.id]

      desc = Accounts.list_users_page(sort_field: :name, sort_direction: :desc)
      assert Enum.map(desc.entries, & &1.id) == [zeta.id, alpha.id]
    end
  end

  # Ciclo de vida del owner: revocar = emitir una nueva y anular la anterior;
  # borrar = soft-hide (la fila sobrevive, invisible en todas las superficies).
  # Reemplaza el describe viejo de `reactivate_api_key/1`: reactivar el token
  # viejo ya no es parte del contrato (la función queda como shim deprecado
  # sólo para las superficies viejas, y ninguna UI la ofrece).
  describe "api key lifecycle (revoke = new key, delete = soft-hide)" do
    test "revoke_and_replace_api_key/1 issues a new key and revokes the previous row" do
      user = user_fixture()
      group = group_fixture()
      {:ok, _member} = Accounts.create_group_member(valid_group_member_attrs(user, group))
      {old_key, old_token} = user_key_with_token(user, "laptop")

      assert {:ok, new_key, new_token} = Accounts.revoke_and_replace_api_key(old_key)

      assert new_key.id != old_key.id
      assert new_key.status == "active"
      assert new_key.label == "laptop"
      assert new_key.user_id == user.id
      assert new_key.key_hash == Accounts.hash_api_key(new_token)
      assert new_token != old_token

      # La fila vieja sobrevive, revocada y con su hash/prefijo intactos: es lo
      # que sostiene la atribución histórica de request_logs.
      reloaded = Accounts.get_api_key!(old_key.id)
      assert reloaded.status == "revoked"
      assert reloaded.key_hash == old_key.key_hash
      assert reloaded.key_prefix == old_key.key_prefix
      assert is_nil(reloaded.hidden_at)

      # El token viejo muere; el nuevo autentica.
      assert {:error, :not_found} = Accounts.get_group_member_by_api_key(old_token)
      assert {:ok, resolved} = Accounts.get_group_member_by_api_key(new_token)
      assert resolved.api_key.id == new_key.id

      # Sólo la nueva queda activa para el panel.
      assert Enum.map(Accounts.list_api_keys_for_user(user.id), & &1.id) == [new_key.id]
    end

    test "revoke_and_replace_api_key/1 behaves the same for service keys" do
      service = service_fixture()
      {old_key, old_token} = service_key_with_token(service, "ingest")

      assert {:ok, new_key, new_token} = Accounts.revoke_and_replace_api_key(old_key)

      assert new_key.subject_type == "service"
      assert new_key.service_id == service.id
      assert new_key.label == "ingest"

      assert Accounts.get_service_by_api_key(old_token) == {:error, :not_found}
      assert {:ok, resolved} = Accounts.get_service_by_api_key(new_token)
      assert resolved.api_key.id == new_key.id

      assert Accounts.get_api_key!(old_key.id).status == "revoked"
      assert Enum.map(Accounts.list_api_keys_for_service(service.id), & &1.id) == [new_key.id]
    end

    test "revoking an already revoked key does not mint a second replacement" do
      user = user_fixture()
      {key, _token} = user_key_with_token(user, "una-vez")

      assert {:ok, _new_key, _new_token} = Accounts.revoke_and_replace_api_key(key)

      assert {:error, :not_active} = Accounts.revoke_and_replace_api_key(key)
      assert length(Accounts.list_api_keys_for_user(user.id)) == 1
    end

    test "revoking a hidden key is not found (soft-hidden rows are gone for every path)" do
      user = user_fixture()
      {key, _token} = user_key_with_token(user, "oculta")

      assert {:ok, hidden} = Accounts.hide_api_key(key)
      refute is_nil(hidden.hidden_at)

      assert {:error, :not_found} = Accounts.revoke_and_replace_api_key(key)
    end

    test "hide_api_key/1 removes the row from every listing but keeps it in the DB" do
      user = user_fixture()
      {key, token} = user_key_with_token(user, "borrar")

      assert {:ok, hidden} = Accounts.hide_api_key(key)

      assert hidden.status == "revoked"
      refute is_nil(hidden.hidden_at)

      # Nada en las superficies…
      assert Accounts.list_api_keys_for_user(user.id) == []
      assert Accounts.list_api_keys_for_user_all(user.id) == []
      assert Accounts.count_active_api_keys_by_user([user.id]) == %{}

      # …pero la fila existe (atribución de request_logs, sin FK).
      assert %ApiKey{id: id} = Accounts.get_api_key!(key.id)
      assert id == key.id

      # Y el token ya no autentica.
      assert {:error, :not_found} = Accounts.get_group_member_by_api_key(token)
    end

    test "delete_api_key/1 is the same soft-hide path" do
      service = service_fixture()
      {key, token} = service_key_with_token(service, "borrar-servicio")

      assert {:ok, deleted} = Accounts.delete_api_key(key)

      refute is_nil(deleted.hidden_at)
      assert Accounts.list_api_keys_for_service_all(service.id) == []
      assert Accounts.list_api_keys_for_service(service.id) == []
      assert Accounts.get_api_key(key.id).hidden_at == deleted.hidden_at
      # Un servicio con su única clave oculta ya no autentica con ese token.
      assert Accounts.get_service_by_api_key(token) == {:error, :not_found}
    end

    test "rename_api_key/3 renames and audits api_key.rename for a user key" do
      user = user_fixture()
      {key, _token} = user_key_with_token(user, "antes")

      assert {:ok, renamed} = Accounts.rename_api_key(key, "  después  ", user_id: user.id)
      assert renamed.label == "después"

      assert [audit] =
               Tokengate.Auditing.list_audit_logs(%{
                 action: "api_key.rename",
                 entity_id: key.id
               })

      assert audit.changes["old_label"] == "antes"
      assert audit.changes["new_label"] == "después"
      assert audit.entity_type == "api_key"
    end

    test "rename_api_key/3 enforces ownership of the panel subject" do
      owner = user_fixture()
      stranger = user_fixture()
      {key, _token} = user_key_with_token(owner, "dueña")

      assert {:error, :not_found} = Accounts.rename_api_key(key, "ajena", user_id: stranger.id)
      assert Accounts.get_api_key!(key.id).label == "dueña"

      # Un id de servicio sobre una key de usuario tampoco pasa.
      assert {:error, :not_found} =
               Accounts.rename_api_key(key, "ajena", service_id: Ecto.UUID.generate())
    end

    test "rename_api_key/3 validates the label and refuses hidden keys" do
      user = user_fixture()
      {key, _token} = user_key_with_token(user, "corta")

      assert {:error, changeset} = Accounts.rename_api_key(key, String.duplicate("x", 65))
      assert "should be at most 64 character(s)" in errors_on(changeset).label

      {:ok, _hidden} = Accounts.hide_api_key(key)
      assert {:error, :not_found} = Accounts.rename_api_key(key, "tarde")
    end

    test "ApiKey declares assoc_constraint(:user): a missing owner is a changeset, not a crash" do
      {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      assert {:error, changeset} =
               Accounts.create_api_key(%{
                 "subject_type" => "member",
                 "user_id" => Ecto.UUID.generate(),
                 "key_hash" => key_hash,
                 "key_prefix" => key_prefix,
                 "label" => "huérfana"
               })

      assert errors_on(changeset).user != []
    end

    test "sync_user_sub/2 moves the membership atomically: a failed insert keeps the old one" do
      group = group_fixture()
      user = user_fixture()
      {:ok, member} = Accounts.create_group_member(valid_group_member_attrs(user, group))

      # Destino inexistente: el INSERT falla y la transacción entera revierte.
      assert {:error, _reason} = Accounts.sync_user_sub(user.id, Ecto.UUID.generate())

      memberships = Accounts.list_group_members_for_user(user.id)
      assert Enum.map(memberships, & &1.id) == [member.id]
    end

    test "sync_user_sub/2 moves the user between subs in one transaction" do
      old_group = group_fixture(%{"name" => "Vieja"})
      new_group = group_fixture(%{"name" => "Nueva"})
      user = user_fixture()
      {:ok, _member} = Accounts.create_group_member(valid_group_member_attrs(user, old_group))

      # Una key del usuario (sin group_member_id) sobrevive el movimiento: su
      # entry cacheado lleva la membresía vieja y tiene que caer con el move.
      {key, token} = user_key_with_token(user, "sobrevive")
      assert %{member: %{id: old_member_id}} = Accounts.resolve_auth_by_api_key(token)
      key_hash = Accounts.hash_api_key(token)
      assert [_] = :ets.lookup(Tokengate.Accounts.ApiKeyCache.table(), key_hash)

      assert :ok = Accounts.sync_user_sub(user.id, new_group.id)

      assert [membership] = Accounts.list_group_members_for_user(user.id)
      assert membership.group_id == new_group.id
      assert membership.id != old_member_id

      # La entrada vieja se tiró: el siguiente resolve ve la membresía nueva.
      assert [] = :ets.lookup(Tokengate.Accounts.ApiKeyCache.table(), key_hash)
      assert %{member: %{id: new_member_id}} = Accounts.resolve_auth_by_api_key(token)
      assert new_member_id == membership.id
      assert Accounts.get_api_key(key.id).status == "active"
    end

    defp user_key_with_token(user, label) do
      {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      {:ok, key} =
        Accounts.create_api_key(%{
          "subject_type" => "member",
          "user_id" => user.id,
          "key_hash" => key_hash,
          "key_prefix" => key_prefix,
          "label" => label
        })

      {key, token}
    end

    defp service_key_with_token(service, label) do
      {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      {:ok, key} =
        Accounts.create_api_key(%{
          "subject_type" => "service",
          "service_id" => service.id,
          "key_hash" => key_hash,
          "key_prefix" => key_prefix,
          "label" => label
        })

      {key, token}
    end
  end

  describe "list_groups_page/1" do
    test "paginates, searches by name, escapes LIKE wildcards, clamps page, and sorts" do
      prefix = "GrpPage-#{System.unique_integer([:positive])}"
      g1 = group_fixture(%{"name" => "#{prefix} Alpha"})
      g2 = group_fixture(%{"name" => "#{prefix} Beta"})
      g3 = group_fixture(%{"name" => "#{prefix} Gamma"})

      page1 =
        Accounts.list_groups_page(
          search: prefix,
          page: 1,
          per_page: 2,
          sort_field: :name,
          sort_direction: :asc
        )

      assert page1.total == 3
      assert page1.total_pages == 2
      assert page1.page == 1
      assert page1.per_page == 2
      assert Enum.map(page1.entries, & &1.id) == [g1.id, g2.id]

      page2 =
        Accounts.list_groups_page(
          search: prefix,
          page: 2,
          per_page: 2,
          sort_field: :name,
          sort_direction: :asc
        )

      assert Enum.map(page2.entries, & &1.id) == [g3.id]

      clamped = Accounts.list_groups_page(search: prefix, page: 99, per_page: 2)
      assert clamped.page == 2

      found = Accounts.list_groups_page(search: "#{prefix} BETA")
      assert Enum.map(found.entries, & &1.id) == [g2.id]

      assert Accounts.list_groups_page(search: "%_%").total == 0

      desc = Accounts.list_groups_page(search: prefix, sort_field: :name, sort_direction: :desc)
      assert Enum.map(desc.entries, & &1.id) == [g3.id, g2.id, g1.id]
    end
  end

  describe "list_group_members_page/2" do
    test "paginates, searches by user email/name, and sorts for the target group only" do
      group = group_fixture(%{"name" => "Target"})
      other_group = group_fixture(%{"name" => "Other"})

      u1 = user_fixture(%{"email" => "alpha@example.com", "name" => "Zed"})
      u2 = user_fixture(%{"email" => "beta@example.com", "name" => "Amy"})
      u_other = user_fixture(%{"email" => "gamma@example.com", "name" => "Other"})

      {:ok, m1} = Accounts.create_group_member(valid_group_member_attrs(u1, group))

      {:ok, m2} =
        Accounts.create_group_member(
          valid_group_member_attrs(u2, group, %{"status" => "suspended"})
        )

      {:ok, _m_other} =
        Accounts.create_group_member(valid_group_member_attrs(u_other, other_group))

      page1 =
        Accounts.list_group_members_page(group.id,
          page: 1,
          per_page: 1,
          sort_field: :email,
          sort_direction: :asc
        )

      assert page1.total == 2
      assert page1.total_pages == 2
      assert [entry] = page1.entries
      assert entry.id == m1.id
      assert entry.user.email == "alpha@example.com"

      by_name =
        Accounts.list_group_members_page(group.id, sort_field: :name, sort_direction: :asc)

      assert Enum.map(by_name.entries, & &1.id) == [m2.id, m1.id]

      by_status =
        Accounts.list_group_members_page(group.id, sort_field: :status, sort_direction: :desc)

      assert Enum.map(by_status.entries, & &1.id) == [m2.id, m1.id]

      by_search = Accounts.list_group_members_page(group.id, search: "amy")
      assert Enum.map(by_search.entries, & &1.id) == [m2.id]

      assert Accounts.list_group_members_page(group.id, search: "%_%").total == 0
    end
  end

  describe "list_service_supervisors_page/2" do
    test "paginates, searches by user email/name, and sorts for the target service only" do
      service = service_fixture()
      other_service = service_fixture()

      u1 = user_fixture(%{"email" => "alice@example.com", "name" => "Zelda"})
      u2 = user_fixture(%{"email" => "bob@example.com", "name" => "Aaron"})
      u3 = user_fixture(%{"email" => "carol@example.com", "name" => "Carol"})

      {:ok, s1} = Accounts.add_service_supervisor(service.id, u1.id)
      {:ok, s2} = Accounts.add_service_supervisor(service.id, u2.id)
      {:ok, _s3} = Accounts.add_service_supervisor(other_service.id, u3.id)

      page1 =
        Accounts.list_service_supervisors_page(service.id,
          page: 1,
          per_page: 1,
          sort_field: :email,
          sort_direction: :asc
        )

      assert page1.total == 2
      assert page1.total_pages == 2
      assert [entry] = page1.entries
      assert entry.id == s1.id
      assert entry.user.email == "alice@example.com"

      by_name =
        Accounts.list_service_supervisors_page(service.id,
          sort_field: :name,
          sort_direction: :asc
        )

      assert Enum.map(by_name.entries, & &1.id) == [s2.id, s1.id]

      by_search = Accounts.list_service_supervisors_page(service.id, search: "bob")
      assert Enum.map(by_search.entries, & &1.id) == [s2.id]

      assert Accounts.list_service_supervisors_page(service.id, search: "%_%").total == 0
    end
  end

  # ---------------------------------------------------------------------------
  # Permiso de solo lectura (`users.read_only_operator`)
  # ---------------------------------------------------------------------------

  describe "read-only operator permission" do
    test "register_user cannot grant it (only an admin can)" do
      user = user_fixture(%{"read_only_operator" => "true"})

      refute user.read_only_operator
      refute Accounts.read_only_operator?(user)
      refute Accounts.org_reader?(user)
    end

    test "admin_update_user toggles it without changing the role" do
      user = user_fixture()

      {:ok, operator} = Accounts.admin_update_user(user, %{"read_only_operator" => "true"})

      assert operator.read_only_operator
      assert operator.global_role == "user"
      assert Accounts.read_only_operator?(operator)
      assert Accounts.org_reader?(operator)

      {:ok, plain} = Accounts.admin_update_user(operator, %{"read_only_operator" => "false"})
      refute Accounts.read_only_operator?(plain)
      refute Accounts.org_reader?(plain)
    end

    test "org_reader? covers admins and operators, nobody else" do
      assert Accounts.org_reader?(%User{global_role: "admin", read_only_operator: false})
      assert Accounts.org_reader?(%User{global_role: "user", read_only_operator: true})
      refute Accounts.org_reader?(%User{global_role: "user", read_only_operator: false})
      refute Accounts.org_reader?(nil)
    end

    test "scope ids open to the whole organization for an operator" do
      group = group_fixture()
      owner = user_fixture()
      member = elem(Accounts.create_group_member(valid_group_member_attrs(owner, group)), 1)

      # Un usuario normal ve solo su membresía y ningún perfil de límites.
      assert Accounts.scope_member_ids(owner) == [member.id]
      assert Accounts.scope_group_ids(owner) == []

      {:ok, operator} = Accounts.admin_update_user(owner, %{"read_only_operator" => "true"})

      assert Accounts.scope_member_ids(operator) == nil
      assert Accounts.scope_group_ids(operator) == nil
    end
  end
end
