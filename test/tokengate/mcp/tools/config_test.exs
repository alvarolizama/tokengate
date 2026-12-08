defmodule Tokengate.MCP.Tools.ConfigTest do
  @moduledoc """
  Contract tests for the `config` family: the catalog, the models, the router
  and the catalog sync state. No credential tool returns a secret (P8): the
  provider credential table stores the encrypted value and these tools never
  read it.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Providers

  alias Tokengate.MCP.Tools.Config.{
    CatalogState,
    ModelsGet,
    ModelsList,
    ProvidersGet,
    ProvidersList,
    ProvidersToggleKey,
    RouterAnalytics,
    RouterStatus
  }

  defp call(module, params) do
    module.execute(params, Frame.new()) |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  defp error_detail(%Anubis.MCP.Error{data: data}),
    do: Map.get(data, :message) || Map.get(data, "message")

  defp uniq, do: System.unique_integer([:positive])

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "mcp-cfg-prov-#{uniq()}",
        base_url: "https://cfg-#{uniq()}.example.com/v1",
        status: "active"
      })

    provider
  end

  defp credential_fixture(provider) do
    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "cred-#{uniq()}",
        api_key_encrypted: "super-secret-value-#{uniq()}",
        status: "active"
      })

    key
  end

  defp model_fixture do
    {:ok, model} =
      Providers.create_model(%{
        name: "mcp-cfg-model-#{uniq()}",
        context_window: 128_000,
        model_type: "llm"
      })

    model
  end

  describe "tokengate_providers__list" do
    test "lists providers with their effective limits" do
      provider = provider_fixture()

      assert {:ok, payload} = call(ProvidersList, %{})
      row = Enum.find(payload["providers"], &(&1["id"] == provider.id))

      assert row["name"] == provider.name
      assert is_integer(payload["providers_with_error_keys"])
      assert row["effective_limits"] != nil
    end
  end

  describe "tokengate_providers__get" do
    test "answers the credentials WITHOUT the encrypted secret (P8)" do
      provider = provider_fixture()
      key = credential_fixture(provider)

      assert {:ok, payload} = call(ProvidersGet, %{"id" => provider.id})
      assert [credential] = payload["credentials"]
      assert credential["id"] == key.id
      assert credential["name"] == key.name

      # El secreto no viaja, ni su campo, ni su valor.
      refute Map.has_key?(credential, "api_key_encrypted")
      refute Map.has_key?(credential, "key_hash")
      refute Jason.encode!(payload) =~ "super-secret-value"
    end

    test "refuses an unknown provider" do
      assert {:error, error} = call(ProvidersGet, %{"id" => Ecto.UUID.generate()})
      assert error_detail(error) =~ "unknown provider"
    end
  end

  describe "tokengate_providers__toggle_key" do
    test "disables a credential and reads the new state back" do
      provider = provider_fixture()
      key = credential_fixture(provider)

      assert {:ok, payload} =
               call(ProvidersToggleKey, %{
                 "credential_id" => key.id,
                 "enabled" => false,
                 "reason" => "401 for two hours"
               })

      assert payload["ok"] == true
      assert payload["credential"]["status"] == "disabled"
      assert payload["reason"] == "401 for two hours"
      assert Providers.get_api_key(key.id).status == "disabled"
    end

    test "an absent enabled flag never turns into a silent disable" do
      provider = provider_fixture()
      key = credential_fixture(provider)

      assert {:error, error} = call(ProvidersToggleKey, %{"credential_id" => key.id})
      assert error_detail(error) =~ "`enabled` is required"
      assert Providers.get_api_key(key.id).status == "active"
    end
  end

  describe "tokengate_models__list + tokengate_models__get" do
    test "lists models, filters by search and reports the market index" do
      model = model_fixture()

      assert {:ok, payload} = call(ModelsList, %{"search" => model.name})
      assert [row] = payload["models"]
      assert row["id"] == model.id
      assert is_boolean(payload["market_prices_loaded?"])
    end

    test "one model answers its provider breakdown" do
      model = model_fixture()

      assert {:ok, payload} =
               call(ModelsGet, %{"id" => model.id, "from" => iso(6), "to" => iso(0)})

      assert payload["model"]["id"] == model.id
      assert is_list(payload["by_provider"])
      assert payload["cost_coverage"] != nil
    end
  end

  describe "tokengate_router__status + tokengate_router__analytics + tokengate_catalog__state" do
    test "router status answers the active configuration" do
      assert {:ok, payload} = call(RouterStatus, %{})

      # `Config.get/0` devuelve `nil` cuando no hay configuración persistida
      # todavía: eso es un estado real del sistema, no un fallo del tool.
      assert Map.has_key?(payload, "config")
      assert payload["config"] == nil or is_map(payload["config"])
    end

    test "router analytics answers savings and the false-savings signals" do
      assert {:ok, payload} =
               call(RouterAnalytics, %{"from" => iso(24), "to" => iso(0)})

      assert payload["summary"] != nil
      assert payload["false_savings_signals"] != nil
      assert payload["period_resolved"]["period"] == "custom"
    end

    test "catalog state answers the sync record and the provider counts" do
      assert {:ok, payload} = call(CatalogState, %{})
      assert is_integer(payload["providers_active"])
      assert is_integer(payload["providers_stale"])
    end
  end

  defp iso(hours_ago) do
    DateTime.utc_now()
    |> DateTime.add(-hours_ago * 3600, :second)
    |> DateTime.to_iso8601()
  end
end
