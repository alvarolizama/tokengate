defmodule TokengateWeb.MCPToolsTabTest do
  @moduledoc """
  The tools tab (P7, P8): every entry of the registry is listed, grouped by
  family, with its own switch — and switching one off really removes it from the
  agent's catalog, which is what decides whether the agent can call it at all.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.Registry

  defp admin_fixture do
    u = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-tools-#{u}@example.com",
        name: "MCP Tools #{u}",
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

  # El sujeto con el alcance máximo: una llave admin sin allowlist. Los tags se
  # expanden con `Registry.grants/1` como lo hace el plug — `[:admin]` a secas
  # no contiene `:read` y no vería ningún tool.
  defp admin_subject do
    %{tags: Registry.grants(["admin"]), allowlist: nil}
  end

  test "lista las entradas del registro agrupadas por familia, con su switch (P7)", %{conn: conn} do
    {user, password} = admin_fixture()

    # El servidor nace en read_only: para ver el catálogo completo la pantalla
    # no basta, el modo lo tiene que abrir el operador.
    {:ok, _} = MCP.set_server_mode("read_write", user)

    {:ok, view, _html} =
      conn |> logged_in_conn(user, password) |> live(~p"/operations/mcp?tab=tools")

    tools = Registry.all()
    assert length(tools) == 46

    for tool <- tools do
      assert has_element?(view, "#mcp-tool-#{tool.name}"),
             "falta la fila de #{tool.name}"

      assert has_element?(view, "#mcp-tool-toggle-#{tool.name}"),
             "falta el switch de #{tool.name}"
    end

    for family <- tools |> Enum.map(& &1.family) |> Enum.uniq() do
      assert has_element?(view, "#mcp-family-#{family}"), "falta la familia #{family}"
      assert has_element?(view, "#mcp-family-toggle-#{family}")
    end

    # El contador sale del registro, no de una constante escrita a mano.
    html = render(view)
    assert html =~ "46 tools"

    # Y la pantalla pinta el estado REAL: `maintenance` nace apagada en el
    # contexto, así que aquí tiene que salir en `off` y no deducido del default
    # global (que es `true`).
    assert has_element?(view, "#mcp-tool-toggle-tokengate_maintenance__purge_logs", "off")
    assert has_element?(view, "#mcp-tool-toggle-tokengate_analytics__period_summary", "on")
  end

  test "apagar un tool lo borra del catálogo que ve el agente (P8)", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, _} = MCP.set_server_mode("read_write", user)

    tool = "tokengate_analytics__period_summary"

    # Antes: el agente lo ve y puede llamarlo.
    assert :ok = MCP.tool_visible?(admin_subject(), tool)
    assert Enum.any?(MCP.visible_tools(admin_subject()), &(&1.name == tool))

    {:ok, view, _html} =
      conn |> logged_in_conn(user, password) |> live(~p"/operations/mcp?tab=tools")

    render_click(view, "toggle_tool", %{"name" => tool})

    # Después: no está en su catálogo y la llamada responde "unknown tool"
    # — no 403, para no revelar el catálogo por el borde.
    refute Enum.any?(MCP.visible_tools(admin_subject()), &(&1.name == tool))
    assert {:error, :unknown_tool} = MCP.tool_visible?(admin_subject(), tool)

    # El switch lo refleja y el resto del catálogo sigue intacto.
    assert has_element?(view, "#mcp-tool-toggle-#{tool}")

    refute MCP.enabled_tools_map() |> Map.get(tool, true)
    assert Enum.any?(MCP.visible_tools(admin_subject()), &(&1.name == "tokengate_requests__list"))

    # Y volver a encenderlo lo devuelve.
    render_click(view, "toggle_tool", %{"name" => tool})
    assert :ok = MCP.tool_visible?(admin_subject(), tool)
  end

  test "el filtro on/off y el interruptor de familia operan sobre el catálogo (P7)", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, _} = MCP.set_server_mode("read_write", user)

    {:ok, view, _html} =
      conn |> logged_in_conn(user, password) |> live(~p"/operations/mcp?tab=tools")

    # Apagar la familia entera `analytics` desde su cabecera.
    render_click(view, "toggle_family", %{"family" => "analytics"})

    analytics = Registry.all() |> Enum.filter(&(Atom.to_string(&1.family) == "analytics"))

    refute Enum.any?(MCP.visible_tools(admin_subject()), fn t ->
             Atom.to_string(t.family) == "analytics"
           end)

    assert analytics != []

    # El filtro "off" muestra las apagadas y el "on" ninguna de esa familia.
    render_click(view, "filter_tools", %{"filter" => "off"})
    assert has_element?(view, "#mcp-tool-#{hd(analytics).name}")

    render_click(view, "filter_tools", %{"filter" => "on"})
    refute has_element?(view, "#mcp-tool-#{hd(analytics).name}")

    # Y encender la familia las devuelve todas.
    render_click(view, "filter_tools", %{"filter" => "all"})
    render_click(view, "toggle_family", %{"family" => "analytics"})

    assert Enum.any?(MCP.visible_tools(admin_subject()), fn t ->
             Atom.to_string(t.family) == "analytics"
           end)
  end
end
