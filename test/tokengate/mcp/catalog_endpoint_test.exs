defmodule TokengateWeb.MCPCatalogTest do
  @moduledoc """
  The transversal contract of the catalog (P11): every one of the 46 entries is
  reachable through the real `/mcp` endpoint under the scope that grants it, and
  invisible under the scope that does not.

  It walks the REGISTRY, not a hand-written list, and it walks it through the
  endpoint: `tools/list` for the announcement and `tools/call` for the gate. The
  read half is invoked for real (they are pure readers, so `%{}` either answers
  or returns a domain error — never "Unknown tool"); the write/destructive half
  is reached WITHOUT its confirmation phrase, which proves the plug let it
  through to the confirm check without executing anything.
  """

  use TokengateWeb.ConnCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.Registry

  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"

  setup do
    # El servidor MCP resuelve el tool en una Task de la sesión, no en el
    # proceso del request: sin modo compartido esa Task no ve la conexión del
    # sandbox (misma razón que el smoke test del endpoint).
    Ecto.Adapters.SQL.Sandbox.mode(Tokengate.Repo, {:shared, self()})
    :ok
  end

  test "las 46 entradas se alcanzan por /mcp según el scope de la llave", %{conn: conn} do
    actor = actor_fixture()

    # El servidor nace en `read_only` y `maintenance` nace apagada: el operador
    # abre las dos cosas antes de que el catálogo completo exista. Sin esto el
    # test mediría los defaults, no el gating.
    {:ok, _} = MCP.set_server_mode("read_write", actor)

    for tool <- Registry.all() do
      {:ok, _} = MCP.set_tool_enabled(tool.name, true, actor)
    end

    all = Registry.all()
    read_tools = Enum.filter(all, &(&1.tags == [:read]))
    privileged = Enum.reject(all, &(&1.tags == [:read]))

    assert length(all) == 46
    assert length(read_tools) + length(privileged) == 46
    # El catálogo tiene que tener de las dos: si `privileged` quedara vacío, la
    # mitad del contrato no estaría probando nada.
    assert privileged != []

    {:ok, _key, read_token} = create_key(actor, %{"scopes" => ["read"]})
    {:ok, _key, admin_token} = create_key(actor, %{"scopes" => ["admin"]})

    # ---- llave read ------------------------------------------------------
    read_session = open_session(conn, read_token)
    read_names = Enum.map(read_tools, & &1.name)

    assert list_names(conn, read_token, read_session) == read_names

    # Las privilegiadas ni se anuncian ni se invocan: desconocidas, nunca 403.
    for tool <- privileged do
      assert response(conn, read_token, read_session, "tools/call", call_params(tool.name))[
               "error"
             ][
               "message"
             ] =~ "Unknown tool"
    end

    # Las 37 de lectura SÍ se invocan por el endpoint. `%{}` basta: o responden
    # o devuelven el error de dominio de sus argumentos requeridos. Lo que no
    # puede pasar es "Unknown tool".
    for tool <- read_tools do
      result = response(conn, read_token, read_session, "tools/call", call_params(tool.name))

      refute get_in(result, ["error", "message"]) == "Unknown tool",
             "#{tool.name} quedó invisible para una llave read"
    end

    # ---- llave admin -----------------------------------------------------
    admin_session = open_session(conn, admin_token)

    assert list_names(conn, admin_token, admin_session) |> length() == 46

    # Las privilegiadas son alcanzables con admin. Se llaman SIN la frase de
    # confirmación: las destructivas responden el rechazo de confirm (prueba de
    # que la puerta las dejó pasar) y las de escritura responden el error de
    # dominio de sus argumentos. Ninguna se ejecuta.
    for tool <- privileged do
      result = response(conn, admin_token, admin_session, "tools/call", call_params(tool.name))
      message = get_in(result, ["error", "message"]) || ""

      refute message == "Unknown tool",
             "#{tool.name} quedó invisible para una llave admin"

      if Registry.destructive?(tool) do
        assert message =~ "confirmation phrase",
               "#{tool.name} es destructiva y no exigió la frase: respondió #{inspect(result)}"
      end
    end

    # ---- recursos y prompts ----------------------------------------------
    # El objetivo del contrato no es solo tools: tres recursos de orientación
    # y cuatro prompts tienen que salir por el mismo endpoint.
    resources =
      conn
      |> rpc(
        %{"jsonrpc" => "2.0", "id" => 92, "method" => "resources/list"},
        admin_token,
        admin_session
      )
      |> decode_rpc()
      |> get_in(["result", "resources"])

    uris = Enum.map(resources, & &1["uri"])

    assert "tg://glossary/metrics" in uris
    assert "tg://catalog/models" in uris
    assert "tg://config/limits" in uris

    prompts =
      conn
      |> rpc(
        %{"jsonrpc" => "2.0", "id" => 93, "method" => "prompts/list"},
        admin_token,
        admin_session
      )
      |> decode_rpc()
      |> get_in(["result", "prompts"])
      |> Enum.map(& &1["name"])

    assert Enum.sort(prompts) ==
             [
               "budget_risk_review",
               "incident_triage",
               "provider_optimization",
               "weekly_cost_report"
             ]
  end

  # ---------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------

  defp actor_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-catalog-#{System.unique_integer([:positive])}@example.com",
        name: "MCP Catalog Actor",
        password: "ValidPassword123"
      })

    user
  end

  defp create_key(user, extra) do
    MCP.create_api_key(
      Map.merge(%{"name" => "catalog-#{System.unique_integer([:positive])}"}, extra),
      user
    )
  end

  defp open_session(conn, token) do
    conn
    |> rpc(initialize_payload(), token)
    |> session_id()
  end

  defp list_names(conn, token, session) do
    conn
    |> rpc(%{"jsonrpc" => "2.0", "id" => 90, "method" => "tools/list"}, token, session)
    |> decode_rpc()
    |> get_in(["result", "tools"])
    |> Enum.map(& &1["name"])
  end

  defp response(conn, token, session, method, params) do
    conn
    |> rpc(
      %{"jsonrpc" => "2.0", "id" => 91, "method" => method, "params" => params},
      token,
      session
    )
    |> decode_rpc()
  end

  defp call_params(name), do: %{"name" => name, "arguments" => %{}}

  defp initialize_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "tokengate-catalog-test", "version" => "0.0.0"}
      }
    }
  end

  defp rpc(conn, payload, token, session \\ nil) do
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
    if String.contains?(
         List.first(get_resp_header(conn, "content-type"), ""),
         "text/event-stream"
       ) do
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

  defp session_id(conn), do: conn |> get_resp_header("mcp-session-id") |> List.first()
end
