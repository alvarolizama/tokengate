defmodule TokengateWeb.ProviderKeysLiveTest do
  @moduledoc """
  `/catalog/providers/:id/keys` is now a redirect: the keys of a provider live in
  the API Keys tab of the provider drawer (`?provider=<id>&tab=keys`). The page
  itself (CRUD, guards, forged payloads) is covered by
  `TokengateWeb.ProviderDrawerTest`.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-#{u}@example.com",
        name: "Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    # El flash del redirect se afirma en español; el idioma por defecto de la
    # UI es inglés, así que el admin arranca en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp register_user do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "user-#{u}@example.com",
        name: "User #{u}",
        password: "password-secret-#{u}1",
        global_role: "user"
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp create_provider(attrs \\ %{}) do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(
        Map.merge(
          %{name: "Prov #{u}", base_url: "https://api-#{u}.example.com/v1"},
          attrs
        )
      )

    provider
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()
    login(conn, admin, password)
  end

  defp old_url(provider), do: ~p"/catalog/providers/#{provider.id}/keys"

  defp drawer_url(provider, new? \\ false) do
    query = if new?, do: "new=1&", else: ""
    "/catalog/providers?#{query}provider=#{provider.id}&tab=keys"
  end

  ## Permissions -----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, old_url(provider))
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, old_url(provider))
  end

  ## Redirect --------------------------------------------------------------

  # La URL vieja no desaparece: un bookmark aterriza en el tab API Keys del
  # drawer, con el provider ya seleccionado.
  test "the old keys URL redirects to the drawer's API Keys tab", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: to}}} = live(conn, old_url(provider))
    assert to == drawer_url(provider)
  end

  # `?new=1` es el flujo de activación de un provider del catálogo: el drawer
  # lo honra abriendo el alta, así que el redirect lo conserva.
  test "the activation flow keeps ?new=1 so the alta modal opens", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: to}}} =
             live(conn, ~p"/catalog/providers/#{provider.id}/keys?new=1")

    assert to == drawer_url(provider, true)

    # Y el destino abre el modal de verdad.
    {:ok, view, _html} = live(conn, to)
    assert has_element?(view, "#credential-form")

    assert has_element?(
             view,
             "#credential-form input[name='credential[provider_id]'][value='#{provider.id}']"
           )
  end

  # Un id que no existe (o que ni siquiera es un UUID) no revienta el mount:
  # cae en el índice de proveedores con el flash de siempre.
  test "an unknown provider id falls back to the providers list", %{conn: conn} do
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: "/catalog/providers", flash: flash}}} =
             live(conn, ~p"/catalog/providers/2f1c2b1e-0000-4000-8000-000000000000/keys")

    assert flash["error"] == "Proveedor no encontrado."

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, "/catalog/providers/no-es-un-uuid/keys")
  end
end
