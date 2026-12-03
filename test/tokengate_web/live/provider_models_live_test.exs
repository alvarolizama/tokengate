defmodule TokengateWeb.ProviderModelsLiveTest do
  @moduledoc """
  `/catalog/providers/:id/models` is now a redirect: the offers of a provider
  live in the Models tab of the provider drawer (`?provider=<id>&tab=models`).
  The page itself (offers, pricing, key pool, discover, delete) is covered by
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

    {:ok, user} = Accounts.update_user_locale(user, "en")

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

    {:ok, user} = Accounts.update_user_locale(user, "en")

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
        Map.merge(%{name: "Prov #{u}", base_url: "https://api-#{u}.example.com/v1"}, attrs)
      )

    provider
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()
    login(conn, admin, password)
  end

  defp old_url(provider), do: ~p"/catalog/providers/#{provider.id}/models"

  defp drawer_url(provider), do: "/catalog/providers?provider=#{provider.id}&tab=models"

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

  # La URL vieja no desaparece: un bookmark aterriza en el tab Modelos del
  # drawer, con el provider ya seleccionado.
  test "the old models URL redirects to the drawer's Models tab", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: to}}} = live(conn, old_url(provider))
    assert to == drawer_url(provider)

    # Y el destino es el tab Modelos de verdad.
    {:ok, view, _html} = live(conn, to)
    assert has_element?(view, "#drawer-tab-panel-models")
    assert has_element?(view, "#provider-models-section-#{provider.id}")
  end

  # Un id que no existe (o que ni siquiera es un UUID) no revienta el mount:
  # cae en el índice de proveedores.
  test "an unknown provider id falls back to the providers list", %{conn: conn} do
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, ~p"/catalog/providers/2f1c2b1e-0000-4000-8000-000000000000/models")

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, "/catalog/providers/no-es-un-uuid/models")
  end
end
