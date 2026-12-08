defmodule TokengateWeb.MCPKeysTabTest do
  @moduledoc """
  The API keys tab (P5, P6): creating a key shows the token exactly once and the
  table can only ever show the prefix; revoking drops the key out of the default
  list and brings it back when revoked keys are asked for.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts
  alias Tokengate.MCP

  defp admin_fixture do
    u = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-keys-#{u}@example.com",
        name: "MCP Keys #{u}",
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

  defp open_keys_tab(conn), do: live(conn, ~p"/operations/mcp?tab=keys")

  test "crear una llave muestra el token UNA vez y luego solo el prefijo (P5)", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, view, _html} = conn |> logged_in_conn(user, password) |> open_keys_tab()

    # Sin llaves, la pantalla lo dice en vez de mostrar una tabla vacía.
    assert has_element?(view, "#mcp-keys-empty")

    render_click(view, "new_key")
    assert has_element?(view, "#mcp-key-form")

    view
    |> form("#mcp-key-form", %{
      "key" => %{"name" => "CI agent", "scopes" => ["read"], "tool_allowlist" => ""}
    })
    |> render_submit()

    # El token aparece completo, una sola vez, en su modal. Se lee del nodo del
    # token: el modal vive fuera del formulario, así que el fragmento que
    # devuelve el submit no lo contiene.
    token =
      view
      |> element("#mcp-created-token")
      |> render()
      |> String.replace(~r/<[^>]*>/, "")
      |> String.trim()

    assert has_element?(view, "#mcp-created-token")

    [key] = MCP.list_api_keys()
    assert key.name == "CI agent"
    assert String.starts_with?(token, key.key_prefix)
    # Más largo que el prefijo: el modal enseña el token entero, no el recorte
    # que la tabla puede enseñar.
    assert byte_size(token) > byte_size(key.key_prefix)

    # El modal NO se cierra sin el acuse: un submit sin la marca solo devuelve
    # un aviso y el token sigue en pantalla.
    render_submit(view, "ack_token", %{"ack" => "false"})
    assert has_element?(view, "#mcp-created-token")

    html = view |> form("#mcp-token-ack", %{"ack" => "true"}) |> render_submit()

    refute has_element?(view, "#mcp-created-token")

    # Y el token completo ya no vive en la página: solo el prefijo.
    refute html =~ token
    assert html =~ key.key_prefix

    # La llave quedó en la tabla con sus scopes y su allowlist declarada.
    assert has_element?(view, "#mcp-key-#{key.id}")
    assert html =~ "CI agent"
    assert html =~ "read"
    assert html =~ "everything its scopes grant"
  end

  test "revocar la saca de la lista salvo que se pidan las revocadas (P6)", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, key, _token} = MCP.create_api_key(%{"name" => "doomed", "scopes" => ["read"]}, user)

    {:ok, view, html} = conn |> logged_in_conn(user, password) |> open_keys_tab()

    assert html =~ "doomed"
    assert has_element?(view, "#mcp-key-#{key.id}")

    render_click(view, "revoke_key", %{"id" => key.id})

    # Por default el filtro está apagado: la revocada desaparece.
    refute has_element?(view, "#mcp-key-#{key.id}")
    refute render(view) =~ "doomed"

    # Y con el filtro encendida vuelve, marcada como revocada.
    render_click(view, "toggle_revoked")
    assert has_element?(view, "#mcp-key-#{key.id}")
    assert render(view) =~ "revoked"

    # La llave revocada ya no sirve: el contexto la reporta con fecha.
    [revoked] = MCP.list_api_keys(include_revoked: true)
    assert revoked.id == key.id
    refute is_nil(revoked.revoked_at)

    # Y el filtro vuelve a esconderlas.
    render_click(view, "toggle_revoked")
    refute has_element?(view, "#mcp-key-#{key.id}")
  end

  test "renombrar y editar la allowlist persiste sin tocar los scopes (P6)", %{conn: conn} do
    {user, password} = admin_fixture()
    {:ok, key, _token} = MCP.create_api_key(%{"name" => "before", "scopes" => ["read"]}, user)

    {:ok, view, _html} = conn |> logged_in_conn(user, password) |> open_keys_tab()

    render_click(view, "edit_key", %{"id" => key.id})
    assert has_element?(view, "#mcp-key-form")
    # En edición el campo de scopes no existe: ampliar alcance es emitir otra.
    refute has_element?(view, "input[name='key[scopes][]']")

    view
    |> form("#mcp-key-form", %{
      "key" => %{
        "name" => "after",
        "tool_allowlist" => "tokengate_analytics__period_summary, tokengate_requests__list"
      }
    })
    |> render_submit()

    [updated] = MCP.list_api_keys()
    assert updated.name == "after"

    assert updated.tool_allowlist == [
             "tokengate_analytics__period_summary",
             "tokengate_requests__list"
           ]

    assert updated.scopes == ["read"]
  end
end
