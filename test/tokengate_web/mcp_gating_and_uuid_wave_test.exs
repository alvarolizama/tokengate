defmodule TokengateWeb.MCPGatingAndUUIDWaveTest do
  @moduledoc """
  S11 regression coverage for the MCP surface:

    * `resources/*` and `prompts/*` pass through the `:read` permission gate
      and malformed `params` answer a clean JSON-RPC error;
    * every tool that takes an id validates it as a UUID before touching the
      context, so a bad value returns a controlled tool error and the MCP
      session stays alive.
  """

  use TokengateWeb.ConnCase, async: false

  alias Anubis.MCP.Error
  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.ApiKey
  alias Tokengate.Providers
  alias Tokengate.Repo
  alias Tokengate.MCP.Tools.Analytics.PeriodSummary
  alias Tokengate.MCP.Tools.Config.{ModelsGet, ProvidersGet, ProvidersToggleKey}
  alias Tokengate.MCP.Tools.Health.AuditList
  alias Tokengate.MCP.Tools.Requests.ListTool
  alias Tokengate.MCP.Tools.Subjects.{ApiKeysList, ApiKeysRevoke, GetTool, SetLimit, TopupsList}

  @bootstrap "tgmc_test_bootstrap_key"
  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"

  setup do
    # Tools run in an Anubis Task; shared sandbox mode makes the DB visible to
    # it (same reason the endpoint smoke test does this).
    Ecto.Adapters.SQL.Sandbox.mode(Tokengate.Repo, {:shared, self()})
    :ok
  end

  defp uniq, do: System.unique_integer([:positive])

  defp actor_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        "email" => "ws2-mcp-#{uniq()}@example.com",
        "name" => "WS2 MCP Actor",
        "password" => "ValidPassword123"
      })

    user
  end

  defp create_key(user, scopes) do
    {:ok, _key, token} =
      MCP.create_api_key(
        %{"name" => "ws2-key-#{uniq()}", "scopes" => scopes},
        user
      )

    token
  end

  # A key row whose scopes grant NO tag. Every real scope includes `:read`
  # (`docs/mcp.md` §2.3: read ⊂ write ⊂ admin), so this is the only way to
  # exercise the denial branch of the resource/prompt gate through /mcp.
  defp no_read_token do
    token = "tgmc_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    Repo.insert!(%ApiKey{
      name: "ws2-no-read-#{uniq()}",
      key_hash: Accounts.hash_api_key(token),
      key_prefix: ApiKey.prefix_from(token),
      scopes: ["legacy"]
    })

    token
  end

  defp initialize_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "ws2-test", "version" => "0.0.0"}
      }
    }
  end

  defp rpc(conn, payload, token, session) do
    conn =
      conn
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)

    conn =
      if session do
        conn
        |> put_req_header("mcp-session-id", session)
        |> put_req_header("mcp-protocol-version", @protocol)
      else
        conn
      end

    post(conn, "/mcp", payload)
  end

  defp decode_rpc(conn) do
    if conn
       |> get_resp_header("content-type")
       |> List.first("")
       |> String.contains?("text/event-stream") do
      conn.resp_body
      |> String.split("\n")
      |> Enum.find_value(fn
        "data: " <> json -> Jason.decode!(json)
        _other -> nil
      end)
    else
      Jason.decode!(conn.resp_body)
    end
  end

  defp session_id(conn) do
    conn |> get_resp_header("mcp-session-id") |> List.first()
  end

  defp open_session(conn, token) do
    init = rpc(conn, initialize_payload(), token, nil)
    assert init.status == 200
    session_id(init)
  end

  defp method_payload(method, params) do
    base = %{"jsonrpc" => "2.0", "id" => 7, "method" => method}
    if is_nil(params), do: base, else: Map.put(base, "params", params)
  end

  defp response(conn, token, session, method, params) do
    conn
    |> rpc(method_payload(method, params), token, session)
    |> decode_rpc()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Error{} = error, _frame}), do: {:error, error}

  # ---------------------------------------------------------------------------
  # S11a: resources/prompts gating
  # ---------------------------------------------------------------------------

  describe "MCP resource and prompt permission gate" do
    test "a read-scoped key can list and read resources and prompts", %{conn: conn} do
      actor = actor_fixture()
      token = create_key(actor, ["read"])
      session = open_session(conn, token)

      list = response(conn, token, session, "resources/list", nil)
      uris = Enum.map(list["result"]["resources"], & &1["uri"])
      assert "tg://config/limits" in uris

      read = response(conn, token, session, "resources/read", %{"uri" => "tg://config/limits"})
      assert read["result"]
      assert get_in(read, ["result", "contents"]) != nil

      prompts = response(conn, token, session, "prompts/list", nil)
      names = Enum.map(prompts["result"]["prompts"], & &1["name"])
      assert "weekly_cost_report" in names

      prompt = response(conn, token, session, "prompts/get", %{"name" => "weekly_cost_report"})
      assert prompt["result"]
      assert get_in(prompt, ["result", "messages"]) != []

      # A write-scope key also carries :read by the scope hierarchy
      # (docs/mcp.md §2.3), so it can read resources too — same tag rule the
      # tool catalog applies to a [:read] tool.
      write_token = create_key(actor, ["write"])
      write_session = open_session(conn, write_token)
      write_list = response(conn, write_token, write_session, "resources/list", nil)
      assert write_list["result"]
    end

    test "a subject without :read is denied resources and prompts", %{conn: conn} do
      token = no_read_token()
      session = open_session(conn, token)

      for {method, params} <- [
            {"resources/list", nil},
            {"resources/read", %{"uri" => "tg://config/limits"}},
            {"prompts/list", nil},
            {"prompts/get", %{"name" => "weekly_cost_report"}}
          ] do
        resp = response(conn, token, session, method, params)

        assert %{"error" => %{"code" => -32_602, "data" => %{"code" => "MCP_TOOL_DENIED"}}} =
                 resp

        refute Map.has_key?(resp, "result")
        refute inspect(resp) =~ "monthly_spend"
      end
    end

    test "a key with an explicit tool_allowlist is denied resources and prompts even with :read",
         %{
           conn: conn
         } do
      user = actor_fixture()
      tool_name = Tokengate.MCP.Registry.all() |> List.first() |> Map.fetch!(:name)

      {:ok, _key, token} =
        MCP.create_api_key(
          %{
            "name" => "ws2-allowlist-#{uniq()}",
            "scopes" => ["read"],
            "tool_allowlist" => [tool_name]
          },
          user
        )

      session = open_session(conn, token)

      for {method, params} <- [
            {"resources/list", nil},
            {"resources/read", %{"uri" => "tg://config/limits"}},
            {"prompts/list", nil},
            {"prompts/get", %{"name" => "weekly_cost_report"}}
          ] do
        resp = response(conn, token, session, method, params)

        assert %{"error" => %{"code" => -32_602, "data" => %{"code" => "MCP_TOOL_DENIED"}}} =
                 resp

        refute Map.has_key?(resp, "result")
        refute inspect(resp) =~ "monthly_spend"
      end
    end

    test "malformed params on resources/read and prompts/get answer JSON-RPC errors", %{
      conn: conn
    } do
      for {method, params} <- [
            {"resources/read", []},
            {"resources/read", "x"},
            {"prompts/get", []},
            {"prompts/get", "x"}
          ] do
        http_conn = rpc(conn, method_payload(method, params), @bootstrap, "no-session-needed")
        resp = decode_rpc(http_conn)

        assert http_conn.status == 200
        assert resp["error"]["message"] =~ "requires params as an object"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # S11b: UUID validation in tools
  # ---------------------------------------------------------------------------

  describe "MCP tools reject malformed UUID ids with a controlled error" do
    test "direct execute/2 never raises for a non-UUID id" do
      cases = [
        {ProvidersGet, %{"id" => "not-a-uuid"}},
        {ProvidersToggleKey, %{"credential_id" => "not-a-uuid", "enabled" => true}},
        {ModelsGet, %{"id" => "not-a-uuid"}},
        {GetTool, %{"kind" => "service", "id" => "not-a-uuid"}},
        {TopupsList, %{"kind" => "service", "id" => "not-a-uuid"}},
        {SetLimit,
         %{"kind" => "service", "id" => "not-a-uuid", "monthly_spend_limit_usd" => "10"}},
        {ApiKeysList, %{"kind" => "service", "id" => "not-a-uuid"}},
        {ApiKeysRevoke, %{"api_key_id" => "not-a-uuid"}},
        {ListTool, %{"provider_id" => "not-a-uuid"}},
        {ListTool, %{"service_id" => "not-a-uuid"}},
        {ListTool, %{"user_ids" => ["not-a-uuid"]}},
        {ListTool, %{"member_ids" => ["not-a-uuid"]}},
        {AuditList, %{"user_id" => "not-a-uuid"}},
        {PeriodSummary, %{"service_id" => "not-a-uuid"}},
        {PeriodSummary, %{"user_ids" => ["not-a-uuid"]}}
      ]

      for {module, params} <- cases do
        assert {:error, %Error{} = error, _frame} = module.execute(params, Frame.new())
        detail = error.data[:message] || error.message

        assert to_string(detail) =~ "valid UUID",
               "#{inspect(module)} answered: #{inspect(detail)}"
      end
    end

    test "direct execute/2 still works with real UUIDs" do
      actor = actor_fixture()

      {:ok, service} = Accounts.create_service(%{name: "ws2-svc-#{uniq()}"})

      {:ok, provider} =
        Providers.create_provider(%{
          name: "ws2-provider-#{uniq()}",
          base_url: "https://relay.example.com/v1",
          source: "custom"
        })

      {:ok, model} =
        Providers.create_model(%{name: "ws2-model-#{uniq()}", context_window: 128_000})

      assert {:ok, %{"provider" => _}} =
               ProvidersGet.execute(%{"id" => provider.id}, Frame.new()) |> reply_payload()

      assert {:ok, %{"model" => _}} =
               ModelsGet.execute(%{"id" => model.id}, Frame.new()) |> reply_payload()

      assert {:ok, %{"service" => _}} =
               GetTool.execute(%{"kind" => "service", "id" => service.id}, Frame.new())
               |> reply_payload()

      assert {:ok, _} =
               TopupsList.execute(%{"kind" => "service", "id" => service.id}, Frame.new())
               |> reply_payload()

      assert {:ok, %{"kind" => "service"}} =
               ApiKeysList.execute(%{"kind" => "service", "id" => service.id}, Frame.new())
               |> reply_payload()

      assert {:ok, %{"ok" => true}} =
               SetLimit.execute(
                 %{
                   "kind" => "service",
                   "id" => service.id,
                   "monthly_spend_limit_usd" => "25"
                 },
                 Frame.new()
               )
               |> reply_payload()

      assert {:ok, %{"rows" => _}} =
               ListTool.execute(%{"provider_id" => provider.id}, Frame.new()) |> reply_payload()

      assert {:ok, %{"entries" => _}} =
               AuditList.execute(%{"user_id" => actor.id}, Frame.new()) |> reply_payload()

      assert {:ok, %{"summary" => _}} =
               PeriodSummary.execute(%{"service_id" => service.id}, Frame.new())
               |> reply_payload()

      assert {:ok, %{"topups" => _}} =
               TopupsList.execute(%{"kind" => "user", "id" => actor.id}, Frame.new())
               |> reply_payload()
    end

    test "an invalid UUID tool call over HTTP answers JSON-RPC and keeps the session alive",
         %{conn: conn} do
      session = open_session(conn, @bootstrap)

      bad =
        conn
        |> rpc(
          %{
            "jsonrpc" => "2.0",
            "id" => 50,
            "method" => "tools/call",
            "params" => %{"name" => "tokengate_providers__get", "arguments" => %{"id" => "abc"}}
          },
          @bootstrap,
          session
        )

      assert bad.status == 200
      decoded = decode_rpc(bad)
      assert decoded["error"]
      assert get_in(decoded, ["error", "data", "message"]) =~ "valid UUID"

      # Same mcp-session-id must still answer: the tool error did not kill the
      # session process.
      ping =
        conn
        |> rpc(
          %{"jsonrpc" => "2.0", "id" => 51, "method" => "ping"},
          @bootstrap,
          session
        )
        |> decode_rpc()

      assert ping["result"]
      refute ping["error"]

      # And a valid UUID on the same session returns the tool's payload.
      {:ok, provider} =
        Providers.create_provider(%{
          name: "ws2-http-#{uniq()}",
          base_url: "https://relay.example.com/v1",
          source: "custom"
        })

      good =
        conn
        |> rpc(
          %{
            "jsonrpc" => "2.0",
            "id" => 52,
            "method" => "tools/call",
            "params" => %{
              "name" => "tokengate_providers__get",
              "arguments" => %{"id" => provider.id}
            }
          },
          @bootstrap,
          session
        )
        |> decode_rpc()

      assert %{"result" => %{"content" => [content], "isError" => false}} = good
      assert Jason.decode!(content["text"])["provider"]["id"] == provider.id
    end
  end
end
