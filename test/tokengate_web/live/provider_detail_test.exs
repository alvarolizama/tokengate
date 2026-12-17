defmodule TokengateWeb.ProviderDetailTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Logs.Inflight
  alias Tokengate.Providers.{ProviderLimits, ProviderPaths}

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-detail-#{u}@example.com",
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
        email: "user-detail-#{u}@example.com",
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

  # A catalog provider's decisions wire is code; a CUSTOM row declares it with
  # the decisions path, so the form says what /systemone means.
  test "a custom provider's decisions path explains the System One wire", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    provider = create_provider(%{capabilities: ["llm", "decision"]})

    {:ok, view, _html} = live(conn, detail_path(provider))

    assert render(element(view, "#detail-paths")) =~ "/systemone"
  end

  # La fila puede declarar el wire EXPLÍCITAMENTE (providers.decisions_shape):
  # gana sobre el código del catálogo y sobre la inferencia por path.
  test "un custom declara el wire de decisiones con el selector", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    provider = create_provider(%{capabilities: ["llm", "decision"]})

    {:ok, view, _html} = live(conn, detail_path(provider))
    assert has_element?(view, "#detail-decisions-shape select")

    html =
      view
      |> form("#detail-provider-form", provider: %{decisions_shape: "systemone"})
      |> render_submit()

    assert html =~ "Proveedor actualizado."
    assert Providers.get_provider!(provider.id).decisions_shape == "systemone"
  end

  # Donde el catálogo decide el wire (una entrada de personalización para la
  # key), el selector mentiría: no se pinta.
  test "un builtin con entrada de catálogo no muestra el selector", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)

    # `typesafe` declara su wire en código (@customizations); el sync de
    # arranque ya la materializó fuera del sandbox, así que se BALA esa fila
    # (o se siembra como lo hace CatalogSync si esta partición no la tiene).
    builtin =
      Repo.get_by(Providers.Provider, key: "typesafe") ||
        %Providers.Provider{}
        |> Ecto.Changeset.change(
          key: "typesafe",
          name: "TypeSafe",
          base_url: "https://api.typesafe.ai/v1",
          source: "builtin",
          dialect: "typesafe",
          capabilities: ["decision"]
        )
        |> Tokengate.Repo.insert!()

    {:ok, view, _html} = live(conn, detail_path(builtin))
    refute has_element?(view, "#detail-decisions-shape")
  end

  # Un builtin SIN entrada de catálogo sí la necesita: su fila es el único
  # sitio donde el wire puede declararse (junto al path de decisiones).
  test "un builtin sin entrada de catálogo muestra el selector", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    builtin = create_builtin()

    {:ok, view, _html} = live(conn, detail_path(builtin))
    assert has_element?(view, "#detail-decisions-shape select")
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
        key: "catalog-detail-#{u}",
        name: "Catalog Detail #{u}",
        base_url: "https://catalog-#{u}.example.com/v1",
        source: "builtin",
        dialect: "openai",
        capabilities: ["llm"],
        status: "active"
      )
      |> Tokengate.Repo.insert()

    builtin
  end

  defp detail_path(provider), do: "/catalog/providers/#{provider.id}"
  defp salud_path(provider), do: "/catalog/providers/#{provider.id}/salud"

  defp create_key(provider, attrs) do
    {:ok, credential} =
      Providers.create_api_key(
        Map.merge(
          %{
            provider_id: provider.id,
            name: "Key #{unique()}",
            api_key_encrypted: "sk-test-abcd",
            status: "active"
          },
          attrs
        )
      )

    credential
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

  ## Guards ----------------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, detail_path(provider))
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, detail_path(provider))
  end

  ## Apertura --------------------------------------------------------------

  test "la ruta directa abre el detalle con header, nav y General", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding"]})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, detail_path(provider))

    assert html =~ provider.name
    assert has_element?(view, "#provider-detail")
    assert has_element?(view, "#detail-provider-name", provider.name)
    assert has_element?(view, "#detail-provider-status", "Activo")
    assert has_element?(view, "#detail-provider-base-url", provider.base_url)
    assert has_element?(view, "#detail-back[href='/catalog/providers']")

    # Nav vertical completa y General activo por live_action.
    assert has_element?(view, "#provider-detail-nav")
    assert has_element?(view, "#detail-nav-general[aria-current='page']")
    refute has_element?(view, "#detail-nav-salud[aria-current='page']")
    assert has_element?(view, "#detail-nav-keys[href='#{detail_path(provider)}/keys']")
    assert has_element?(view, "#detail-nav-models[href='#{detail_path(provider)}/models']")
    assert has_element?(view, "#detail-nav-salud[href='#{salud_path(provider)}']")

    # El tab General monta el form compartido con la identidad del custom.
    assert has_element?(view, "#detail-tab-panel-general")
    assert has_element?(view, "#detail-provider-form")
    assert has_element?(view, "#detail-paths")
    # Un solo botón de Save para todo el tab General.
    assert has_element?(view, "#detail-save-provider")
    refute has_element?(view, "#detail-save-paths")

    assert has_element?(
             view,
             "#detail-provider-form input[name='provider[name]'][value='#{provider.name}']"
           )

    refute has_element?(view, "#detail-provider-form input[name='provider[name]'][disabled]")
    assert has_element?(view, "#detail-provider-capabilities input[value='embedding'][checked]")
  end

  test "el nombre del provider en la tabla navega al detalle", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/providers")

    refute has_element?(view, "#provider-detail")

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#provider-open-#{provider.id}") |> render_click()

    assert to == detail_path(provider)
  end

  test "la ruta de salud lista cada key con estado, inflight y breaker", %{conn: conn} do
    provider = create_provider()
    active = create_key(provider, %{name: "Producción", status: "active"})
    errored = create_key(provider, %{name: "Caída", status: "error"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, salud_path(provider))

    assert has_element?(view, "#detail-nav-salud[aria-current='page']")
    refute has_element?(view, "#detail-nav-general[aria-current='page']")
    assert has_element?(view, "#detail-tab-salud")
    assert has_element?(view, "#health-table")
    refute has_element?(view, "#detail-provider-form")

    # Una fila por key, con su alias y su estado de ciclo de vida.
    assert has_element?(view, "#health-key-#{active.id}", "Producción")
    assert has_element?(view, "#health-key-status-#{active.id}", "Activo")
    assert has_element?(view, "#health-key-#{errored.id}", "Caída")
    assert has_element?(view, "#health-key-status-#{errored.id}", "Error")

    # Sin tráfico y con los breakers cerrados.
    assert has_element?(view, "#health-key-inflight-#{active.id}", "0")
    assert has_element?(view, "#health-key-breaker-#{active.id}", "Cerrado")

    # El resumen del provider usa los mismos contadores que la tabla índice.
    assert has_element?(view, "#health-summary-keys", "2")
    assert has_element?(view, "#health-summary-active", "1")
    assert has_element?(view, "#health-summary-errored", "1")
    assert has_element?(view, "#health-summary-open", "0")
    assert has_element?(view, "#health-summary-inflight", "0")
  end

  test "un breaker abierto se ve en salud y se resetea desde el tab", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción"})
    open_breaker(key)

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, salud_path(provider))

    assert has_element?(view, "#health-key-breaker-#{key.id}", "Abierto")
    assert has_element?(view, "#health-summary-open", "1")

    html = view |> element("#health-reset-breaker-#{key.id}") |> render_click()

    assert html =~ "Circuit breaker reseteado."
    assert Tokengate.Routing.CircuitBreakerManager.status(key.id) == :closed
    assert has_element?(view, "#health-key-breaker-#{key.id}", "Cerrado")
    assert has_element?(view, "#health-summary-open", "0")
  end

  # El inflight llega por el PubSub de `Logs.Inflight`, el mismo que alimenta la
  # tabla índice. Sin sleeps: el broadcast se entrega antes del `:sys.get_state`
  # que lo comprueba, y el tick coalescido se dispara a mano.
  test "el inflight por key se actualiza en vivo desde el PubSub", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción"})

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, salud_path(provider))

    entry = Inflight.start_request(%{credential_id: key.id, provider_name: provider.name})

    state = :sys.get_state(view.pid)
    assert state.socket.assigns.keys_inflight_scheduled == true

    send(view.pid, :refresh_inflight)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, "#health-key-inflight-#{key.id}", "1")
    assert has_element?(view, "#health-summary-inflight", "1")

    Inflight.finish_request(entry.id)
  end

  test "los tabs API Keys y Modelos montan sus secciones en el detalle", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Producción"})

    {:ok, model} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "gpt-4o-mini",
        model_type: "llm"
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, detail_path(provider) <> "/keys")
    assert has_element?(view, "#detail-nav-keys[aria-current='page']")
    assert has_element?(view, "#detail-tab-panel-keys")
    assert has_element?(view, "#credential-#{key.id}", "Producción")
    refute has_element?(view, "#detail-provider-form")

    {:ok, view, _html} = live(conn, detail_path(provider) <> "/models")
    assert has_element?(view, "#detail-nav-models[aria-current='page']")
    assert has_element?(view, "#detail-tab-panel-models")
    assert has_element?(view, "#provider-model-#{model.id}", "gpt-4o-mini")
    refute has_element?(view, "#detail-provider-form")
  end

  # El tab API Keys es la cadena de fallback del provider: mover una key sube o
  # baja su posición y la default del detalle sigue al nuevo head.
  test "mover la cadena de keys desde el detalle reordena y mueve la default", %{conn: conn} do
    provider = create_provider()
    first = create_key(provider, %{name: "Primera"})
    second = create_key(provider, %{name: "Segunda"})

    assert Providers.get_provider!(provider.id).default_api_key_id == first.id

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider) <> "/keys")

    assert has_element?(view, "#keys-move-up-#{first.id}[disabled]")

    view |> element("#keys-move-up-#{second.id}") |> render_click()

    assert Enum.map(Providers.list_api_keys_for_provider(provider.id), & &1.id) ==
             [second.id, first.id]

    assert Providers.get_provider!(provider.id).default_api_key_id == second.id
    assert has_element?(view, "#default-badge-#{second.id}")

    html = render(view)
    {second_at, _} = :binary.match(html, "credential-#{second.id}")
    {first_at, _} = :binary.match(html, "credential-#{first.id}")
    assert second_at < first_at
  end

  test "los contadores de la nav reflejan keys y modelos", %{conn: conn} do
    provider = create_provider()

    {:ok, _key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "Producción",
        api_key_encrypted: "«redacted:sk-…»",
        status: "active"
      })

    {:ok, _model} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "gpt-4o-mini",
        model_type: "llm"
      })

    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    assert has_element?(view, "#detail-nav-keys", "1")
    assert has_element?(view, "#detail-nav-models", "1")
  end

  ## General ---------------------------------------------------------------

  test "guardar los límites desde el detalle los persiste y se queda en General", %{
    conn: conn
  } do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    html =
      view
      |> form("#detail-provider-form",
        provider: %{
          max_rpm: "120",
          max_concurrent: "8",
          receive_timeout_ms: "90000",
          first_token_timeout_ms: "45000"
        }
      )
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.max_rpm == 120
    assert reloaded.max_concurrent == 8
    assert reloaded.receive_timeout_ms == 90_000
    assert reloaded.first_token_timeout_ms == 45_000

    # Sigue en el tab General con lo guardado a la vista.
    assert has_element?(view, "#detail-provider-form")

    assert has_element?(
             view,
             "#detail-provider-form input[name='provider[max_rpm]'][value='120']"
           )
  end

  test "guardar los paths por servicio desde el detalle", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    for service <- ProviderPaths.services() do
      assert has_element?(
               view,
               "#detail-provider-form input[name='paths[#{service.key}]'][value='']"
             )

      # Vacío = hereda: el placeholder dice exactamente qué heredaría.
      assert has_element?(
               view,
               "#detail-provider-form input[name='paths[#{service.key}]'][placeholder='#{service.default}']"
             )
    end

    html =
      view
      |> form("#detail-provider-form", paths: %{chat: "/v1/chat", image: "/v1/images"})
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    assert Providers.get_provider!(provider.id).path_overrides == %{
             "chat" => "/v1/chat",
             "image" => "/v1/images"
           }

    assert has_element?(view, "#detail-provider-form input[name='paths[chat]'][value='/v1/chat']")
    assert has_element?(view, "#detail-path-overrides", "2")
  end

  # El punto del form unificado: un solo Save persiste identidad, límites y
  # paths en una sola pasada atómica — no hay un botón por sección.
  test "un solo Save guarda límites y paths juntos", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    html =
      view
      |> form("#detail-provider-form",
        provider: %{max_rpm: "90"},
        paths: %{chat: "/v1/chat", image: "/v1/images"}
      )
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.max_rpm == 90
    assert reloaded.path_overrides == %{"chat" => "/v1/chat", "image" => "/v1/images"}
  end

  # Un límite inválido rechaza TODO el submit: ni el límite ni los paths se
  # guardan, y el form conserva lo tecleado en ambas secciones.
  test "un límite inválido rechaza el submit completo y conserva lo tecleado", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    html =
      view
      |> form("#detail-provider-form",
        provider: %{max_rpm: "0"},
        paths: %{chat: "/v1/chat"}
      )
      |> render_submit()

    assert html =~ "No se pudo guardar el provider"

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.max_rpm == nil
    assert reloaded.path_overrides == %{}

    assert has_element?(
             view,
             "#detail-provider-form input[name='paths[chat]'][value='/v1/chat']"
           )
  end

  test "un path inválido no se guarda y el form conserva lo tecleado", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    html =
      view
      |> form("#detail-provider-form", paths: %{chat: "chat/completions"})
      |> render_submit()

    assert html =~ "debe empezar con /"
    assert has_element?(view, "#detail-provider-form")

    assert has_element?(
             view,
             "#detail-provider-form input[name='paths[chat]'][value='chat/completions']"
           )

    assert Providers.get_provider!(provider.id).path_overrides == %{}
  end

  test "quitar el override devuelve la capacidad a su default", %{conn: conn} do
    provider = create_provider(%{path_overrides: %{"chat" => "/v1/chat"}})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    assert has_element?(
             view,
             "#detail-provider-form input[name='paths[chat]'][value='/v1/chat']"
           )

    html = view |> form("#detail-provider-form", paths: %{chat: ""}) |> render_submit()

    assert html =~ "Proveedor actualizado."
    assert Providers.get_provider!(provider.id).path_overrides == %{}
  end

  ## Capacidades -----------------------------------------------------------

  test "las capabilities del custom se precargan y se pueden extender", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding", "stt"]})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    assert has_element?(view, "#detail-provider-capabilities")
    assert has_element?(view, "#detail-provider-capabilities input[value='stt'][checked]")
    refute has_element?(view, "#detail-provider-capabilities input[value='decision'][checked]")

    html =
      view
      |> form("#detail-provider-form",
        provider: %{
          max_rpm: "60",
          capabilities: ["llm", "embedding", "stt", "decision"]
        }
      )
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.max_rpm == 60
    assert reloaded.capabilities == ["llm", "embedding", "stt", "decision"]
  end

  # El caso con consecuencia real: un custom que YA declara servicios los
  # pierde todos en un desmarcar-todo deliberado; el set vacío es chat-only.
  test "desmarcar todas las capabilities guarda un set vacío", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding", "stt"]})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    assert has_element?(view, "#detail-provider-capabilities input[value='stt'][checked]")

    html =
      view
      |> form("#detail-provider-form", provider: %{capabilities: [""]})
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(provider.id)
    assert reloaded.capabilities == []
    # Empty set = chat only, by the effective_capabilities fallback.
    assert Providers.declares?(reloaded, "llm")
    refute Providers.declares?(reloaded, "stt")
  end

  test "renombrar un custom desde General persiste el nombre", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    html =
      view
      |> form("#detail-provider-form",
        provider: %{name: "nombre-cambiado", base_url: provider.base_url}
      )
      |> render_submit()

    assert html =~ "Proveedor actualizado."
    assert has_element?(view, "#detail-provider-name", "nombre-cambiado")
    assert Providers.get_provider!(provider.id).name == "nombre-cambiado"
  end

  # Sin límites los cuatro campos quedan vacíos (vacío = sin límite) y el hint
  # del timeout dice cuál es el default global que se aplica.
  test "un provider sin límites los muestra vacíos y el timeout como global", %{conn: conn} do
    provider = create_provider()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    for field <- ~w(max_rpm max_concurrent max_concurrent_per_user receive_timeout_ms) do
      field_html =
        view
        |> element("#detail-provider-form input[name='provider[#{field}]']")
        |> render()

      refute field_html =~ "value="
    end

    default_ms = ProviderLimits.default_receive_timeout_ms()

    assert has_element?(
             view,
             "#detail-limits",
             "Vacío = default global (#{default_ms} ms)"
           )
  end

  # Otro admin borra el provider mientras esta página está abierta: el submit
  # avisa y vuelve a la lista, nunca un StaleEntryError.
  test "un submit de un provider ya borrado avisa y vuelve a la lista", %{conn: conn} do
    provider = create_provider(%{name: "stale-#{unique()}"})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    {:ok, _} = Providers.delete_provider(provider)

    assert {:error, {:live_redirect, %{to: "/catalog/providers"}}} =
             view
             |> form("#detail-provider-form", provider: %{name: "renombrado"})
             |> render_submit()
  end

  ## Builtins --------------------------------------------------------------

  test "un builtin abre con identidad read-only y límites editables", %{conn: conn} do
    builtin = create_builtin()
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(builtin))

    assert has_element?(view, "#detail-provider-key", builtin.key)
    assert has_element?(view, "#detail-provider-form input[name='provider[name]'][disabled]")
    assert has_element?(view, "#detail-provider-form input[name='provider[base_url]'][disabled]")
    refute has_element?(view, "#detail-provider-form input[name='provider[max_rpm]'][disabled]")
    assert has_element?(view, "#detail-identity-readonly")
    # Las capabilities las fija el catálogo: su grupo no se pinta.
    refute has_element?(view, "#detail-provider-capabilities")

    html =
      view
      |> form("#detail-provider-form", provider: %{max_rpm: "45"})
      |> render_submit()

    assert html =~ "Proveedor actualizado."

    reloaded = Providers.get_provider!(builtin.id)
    assert reloaded.max_rpm == 45
    assert reloaded.name == builtin.name
    assert reloaded.base_url == builtin.base_url
    assert reloaded.capabilities == ["llm"]

    # Sus paths también son del operador y se sobrescriben desde el mismo tab.
    html =
      view
      |> form("#detail-provider-form", paths: %{image: "/v1/images"})
      |> render_submit()

    assert html =~ "Proveedor actualizado."
    assert Providers.get_provider!(builtin.id).path_overrides == %{"image" => "/v1/images"}
  end

  ## Toggle y errores ------------------------------------------------------

  test "el botón del header activa y desactiva el provider", %{conn: conn} do
    provider = create_provider(%{status: "active"})
    %{user: admin, password: password} = register_admin()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, detail_path(provider))

    assert has_element?(view, "#detail-provider-status", "Activo")

    html = view |> element("#detail-toggle-provider") |> render_click()

    assert html =~ "Proveedor desactivado."
    assert has_element?(view, "#detail-provider-status", "Desactivado")
    assert Providers.get_provider!(provider.id).status == "disabled"

    html = view |> element("#detail-toggle-provider") |> render_click()
    assert html =~ "Proveedor activado."
    assert Providers.get_provider!(provider.id).status == "active"
  end

  test "un provider inexistente o con id inválido redirige a la lista", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    conn = login(conn, admin, password)

    for id <- ["no-es-un-uuid", Ecto.UUID.generate()] do
      assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
               live(conn, "/catalog/providers/#{id}")
    end
  end
end
