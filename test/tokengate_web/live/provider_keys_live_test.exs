defmodule TokengateWeb.ProviderKeysLiveTest do
  @moduledoc """
  `/catalog/providers/:id/keys` is the API Keys tab of the provider detail
  page. The tab mounts the shared `ProviderKeysSection`, so the CRUD, the
  guards, the forged payloads and the `?new=1` activation flow are exercised
  here against the real route.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-keys-#{u}@example.com",
        name: "Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    # Los textos de la UI se afirman en español (el locale default es inglés).
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp register_user do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "user-keys-#{u}@example.com",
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

  defp create_key(provider, attrs \\ %{}) do
    {:ok, credential} =
      Providers.create_api_key(
        Map.merge(
          %{
            provider_id: provider.id,
            name: "Prod #{unique()}",
            api_key_encrypted: "sk-test-abcd",
            status: "active"
          },
          attrs
        )
      )

    credential
  end

  # The ordered ids of the provider's chain: the list the router walks.
  defp key_ids(provider) do
    provider.id |> Providers.list_api_keys_for_provider() |> Enum.map(& &1.id)
  end

  defp position_of(html, needle) do
    {index, _length} = :binary.match(html, needle)
    index
  end

  # The breaker registry is global: the id of the key is unique per test, so
  # opening it here cannot leak into another one.
  defp open_breaker(key) do
    Tokengate.Routing.CircuitBreakerManager.reset(key.id)

    for _ <- 1..15 do
      :ok = Tokengate.Routing.CircuitBreakerManager.record_failure(key.id, :server_error)
    end

    assert Tokengate.Routing.CircuitBreakerManager.status(key.id) == :open
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()
    login(conn, admin, password)
  end

  defp keys_path(provider), do: ~p"/catalog/providers/#{provider.id}/keys"
  defp detail_path(provider), do: ~p"/catalog/providers/#{provider.id}"

  ## Permissions -----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, keys_path(provider))
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, keys_path(provider))
  end

  test "an unknown or malformed provider id falls back to the providers list", %{conn: conn} do
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: "/catalog/providers", flash: flash}}} =
             live(conn, ~p"/catalog/providers/2f1c2b1e-0000-4000-8000-000000000000/keys")

    assert flash["error"] == "El proveedor ya no existe."

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, "/catalog/providers/no-es-un-uuid/keys")
  end

  ## Tab -------------------------------------------------------------------

  test "the tab lists the provider's keys, masked, and marks itself in the nav", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    key = create_key(provider, %{name: "Producción"})
    foreign = create_key(other, %{name: "Ajena"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#detail-nav-keys[aria-current='page']")
    assert has_element?(view, "#detail-tab-panel-keys")
    assert has_element?(view, "ul#keys-table")
    assert has_element?(view, "#credential-#{key.id}", "Producción")
    # La key se muestra enmascarada, nunca completa.
    assert has_element?(view, "#credential-#{key.id}", "••••••abcd")
    refute render(view) =~ "sk-test-abcd"
    refute has_element?(view, "#credential-#{foreign.id}")

    assert has_element?(view, "#detail-new-credential")
    assert has_element?(view, "#detail-nav-keys", "1")
  end

  test "a provider without keys shows the empty state", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#keys-empty")
    refute has_element?(view, "ul#keys-table")
  end

  ## CRUD ------------------------------------------------------------------

  test "creating a key from the tab updates the list and the nav counter", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#detail-nav-keys", "0")

    view |> element("#detail-new-credential") |> render_click()
    assert has_element?(view, "#credential-form")

    assert has_element?(
             view,
             "#credential-form input[name='credential[provider_id]'][value='#{provider.id}']"
           )

    html =
      view
      |> form("#credential-form",
        credential: %{name: "Producción", api_key_encrypted: "«redacted:sk-…»"}
      )
      |> render_submit()

    assert html =~ "Credencial creada."
    refute has_element?(view, "#credential-form")

    [key] = Providers.list_api_keys_for_provider(provider.id)
    assert key.name == "Producción"
    assert has_element?(view, "#credential-#{key.id}", "Producción")
    assert has_element?(view, "#detail-nav-keys", "1")
  end

  # El alta toma el provider de la ruta: el campo oculto es del cliente y no
  # puede desviar el secreto a otro provider.
  test "a forged provider_id on create is ignored", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    view |> element("#detail-new-credential") |> render_click()

    html =
      render_submit(view, "keys_save", %{
        "credential" => %{
          "provider_id" => other.id,
          "name" => "Forjada",
          "api_key_encrypted" => "sk-test-wxyz"
        }
      })

    assert html =~ "Credencial creada."
    refute html =~ "sk-test-wxyz"

    assert [credential] = Providers.list_api_keys_for_provider(provider.id)
    assert credential.name == "Forjada"
    assert Providers.list_api_keys_for_provider(other.id) == []
  end

  test "editing the alias keeps the stored secret", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción", api_key_encrypted: "sk-keep-1234"})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    view |> element("#edit-credential-#{key.id}") |> render_click()
    assert has_element?(view, "#credential-form")
    refute render(view) =~ "sk-keep-1234"

    html =
      view
      |> form("#credential-form", credential: %{name: "Staging", api_key_encrypted: ""})
      |> render_submit()

    assert html =~ "Credencial actualizada."

    updated = Providers.get_api_key!(key.id)
    assert updated.name == "Staging"
    assert updated.api_key_encrypted == "sk-keep-1234"
    assert has_element?(view, "#credential-#{key.id}", "Staging")
  end

  test "setting the default key from the tab", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider)
    second = create_key(provider)
    {:ok, _provider} = Providers.set_default_api_key(provider, first)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#default-badge-#{first.id}")

    html = view |> element("#set-default-#{second.id}") |> render_click()

    assert html =~ "default"
    assert has_element?(view, "#default-badge-#{second.id}")
    assert Providers.get_provider!(provider.id).default_api_key_id == second.id
  end

  ## Orden (cadena de fallback) --------------------------------------------

  # El listado ES la cadena de fallback: la primera posición es la default del
  # provider, así que mover una key reescribe el orden en el contexto y la
  # default sigue al nuevo head.
  test "mover una key sube y baja el orden y la default sigue a la primera", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider, %{name: "Primera"})
    second = create_key(provider, %{name: "Segunda"})
    third = create_key(provider, %{name: "Tercera"})

    assert Providers.get_provider!(provider.id).default_api_key_id == first.id

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#default-badge-#{first.id}")

    view |> element("#keys-move-up-#{second.id}") |> render_click()

    assert key_ids(provider) == [second.id, first.id, third.id]
    assert Providers.get_provider!(provider.id).default_api_key_id == second.id
    assert has_element?(view, "#default-badge-#{second.id}")
    refute has_element?(view, "#default-badge-#{first.id}")

    view |> element("#keys-move-down-#{second.id}") |> render_click()

    assert key_ids(provider) == [first.id, second.id, third.id]
    assert Providers.get_provider!(provider.id).default_api_key_id == first.id
    assert has_element?(view, "#default-badge-#{first.id}")
  end

  test "las filas se pintan en el orden de la cadena", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider, %{name: "Primera"})
    second = create_key(provider, %{name: "Segunda"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    view |> element("#keys-move-up-#{second.id}") |> render_click()

    html = render(view)

    assert position_of(html, "credential-#{second.id}") <
             position_of(html, "credential-#{first.id}")
  end

  # Los extremos no tienen vecino: el botón queda deshabilitado y un evento
  # forjado en el borde no escribe nada.
  test "los extremos no se mueven: primera no sube, última no baja", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider)
    middle = create_key(provider)
    last = create_key(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#keys-move-up-#{first.id}[disabled]")
    refute has_element?(view, "#keys-move-down-#{first.id}[disabled]")
    refute has_element?(view, "#keys-move-up-#{middle.id}[disabled]")
    refute has_element?(view, "#keys-move-down-#{middle.id}[disabled]")
    assert has_element?(view, "#keys-move-down-#{last.id}[disabled]")
    refute has_element?(view, "#keys-move-up-#{last.id}[disabled]")

    html = render_click(view, "keys_move", %{"id" => first.id, "direction" => "up"})

    assert key_ids(provider) == [first.id, middle.id, last.id]
    refute html =~ "No se pudo mover"
  end

  test "disabling and enabling a key from the tab", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{status: "active"})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    html = view |> element("#toggle-credential-btn-#{key.id}") |> render_click()
    assert html =~ "desactivada"
    assert Providers.get_api_key!(key.id).status == "disabled"

    html = view |> element("#toggle-credential-btn-#{key.id}") |> render_click()
    assert html =~ "activada"
    assert Providers.get_api_key!(key.id).status == "active"
  end

  test "a key in error is reactivated, not toggled", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{status: "error"})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    refute has_element?(view, "#toggle-credential-btn-#{key.id}")
    assert has_element?(view, "#reactivate-credential-#{key.id}")

    html = view |> element("#reactivate-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial reactivada."
    assert Providers.get_api_key!(key.id).status == "active"
  end

  test "resetting the circuit breaker from the tab", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider)
    open_breaker(key)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#reset-breaker-#{key.id}")

    html = view |> element("#reset-breaker-#{key.id}") |> render_click()

    assert html =~ "Circuit breaker reseteado."
    assert Tokengate.Routing.CircuitBreakerManager.status(key.id) == :closed
    refute has_element?(view, "#reset-breaker-#{key.id}")
  end

  test "deleting a key from the tab updates the list and the nav counter", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider)
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#detail-nav-keys", "1")

    html = view |> element("#delete-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial eliminada."
    refute has_element?(view, "#credential-#{key.id}")
    assert has_element?(view, "#keys-empty")
    refute Providers.get_api_key(key.id)
    assert has_element?(view, "#detail-nav-keys", "0")
  end

  ## ?new=1 -----------------------------------------------------------------

  # `?new=1` es el flujo de activación de un provider del catálogo: el tab
  # abre el alta directo.
  test "?new=1 opens the alta modal", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    {:ok, view, _html} = live(conn, keys_path(provider) <> "?new=1")

    assert has_element?(view, "#credential-form")

    assert has_element?(
             view,
             "#credential-form input[name='credential[provider_id]'][value='#{provider.id}']"
           )
  end

  # Cambiar de tab tira el alta a medias; volver ya no la reabre (el flag se
  # consumió al navegar).
  test "switching tabs closes the credential form", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    {:ok, view, _html} = live(conn, keys_path(provider) <> "?new=1")
    assert has_element?(view, "#credential-form")

    view |> render_patch(detail_path(provider))
    refute has_element?(view, "#credential-form")

    view |> render_patch(keys_path(provider))
    refute has_element?(view, "#credential-form")
  end

  ## Guards ----------------------------------------------------------------

  test "a key of another provider is not touched from the tab", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    foreign = create_key(other, %{name: "Ajena"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    for event <- ~w(keys_edit keys_toggle keys_reactivate keys_reset_breaker keys_delete) do
      html = render_click(view, event, %{"id" => foreign.id})
      assert html =~ "Esta API key no pertenece a este proveedor."
    end

    # Mover una key ajena tampoco la toca (ni reordena la cadena del provider).
    html = render_click(view, "keys_move", %{"id" => foreign.id, "direction" => "up"})
    assert html =~ "Esta API key no pertenece a este proveedor."

    assert has_element?(view, "#keys-empty")
    refute has_element?(view, "#credential-form")

    unchanged = Providers.get_api_key!(foreign.id)
    assert unchanged.status == "active"
    assert unchanged.name == "Ajena"
  end

  test "non-UUID or missing ids do not kill the tab", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción"})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    for bad_id <- ["no-es-un-uuid", Ecto.UUID.generate()] do
      for event <- ~w(keys_edit keys_toggle keys_reactivate keys_reset_breaker keys_delete) do
        html = render_click(view, event, %{"id" => bad_id})
        assert html =~ "Esta API key no pertenece a este proveedor."
      end

      html = render_click(view, "keys_move", %{"id" => bad_id, "direction" => "down"})
      assert html =~ "Esta API key no pertenece a este proveedor."
    end

    assert has_element?(view, "#credential-#{key.id}", "Producción")
    assert Providers.get_api_key!(key.id).name == "Producción"
  end

  # Cada fila dice qué modelos sirve la key: el pool explícito y los que la
  # heredan como default. Es lo que explica el flash del borrado.
  test "cada key lista los modelos que sirve", %{conn: conn} do
    provider = create_provider()
    default_key = create_key(provider, %{name: "Default"})
    pool_key = create_key(provider, %{name: "Pool"})
    {:ok, _provider} = Providers.set_default_api_key(provider, default_key)

    {:ok, _inherited} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "inherited-model",
        model_type: "llm"
      })

    {:ok, _pooled} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "pooled-model",
          model_type: "llm",
          use_default_api_key: false
        },
        [pool_key.id]
      )

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    assert has_element?(view, "#credential-usage-#{default_key.id}", "inherited-model")
    refute has_element?(view, "#credential-usage-#{default_key.id}", "pooled-model")
    assert has_element?(view, "#credential-usage-#{pool_key.id}", "pooled-model")
  end

  # Borrar una key que una oferta monta deja esa oferta sin lane: el contexto
  # la desactiva y el flash lo dice, para que el operador no lo descubra después.
  test "borrar una key avisa cuando deja una oferta sin keys y la desactiva", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Mounted"})

    {:ok, offer} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "gpt-4o-mini",
          model_type: "llm",
          use_default_api_key: false
        },
        [key.id]
      )

    assert offer.enabled

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    html = view |> element("#delete-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial eliminada."
    assert html =~ "quedó sin keys"
    assert has_element?(view, "#keys-empty")

    refute Providers.get_api_key(key.id)
    refute Providers.get_provider_model!(offer.id).enabled
    assert Providers.effective_api_keys(Providers.get_provider_model!(offer.id)) == []
  end

  # Un submit de edición forjado no mueve el ciclo de vida ni re-parenta la
  # credencial: solo el alias (y el secreto, si se teclea uno nuevo) son del
  # operador.
  test "un status o provider_id forjados en la edición se ignoran", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    key = create_key(provider, %{name: "Producción", status: "disabled"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, keys_path(provider))

    view |> element("#edit-credential-#{key.id}") |> render_click()

    html =
      render_submit(view, "keys_save", %{
        "credential" => %{
          "name" => "Staging",
          "api_key_encrypted" => "",
          "provider_id" => other.id,
          "status" => "active",
          "error_reason" => "unauthorized"
        }
      })

    assert html =~ "Credencial actualizada."

    updated = Providers.get_api_key!(key.id)
    assert updated.name == "Staging"
    assert updated.status == "disabled"
    assert updated.provider_id == provider.id
    assert is_nil(updated.error_reason)
    assert updated.api_key_encrypted == key.api_key_encrypted
  end
end
