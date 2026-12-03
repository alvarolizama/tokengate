defmodule TokengateWeb.ProviderDrawerTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Providers.ProviderLimits
  alias Tokengate.Providers.ProviderPaths

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-drawer-#{u}@example.com",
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
        email: "user-drawer-#{u}@example.com",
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

  # Un builtin se siembra como lo hace CatalogSync: cambio directo, sin el
  # changeset de operador que bloquea la identidad.
  defp create_builtin do
    u = unique()

    {:ok, builtin} =
      %Providers.Provider{}
      |> Ecto.Changeset.change(
        key: "catalog-drawer-#{u}",
        name: "Catalog Drawer #{u}",
        base_url: "https://catalog-#{u}.example.com/v1",
        source: "builtin",
        dialect: "openai",
        capabilities: ["llm"],
        status: "active"
      )
      |> Tokengate.Repo.insert()

    {:ok, _cred} =
      Providers.create_api_key(%{
        provider_id: builtin.id,
        name: "Producción",
        api_key_encrypted: "«redacted:sk-…»",
        status: "active"
      })

    builtin
  end

  defp drawer_path(provider, tab \\ "general") do
    "/catalog/providers?provider=#{provider.id}&tab=#{tab}"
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

  defp create_offer(provider, attrs) do
    {:ok, provider_model} =
      Providers.create_provider_model(
        Map.merge(
          %{
            provider_id: provider.id,
            upstream_model: "model-#{unique()}",
            model_type: "llm"
          },
          attrs
        )
      )

    provider_model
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

  ## Apertura y URL ---------------------------------------------------------

  # El nombre de la fila ES la entrada: un patch deja la URL compartible y no
  # pierde la lista (ni su scroll) detrás del panel.
  test "el nombre del provider abre el drawer en General", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/providers")

    refute has_element?(view, "#provider-drawer")

    view |> element("#provider-open-#{provider.id}") |> render_click()

    assert_patch(view, drawer_path(provider))
    assert has_element?(view, "#provider-drawer")
    assert has_element?(view, "#drawer-tab-panel-general")
    assert has_element?(view, "#drawer-provider-name", provider.name)
    assert has_element?(view, "#drawer-tab-general[aria-current='page']")
    # La lista sigue detrás del panel.
    assert has_element?(view, "#providers-#{provider.id}")
  end

  # La URL es la fuente de verdad: entrar directo abre el drawer en el tab
  # pedido, sin pasar por la tabla.
  test "entrar directo a la URL abre el drawer en su tab", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, drawer_path(provider, "general"))

    assert html =~ provider.name
    assert has_element?(view, "#provider-drawer")
    assert has_element?(view, "#drawer-tab-panel-general")
    assert has_element?(view, "#drawer-tab-general[aria-current='page']")

    # Un tab desconocido cae en general en vez de romper el panel.
    view |> render_patch(drawer_path(provider, "no-existe"))
    assert has_element?(view, "#drawer-tab-panel-general")

    # Sin `provider` la URL es la lista: el drawer no existe.
    view |> render_patch("/catalog/providers")
    refute has_element?(view, "#provider-drawer")
  end

  # Los demás query params de la lista viajan con el drawer: abrirlo, cambiar de
  # tab o cerrarlo nunca los tira.
  test "abrir y cerrar conservan el resto de query params", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, "/catalog/providers?q=alpha&status=active")

    view |> element("#provider-open-#{provider.id}") |> render_click()

    assert_patch(
      view,
      "/catalog/providers?provider=#{provider.id}&q=alpha&status=active&tab=general"
    )

    view |> element("#drawer-close") |> render_click()
    assert_patch(view, "/catalog/providers?q=alpha&status=active")
    refute has_element?(view, "#provider-drawer")
  end

  ## Cierre -----------------------------------------------------------------

  test "el drawer cierra con el botón, Escape y click-away", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider))

    # ✕ propio, Escape (window keydown) y el overlay atenuado.
    assert has_element?(view, "#drawer-close[phx-click='close_drawer']")

    assert has_element?(
             view,
             "#provider-drawer[phx-window-keydown='close_drawer'][phx-key='Escape']"
           )

    assert has_element?(view, "#provider-drawer-overlay[phx-click='close_drawer']")

    view |> element("#drawer-close") |> render_click()

    assert_patch(view, "/catalog/providers")
    refute has_element?(view, "#provider-drawer")
    refute has_element?(view, "#provider-drawer-overlay")
    assert has_element?(view, "#providers-#{provider.id}")
  end

  ## Tabs -------------------------------------------------------------------

  test "los tabs son links patch y cada uno tiene su panel", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider))

    assert has_element?(
             view,
             "a#drawer-tab-general[href='#{drawer_path(provider, "general")}']"
           )

    assert has_element?(view, "a#drawer-tab-keys[href='#{drawer_path(provider, "keys")}']")

    assert has_element?(
             view,
             "a#drawer-tab-models[href='#{drawer_path(provider, "models")}']"
           )

    # API Keys: el tab monta la sección compartida (la misma de la página vieja).
    view |> render_patch(drawer_path(provider, "keys"))
    assert has_element?(view, "#drawer-tab-panel-keys")
    assert has_element?(view, "#drawer-tab-keys[aria-current='page']")
    refute has_element?(view, "#drawer-tab-panel-general")
    assert has_element?(view, "#keys-panel-#{provider.id}")
    assert has_element?(view, "#drawer-new-credential-#{provider.id}")

    # Modelos: el tab monta la sección compartida (la misma de la página vieja),
    # con su alta y su lista dentro del panel.
    view |> render_patch(drawer_path(provider, "models"))
    assert has_element?(view, "#drawer-tab-panel-models")
    assert has_element?(view, "#drawer-tab-models[aria-current='page']")
    assert has_element?(view, "#provider-models-section-#{provider.id}")
    assert has_element?(view, "#drawer-new-model-#{provider.id}")
    refute has_element?(view, "#drawer-tab-panel-keys")

    # Y de vuelta a General con los dos forms.
    view |> render_patch(drawer_path(provider, "general"))
    assert has_element?(view, "#drawer-provider-form")
    assert has_element?(view, "#drawer-paths-form")
  end

  ## General: límites ------------------------------------------------------

  test "guardar los límites desde el drawer los persiste", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider))

    html =
      view
      |> form("#drawer-provider-form",
        provider: %{max_rpm: "120", max_concurrent: "8", receive_timeout_ms: "90000"}
      )
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.max_rpm == 120
    assert reloaded.max_concurrent == 8
    assert reloaded.receive_timeout_ms == 90_000

    # El drawer sigue abierto y el form muestra lo guardado.
    assert has_element?(view, "#provider-drawer")

    assert has_element?(
             view,
             "#drawer-provider-form input[name='provider[max_rpm]'][value='120']"
           )
  end

  # Un límite inválido no se guarda y el drawer se queda con el error a la vista
  # (max_rpm = 0 no es "sin límite": eso es vacío).
  test "un límite inválido se rechaza sin cerrar el drawer", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider))

    html = view |> form("#drawer-provider-form", provider: %{max_rpm: "0"}) |> render_submit()

    refute html =~ "Proveedor actualizado."
    assert has_element?(view, "#drawer-provider-form")
    assert has_element?(view, "#drawer-provider-form .text-error", "debe ser mayor a 0")
    assert Providers.get_provider!(provider.id).max_rpm == nil
  end

  ## General: paths --------------------------------------------------------

  test "guardar los paths por servicio desde el drawer", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider))

    # Un input por servicio, vacío = hereda; el placeholder dice qué heredaría.
    for service <- ProviderPaths.services() do
      assert has_element?(
               view,
               "#drawer-paths-form input[name='paths[#{service.key}]'][value='']"
             )

      assert has_element?(
               view,
               "#drawer-paths-form input[name='paths[#{service.key}]'][placeholder='#{service.default}']"
             )
    end

    html =
      view
      |> form("#drawer-paths-form", paths: %{chat: "/v1/chat", image: "/v1/images"})
      |> render_submit()

    assert html =~ "Paths actualizados (2 overrides)."

    assert Providers.get_provider!(provider.id).path_overrides == %{
             "chat" => "/v1/chat",
             "image" => "/v1/images"
           }

    assert has_element?(view, "#drawer-paths-form input[name='paths[chat]'][value='/v1/chat']")
  end

  ## General: builtins -----------------------------------------------------

  # La identidad de un builtin es del catálogo: se ve, no se edita. Los límites
  # y los paths sí son del operador.
  test "un builtin se abre con la identidad read-only y límites editables", %{conn: conn} do
    builtin = create_builtin()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(builtin))

    assert has_element?(view, "#drawer-provider-form input[name='provider[name]'][disabled]")
    assert has_element?(view, "#drawer-provider-form input[name='provider[base_url]'][disabled]")
    refute has_element?(view, "#drawer-provider-form input[name='provider[max_rpm]'][disabled]")
    assert has_element?(view, "#drawer-identity-readonly")
    # Las capabilities las fija el catálogo: su grupo no se pinta.
    refute has_element?(view, "#drawer-provider-capabilities")
    # El header lleva la identidad del catálogo (key) y su link de docs.
    assert has_element?(view, "#drawer-provider-key", builtin.key)

    html =
      view
      |> form("#drawer-provider-form", provider: %{max_rpm: "45"})
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(builtin.id)
    assert reloaded.max_rpm == 45
    assert reloaded.name == builtin.name
    assert reloaded.base_url == builtin.base_url
    assert reloaded.capabilities == ["llm"]

    # Y sus paths también se pueden sobrescribir desde el mismo tab.
    html =
      view
      |> form("#drawer-paths-form", paths: %{image: "/v1/images"})
      |> render_submit()

    assert html =~ "Paths actualizados (1 override)."
    assert Providers.get_provider!(builtin.id).path_overrides == %{"image" => "/v1/images"}
  end

  ## API Keys: el CRUD completo vive en el drawer ---------------------------

  # El tab monta la MISMA sección que la página vieja: lista, alta, edición,
  # default, toggle, reactivación, reset del breaker y borrado sin salir del
  # panel.
  test "el tab API Keys lista las keys del provider, enmascaradas", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    key = create_key(provider, %{name: "Producción"})
    foreign = create_key(other, %{name: "Ajena"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#drawer-tab-panel-keys")
    assert has_element?(view, "ul#keys-table")
    assert has_element?(view, "#credential-#{key.id}", "Producción")
    # La key se muestra enmascarada, nunca completa.
    assert has_element?(view, "#credential-#{key.id}", "••••••abcd")
    refute render(view) =~ "sk-test-abcd"
    refute has_element?(view, "#credential-#{foreign.id}")
    # El botón de alta y el contador del tab siguen a la vista.
    assert has_element?(view, "#drawer-new-credential-#{provider.id}")
    assert has_element?(view, "#provider-keys-#{provider.id}", "1")
  end

  test "un provider sin keys muestra el estado vacío en el drawer", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#keys-empty")
    refute has_element?(view, "ul#keys-table")
  end

  test "el alta desde el drawer crea la key y actualiza los contadores", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#provider-keys-#{provider.id}", "0")

    view |> element("#drawer-new-credential-#{provider.id}") |> render_click()
    assert has_element?(view, "#credential-form")
    # Con el modal de la credencial abierto, Escape cierra el modal — no el panel.
    refute has_element?(view, "#provider-drawer[phx-window-keydown]")

    assert has_element?(
             view,
             "#credential-form input[name='credential[provider_id]'][value='#{provider.id}']"
           )

    html =
      view
      |> form("#credential-form",
        credential: %{name: "Producción", api_key_encrypted: "sk-drawer-wxyz"}
      )
      |> render_submit()

    assert html =~ "Credencial creada."

    # El drawer sigue abierto, el modal se cerró y la lista ya tiene la key.
    assert has_element?(view, "#provider-drawer")
    refute has_element?(view, "#credential-form")

    [key] = Providers.list_api_keys_for_provider(provider.id)
    assert key.name == "Producción"
    assert has_element?(view, "#credential-#{key.id}", "Producción")

    # El contador de la tabla (detrás del panel) ya cuenta la key nueva.
    assert has_element?(view, "#provider-keys-#{provider.id}", "1")
  end

  test "la edición del alias desde el drawer conserva el secreto", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción", api_key_encrypted: "sk-keep-1234"})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    view |> element("#edit-credential-#{key.id}") |> render_click()
    assert has_element?(view, "#credential-form")
    # El secreto guardado nunca vuelve al DOM.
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

  test "marcar el default desde el drawer", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider)
    second = create_key(provider)
    {:ok, _provider} = Providers.set_default_api_key(provider, first)

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#default-badge-#{first.id}")
    refute has_element?(view, "#set-default-#{first.id}")

    html = view |> element("#set-default-#{second.id}") |> render_click()

    assert html =~ "default"
    assert has_element?(view, "#default-badge-#{second.id}")
    refute has_element?(view, "#set-default-#{second.id}")
    assert Providers.get_provider!(provider.id).default_api_key_id == second.id
  end

  test "desactivar y reactivar una key desde el drawer", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{status: "active"})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    html = view |> element("#toggle-credential-btn-#{key.id}") |> render_click()
    assert html =~ "desactivada"
    assert Providers.get_api_key!(key.id).status == "disabled"

    html = view |> element("#toggle-credential-btn-#{key.id}") |> render_click()
    assert html =~ "activada"
    assert Providers.get_api_key!(key.id).status == "active"
  end

  test "una key en error se reactiva desde el drawer, no se togglea", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{status: "error"})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    refute has_element?(view, "#toggle-credential-btn-#{key.id}")
    assert has_element?(view, "#reactivate-credential-#{key.id}")

    html = view |> element("#reactivate-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial reactivada."
    assert Providers.get_api_key!(key.id).status == "active"
  end

  test "el reset del circuit breaker desde el drawer", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider)
    open_breaker(key)

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#reset-breaker-#{key.id}")
    # La salud de la fila del provider también refleja el breaker abierto.
    assert has_element?(view, "#provider-breaker-#{provider.id}")

    html = view |> element("#reset-breaker-#{key.id}") |> render_click()

    assert html =~ "Circuit breaker reseteado."
    assert Tokengate.Routing.CircuitBreakerManager.status(key.id) == :closed
    refute has_element?(view, "#reset-breaker-#{key.id}")
    # Los contadores/salud de la tabla se refrescaron con el reset.
    refute has_element?(view, "#provider-breaker-#{provider.id}")
  end

  test "borrar una key desde el drawer", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider)
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    assert has_element?(view, "#provider-keys-#{provider.id}", "1")

    html = view |> element("#delete-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial eliminada."
    refute has_element?(view, "#credential-#{key.id}")
    assert has_element?(view, "#keys-empty")
    refute Providers.get_api_key(key.id)
    assert has_element?(view, "#provider-keys-#{provider.id}", "0")
  end

  # `?new=1` es el mismo contrato que en la página vieja: llegar al drawer con
  # la alta abierta. El flag se consume: cambiar de tab la cierra y volver ya no
  # la reabre.
  test "?new=1 abre el alta en el drawer y se consume al cambiar de tab", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)

    {:ok, view, _html} =
      live(conn, "/catalog/providers?provider=#{provider.id}&tab=keys&new=1")

    assert has_element?(view, "#provider-drawer")
    assert has_element?(view, "#credential-form")

    assert has_element?(
             view,
             "#credential-form input[name='credential[provider_id]'][value='#{provider.id}']"
           )

    view |> render_patch(drawer_path(provider, "general"))
    refute has_element?(view, "#credential-form")

    view |> render_patch(drawer_path(provider, "keys"))
    refute has_element?(view, "#credential-form")
  end

  # La sección resuelve cada id contra el provider del drawer: una key ajena no
  # se toca (ningún evento) y el panel sobrevive.
  test "una key de otro provider no se toca desde el drawer", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    foreign = create_key(other, %{name: "Ajena"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    for event <- ~w(keys_edit keys_toggle keys_reactivate keys_reset_breaker keys_delete) do
      html = render_click(view, event, %{"id" => foreign.id})
      assert html =~ "Esta API key no pertenece a este proveedor."
    end

    assert has_element?(view, "#provider-drawer")
    assert has_element?(view, "#keys-empty")
    refute has_element?(view, "#credential-form")

    unchanged = Providers.get_api_key!(foreign.id)
    assert unchanged.status == "active"
    assert unchanged.name == "Ajena"
  end

  # Un id que no es UUID (CastError) y uno que no existe (NoResultsError) son
  # la misma respuesta: un flash y el panel intacto.
  test "ids que no son UUID o no existen no matan el panel", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    for bad_id <- ["no-es-un-uuid", Ecto.UUID.generate()] do
      for event <- ~w(keys_edit keys_toggle keys_reactivate keys_reset_breaker keys_delete) do
        html = render_click(view, event, %{"id" => bad_id})
        assert html =~ "Esta API key no pertenece a este proveedor."
      end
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

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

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

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    html = view |> element("#delete-credential-#{key.id}") |> render_click()

    assert html =~ "Credencial eliminada."
    assert html =~ "quedó sin keys"
    assert has_element?(view, "#keys-empty")

    refute Providers.get_api_key(key.id)
    refute Providers.get_provider_model!(offer.id).enabled
    assert Providers.effective_api_keys(Providers.get_provider_model!(offer.id)) == []
  end

  # El alta toma el provider del drawer: el campo oculto es del cliente y no
  # puede desviar el secreto a otro provider.
  test "el alta asigna la key al provider del drawer, no al campo del form", %{conn: conn} do
    provider = create_provider()
    other = create_provider()

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

    view |> element("#drawer-new-credential-#{provider.id}") |> render_click()

    # Un submit forjado: el payload nombra al OTRO provider.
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

  # Un submit de edición forjado no mueve el ciclo de vida ni re-parenta la
  # credencial: solo el alias (y el secreto, si se teclea uno nuevo) son del
  # operador.
  test "un status o provider_id forjados en la edición se ignoran", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    key = create_key(provider, %{name: "Producción", status: "disabled"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "keys"))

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

  ## Modelos: el CRUD completo vive en el drawer -----------------------------

  # El tab Modelos monta la MISMA sección que la página vieja: lista, alta y
  # edición (con el picker del catálogo upstream), pricing, pool ordenado de
  # keys, toggle y borrado, todo sin salir de `/catalog/providers`.
  test "el tab Modelos lista las offers del provider y el contador de la tabla", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    offer = create_offer(provider, %{upstream_model: "gpt-4o-mini", display_name: "Mini"})
    foreign = create_offer(other, %{upstream_model: "ajeno"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#drawer-tab-panel-models")
    assert has_element?(view, "#provider-models-section-#{provider.id}")
    assert has_element?(view, "#provider-model-#{offer.id}", "gpt-4o-mini")
    assert has_element?(view, "#provider-model-#{offer.id}", "Mini")
    assert has_element?(view, "#provider-model-status-#{offer.id}")
    # La oferta de otro provider no aparece: la sección es de ESTE provider.
    refute has_element?(view, "#provider-model-#{foreign.id}")
    # El contador del tab y el de la fila de la tabla (detrás del panel).
    assert has_element?(view, "#drawer-models-count", "1")
    assert has_element?(view, "#provider-models-#{provider.id}", "1")
  end

  test "un provider sin offers muestra el estado vacío en el drawer", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#provider-models-empty")
    refute has_element?(view, "ul#provider-models")
  end

  test "el alta desde el drawer crea la offer y refresca el contador de modelos", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#provider-models-#{provider.id}", "0")

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()
    assert has_element?(view, "#provider-model-modal")
    assert has_element?(view, "#provider-model-form")
    assert has_element?(view, "#pm-model-type option[value='llm']")
    # Con el modal del modelo abierto, Escape cierra el modal — no el panel.
    refute has_element?(view, "#provider-drawer[phx-window-keydown]")

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{upstream_model: "gpt-4o-mini", display_name: "Mini", model_type: "llm"}
      )
      |> render_submit()

    assert html =~ "Modelo guardado."

    [offer] = Providers.list_provider_models(provider.id)
    assert offer.upstream_model == "gpt-4o-mini"
    assert offer.use_default_api_key
    assert offer.enabled

    # El modal se cerró, el drawer sigue abierto y la lista ya lo tiene.
    refute has_element?(view, "#provider-model-form")
    assert has_element?(view, "#provider-drawer")
    assert has_element?(view, "#provider-model-#{offer.id}", "gpt-4o-mini")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "Default: Default")
    # El contador de la tabla (detrás del panel) ya cuenta la oferta nueva.
    assert has_element?(view, "#provider-models-#{provider.id}", "1")
    assert has_element?(view, "#drawer-models-count", "1")
  end

  test "la edición desde el drawer guarda el form y el picker rellena el id", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    offer = create_offer(provider, %{upstream_model: "old-model", display_name: "Viejo"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#edit-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#provider-model-form")
    assert has_element?(view, "#provider_model_upstream_model[value='old-model']")
    assert has_element?(view, "#discover-provider-models-btn")

    # El chip del discover solo escribe el id en el form: es el picker.
    render_click(view, "pm_pick_discovered", %{"model" => "upstream/chosen"})
    assert has_element?(view, "#provider_model_upstream_model[value='upstream/chosen']")

    # El picker no guarda por sí solo: el submit sí.
    assert Providers.get_provider_model!(offer.id).upstream_model == "old-model"

    html =
      view
      |> form("#provider-model-form", provider_model: %{display_name: "Renombrado"})
      |> render_submit()

    assert html =~ "Modelo guardado."

    updated = Providers.get_provider_model!(offer.id)
    assert updated.upstream_model == "upstream/chosen"
    assert updated.display_name == "Renombrado"
    assert has_element?(view, "#provider-model-#{offer.id}", "upstream/chosen")
  end

  test "el pool ordenado de keys y el pricing se guardan desde el drawer", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100})
    key_a = create_key(provider, %{name: "Key A"})
    key_b = create_key(provider, %{name: "Key B"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()

    # Sin la default, la oferta monta su pool ordenado.
    view
    |> form("#provider-model-form",
      provider_model: %{upstream_model: "pooled-model", use_default_api_key: "false"}
    )
    |> render_change()

    assert has_element?(view, "#pm-zero-keys-alert")

    view |> element("#pm-add-key-#{key_a.id}") |> render_click()
    view |> element("#pm-add-key-#{key_b.id}") |> render_click()

    # B sube por encima de A: el orden del pool es el orden de rotación.
    view |> element("#pm-key-up-#{key_b.id}") |> render_click()
    assert has_element?(view, "#pm-key-pool li:nth-of-type(1)", "Key B")

    # Quitar y volver a agregar reordena el pool igual que en la página.
    view |> element("#pm-key-remove-#{key_a.id}") |> render_click()
    refute has_element?(view, "#pm-key-row-#{key_a.id}")

    view |> element("#pm-add-key-#{key_a.id}") |> render_click()
    assert has_element?(view, "#pm-key-pool li:nth-of-type(2)", "Key A")

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{input_cost_per_million: "0.15", output_cost_per_million: "0.6"}
      )
      |> render_submit()

    assert html =~ "Modelo guardado."

    [offer] = Providers.list_provider_models(provider.id)
    refute offer.use_default_api_key

    positions =
      offer.api_key_links |> Enum.sort_by(& &1.position) |> Enum.map(& &1.api_key_id)

    assert positions == [key_b.id, key_a.id]
    assert Decimal.equal?(offer.input_cost_per_million, Decimal.new("0.15"))
    assert Decimal.equal?(offer.output_cost_per_million, Decimal.new("0.6"))

    # La tarifa se ve en la fila compacta y el pool en el orden guardado.
    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "1M in 0.15")
    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "out 0.6")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "1. Key B")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "2. Key A")
  end

  test "toggle y borrado de una offer desde el drawer", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    offer = create_offer(provider, %{upstream_model: "toggle-me"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    html = view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert html =~ "Modelo desactivado."
    refute Providers.get_provider_model!(offer.id).enabled
    assert has_element?(view, "#provider-model-status-#{offer.id}", "Desactivado")

    html = view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert html =~ "Modelo activado."
    assert Providers.get_provider_model!(offer.id).enabled

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#delete-provider-model-modal")
    assert has_element?(view, "#delete-provider-model-target", "toggle-me")
    # Igual que el alta: el Escape pertenece al modal de borrado.
    refute has_element?(view, "#provider-drawer[phx-window-keydown]")

    view |> element("#cancel-delete-provider-model") |> render_click()
    refute has_element?(view, "#delete-provider-model-modal")
    assert Providers.get_provider_model(offer.id)

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "Modelo eliminado."
    refute has_element?(view, "#provider-model-#{offer.id}")
    assert has_element?(view, "#provider-models-empty")
    refute Providers.get_provider_model(offer.id)
    # Y el contador de la tabla vuelve a cero.
    assert has_element?(view, "#provider-models-#{provider.id}", "0")
  end

  # El form del modelo es del tab: cambiar de tab lo tira (igual que el alta de
  # la credencial), así que volver no encuentra un modal que quedó a medias.
  test "cambiar de tab cierra el form del modelo", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()
    assert has_element?(view, "#provider-model-form")

    view |> render_patch(drawer_path(provider, "keys"))
    refute has_element?(view, "#provider-model-form")

    view |> render_patch(drawer_path(provider, "models"))
    refute has_element?(view, "#provider-model-form")
  end

  # La sección resuelve cada id contra el provider del drawer: una offer ajena
  # no se toca y el panel sobrevive.
  test "una offer de otro provider no se toca desde el drawer", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    foreign = create_offer(other, %{upstream_model: "ajena"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    html = render_click(view, "pm_toggle", %{"id" => foreign.id})

    assert html =~ "Este modelo no pertenece a este proveedor."
    assert has_element?(view, "#provider-drawer")
    assert Providers.get_provider_model!(foreign.id).upstream_model == "ajena"
  end

  # El discover es una llamada autenticada al upstream: los dos caminos que se
  # pueden probar sin red son "no hay key" y "la llamada falla".
  test "el discover del drawer pide una key y no rompe el panel", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()
    html = view |> element("#discover-provider-models-btn") |> render_click()

    assert html =~ "Agrega primero una API key a este proveedor"
    assert has_element?(view, "#provider-model-form")
    assert Process.alive?(view.pid)
  end

  test "un discover fallido se reporta sin cerrar el drawer", %{conn: conn} do
    provider = create_provider(%{base_url: "http://127.0.0.1:1/v1"})
    create_key(provider)

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()
    html = view |> element("#discover-provider-models-btn") |> render_click()

    assert html =~ "No se pudieron listar los modelos de este proveedor."
    assert has_element?(view, "#provider-drawer")
    assert Process.alive?(view.pid)
  end

  # El lookup de precio de mercado también es async y de red: sin nombre en el
  # upstream avisa en vez de llamar.
  test "el lookup de precio de mercado exige el upstream model", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()

    html = view |> element("#lookup-pm-market-price") |> render_click()
    assert html =~ "Escribe primero el modelo upstream"
  end

  # El select de tipo no ofrece tipos que el proveedor no sirve: la oferta se
  # crea con una capability que sí tiene.
  test "el select de tipo se limita a las capabilities del provider", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding"]})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()

    assert has_element?(view, "#pm-model-type option[value='llm']")
    assert has_element?(view, "#pm-model-type option[value='embedding']")
    refute has_element?(view, "#pm-model-type option[value='image']")
  end

  # Una oferta sin keys se guarda desactivada y el toggle la rechaza hasta que
  # monte al menos una: un lane que no autentica no es un lane.
  test "una oferta sin keys se guarda desactivada y no se reactiva hasta tener una", %{
    conn: conn
  } do
    provider = create_provider()
    key = create_key(provider, %{name: "Only key"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#drawer-new-model-#{provider.id}") |> render_click()

    view
    |> form("#provider-model-form",
      provider_model: %{upstream_model: "keyless", use_default_api_key: "false"}
    )
    |> render_change()

    html = view |> form("#provider-model-form") |> render_submit()
    assert html =~ "Modelo guardado."

    [offer] = Providers.list_provider_models(provider.id)
    refute offer.enabled
    assert Providers.effective_api_keys(offer) == []
    assert has_element?(view, "#provider-model-status-#{offer.id}", "0 llaves")

    html = view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert html =~ "0 llaves: este modelo se volvería a desactivar"
    refute Providers.get_provider_model!(offer.id).enabled

    # Agregar una key es lo que la vuelve servible; el toggle entonces sí.
    view |> element("#edit-pm-#{offer.id}") |> render_click()
    view |> element("#pm-add-key-#{key.id}") |> render_click()
    view |> form("#provider-model-form") |> render_submit()

    refute Providers.get_provider_model!(offer.id).enabled

    view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert Providers.get_provider_model!(offer.id).enabled
  end

  # Los límites de la fila dicen, campo por campo, si el valor es una
  # sobrescritura propia o el heredado del proveedor; los placeholders del form
  # muestran lo que se heredaría.
  test "los límites dicen si el valor es propio o heredado", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100, max_concurrent: 8})
    offer = create_offer(provider, %{upstream_model: "limited", max_rpm: 500})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#provider-model-limits-#{offer.id}", "RPM 500 (propio)")
    assert has_element?(view, "#provider-model-limits-#{offer.id}", "Conc. 8")

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    assert has_element?(view, "#provider_model_max_rpm[value='500']")
    assert has_element?(view, "#provider_model_max_concurrent[placeholder='8']")

    assert has_element?(
             view,
             "#provider_model_receive_timeout_ms[placeholder='#{ProviderLimits.default_receive_timeout_ms()}']"
           )
  end

  # El pricing por tokens son tres tarifas por millón; una oferta por unidad
  # (imagen, audio…) usa unit_cost y no muestra las de tokens.
  test "el pricing por tokens se edita con las tres tarifas", %{conn: conn} do
    provider = create_provider()

    offer =
      create_offer(provider, %{
        upstream_model: "priced",
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: Decimal.new("0.15"),
        output_cost_per_million: Decimal.new("0.60")
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "1M in 0.15")
    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "out 0.6")

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    assert has_element?(view, "#provider_model_input_cost_per_million[value='0.150000']")
    assert has_element?(view, "#provider_model_output_cost_per_million[value='0.600000']")
    assert has_element?(view, "#provider_model_cache_cost_per_million")
    refute has_element?(view, "#provider_model_unit_cost")
  end

  test "una oferta que no es de tokens se tarifa por unidad", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "image"]})

    offer =
      create_offer(provider, %{
        upstream_model: "flux-1",
        model_type: "image",
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04")
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "0.04 / image")

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    assert has_element?(view, "#provider_model_unit_cost[value='0.04']")
    refute has_element?(view, "#provider_model_input_cost_per_million")
  end

  # Los overrides de payload viajan por el form (JSON y listas separadas por
  # coma) y vuelven al estado guardado.
  test "el body extra y las listas de omisión viajan por el form", %{conn: conn} do
    provider = create_provider()

    offer =
      create_offer(provider, %{
        upstream_model: "override-me",
        extra_body: %{"temperature" => 0.2},
        omit_body_fields: ["top_p"],
        omit_headers: ["x-trace"]
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    assert has_element?(view, "#provider_model_extra_body_json", "temperature")
    assert has_element?(view, "#provider_model_omit_body_fields_csv[value='top_p']")
    assert has_element?(view, "#provider_model_omit_headers_csv[value='x-trace']")

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{
          extra_body_json: ~s({"presence_penalty": 0.1}),
          omit_body_fields_csv: "top_p, temperature",
          omit_headers_csv: "x-trace, x-extra"
        }
      )
      |> render_submit()

    assert html =~ "Modelo guardado."

    updated = Providers.get_provider_model!(offer.id)
    assert updated.extra_body == %{"presence_penalty" => 0.1}
    assert Enum.sort(updated.omit_body_fields) == ["temperature", "top_p"]
    assert Enum.sort(updated.omit_headers) == ["x-extra", "x-trace"]
  end

  # Una oferta que una ruta monta no se puede borrar: primero se quita la ruta.
  test "una oferta montada por una ruta no se puede borrar", %{conn: conn} do
    provider = create_provider()

    {:ok, model_} = Providers.create_model(%{name: "alias-#{unique()}", context_window: 8_000})
    offer = create_offer(provider, %{upstream_model: "routed"})

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model_.id,
        provider_model_id: offer.id,
        priority: 1
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, drawer_path(provider, "models"))

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#delete-provider-model-modal")

    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "No se puede eliminar: una ruta de modelo aún usa esta oferta."
    assert has_element?(view, "#provider-model-#{offer.id}")
    assert Providers.get_provider_model(offer.id)
  end

  ## Guards -----------------------------------------------------------------

  # Una URL compartida a un provider que ya no existe no puede dejar un panel
  # muerto: flash y la lista limpia.
  test "un provider inexistente en la URL no abre el drawer", %{conn: conn} do
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)

    {:ok, view, html} =
      live(conn, "/catalog/providers?provider=#{Ecto.UUID.generate()}&tab=general")

    assert html =~ "El proveedor ya no existe."
    refute has_element?(view, "#provider-drawer")
    # La lista vacía (el único provider era el de la URL) sigue en su lugar.
    assert has_element?(view, "#providers-empty")
  end

  # El router ya deja fuera a un no-admin, y el attach_hook de la LiveView
  # haltea cualquier evento aunque llegue por el socket: el drawer no es una
  # puerta trasera a la configuración.
  test "un no-admin no llega al drawer", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, drawer_path(provider))
  end

  test "sin sesión la URL del drawer manda al login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, drawer_path(provider))
  end
end
