defmodule TokengateWeb.MCPEndpointTest do
  @moduledoc """
  Protocol smoke test for `/mcp`: the three verbs an agent needs before it can
  do anything — `initialize`, `tools/list` and `tools/call` — plus the two
  failure shapes that make the surface safe to expose.

  The endpoint is exercised through the real router, so this also proves the
  transport is fed from `body_params` (the Phoenix endpoint parses JSON before
  the router runs) and that `/mcp` inherits nothing from the `:browser`
  pipeline.
  """

  use TokengateWeb.ConnCase, async: false

  @bootstrap "tgmc_test_bootstrap_key"
  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"

  setup do
    # The tool runs in a Task the MCP session spawns, not in the request
    # process: without shared mode that Task cannot see the sandbox connection
    # and every database read fails (same reason the shadow-router proxy test
    # does this). Shared mode is incompatible with `async: true`.
    Ecto.Adapters.SQL.Sandbox.mode(Tokengate.Repo, {:shared, self()})
    :ok
  end

  describe "POST /mcp without a valid bearer" do
    test "answers 401 in JSON-RPC shape and never redirects", %{conn: conn} do
      conn = rpc(conn, initialize_payload(), nil)

      assert json_status(conn) == 401
      assert get_resp_header(conn, "location") == []

      assert %{"jsonrpc" => "2.0", "error" => %{"message" => message}} =
               decode_rpc(conn)

      assert message =~ "Missing bearer token"
    end

    test "answers 401 for a well-formed but wrong key", %{conn: conn} do
      conn = rpc(conn, initialize_payload(), "tgmc_not_the_bootstrap_key")

      assert json_status(conn) == 401
      assert get_resp_header(conn, "location") == []

      assert %{"error" => %{"message" => message}} = decode_rpc(conn)
      assert message =~ "Invalid MCP API key"
    end
  end

  describe "POST /mcp with the bootstrap key" do
    test "initialize opens a session and lists the catalog", %{conn: conn} do
      init_conn = rpc(conn, initialize_payload())
      assert json_status(init_conn) == 200

      init = decode_rpc(init_conn)
      assert init["jsonrpc"] == "2.0"
      assert init["result"]["serverInfo"]["name"] == "tokengate"
      assert init["result"]["capabilities"]["tools"]
      assert init["result"]["protocolVersion"] == @protocol

      session = session_id(init_conn)
      assert is_binary(session) and session != ""

      list_conn =
        rpc(conn, %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list"}, @bootstrap, session)

      assert json_status(list_conn) == 200

      tools = decode_rpc(list_conn)["result"]["tools"]
      names = Enum.map(tools, & &1["name"])

      # El catálogo lo responde el plug desde `Tokengate.MCP.Registry`, no del
      # servidor de anubis: si el registry y las declaraciones de `server.ex` se
      # separan, esta lista es lo primero que lo nota.
      assert "tokengate_health__status" in names
      assert Enum.count(names, &String.starts_with?(&1, "tokengate_analytics__")) == 14
      assert names == Enum.uniq(names)
      assert Enum.any?(tools, &(&1["inputSchema"]["type"] == "object"))
    end

    test "tools/call runs an analytics tool and answers with cost and coverage", %{conn: conn} do
      session = session_id(rpc(conn, initialize_payload()))

      call_conn =
        rpc(
          conn,
          %{
            "jsonrpc" => "2.0",
            "id" => 4,
            "method" => "tools/call",
            "params" => %{"name" => "tokengate_analytics__period_summary", "arguments" => %{}}
          },
          @bootstrap,
          session
        )

      assert json_status(call_conn) == 200

      assert %{"result" => %{"content" => [content], "isError" => false}} =
               decode_rpc(call_conn)

      payload = Jason.decode!(content["text"])
      assert is_map(payload["summary"])
      # Un costo sin cobertura es la mentira más fácil de leer, así que la
      # respuesta del período está obligada a declararla.
      assert payload["cost_coverage"] != nil
    end

    test "tools/call runs tokengate_health__status against the live database", %{conn: conn} do
      init_conn = rpc(conn, initialize_payload())
      session = session_id(init_conn)

      call_conn =
        rpc(
          conn,
          %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "method" => "tools/call",
            "params" => %{"name" => "tokengate_health__status", "arguments" => %{}}
          },
          @bootstrap,
          session
        )

      assert json_status(call_conn) == 200

      assert %{"result" => %{"content" => [content], "isError" => false}} =
               decode_rpc(call_conn)

      payload = Jason.decode!(content["text"])
      assert payload["database"] == "ok"
      assert payload["status"] == "ok"
      assert is_map(payload["oban"])
      assert is_binary(payload["version"])
      assert is_integer(payload["uptime_seconds"])
    end

    test "malformed params answer a JSON-RPC error instead of crashing", %{conn: conn} do
      session = session_id(rpc(conn, initialize_payload()))

      # `params` como cadena: navegarlo a ciegas tiraba el plug con 500.
      bad_params =
        rpc(
          conn,
          %{"jsonrpc" => "2.0", "id" => 9, "method" => "tools/call", "params" => "nope"},
          @bootstrap,
          session
        )

      assert json_status(bad_params) == 200
      assert decode_rpc(bad_params)["error"]["message"] =~ "params.name"

      # `arguments` como lista: igual, error del protocolo y no un crash.
      bad_args =
        rpc(
          conn,
          %{
            "jsonrpc" => "2.0",
            "id" => 10,
            "method" => "tools/call",
            "params" => %{"name" => "tokengate_health__status", "arguments" => [1, 2]}
          },
          @bootstrap,
          session
        )

      assert decode_rpc(bad_args)["error"]["message"] =~ "arguments"
    end

    test "honors every period label the tools advertise", %{conn: conn} do
      session = session_id(rpc(conn, initialize_payload()))

      # `month`, `last_month` y `7d` se anuncian en el schema y `Periods` los
      # resuelve: devolver la ventana de `week` era un número correcto de un
      # período que nadie pidió, el peor error posible en un tablero de costos.
      for label <- ["month", "last_month", "7d"] do
        call =
          rpc(
            conn,
            %{
              "jsonrpc" => "2.0",
              "id" => 11,
              "method" => "tools/call",
              "params" => %{
                "name" => "tokengate_analytics__period_summary",
                "arguments" => %{"period" => label}
              }
            },
            @bootstrap,
            session
          )

        content = hd(decode_rpc(call)["result"]["content"])
        assert Jason.decode!(content["text"])["period_resolved"]["period"] == label
      end
    end

    test "rejects a request that does not accept application/json", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> @bootstrap)
        |> put_req_header("accept", "text/html")
        |> put_req_header("content-type", "application/json")
        |> post("/mcp", initialize_payload())

      assert conn.status == 406
    end
  end

  describe "POST /mcp with the boot ceiling off" do
    setup do
      # `enabled_at_boot` is a ceiling, so this is exactly the state a deploy
      # where the MCP must not exist boots into: 503 regardless of anything
      # else the instance knows.
      previous = Application.get_env(:tokengate, :mcp, [])
      Application.put_env(:tokengate, :mcp, Keyword.put(previous, :enabled_at_boot, false))
      on_exit(fn -> Application.put_env(:tokengate, :mcp, previous) end)

      :ok
    end

    test "answers 503 with a JSON-RPC error and never reaches the protocol", %{conn: conn} do
      conn = rpc(conn, initialize_payload())

      assert conn.status == 503
      assert get_resp_header(conn, "location") == []

      assert %{"jsonrpc" => "2.0", "error" => %{"data" => %{"code" => "MCP_DISABLED"}}} =
               Jason.decode!(conn.resp_body)
    end
  end

  ## Helpers ---------------------------------------------------------------

  defp initialize_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "tokengate-test", "version" => "0.0.0"}
      }
    }
  end

  defp rpc(conn, payload, token \\ @bootstrap, session \\ nil) do
    conn =
      conn
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn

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

  # The transport answers either a single JSON document or a one-event SSE
  # stream, depending on what the client accepted. Both are legal, so the test
  # reads whichever came back instead of pinning one.
  defp decode_rpc(conn) do
    if sse?(conn) do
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

  defp json_status(conn), do: conn.status

  defp sse?(conn) do
    conn
    |> get_resp_header("content-type")
    |> List.first("")
    |> String.contains?("text/event-stream")
  end

  defp session_id(conn) do
    conn |> get_resp_header("mcp-session-id") |> List.first()
  end
end
