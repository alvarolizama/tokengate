defmodule Tokengate.Providers.ProviderApiKeyTest do
  @moduledoc """
  An API key's fields split in two trust levels: `name`/`api_key_encrypted` are
  the operator-editable surface (cast from form params) while `provider_id`,
  `status` and the `error_*` bookkeeping are lifecycle state assigned
  explicitly by server code. These are changeset tests — no database.

  `provider_api_keys` replaces the retired `credentials`: same secret + status
  contract, but the key is no longer what a routing lane points at — an offer
  (`provider_models`) either inherits the provider's default key or mounts an
  ordered pool through `provider_model_api_keys`.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Providers.ProviderApiKey

  defp new_id, do: Ecto.UUID.generate()

  defp persisted(attrs \\ []) do
    struct(
      %ProviderApiKey{
        id: new_id(),
        provider_id: new_id(),
        name: "Producción",
        api_key_encrypted: "sk-test-abcd",
        status: "active"
      },
      attrs
    )
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)
  end

  describe "create_changeset/2" do
    test "casts the operator fields, takes the provider explicitly and defaults status" do
      provider_id = new_id()

      changeset =
        ProviderApiKey.create_changeset(%ProviderApiKey{}, %{
          provider_id: provider_id,
          name: "Producción",
          api_key_encrypted: "sk-test-abcd"
        })

      assert changeset.valid?
      assert changeset.changes.name == "Producción"
      assert changeset.changes.api_key_encrypted == "sk-test-abcd"

      applied = Ecto.Changeset.apply_changes(changeset)
      assert applied.provider_id == provider_id
      assert applied.status == "active"
    end

    test "requires a provider and a secret" do
      changeset = ProviderApiKey.create_changeset(%ProviderApiKey{}, %{name: "Sin secretos"})

      refute changeset.valid?

      assert %{provider_id: ["can't be blank"], api_key_encrypted: ["can't be blank"]} =
               errors_on(changeset)
    end

    test "accepts the provider in form shape (string key), always server-set" do
      provider_id = new_id()

      changeset =
        ProviderApiKey.create_changeset(%ProviderApiKey{}, %{
          "provider_id" => provider_id,
          "api_key_encrypted" => "sk-test-abcd"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :provider_id) == provider_id
    end

    test "a provider already set on the struct wins over the submitted one" do
      provider_id = new_id()

      changeset =
        ProviderApiKey.create_changeset(
          %ProviderApiKey{provider_id: provider_id},
          %{"provider_id" => new_id(), "api_key_encrypted" => "sk-test-abcd"}
        )

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :provider_id) == provider_id
    end

    test "rejects a status outside the vocabulary" do
      changeset =
        ProviderApiKey.create_changeset(%ProviderApiKey{}, %{
          provider_id: new_id(),
          api_key_encrypted: "sk-test-abcd",
          status: "banned"
        })

      refute changeset.valid?
      assert %{status: ["is invalid"]} = errors_on(changeset)
    end

    test "a status forged through string-keyed params never reaches the row" do
      changeset =
        ProviderApiKey.create_changeset(%ProviderApiKey{}, %{
          "provider_id" => new_id(),
          "api_key_encrypted" => "sk-test-abcd",
          "status" => "error",
          "error_reason" => "unauthorized"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :status) == "active"
      assert Ecto.Changeset.get_field(changeset, :error_reason) == nil
    end
  end

  describe "update_changeset/2" do
    test "casts the operator fields from form params" do
      changeset =
        persisted()
        |> ProviderApiKey.update_changeset(%{
          "name" => "Staging",
          "api_key_encrypted" => "sk-new-1234"
        })

      assert changeset.valid?
      assert changeset.changes == %{name: "Staging", api_key_encrypted: "sk-new-1234"}
    end

    # The edit modal submits string-keyed params. None of the lifecycle fields
    # may move from there: a forged `provider_api_key[status]` would reactivate
    # a key the gateway disabled, and a forged `provider_id` would hand another
    # provider's offers this secret.
    test "ignores provider_id, status and error bookkeeping coming from form params" do
      api_key = persisted()

      changeset =
        ProviderApiKey.update_changeset(api_key, %{
          "provider_id" => new_id(),
          "status" => "error",
          "error_reason" => "unauthorized",
          "error_message" => "401 from upstream",
          "error_at" => "2026-11-17T10:00:00Z"
        })

      assert changeset.valid?
      assert changeset.changes == %{}
      assert Ecto.Changeset.get_field(changeset, :provider_id) == api_key.provider_id
      assert Ecto.Changeset.get_field(changeset, :status) == "active"
    end

    test "never re-parents a key, not even from programmatic attrs" do
      api_key = persisted()

      changeset = ProviderApiKey.update_changeset(api_key, %{provider_id: new_id()})

      assert changeset.valid?
      refute Map.has_key?(changeset.changes, :provider_id)
      assert Ecto.Changeset.get_field(changeset, :provider_id) == api_key.provider_id
    end

    # The gateway disables a key after a 401/402/403 by calling
    # `Providers.update_api_key/2` with atom-keyed attrs; the admin
    # reactivation clears them the same way.
    test "applies lifecycle state set programmatically with atom keys" do
      error_at = ~U[2026-11-17 10:00:00Z]

      changeset =
        persisted()
        |> ProviderApiKey.update_changeset(%{
          status: "error",
          error_reason: "unauthorized",
          error_message: "401 from upstream",
          error_at: error_at
        })

      assert changeset.valid?

      assert changeset.changes == %{
               status: "error",
               error_reason: "unauthorized",
               error_message: "401 from upstream",
               error_at: error_at
             }
    end

    test "reactivation clears the error bookkeeping with explicit nils" do
      api_key =
        persisted(
          status: "error",
          error_reason: "unauthorized",
          error_message: "401 from upstream",
          error_at: ~U[2026-11-17 10:00:00Z]
        )

      changeset =
        ProviderApiKey.update_changeset(api_key, %{
          status: "active",
          error_reason: nil,
          error_message: nil,
          error_at: nil
        })

      assert changeset.valid?

      assert changeset.changes == %{
               status: "active",
               error_reason: nil,
               error_message: nil,
               error_at: nil
             }
    end

    test "rejects a programmatic status outside the vocabulary" do
      changeset = ProviderApiKey.update_changeset(persisted(), %{status: "banned"})

      refute changeset.valid?
      assert %{status: ["is invalid"]} = errors_on(changeset)
    end

    test "keeps the stored secret when the edit submits no new one" do
      api_key = persisted()

      changeset = ProviderApiKey.update_changeset(api_key, %{"name" => "Staging"})

      assert changeset.valid?
      assert changeset.changes == %{name: "Staging"}
      assert Ecto.Changeset.get_field(changeset, :api_key_encrypted) == "sk-test-abcd"
    end
  end

  # The fallback chain is server state: `name`/`api_key_encrypted` are the only
  # castable fields, so a submit can never reorder a provider's keys.
  describe "position (programmatic)" do
    test "create_changeset/2 never casts a submitted position" do
      changeset =
        ProviderApiKey.create_changeset(%ProviderApiKey{}, %{
          "provider_id" => new_id(),
          "api_key_encrypted" => "sk-test-abcd",
          "position" => 5
        })

      assert changeset.valid?
      refute Map.has_key?(changeset.changes, :position)
      assert Ecto.Changeset.get_field(changeset, :position) == nil
    end

    test "update_changeset/2 ignores a position set through params or attrs" do
      api_key = persisted()

      changeset =
        ProviderApiKey.update_changeset(api_key, %{
          "name" => "Staging",
          "position" => 3
        })

      assert changeset.valid?
      refute Map.has_key?(changeset.changes, :position)
      assert changeset.changes == %{name: "Staging"}

      # Atom-keyed attrs (gateway code) do not reach it either: `position` is
      # not part of the programmatic state vocabulary.
      programmatic = ProviderApiKey.update_changeset(api_key, %{position: 3})
      assert programmatic.valid?
      refute Map.has_key?(programmatic.changes, :position)
    end
  end
end
