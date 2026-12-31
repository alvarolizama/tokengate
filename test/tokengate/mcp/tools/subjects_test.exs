defmodule Tokengate.MCP.Tools.SubjectsTest do
  @moduledoc """
  Contract tests for the `subjects` family: caps come from the same budget
  snapshot the proxy enforces, `tokengate_subjects__get` resolves the EFFECTIVE limit
  through `Accounts.effective_limits/1`, no credential tool ever returns a
  secret or its verifier, and the write tools really write.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.Credits.Topups

  alias Tokengate.MCP.Tools.Subjects.ApiKeysList
  alias Tokengate.MCP.Tools.Subjects.ApiKeysRevoke
  alias Tokengate.MCP.Tools.Subjects.SetLimit
  alias Tokengate.MCP.Tools.Subjects.TopupsList

  alias Tokengate.MCP.Tools.Subjects.GetTool, as: SubjectGet
  alias Tokengate.MCP.Tools.Subjects.ListTool, as: SubjectList

  # ---------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------

  defp call(module, params) do
    module.execute(params, Frame.new())
    |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  defp error_detail(%Anubis.MCP.Error{data: data}),
    do: Map.get(data, :message) || Map.get(data, "message")

  defp uniq, do: System.unique_integer([:positive])

  defp member_fixture do
    {:ok, group} = Accounts.create_group(%{name: "mcp-sub-group-#{uniq()}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-sub-#{uniq()}@example.com",
        name: "MCP Subject User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, group, user}
  end

  defp service_fixture do
    {:ok, service} = Accounts.create_service(%{name: "mcp-sub-svc-#{uniq()}"})
    service
  end

  defp api_key_fixture(subject) do
    subject_attrs =
      case subject do
        {:service, service} -> %{subject_type: "service", service_id: service.id}
        {:user, user} -> %{subject_type: "member", user_id: user.id}
      end

    {:ok, key} =
      Accounts.create_api_key(
        Map.merge(subject_attrs, %{
          label: "key-#{uniq()}",
          key_hash: "hash-#{uniq()}",
          key_prefix: "tg-abc#{uniq()}"
        })
      )

    key
  end

  # ---------------------------------------------------------------------
  # tokengate_subjects__list
  # ---------------------------------------------------------------------

  describe "tokengate_subjects__list" do
    test "services come with their monthly cap and spend" do
      service = service_fixture()
      {:ok, _} = Accounts.update_service(service, %{monthly_spend_limit_usd: "100.00"})

      assert {:ok, payload} = call(SubjectList, %{"kind" => "service"})
      row = Enum.find(payload["rows"], &(&1["id"] == service.id))

      assert row["kind"] == "service"
      assert row["monthly_limit_usd"] == "100.00"
      assert payload["spend_basis"] =~ "monthly spend"
    end

    test "users come with their membership's cap" do
      {_member, group, user} = member_fixture()
      {:ok, _} = Accounts.update_group(group, %{monthly_spend_limit_usd: "50.00"})

      assert {:ok, payload} = call(SubjectList, %{"kind" => "user"})
      row = Enum.find(payload["rows"], &(&1["id"] == user.id))

      assert row["kind"] == "user"
      assert row["group_id"] == group.id
      assert row["monthly_limit_usd"] == "50.00"
    end

    test "refuses a kind the readers cannot honour" do
      assert {:error, error} = call(SubjectList, %{"kind" => "team"})
      assert error_detail(error) =~ "unknown kind"
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_subjects__get
  # ---------------------------------------------------------------------

  describe "tokengate_subjects__get" do
    test "a service answers its effective limits and its keys" do
      service = service_fixture()
      key = api_key_fixture({:service, service})

      assert {:ok, payload} = call(SubjectGet, %{"kind" => "service", "id" => service.id})
      assert payload["service"]["id"] == service.id
      assert payload["effective_limits"] != nil
      assert [returned] = payload["api_keys"]
      assert returned["id"] == key.id
      assert returned["key_prefix"] == key.key_prefix
      # El verificador del secreto no viaja nunca.
      refute Map.has_key?(returned, "key_hash")
    end

    test "a user answers one row per membership with the EFFECTIVE limit" do
      {member, group, user} = member_fixture()
      {:ok, _} = Accounts.update_group(group, %{monthly_spend_limit_usd: "80.00"})

      assert {:ok, payload} = call(SubjectGet, %{"kind" => "user", "id" => user.id})
      assert payload["user"]["id"] == user.id

      assert [membership] = payload["memberships"]
      assert membership["group_id"] == group.id
      assert membership["monthly_limit_usd"] == "80.00"

      # P6: el límite efectivo sale de `Accounts.effective_limits/1`, no de
      # una copia armada por el tool.
      assert membership["effective_limits"] ==
               Accounts.effective_limits(member) |> Jason.encode!() |> Jason.decode!()
    end

    test "refuses an unknown id instead of answering an empty subject" do
      assert {:error, error} =
               call(SubjectGet, %{"kind" => "service", "id" => Ecto.UUID.generate()})

      assert error_detail(error) =~ "unknown service"
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_subjects__set_limit
  # ---------------------------------------------------------------------

  describe "tokengate_subjects__set_limit" do
    test "writes the cap through the accounts context and echoes the read-back state" do
      service = service_fixture()

      assert {:ok, payload} =
               call(SetLimit, %{
                 "kind" => "service",
                 "id" => service.id,
                 "monthly_spend_limit_usd" => "25.50"
               })

      assert payload["ok"] == true
      assert payload["applied"]["monthly_spend_limit_usd"] == "25.50"
      assert payload["state"]["monthly_limit_usd"] == "25.50"

      # La escritura es real: se lee distinto desde el contexto de cuentas.
      assert Accounts.get_service(service.id).monthly_spend_limit_usd ==
               Decimal.new("25.50")
    end

    test "refuses a call with nothing to write" do
      service = service_fixture()

      assert {:error, error} = call(SetLimit, %{"kind" => "service", "id" => service.id})
      assert error_detail(error) =~ "nothing to write"
    end

    test "refuses to leave the subject with no cap and no explicit flag" do
      service = service_fixture()

      assert {:error, error} =
               call(SetLimit, %{
                 "kind" => "service",
                 "id" => service.id,
                 "unlimited_spend" => false
               })

      assert error_detail(error) =~ "no cap and no explicit flag"
    end

    test "unlimited_spend true removes the cap" do
      service = service_fixture()
      {:ok, _} = Accounts.update_service(service, %{monthly_spend_limit_usd: "10.00"})

      assert {:ok, payload} =
               call(SetLimit, %{
                 "kind" => "service",
                 "id" => service.id,
                 "unlimited_spend" => true
               })

      assert payload["state"]["unlimited"] == true
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_topups__list + apikeys
  # ---------------------------------------------------------------------

  describe "tokengate_topups__list" do
    test "lists the subject's top-ups with what is left on each" do
      service = service_fixture()
      {:ok, topup} = Topups.create(%{service_id: service.id, amount_usd: Decimal.new("10.00")})

      assert {:ok, payload} = call(TopupsList, %{"kind" => "service", "id" => service.id})
      assert payload["summary"] != nil

      assert [row] = payload["topups"]
      assert row["topup"]["id"] == topup.id
      # Los lectores publican 6 decimales: se compara el valor, no el formato.
      assert Decimal.equal?(Decimal.new(row["remaining_usd"]), Decimal.new("10.00"))
      assert Decimal.equal?(Decimal.new(row["consumed_usd"]), Decimal.new("0.00"))
    end
  end

  describe "tokengate_apikeys__list" do
    test "lists active and revoked keys with prefix only, never the hash" do
      service = service_fixture()
      active = api_key_fixture({:service, service})
      revoked = api_key_fixture({:service, service})
      {:ok, _} = Accounts.revoke_api_key(revoked)

      assert {:ok, payload} = call(ApiKeysList, %{"kind" => "service", "id" => service.id})
      ids = Enum.map(payload["api_keys"], & &1["id"])

      assert active.id in ids
      assert revoked.id in ids
      refute Enum.any?(payload["api_keys"], &Map.has_key?(&1, "key_hash"))
      assert Enum.all?(payload["api_keys"], &is_binary(&1["key_prefix"]))
    end
  end

  describe "tokengate_apikeys__revoke" do
    test "revokes the active key without issuing a replacement or returning a secret" do
      service = service_fixture()
      key = api_key_fixture({:service, service})

      {:ok, before_list} = call(ApiKeysList, %{"kind" => "service", "id" => service.id})
      before_ids = Enum.map(before_list["api_keys"], & &1["id"])

      assert {:ok, payload} = call(ApiKeysRevoke, %{"api_key_id" => key.id})
      assert payload["ok"] == true
      assert payload["revoked_key_id"] == key.id
      assert payload["revoked_key"]["id"] == key.id
      assert payload["revoked_key"]["status"] == "revoked"
      assert payload["token_delivery"] =~ "no new token"

      # Ni el token ni nada que lo parezca en la respuesta, ni reemplazo fantasma.
      serialized = Jason.encode!(payload)
      refute serialized =~ "key_hash"
      refute Map.has_key?(payload, "token")
      refute Map.has_key?(payload, "replacement")

      # La llave quedó revocada y NO se creó ninguna fila nueva en api_keys.
      assert Accounts.get_service_api_key(key.id).status == "revoked"

      {:ok, after_list} = call(ApiKeysList, %{"kind" => "service", "id" => service.id})
      assert Enum.map(after_list["api_keys"], & &1["id"]) == before_ids
    end

    test "refuses an already revoked key" do
      service = service_fixture()
      key = api_key_fixture({:service, service})
      {:ok, _} = Accounts.revoke_api_key(key)

      assert {:error, error} = call(ApiKeysRevoke, %{"api_key_id" => key.id})
      assert error_detail(error) =~ "not active"
    end
  end
end
