defmodule Tokengate.MCP.SettingsTest do
  @moduledoc """
  The singleton (id = 1), the kill switch changeset and the audited writes
  of the `Tokengate.MCP` context — the surface of record for the operator.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Auditing
  alias Tokengate.MCP
  alias Tokengate.MCP.{ApiKey, Settings, ToolSetting}
  alias Tokengate.Repo

  setup do
    # La cache es ETS global y vive más allá del sandbox: cada test parte
    # frío para que ningún toggle de otro test sobreviva.
    Tokengate.Cache.invalidate_all()

    {:ok, user: user_fixture()}
  end

  describe "singleton settings" do
    test "creates and resolves the fixed row id = 1" do
      settings = MCP.server_settings()

      assert settings.id == Settings.singleton_id()
      assert is_boolean(settings.enabled)
      assert settings.mode in ~w(read_only read_write)
      assert Repo.aggregate(Settings, :count, :id) == 1
    end

    test "the table refuses a second row (default PK forces id = 1)" do
      assert_raise Ecto.ConstraintError, fn -> Repo.insert(%Settings{}) end
    end

    test "kill switch flip audits origin web with the operator and refuses to repeat itself", %{
      user: user
    } do
      settings = MCP.server_settings()
      assert settings.enabled == true

      assert {:ok, disabled} = MCP.set_server_enabled(false, user)
      assert disabled.enabled == false
      assert MCP.server_enabled?() == false

      assert {:error, %Ecto.Changeset{}} = MCP.set_server_enabled(false, user)

      assert {:ok, reenabled} = MCP.set_server_enabled(true, user)

      entries = Auditing.list_audit_logs(%{action: "mcp_server.switch"})

      assert length(entries) == 2
      assert Enum.all?(entries, &(&1.origin == "web"))
      assert hd(entries).user_id == user.id
      assert hd(entries).entity_id == to_string(Settings.singleton_id())
      # El changeset escribe la marca de cuándo y a dónde se movió la palanca.
      assert reenabled.enabled_at != nil
      assert disabled.disabled_at != nil
    end

    test "an MCP key as actor writes the same switch with origin mcp and no user", %{user: user} do
      {:ok, key, _token} = MCP.create_api_key(%{"name" => "agente", "scopes" => ["read"]}, user)

      assert {:ok, _} = MCP.set_server_enabled(false, key)

      entry = hd(Auditing.list_audit_logs(%{origin: "mcp", action: "mcp_server.switch"}))
      assert entry.actor_email == "mcp:agente"
      assert entry.user_id == nil
    end

    test "mode is validated against the two known values", %{user: user} do
      {:ok, key, _token} = MCP.create_api_key(%{"name" => "modo", "scopes" => ["read"]}, user)

      assert {:ok, %Settings{mode: "read_write"}} = MCP.set_server_mode("read_write", key)
      assert {:error, %Ecto.Changeset{}} = MCP.set_server_mode("yolo", user)
    end

    # Guarda del cierre de campos muertos: session_idle_minutes y
    # public_base_url se quitaron porque NADA los leía (el idle timeout real
    # vive en application.ex y la URL pública en config/runtime.exs). Que el
    # changeset los componga a medias tampoco vale: la columna ya no existe.
    test "los campos que nada puede efectuar ya ni existen en el schema" do
      refute :session_idle_minutes in Settings.__schema__(:fields)
      refute :public_base_url in Settings.__schema__(:fields)

      changeset =
        Settings.changeset(%Settings{}, %{
          "session_idle_minutes" => 10,
          "public_base_url" => "https://gate.example"
        })

      assert changeset.changes == %{}
    end
  end

  describe "per-tool switches" do
    test "missing row inherits tool_default_enabled; explicit row wins", %{user: user} do
      assert MCP.tool_enabled?("tokengate_health__status") ==
               MCP.server_settings().tool_default_enabled

      assert {:ok, _} = MCP.set_tool_enabled("tokengate_health__status", false, user)
      assert MCP.tool_enabled?("tokengate_health__status") == false

      entry = hd(Auditing.list_audit_logs(%{action: "mcp_tool.update"}))
      assert entry.entity_id == "tokengate_health__status"
      assert entry.changes["enabled"] == false
      assert entry.origin == "web"
    end

    test "set_tool_enabled upserts without duplicating rows", %{user: user} do
      {:ok, _} = MCP.set_tool_enabled("tokengate_audit__list", false, user)
      {:ok, _} = MCP.set_tool_enabled("tokengate_audit__list", true, user)

      assert %{tool_name: "tokengate_audit__list", enabled: true} =
               Repo.get_by(ToolSetting, tool_name: "tokengate_audit__list")

      assert Repo.aggregate(ToolSetting, :count, :id) == 1
    end

    test "bearer-ish writes by an agent stamp updated_by nil but keep the audit trail", %{
      user: user
    } do
      {:ok, key, _token} =
        MCP.create_api_key(%{"name" => "tool-writer", "scopes" => ["read"]}, user)

      assert {:ok, setting} = MCP.set_tool_enabled("tokengate_alerts__list", false, key)
      assert setting.updated_by_user_id == nil

      entry = hd(Auditing.list_audit_logs(%{origin: "mcp", action: "mcp_tool.update"}))
      assert entry.actor_email == "mcp:tool-writer"
    end
  end

  describe "keys" do
    test "create answers the plaintext token once; the row keeps only hash and prefix", %{
      user: user
    } do
      {:ok, key, token} =
        MCP.create_api_key(%{"name" => "Claude Desktop", "scopes" => ["read"]}, user)

      assert String.starts_with?(token, ApiKey.token_prefix())
      assert String.starts_with?(key.key_prefix, ApiKey.token_prefix())

      assert key.key_hash == Accounts.hash_api_key(token)
      assert key.key_prefix == binary_part(token, 0, 12)
      assert key.created_by_user_id == user.id

      row = Repo.get!(ApiKey, key.id)
      refute Map.values(Map.from_struct(row)) |> Enum.any?(&(&1 == token))
    end

    test "creation validates scopes, past expiry, and writes an audited create", %{user: user} do
      assert {:error, %Ecto.Changeset{}} =
               MCP.create_api_key(%{"name" => "sin scopes", "scopes" => []}, user)

      # Expira pasado: la llave continua ya muerta no se emite.
      past = DateTime.add(DateTime.utc_now(), -1, :second) |> DateTime.truncate(:second)

      assert {:error, %Ecto.Changeset{}} =
               MCP.create_api_key(
                 %{"name" => "x", "scopes" => ["read"], "expires_at" => past},
                 user
               )

      assert Auditing.list_audit_logs(%{action: "mcp_api_key.create"}) == []
    end

    test "future expiry is accepted", %{user: user} do
      future = DateTime.add(DateTime.utc_now(), 86_400, :second) |> DateTime.truncate(:second)

      assert {:ok, _key, _token} =
               MCP.create_api_key(
                 %{"name" => "con expira", "scopes" => ["read"], "expires_at" => future},
                 user
               )
    end

    test "revocation stamps revoked_at, double-revocation errors and audits as web", %{user: user} do
      {:ok, key, _token} = MCP.create_api_key(%{"name" => "rev", "scopes" => ["read"]}, user)
      assert key.revoked_at == nil

      assert {:ok, revoked} = MCP.revoke_api_key(key, user)
      assert revoked.revoked_at != nil
      assert {:error, :already_revoked} = MCP.revoke_api_key(revoked, user)

      entry = hd(Auditing.list_audit_logs(%{action: "mcp_api_key.revoke"}))
      assert entry.entity_id == key.id
      assert entry.origin == "web"
      assert entry.target_label == key.key_prefix
    end

    test "list_api_keys hides revoked by default", %{user: user} do
      {:ok, _alive, _t1} = MCP.create_api_key(%{"name" => "viva", "scopes" => ["read"]}, user)
      {:ok, dead, _t2} = MCP.create_api_key(%{"name" => "muerta", "scopes" => ["read"]}, user)
      {:ok, _} = MCP.revoke_api_key(dead, user)

      names_hidden = MCP.list_api_keys() |> Enum.map(& &1.name)
      refute "muerta" in names_hidden
      assert "viva" in names_hidden

      names_shown = MCP.list_api_keys(include_revoked: true) |> Enum.map(& &1.name)
      assert "muerta" in names_shown
    end
  end

  defp user_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        "email" => "mcp-settings#{System.unique_integer([:positive])}@example.com",
        "name" => "Settings User",
        "password" => "ValidPassword123"
      })

    user
  end
end
