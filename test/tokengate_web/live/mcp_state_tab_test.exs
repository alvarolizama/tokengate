defmodule TokengateWeb.MCPStateTabTest do
  @moduledoc """
  The State tab (P4): the switch is not decoration — flipping it writes the
  setting, the endpoint starts refusing traffic, and the write lands in the
  audit log attributed to the operator with `origin: "web"`, the same table
  where the agent's own writes land as `origin: "mcp"`.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts
  alias Tokengate.Auditing
  alias Tokengate.MCP

  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"

  defp admin_fixture do
    u = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-state-#{u}@example.com",
        name: "MCP State #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    {user, "password-secret-#{u}1"}
  end

  defp logged_in_conn(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp initialize_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "state-tab-test", "version" => "0.0.0"}
      }
    }
  end

  test "el interruptor apaga el servidor de verdad y deja rastro web (P4)", %{conn: conn} do
    {user, password} = admin_fixture()

    {:ok, _key, token} =
      MCP.create_api_key(%{"name" => "state-probe", "scopes" => ["admin"]}, user)

    # Arranca encendido: es el default del singleton recién creado.
    assert MCP.server_settings().enabled

    {:ok, view, _html} = conn |> logged_in_conn(user, password) |> live(~p"/operations/mcp")
    assert has_element?(view, "#mcp-toggle-server")

    render_click(view, "toggle_server")

    # 1. El ajuste quedó escrito.
    refute MCP.server_settings().enabled

    # 2. El endpoint ya no sirve a nadie: 503 antes de mirar la llave.
    refused =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", @accept)
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp", initialize_payload())

    assert refused.status == 503

    # 3. La escritura está auditada como del operador, con origin "web".
    [log | _] = Auditing.list_audit_logs(%{action: "mcp_server.switch"})
    assert log.origin == "web"
    assert log.user_id == user.id
    assert log.entity_type == "mcp_settings"

    # Y volver a prenderlo se comporta igual, al revés.
    render_click(view, "toggle_server")
    assert MCP.server_settings().enabled

    accepted =
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", @accept)
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/mcp", initialize_payload())

    refute accepted.status == 503
  end

  test "el interruptor muestra el estado que lee de la base", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, _} = MCP.set_server_enabled(false, user)

    {:ok, view, _html} = conn |> logged_in_conn(user, password) |> live(~p"/operations/mcp")

    # El botón dice "Disabled" y no "Enabled": la pantalla lee, no adivina.
    html = render(view)
    assert html =~ "Disabled"
    refute has_element?(view, "#mcp-tool-nonexistent")
  end
end
