defmodule TokengateWeb.ModelsLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Repo
  alias TokengateWeb.ModelsLive
  import Ecto.Query

  defp unique, do: System.unique_integer([:positive])

  # A provider carrying a models.dev `key`, which is what the catalog
  # customizations (capabilities, dialect, pins) resolve by. Created as a custom
  # on purpose: a builtin's identity (name, base_url) is catalog-owned and the
  # changeset locks it, so a test must not build one by hand — `key` is all
  # `ServiceModels.classify/2` (y `Catalog.declares?/2` en el paso 1) necesitan.
  defp create_keyed_provider(key, attrs) do
    {:ok, provider} =
      Providers.create_provider(
        Map.merge(
          %{name: key, base_url: "http://localhost:1", key: key, source: "custom"},
          attrs
        )
      )

    provider
  end

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "model-#{u}@example.com",
        name: "User #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    # Este archivo afirma los mensajes en español del LiveView; el idioma por
    # defecto de la UI es inglés, así que el usuario arranca en español.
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
          %{
            name: "Provider #{u}",
            base_url: "http://localhost:1"
          },
          attrs
        )
      )

    provider
  end

  defp create_model(attrs \\ %{}) do
    u = unique()

    {:ok, model_record} =
      Providers.create_model(
        Map.merge(
          %{
            name: "model-#{u}",
            context_window: 128_000,
            pinned: true
          },
          attrs
        )
      )

    model_record
  end

  defp create_custom_lab(attrs) do
    u = unique()

    {:ok, lab} =
      Providers.create_custom_lab(Map.merge(%{"name" => "Lab #{u}", "key" => "lab-#{u}"}, attrs))

    lab
  end

  # El mirror de models.dev se siembra en el ARRANQUE de la app, fuera del
  # sandbox del test: en este proceso está vacío. Sembrarlo aquí (idempotente,
  # mismo camino que `catalog_test.exs`) es lo que hace determinista lo que el
  # picker ve — sin esto, el dropdown de proveedores y la lista del catálogo
  # salen vacíos y los tests no probarían nada.
  defp seed_mirror! do
    Tokengate.Providers.CatalogSeed.seed_if_empty()
    :ok = Tokengate.Providers.CatalogSync.sync()
    :ok
  end

  # OpenRouter sale de la materialización del catálogo (no se puede crear a
  # mano: su key es builtin). El base_url se apunta a un upstream muerto para
  # que el listado del modal falle rápido, sin red.
  defp openrouter_provider! do
    seed_mirror!()

    Tokengate.Providers.Provider
    |> Repo.get_by!(key: "openrouter")
    |> Ecto.Changeset.change(base_url: "http://localhost:1")
    |> Repo.update!()
  end

  defp create_model_provider(model, provider, attrs \\ %{}) do
    u = unique()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-#{u}",
        status: "active"
      })

    {:ok, ap} =
      Providers.create_model_provider(
        Map.merge(
          %{
            model_id: model.id,
            credential_id: credential.id,
            provider_model: "gpt-4o-#{u}",
            priority: 1,
            enabled: true
          },
          attrs
        )
      )

    ap
  end

  ## Pools ---------------------------------------------------------------

  defp create_pool(provider, name) do
    {:ok, pool} = Providers.create_pool(provider, %{name: name})
    pool
  end

  defp add_pool_member(pool, credential) do
    {:ok, member} = Providers.add_pool_member(pool, credential)
    member
  end

  defp create_credential(provider, name) do
    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: name,
        api_key_encrypted: "sk-pool-#{unique()}",
        status: "active"
      })

    credential
  end

  # -- Permissions ----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/catalog/models")
  end

  test "admin sees the create button", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")

    assert has_element?(view, "#new-model-btn")
    assert html =~ "Modelos"
  end

  test "regular user is redirected from models page", %{conn: conn} do
    %{user: user, password: password} = register("user")
    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/catalog/models")
  end

  # -- Alias CRUD -----------------------------------------------------------

  test "admin can create a new model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-custom") |> render_click()

    assert has_element?(view, "#model-form")

    html =
      view
      |> form("#model-form", %{
        model: %{
          name: "gpt-4o-test",
          context_window: 128_000
        }
      })
      |> render_submit()

    assert html =~ "Modelo creado"

    # No filters left on the page: a freshly created (unpinned) model shows.
    html = render(view)
    assert html =~ "gpt-4o-test"

    model_record = Tokengate.Providers.get_model_by_name("gpt-4o-test")
    # The optimization checkboxes are gone from the form: the transforms are
    # mandatory for chat models, so the schema defaults simply hold.
    assert model_record.prompt_cache_enabled == false
    assert model_record.lazy_cleanup_enabled == false
  end

  # Operator effort policy: the form offers the two selects (empty = no-op)
  # and the values persist on the model row.
  test "admin sets the effort policy on a new model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-custom") |> render_click()

    assert has_element?(view, "#model-form")
    assert has_element?(view, "#model_effort_default")
    assert has_element?(view, "#model_effort_override")

    html =
      view
      |> form("#model-form", %{
        model: %{
          name: "gpt-4o-effort",
          context_window: 128_000,
          effort_default: "low",
          effort_override: "high"
        }
      })
      |> render_submit()

    assert html =~ "Modelo creado"

    model_record = Tokengate.Providers.get_model_by_name("gpt-4o-effort")
    assert model_record.effort_default == "low"
    assert model_record.effort_override == "high"
  end

  # The type picked at step 0 IS the persisted model_type now: a service
  # model (stt) saves with its real type, not collapsed to "llm".
  test "admin creates a service model with its real type", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    # Step 0: the type picker, not the form
    assert has_element?(view, "#model-type-picker")
    refute has_element?(view, "#model-form")
    view |> element("#pick-type-stt") |> render_click()
    view |> element("#wizard-custom") |> render_click()

    assert has_element?(view, "#model-form")

    view
    |> form("#model-form", %{model: %{name: "whisper-test"}})
    |> render_submit()

    model_record = Tokengate.Providers.get_model_by_name("whisper-test")
    assert model_record.model_type == "stt"
    # Un modelo de transcripción no declara ventana: no la usa nadie.
    assert model_record.context_window == nil
  end

  # El dropdown de proveedores del picker se acota por el tipo elegido: un
  # proveedor que no declara la capability no puede servir el modelo, así que
  # ofrecerlo es un callejón sin salida.

  # Un modelo de decisión (Jev / System One) tiene SU PROPIO tipo en el paso 0,
  # y sólo los proveedores que lo declaran entran al paso 1: TypeSafe (el
  # origen), Fireworks (rune), OpenAI (gpt-6-luna), Vercel y OpenRouter
  # (reseller de Jev). Los que no lo declaran (alibaba, cerebras…) quedan fuera.
  test "decision type is offered and only declaring providers are listed", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    assert has_element?(view, "#pick-type-decision")

    view |> element("#pick-type-decision") |> render_click()

    for key <- ["typesafe", "fireworks-ai", "openai", "vercel", "openrouter"] do
      assert has_element?(view, "#wizard-provider-#{key}")
    end

    refute has_element?(view, "#wizard-provider-alibaba")
    refute has_element?(view, "#wizard-provider-cerebras")
  end

  test "rerank type is not offered in the type picker", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    refute has_element?(view, "#pick-type-rerank")
  end

  # El render del logo era `img si logo_url / icono si nil`, así que una URL que
  # responde 404 NO caía al icono: dejaba el chip VACÍO, y desde fuera se leía
  # como «a este proveedor le falta el logo». Es justo lo que pasaba con el PNG
  # de alicdn de la ya retirada fila `qwen-cloud` y con typesafe (favicon
  # inexistente).
  # Ahora el icono va SIEMPRE en el markup (oculto sólo si hay logo) y el <img>
  # lleva `data-logo` para que el listener global de `error` (app.js) sepa cuál
  # falló y lo sustituya por el icono.
  test "con logo, la fila del wizard marca el img y deja el icono oculto de reserva", %{
    conn: conn
  } do
    seed_mirror!()
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()

    # openrouter sí trae logo del catálogo: img marcado + icono presente y oculto.
    assert has_element?(view, "#wizard-provider-openrouter img[data-logo]")
    assert has_element?(view, "#wizard-provider-openrouter .hero-server-stack.hidden")
  end

  test "sin logo, la fila del wizard pinta el icono visible y ningún img", %{conn: conn} do
    seed_mirror!()
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-decision") |> render_click()

    # typesafe se queda SIN logo a propósito (su web no expone ningún asset
    # usable): icono visible, sin img y sin la clase `hidden`.
    refute has_element?(view, "#wizard-provider-typesafe img[data-logo]")
    assert has_element?(view, "#wizard-provider-typesafe .hero-server-stack")
    refute has_element?(view, "#wizard-provider-typesafe .hero-server-stack.hidden")
  end

  # Regresión del bug reportado: elegir un tipo de SERVICIO mostraba el catálogo
  # entero de models.dev (~3000 modelos de chat) en vez de nada, porque la
  # cláusula del filtro por tipo era `do: models` para todo lo que no fuera
  # llm/embedding/decision.

  # Y el mismo buscador SÍ trae el catálogo cuando el tipo lo tiene.

  # El paso 2 combina DOS fuentes: la semilla (instantánea) y el listado EN VIVO
  # del proveedor. El resultado llega por mensaje porque es una llamada HTTP.
  test "el paso 3 une el listado en vivo del proveedor con la semilla curada", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()

    # El proveedor real apuntando a un puerto muerto: el listado en vivo falla
    # rápido y sin red, que es justo lo que este test quiere (la semilla manda).
    provider =
      Tokengate.Providers.Provider
      |> Repo.get_by(key: "openrouter")
      |> Ecto.Changeset.change(base_url: "http://localhost:1")
      |> Repo.update!()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "live",
        api_key_encrypted: "sk-live",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-image") |> render_click()
    view |> element("#wizard-provider-openrouter") |> render_click()

    # Paso 2: la key. Elegirla es lo que dispara el listado del proveedor.
    view
    |> element("#wizard-credential-form")
    |> render_change(%{"credential_id" => credential.id})

    view |> element("#wizard-continue") |> render_click()

    # La semilla curada ya está en la lista (no se espera a la red).
    assert has_element?(view, "#wizard-model-#{ModelsLive.dom_key("openai/gpt-image-2")}")

    # Y cuando llega el catálogo del proveedor, se UNE a la semilla.
    send(
      view.pid,
      {:wizard_models_result, "openrouter", "image", credential.id,
       {:ok, ["nuevo/proveedor-modelo-1", "otro/proveedor-modelo-2"]}}
    )

    html = render(view)

    assert html =~ "nuevo/proveedor-modelo-1"
    assert html =~ "otro/proveedor-modelo-2"
    # La semilla NO se pierde: es unión, no reemplazo.
    assert html =~ "black-forest-labs/flux.2-pro"
  end

  # Una respuesta tardía del proveedor anterior no debe pisar la lista del
  # proveedor que el operador acaba de elegir.
  test "el listado en vivo obsoleto se descarta", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-image") |> render_click()
    view |> element("#wizard-custom") |> render_click()

    # El resultado llega con un proveedor/tipo/key que NO son los del modal (el
    # operador ya cambió de paso): no puede pintar nada.
    send(
      view.pid,
      {:wizard_models_result, "openrouter", "image", "cred-vieja", {:ok, ["no/deberia-aparecer"]}}
    )

    html = render(view)
    refute html =~ "no/deberia-aparecer"
  end

  # Jev (TypeSafe) es el caso donde el precio de LISTA del catálogo es lo ÚNICO
  # que cobra: la API de TypeSafe NO reporta `usage.cost`, así que si el wizard no
  # volcara ese precio al lane, el modelo quedaría en $0 para siempre.

  test "admin can edit an existing model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#edit-model-#{model_record.id}") |> render_click()

    assert has_element?(view, "#model-form")

    html =
      view
      |> form("#model-form", %{
        model: %{
          name: "gpt-4o-renamed",
          context_window: 200_000
        }
      })
      |> render_submit()

    assert html =~ "Modelo actualizado"
    assert html =~ "gpt-4o-renamed"
  end

  test "admin can delete an model without providers", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model()
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")
    assert html =~ model_record.name

    view |> element("#delete-model-#{model_record.id}") |> render_click()
    assert has_element?(view, "#delete-model-modal")
    view |> element("#confirm-delete-model") |> render_click()

    html = render(view)
    assert html =~ "Modelo eliminado"
    refute html =~ model_record.name
  end

  test "canceling model delete modal keeps the model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model()
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#delete-model-#{model_record.id}") |> render_click()
    assert has_element?(view, "#delete-model-modal")
    view |> element("#cancel-delete-model") |> render_click()

    refute has_element?(view, "#delete-model-modal")
    assert has_element?(view, "#model-link-#{model_record.id}")
    assert Providers.get_model(model_record.id) != nil
  end

  test "key rows show the Priority badge from extra_body", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    # The premium serving path is an extra_body key the UI surfaces as a badge.
    create_model_provider(model_record, provider, %{
      extra_body: %{"service_tier" => "priority"}
    })

    conn = login(conn, admin, password)

    {:ok, _view, html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    # The provider table lives inside the model's collapsible card, but the
    # rows are in the rendered DOM regardless (the collapse is client-side).
    # The UI locale is es, so badge labels render translated — assert on
    # non-translatable markers: the badge icon.
    assert html =~ "hero-bolt"
  end

  test "admin cannot delete an model with providers assigned", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()
    create_model_provider(model_record, provider)
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#delete-model-#{model_record.id}") |> render_click()
    assert has_element?(view, "#delete-model-modal")
    view |> element("#confirm-delete-model") |> render_click()

    html = render(view)
    assert html =~ "No se puede eliminar"
  end

  # -- Alias provider management -------------------------------------------

  test "admin can assign a provider to an model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    # Create credential before mounting LiveView so it appears in the select
    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    # The new_model_provider button is inline in each model card
    assert has_element?(view, "#new-ap-#{model_record.id}")

    view |> element("#new-ap-#{model_record.id}") |> render_click()

    assert has_element?(view, "#model-provider-form")

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "claude-3-opus",
          priority: 1,
          enabled: true
        }
      })
      |> render_submit()

    assert html =~ "Proveedor asignado"
    assert html =~ "claude-3-opus"
  end

  # Regresión del bug reportado: un proveedor CUSTOM no tiene key de catálogo,
  # así que el botón del picker del modal mandaba `phx-value-key` nil — HEEx
  # omite el atributo, el evento llegaba sin "key" y `select_provider` moría con
  # FunctionClauseError llevándose el LiveView. La referencia ahora es
  # `provider_ref/1` (key || id), la misma convención del wizard del alta.
  test "elegir un proveedor custom en el modal de API key selecciona y asigna", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider(%{name: "Mi gateway"})
    model_record = create_model()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-custom",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#new-ap-#{model_record.id}") |> render_click()

    # El picker muestra la primera página alfabética; el operador (y el test)
    # encuentra al custom por el buscador.
    view |> element("#provider-search") |> render_change(%{"q" => provider.name})

    # El click en la fila del custom (su ref es el id) ya no rompe: el chip del
    # proveedor elegido aparece con su nombre.
    view |> element("#provider-row-#{ModelsLive.dom_key(provider.id)}") |> render_click()

    html = render(view)
    assert has_element?(view, "#selected-provider")
    assert html =~ "Mi gateway"

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "mi-modelo",
          priority: 1,
          enabled: true
        }
      })
      |> render_submit()

    assert html =~ "Proveedor asignado"

    ap =
      Repo.one!(
        from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^model_record.id
      )

    assert ap.credential_id == credential.id
  end

  # El "New API key" inline depende de `selected_provider/1`, que también
  # resolvía por key de catálogo: para un custom devolvía nil y el guard
  # rechazaba con «Pick the provider the API key belongs to first.» aunque el
  # proveedor ya estuviera elegido.
  test "crear una API key inline para un proveedor custom la deja seleccionada", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#new-ap-#{model_record.id}") |> render_click()
    view |> element("#provider-search") |> render_change(%{"q" => provider.name})
    view |> element("#provider-row-#{ModelsLive.dom_key(provider.id)}") |> render_click()

    view |> element("#new-credential-inline") |> render_click()

    html =
      view
      |> form("#inline-credential", %{
        credential: %{name: "prod", api_key_encrypted: "sk-inline-#{unique()}"}
      })
      |> render_submit()

    assert html =~ "API key creada y seleccionada"

    credential =
      Repo.one!(from c in Tokengate.Providers.Credential, where: c.provider_id == ^provider.id)

    assert credential.name == "prod"

    # La key recién creada queda seleccionada en el form del lane.
    assert view |> element("#model_provider_credential_id") |> render() =~
             "selected"
  end

  # La unidad de precio la decide el TIPO del modelo: un lane de imagen no se
  # cobra por tokens, así que el modal abre en «por imagen» y ofrece `unit_cost`
  # en vez de los tres campos por millón — que sin unidad quedaban en $0 salvo
  # que el upstream reportara el coste.
  test "el modal de proveedor abre con la unidad del tipo del modelo (image)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    image_model = create_model(%{model_type: "image"})

    {:ok, _credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{image_model.id}")

    view |> element("#new-ap-#{image_model.id}") |> render_click()

    assert has_element?(view, "#ap-pricing-unit option[value=\"per_image\"]")
    assert view |> element("#ap-pricing-unit") |> render() =~ "selected"

    assert has_element?(view, "#model_provider_unit_cost")
    refute has_element?(view, "#model_provider_input_cost_per_million")
  end

  test "el modal de proveedor ofrece tokens cuando el modelo es de chat", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    chat_model = create_model(%{model_type: "llm"})

    {:ok, _credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{chat_model.id}")

    view |> element("#new-ap-#{chat_model.id}") |> render_click()

    assert has_element?(view, "#ap-pricing-unit option[value=\"per_1m_tokens\"]")
    assert has_element?(view, "#model_provider_input_cost_per_million")
    assert has_element?(view, "#model_provider_output_cost_per_million")
    refute has_element?(view, "#model_provider_unit_cost")
  end

  test "cambiar la unidad conmuta los campos de precio", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    chat_model = create_model(%{model_type: "llm"})

    {:ok, _credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{chat_model.id}")

    view |> element("#new-ap-#{chat_model.id}") |> render_click()

    # Por defecto: tokens.
    assert has_element?(view, "#model_provider_input_cost_per_million")

    view
    |> element("#ap-pricing-unit")
    |> render_change(%{"model_provider" => %{"pricing_unit" => "per_request"}})

    assert has_element?(view, "#model_provider_unit_cost")
    refute has_element?(view, "#model_provider_input_cost_per_million")
    refute has_element?(view, "#model_provider_output_cost_per_million")
  end

  test "el lane guarda su unidad y su precio por unidad", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    image_model = create_model(%{model_type: "image"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{image_model.id}")

    view |> element("#new-ap-#{image_model.id}") |> render_click()

    view
    |> form("#model-provider-form", %{
      model_provider: %{
        credential_id: credential.id,
        provider_model: "gpt-image-2",
        priority: 1,
        enabled: true,
        pricing_unit: "per_image",
        unit_cost: "0.0400"
      }
    })
    |> render_submit()

    ap =
      Repo.one(
        from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^image_model.id
      )

    assert ap.pricing_unit == "per_image"
    assert Decimal.equal?(ap.unit_cost, Decimal.new("0.0400"))
  end

  # La cuarta tarifa (cache WRITE) sólo tiene algo que cobrar donde el upstream
  # reporta los tokens escritos en la caché: los cuerpos OpenAI-compatible
  # (`prompt_tokens_details.cache_write_tokens`). Fuera de openai/openrouter el
  # campo no se ofrece.
  test "la tarifa de cache write sólo se ofrece en lanes openai/openrouter", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    openrouter = openrouter_provider!()
    other = create_provider()
    model_record = create_model(%{model_type: "llm"})

    {:ok, or_cred} =
      Providers.create_credential(%{
        provider_id: openrouter.id,
        api_key_encrypted: "sk-or-test",
        status: "active"
      })

    {:ok, other_cred} =
      Providers.create_credential(%{
        provider_id: other.id,
        api_key_encrypted: "sk-other",
        status: "active"
      })

    {:ok, or_ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: or_cred.id,
        provider_model: "anthropic/claude-sonnet-4.5",
        priority: 1,
        enabled: true
      })

    {:ok, other_ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: other_cred.id,
        provider_model: "whatever-model",
        priority: 2,
        enabled: true
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#edit-ap-#{or_ap.id}") |> render_click()
    assert has_element?(view, "#model_provider_cache_write_cost_per_million")

    view |> element("#edit-ap-#{other_ap.id}") |> render_click()
    refute has_element?(view, "#model_provider_cache_write_cost_per_million")
  end

  # El rótulo del precio sigue a la UNIDAD del lane (USD / 1M o USD / 1K), y la
  # cuarta tarifa persiste tal cual — sin tocar los otros tres campos.
  test "el lane guarda su tarifa de cache write y el label sigue la unidad", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    openrouter = openrouter_provider!()
    model_record = create_model(%{model_type: "llm"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: openrouter.id,
        api_key_encrypted: "sk-or-test",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#new-ap-#{model_record.id}") |> render_click()

    # Elegir la API key deriva el proveedor del lane (openrouter): ahí aparece
    # la cuarta tarifa.
    view
    |> form("#model-provider-form", %{model_provider: %{credential_id: credential.id}})
    |> render_change()

    assert has_element?(view, "#model_provider_cache_write_cost_per_million")

    # per_1k_tokens: los rótulos dicen 1K, no 1M.
    view
    |> element("#ap-pricing-unit")
    |> render_change(%{"model_provider" => %{"pricing_unit" => "per_1k_tokens"}})

    html = render(view)
    assert html =~ "USD / 1K"
    refute html =~ "Input cost (USD / 1M)"

    view
    |> form("#model-provider-form", %{
      model_provider: %{
        credential_id: credential.id,
        provider_model: "anthropic/claude-sonnet-4.5",
        priority: 1,
        enabled: true,
        pricing_unit: "per_1k_tokens",
        input_cost_per_million: "0.0025",
        cache_cost_per_million: "0.0005",
        cache_write_cost_per_million: "0.0030",
        output_cost_per_million: "0.0100"
      }
    })
    |> render_submit()

    ap =
      Repo.one(
        from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^model_record.id
      )

    assert ap.pricing_unit == "per_1k_tokens"
    assert Decimal.equal?(ap.cache_write_cost_per_million, Decimal.new("0.0030"))
    assert Decimal.equal?(ap.cache_cost_per_million, Decimal.new("0.0005"))
    assert Decimal.equal?(ap.input_cost_per_million, Decimal.new("0.0025"))
  end

  # El wizard crea el modelo Y su primer lane en una sola pasada: elegido el
  # proveedor (paso 1) y el modelo de servicio (paso 2), la credencial (paso 3)
  # es lo único que falta. Sin esto el operador tendría que volver a la fila
  # recién creada y abrir el modal de asignar proveedor acto seguido.
  test "el wizard crea el modelo Y su primer lane de una vez", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    # OpenRouter sale de la materialización del catálogo (declara `image` en
    # código), así que se siembra el mirror en vez de inventar un custom.
    seed_mirror!()

    # El listado del paso 3 va contra un upstream muerto a propósito: falla
    # rápido, sin red, y el paso se queda con la semilla curada.
    provider =
      Tokengate.Providers.Provider
      |> Repo.get_by(key: "openrouter")
      |> Ecto.Changeset.change(base_url: "http://localhost:1")
      |> Repo.update!()

    assert provider, "el sync debía materializar openrouter"

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "img",
        api_key_encrypted: "sk-wizard",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-image") |> render_click()

    # Paso 1: el proveedor que declara el tipo.
    view |> element("#wizard-provider-openrouter") |> render_click()

    # Paso 2: la API key — es el input NECESARIO del alta y lo que dispara el
    # listado del proveedor.
    view
    |> element("#wizard-credential-form")
    |> render_change(%{"credential_id" => credential.id})

    view |> element("#wizard-continue") |> render_click()

    # Paso 3: los modelos que ese proveedor publica para `image`.
    nano = ModelsLive.dom_key("openai/gpt-image-2")
    assert has_element?(view, "#wizard-model-#{nano}")
    view |> element("#wizard-model-#{nano}") |> render_click()

    # Paso 4: los datos, con el lane ya decidido.

    name = "gpt-image-wizard-#{unique()}"

    view
    |> form("#model-form", %{model: %{name: name}})
    |> render_submit()

    model = Providers.get_model_by_name(name)
    assert model.model_type == "image"

    ap =
      Repo.one(from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^model.id)

    assert ap != nil, "el wizard debía crear el lane junto con el modelo"
    assert ap.credential_id == credential.id
    assert ap.provider_model == "openai/gpt-image-2"
    # El lane nace con la unidad del TIPO del modelo, no en tokens.
    assert ap.pricing_unit == "per_image"
  end

  test "admin can set sticky_ttl_ms when creating a model provider", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    credential =
      Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
        provider_id: provider.id,
        name: "Test Cred",
        api_key_encrypted: "sk-...",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#new-ap-#{model_record.id}") |> render_click()

    # Form input is in seconds; the column is stored in ms.
    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "gpt-4o-sticky",
          priority: 1,
          enabled: true,
          sticky_ttl_seconds: 60
        }
      })
      |> render_submit()

    assert html =~ "Proveedor asignado"

    ap =
      Repo.one!(
        from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^model_record.id
      )

    assert ap.sticky_ttl_ms == 60_000
  end

  test "admin can set per-provider request overrides when creating a model provider", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    {_provider, credential} = fw_fixtures()
    model_record = create_model()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#new-ap-#{model_record.id}") |> render_click()

    # Selecting the fireworks credential reveals the priority checkbox.
    view
    |> form("#model-provider-form", %{
      model_provider: %{credential_id: credential.id, provider_model: "fw", priority: 1}
    })
    |> render_change()

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "fw",
          priority: 1,
          enabled: true,
          service_tier_priority: true
        }
      })
      |> render_submit()

    assert html =~ "Proveedor asignado"

    ap =
      Repo.one!(
        from mp in Tokengate.Providers.ModelProvider, where: mp.model_id == ^model_record.id
      )

    # The checkbox owns extra_body's managed key.
    assert ap.extra_body == %{"service_tier" => "priority"}
    # Raw overrides stay at their no-op defaults (not submittable from the UI).
    assert ap.omit_body_fields == []
    assert ap.omit_headers == []
  end

  test "edit form no longer renders the raw override inputs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    credential =
      Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
        provider_id: provider.id,
        name: "Test Cred",
        api_key_encrypted: "sk-...",
        status: "active"
      })

    mp =
      Tokengate.Repo.insert!(%Tokengate.Providers.ModelProvider{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "fireworks-strict",
        enabled: true,
        extra_body: %{"service_tier" => "priority"},
        omit_body_fields: ["session_id"],
        omit_headers: ["user-agent"]
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#edit-ap-#{mp.id}") |> render_click()

    # The raw override inputs are gone from the form entirely.
    refute has_element?(view, "input[name='model_provider[omit_body_fields_csv]']")
    refute has_element?(view, "input[name='model_provider[omit_headers_csv]']")
    refute has_element?(view, "textarea[name='model_provider[extra_body_json]']")
  end

  describe "fireworks-backed provider form" do
    defp fw_fixtures do
      Repo.get_by(Tokengate.Providers.Provider, key: "fireworks-ai")
      |> case do
        nil -> :ok
        builtin -> {:ok, _} = Repo.delete(builtin)
      end

      provider =
        create_provider(%{
          key: "fireworks-ai",
          name: "Fireworks AI (probe)",
          base_url: "http://localhost:1"
        })

      credential =
        Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
          provider_id: provider.id,
          name: "FW Cred #{unique()}",
          api_key_encrypted: "fw-test",
          status: "active"
        })

      {provider, credential}
    end

    test "shows the service_tier checkbox and the automatic-cache note for fireworks", %{
      conn: conn
    } do
      %{user: admin, password: password} = register("admin")

      # Drop the builtin row to own the unique key, then stamp it on a local
      # provider (same trick as the proxy controller test).
      Repo.get_by(Tokengate.Providers.Provider, key: "fireworks-ai")
      |> case do
        nil -> :ok
        builtin -> {:ok, _} = Repo.delete(builtin)
      end

      provider =
        create_provider(%{
          key: "fireworks-ai",
          name: "Fireworks AI (probe)",
          base_url: "http://localhost:1"
        })

      model_record = create_model()

      credential =
        Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
          provider_id: provider.id,
          name: "FW Cred",
          api_key_encrypted: "fw-test",
          status: "active"
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()

      # Selecting the fireworks credential flips the form.
      view
      |> form("#model-provider-form", %{
        model_provider: %{credential_id: credential.id, provider_model: "fw-model", priority: 1}
      })
      |> render_change()

      # The priority checkbox appears…
      assert has_element?(view, "input[name='model_provider[service_tier_priority]']")
      # The automatic prompt-cache note is visible.
      assert render(view) =~ "activa por defecto"
    end
  end

  test "sticky_ttl_seconds below 1 second is rejected by the form", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    credential =
      Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
        provider_id: provider.id,
        name: "Test Cred",
        api_key_encrypted: "sk-...",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#new-ap-#{model_record.id}") |> render_click()

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "gpt-4o-bad",
          priority: 1,
          enabled: true,
          sticky_ttl_seconds: 0
        }
      })
      |> render_submit()

    refute html =~ "Proveedor asignado"
    # Validation error surfaces the seconds field (the form input source of truth).
    assert html =~ "sticky_ttl_seconds" or html =~ "TTL sticky"
  end

  test "sticky_ttl_seconds above 24 h is rejected by the form", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    credential =
      Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
        provider_id: provider.id,
        name: "Test Cred",
        api_key_encrypted: "sk-...",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#new-ap-#{model_record.id}") |> render_click()

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "gpt-4o-toobig",
          priority: 1,
          enabled: true,
          sticky_ttl_seconds: 86_401
        }
      })
      |> render_submit()

    refute html =~ "Proveedor asignado"
    assert html =~ "sticky_ttl_seconds" or html =~ "TTL sticky"
  end

  test "editing a model provider pre-fills sticky_ttl_seconds from sticky_ttl_ms", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    credential =
      Tokengate.Repo.insert!(%Tokengate.Providers.Credential{
        provider_id: provider.id,
        name: "Test Cred",
        api_key_encrypted: "sk-...",
        status: "active"
      })

    {:ok, ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "gpt-4o-edit",
        priority: 1,
        enabled: true,
        sticky_ttl_ms: 300_000
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#edit-ap-#{ap.id}") |> render_click()

    # Form should be open with 300 (seconds) pre-filled, not 300_000.
    html = render(view)
    assert has_element?(view, "#model-provider-form")
    assert html =~ ~s(value="300")
    refute html =~ ~s(value="300000")
  end

  test "admin can reorder provider priorities via drag-drop event", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    ap1 = create_model_provider(model_record, provider, %{priority: 1})
    ap2 = create_model_provider(model_record, provider, %{priority: 2})
    ap3 = create_model_provider(model_record, provider, %{priority: 3})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    # Drag ap3 to the top
    render_hook(view, "reorder_providers", %{
      "model_id" => model_record.id,
      "ids" => [ap3.id, ap1.id, ap2.id]
    })

    assert Providers.get_model_provider!(ap3.id).priority == 1
    assert Providers.get_model_provider!(ap1.id).priority == 2
    assert Providers.get_model_provider!(ap2.id).priority == 3
  end

  test "reorder rejects ids from another model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_a = create_model()
    model_b = create_model()

    ap_a = create_model_provider(model_a, provider, %{priority: 1})
    ap_b = create_model_provider(model_b, provider, %{priority: 7})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_b.id}")

    render_hook(view, "reorder_providers", %{
      "model_id" => model_a.id,
      "ids" => [ap_b.id]
    })

    # Foreign id was rejected — priorities untouched
    assert Providers.get_model_provider!(ap_a.id).priority == 1
    assert Providers.get_model_provider!(ap_b.id).priority == 7
  end

  test "shows credential model badge when the credential has a name", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    u = unique()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "prod-openrouter",
        api_key_encrypted: "sk-#{u}",
        status: "active"
      })

    {:ok, _ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "gpt-4o-#{u}",
        priority: 1,
        enabled: true
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    html = render(view)

    assert html =~ "prod-openrouter"
  end

  test "admin can toggle model_provider enabled state", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()
    ap = create_model_provider(model_record, provider)
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#toggle-ap-#{ap.id}") |> render_click()

    html = render(view)
    assert html =~ "desactivado"
  end

  test "edit pre-fills the member search input with the full email", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{user: target, password: _} = register("user")
    provider = create_provider()
    model_record = create_model()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    # Add target as a group_member of any group so members_for_select can preload it.
    {:ok, group} = Accounts.create_group(%{name: "Group #{unique()}"})
    {:ok, group_member} = Accounts.create_group_member(%{group_id: group.id, user_id: target.id})

    {:ok, ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "gpt-4o-exc",
        priority: 1,
        enabled: true,
        exclusive_to_group_member_id: group_member.id
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#edit-ap-#{ap.id}") |> render_click()

    html = render(view)

    # The member search input should be pre-filled with the FULL email,
    # not a single character, so the user sees who is bound.
    assert html =~ ~s(value="#{target.email}")

    assert has_element?(
             view,
             ~s(input[name="model_provider[scope_member_id_display]"])
           )

    # The dropdown must start CLOSED in edit mode: opening the modal never
    # auto-expands it anymore.
    refute html =~ "(actual)"

    # Opening the picker renders the currently-bound member as an item,
    # marked as (actual).
    view |> render_click("open_scope_picker", %{"picker" => "member"})
    assert render(view) =~ "(actual)"

    # Picking the item reflects its label into the search input and closes
    # the dropdown.
    view
    |> render_click("select_scope_member_item", %{
      "member_id" => group_member.id,
      "member_label" => target.email
    })

    html = render(view)
    assert html =~ ~s(value="#{target.email}")
    refute html =~ "(actual)"

    # Click-away / Escape share the same closer and are safe when already
    # closed.
    view |> render_click("close_scope_pickers", %{})

    # Typing in the edit-mode picker filters via phx-change: being a named
    # input inside the form, its value arrives nested under its
    # model_provider[...] field name (not as %{"value"}).
    view
    |> render_change("scope_member_search", %{
      "model_provider" => %{"scope_member_id_display" => target.email}
    })

    html = render(view)
    assert html =~ ~s(value="#{target.email}")

    # Clearing the input closes the list until the field regains focus.
    view
    |> render_change("scope_member_search", %{
      "model_provider" => %{"scope_member_id_display" => ""}
    })

    refute render(view) =~ "(actual)"

    refute html =~ ~s(value="a")
  end

  test "edit pre-fills the group search input and the picker closes on pick", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()
    {:ok, group} = Accounts.create_group(%{name: "Scope #{unique()}"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    {:ok, ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "gpt-4o-group",
        priority: 1,
        enabled: true,
        exclusive_to_group_id: group.id
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#edit-ap-#{ap.id}") |> render_click()

    html = render(view)

    # Prefilled with the bound group's name, dropdown born closed.
    assert has_element?(view, ~s(input[name="model_provider[scope_group_id_display]"]))
    assert html =~ ~s(value="#{group.name}")
    refute html =~ "(actual)"

    # Opening renders the bound group marked as (actual).
    view |> render_click("open_scope_picker", %{"picker" => "group"})
    assert render(view) =~ "(actual)"

    # Picking reflects the label into the input and closes the dropdown.
    view
    |> render_click("select_scope_group_item", %{
      "group_id" => group.id,
      "group_label" => group.name
    })

    html = render(view)
    assert html =~ ~s(value="#{group.name}")
    refute html =~ "(actual)"
  end

  test "creating with multiple members builds one exclusive provider per member", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    {:ok, group} = Accounts.create_group(%{name: "Group #{unique()}"})
    {:ok, tm_a} = Accounts.create_group_member(%{group_id: group.id, user_id: admin.id})

    %{user: other, password: _} = register("user2")
    {:ok, tm_b} = Accounts.create_group_member(%{group_id: group.id, user_id: other.id})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
    view |> element("#new-ap-#{model_record.id}") |> render_click()

    # Multi-select flow: pick the member scope, accumulate two members,
    # submit once.
    view |> render_click("change_scope", %{"scope" => "member"})
    view |> render_click("toggle_scope_member", %{"member_id" => tm_a.id})
    view |> render_click("toggle_scope_member", %{"member_id" => tm_b.id})

    html =
      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: credential.id,
          provider_model: "gpt-4o-multi",
          priority: 1,
          enabled: true
        }
      })
      |> render_submit()

    assert html =~ "2 proveedores asignados"

    bound_member_ids =
      Repo.all(
        from mp in Tokengate.Providers.ModelProvider,
          where: mp.model_id == ^model_record.id,
          select: mp.exclusive_to_group_member_id
      )

    assert Enum.sort(bound_member_ids) == Enum.sort([tm_a.id, tm_b.id])
  end

  test "stale provider models results are discarded when credential changes", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    {:ok, c1} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test-1",
        status: "active"
      })

    {:ok, c2} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test-2",
        status: "active"
      })

    # Provider currently bound to c2: opening the editor sets c2 as the
    # expected credential for models results. Created before live/3 so it
    # is part of the initially-mounted stream.
    {:ok, ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: c2.id,
        provider_model: "gpt-4o-race",
        priority: 1,
        enabled: true
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    view |> element("#edit-ap-#{ap.id}") |> render_click()

    # An old credential's slow response arrives late: it must be ignored.
    send(
      view.pid,
      {:provider_models_result, c1.id, {:ok, ["stale-model-a", "stale-model-b"]}}
    )

    refute render(view) =~ "stale-model-a"

    # Current credential's response is still accepted.
    send(view.pid, {:provider_models_result, c2.id, {:ok, ["fresh-model"]}})
    assert render(view) =~ "fresh-model"
  end

  test "model_provider row surfaces credential disabled state in /catalog/models", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()

    # Create credential under the model's model_provider, then disable it.
    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-test",
        status: "active"
      })

    {:ok, ap} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "gpt-4o-dis",
        priority: 1,
        enabled: true
      })

    # Now flip the credential to "disabled" (what /catalog/providers does).
    {:ok, _} = Providers.update_credential(credential, %{status: "disabled"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    html = render(view)

    # Effective state should be "Inactivo" even though ap.enabled is still true.
    assert html =~ "Inactivo"

    # The status badge title should explain why.
    assert html =~ "credential desactivada"

    # The toggle should show the play icon (it would not actually re-enable the
    # credential — admin must go to /catalog/providers for that).
    assert has_element?(view, "#toggle-ap-#{ap.id} span.hero-play")
    refute has_element?(view, "#toggle-ap-#{ap.id} span.hero-pause")
  end

  test "admin can delete an model_provider", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()
    ap = create_model_provider(model_record, provider)
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    html = render(view)
    assert html =~ ap.provider_model

    view |> element("#delete-ap-#{ap.id}") |> render_click()

    html = render(view)
    assert html =~ "Proveedor eliminado"
  end

  # -- Empty state ----------------------------------------------------------

  test "shows empty state when no models exist", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    # The suite runs against a shared DB (async: false): other tests may
    # have created models already. Wipe them so the empty state holds.
    Repo.delete_all(Providers.Model)

    {:ok, _view, html} = live(conn, ~p"/catalog/models")

    assert html =~ "No hay models configurados"
    refute html =~ "No hay modelos pineados"
  end

  # -- Read-only view shows model data -------------------------------------

  test "regular user is redirected from models (admin-only)", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    _alias_record = create_model()
    conn = login(conn, admin, admin_password)
    {:ok, _view, _html} = live(conn, ~p"/catalog/models")

    # Now login as regular user — should be redirected
    %{user: user, password: password} = register("user")
    conn = login(Phoenix.ConnTest.build_conn(), user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/catalog/models")
  end

  # -- Credential daily spending cap indicator -------------------------------

  # -- Pin to top -----------------------------------------------------------

  test "admin can pin a model to the top", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    _alias_a = create_model(%{name: "aa-pinned-test", pinned: false})
    model_b = create_model(%{name: "bb-pinned-test", pinned: false})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    html = render(view)
    assert order_before?(html, "aa-pinned-test", "bb-pinned-test")

    view |> element("#pin-model-#{model_b.id}") |> render_click()

    assert Tokengate.Providers.get_model!(model_b.id).pinned == true

    html = render(view)
    assert order_before?(html, "bb-pinned-test", "aa-pinned-test")
  end

  test "admin can unpin a model", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model(%{name: "pinned-then-unpinned", pinned: true})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#pin-model-#{model_record.id}") |> render_click()

    assert Tokengate.Providers.get_model!(model_record.id).pinned == false
  end

  # -- Agrupación del listado por tipo ---------------------------------------

  test "every card carries its type badge and the /v1 endpoint of that type", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    u = unique()

    Repo.delete_all(Tokengate.Providers.ModelProvider)
    Repo.delete_all(Providers.Model)

    llm = create_model(%{name: "#{u}-llm-model", pinned: false})
    stt = create_model(%{name: "#{u}-stt-model", pinned: false, model_type: "stt"})
    decision = create_model(%{name: "#{u}-decision-model", pinned: false, model_type: "decision"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    # El badge va en TODAS las filas — llm incluido (antes se omitía).
    assert has_element?(view, "#model-badge-#{llm.id}", "llm")
    assert has_element?(view, "#model-badge-#{stt.id}", "stt")
    assert has_element?(view, "#model-badge-#{decision.id}", "decision")

    # El endpoint mostrado es el que de verdad sirve el tipo en /v1:
    # decision tiene superficie propia (/v1/decisions, shape OpenAI con
    # traducción a System One), stt en su propio path.
    assert has_element?(view, "#model-endpoint-#{llm.id}", "POST /v1/chat/completions")
    assert has_element?(view, "#model-endpoint-#{stt.id}", "POST /v1/audio/transcriptions")
    assert has_element?(view, "#model-endpoint-#{decision.id}", "POST /v1/decisions")

    # El mapa no puede apuntar a un endpoint que el router no expone.
    for {type, endpoint} <- ModelsLive.type_endpoint_pairs() do
      path = endpoint |> String.split(" ") |> List.last()

      assert String.starts_with?(path, "/v1/"),
             "endpoint de #{type} fuera de /v1: #{endpoint}"
    end

    assert ModelsLive.type_endpoint(nil) == nil
  end

  test "groups the list by type with pinned models first", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    u = unique()

    # La suite corre sobre una DB compartida (async: false): se barre para que
    # el orden sea determinista.
    Repo.delete_all(Tokengate.Providers.ModelProvider)
    Repo.delete_all(Providers.Model)

    # El orden canónico pone llm (rank 0) antes que embedding e image, aunque
    # los nombres digan lo contrario: el grupo manda sobre el alfabético.
    create_model(%{name: "#{u}-zz-llm", pinned: false})
    create_model(%{name: "#{u}-aa-emb", pinned: false, model_type: "embedding"})
    create_model(%{name: "#{u}-bb-img", pinned: false, model_type: "image"})
    create_model(%{name: "#{u}-cc-pinned", pinned: true})
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")

    # Sin headers en celda (#model-section-*) que desalineen la primera fila.
    refute has_element?(view, "#model-section-pinned")
    refute has_element?(view, "#model-section-llm")

    # Orden por defecto: Fijados primero, luego los tipos en orden canónico.
    assert order_before?(html, "#{u}-cc-pinned", "#{u}-zz-llm")
    assert order_before?(html, "#{u}-zz-llm", "#{u}-aa-emb")
    assert order_before?(html, "#{u}-aa-emb", "#{u}-bb-img")
  end

  test "pinning a model moves it to the top of the list", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    u = unique()

    Repo.delete_all(Tokengate.Providers.ModelProvider)
    Repo.delete_all(Providers.Model)

    _already = create_model(%{name: "#{u}-aa-already-pinned", pinned: true})
    model = create_model(%{name: "#{u}-mm-fresh-llm", pinned: false})
    _tail = create_model(%{name: "#{u}-zz-tail-llm", pinned: false})
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")

    assert order_before?(html, "#{u}-aa-already-pinned", "#{u}-mm-fresh-llm")

    view |> element("#pin-model-#{model.id}") |> render_click()
    html = render(view)

    # Tras el pin: fresh entra a los fijados (queda antes de cualquier no pinneado).
    assert order_before?(html, "#{u}-mm-fresh-llm", "#{u}-zz-tail-llm")
    assert has_element?(view, "#model-pinned-#{model.id}")
  end

  # -- Collapsed providers section ------------------------------------------

  # El listado ya no embebe la tabla de lanes en un acordeón: la fila cuenta
  # las keys y lleva a la página del modelo, que es donde se editan.
  test "el listado no embebe las lanes: la fila lleva a la página del modelo", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_provider()
    model_record = create_model()
    create_model_provider(model_record, provider)
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")

    assert has_element?(
             view,
             "a#model-keys-#{model_record.id}[href='/catalog/models/#{model_record.id}']"
           )

    refute html =~ ~s(id="model-providers-#{model_record.id}")
    refute has_element?(view, "#ap-sortable-#{model_record.id}")
  end

  # -- Provider catalogue follows the model's own type -----------------------

  test "the provider catalogue type follows the model inside the form", %{conn: _conn} do
    emb = create_model(%{name: "emb-catalogue-model", model_type: "embedding"})
    llm = create_model(%{name: "llm-catalogue-model", model_type: "llm"})

    # The form's model decides which upstream catalogue is listed.
    assert TokengateWeb.ModelsLive.model_type_for(emb.id) == "embedding"
    assert TokengateWeb.ModelsLive.model_type_for(llm.id) == "llm"

    # No form open yet / unknown id: safe chat-model default.
    assert TokengateWeb.ModelsLive.model_type_for(nil) == "llm"
    assert TokengateWeb.ModelsLive.model_type_for(Ecto.UUID.generate()) == "llm"
  end

  # -- Type / favorites tabs are gone ---------------------------------------

  test "the list is unfiltered and carries no type tabs", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    _pinned = create_model(%{name: "nl-pinned-model", pinned: true})
    _unpinned = create_model(%{name: "nl-unpinned-model", pinned: false})
    conn = login(conn, admin, password)

    {:ok, view, html} = live(conn, ~p"/catalog/models")

    # Both pinned and unpinned models show in the single unfiltered list.
    assert html =~ "nl-pinned-model"
    assert html =~ "nl-unpinned-model"

    # The tab strip and each of its buttons are gone.
    refute has_element?(view, "#model-type-tabs")
    refute has_element?(view, "#model-type-favorites")
    refute has_element?(view, "#model-type-llm")
    refute has_element?(view, "#model-type-embedding")
    refute has_element?(view, "#model-type-all")
  end

  defp order_before?(html, first, second) do
    with {first_pos, _len} <- :binary.match(html, first),
         {second_pos, _len} <- :binary.match(html, second) do
      first_pos < second_pos
    else
      _ -> false
    end
  end

  # El resultado del listado del wizard llega por MENSAJE (Task + handle_info),
  # así que el render que devuelve el click no lo garantiza: se espera al
  # re-render, con techo. Sin esto el assert depende del scheduling de la Task.
  defp eventually(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(20)
        do_eventually(fun, deadline)
    end
  end

  # -- Marca del modelo (lab + icono) ---------------------------------------

  describe "campos por tipo de modelo" do
    # El context window sólo lo lee el camino de chat: audio, voz e imagen se
    # guardan sin él.
    test "an audio or image model saves without a context window" do
      for type <- ~w(stt tts image) do
        assert {:ok, model} =
                 Providers.create_model(%{name: "#{type}-#{unique()}", model_type: type}),
               "un modelo #{type} debía guardarse sin context window"

        assert model.context_window == nil
      end

      # En chat sí es obligatorio: sin ventana, SmartRouter no puede descartar
      # candidatos por tamaño del prompt.
      assert {:error, changeset} =
               Providers.create_model(%{name: "llm-#{unique()}", model_type: "llm"})

      assert {"can't be blank", _} = changeset.errors[:context_window]
    end

    test "the form asks the window only for types that read it", %{conn: conn} do
      llm = create_model()
      stt = create_model(%{model_type: "stt", context_window: nil})
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models")
      view |> element("#edit-model-#{llm.id}") |> render_click()
      assert has_element?(view, "#model_context_window")

      {:ok, stt_view, _html} = live(conn, ~p"/catalog/models")
      stt_view |> element("#edit-model-#{stt.id}") |> render_click()
      refute has_element?(stt_view, "#model_context_window")
    end
  end

  describe "lista agrupada por laboratorio" do
    # El catálogo se recorre por marca: el encabezado viaja en la PRIMERA fila
    # del grupo (`.table` no dibuja filas separadoras).
    test "each lab heads its block, once", %{conn: conn} do
      a1 = create_model(%{name: "lab-a-1-#{unique()}", lab_key: "lab-a"})
      a2 = create_model(%{name: "lab-a-2-#{unique()}", lab_key: "lab-a"})
      b1 = create_model(%{name: "lab-b-1-#{unique()}", lab_key: "lab-b"})
      orphan = create_model(%{name: "sin-lab-#{unique()}", lab_key: nil})

      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/catalog/models")

      assert has_element?(view, "#model-lab-header-#{a1.id}")
      refute has_element?(view, "#model-lab-header-#{a2.id}")
      assert has_element?(view, "#model-lab-header-#{b1.id}")
      # Los modelos sin laboratorio también forman grupo, al final.
      assert has_element?(view, "#model-lab-header-#{orphan.id}")
    end

    # Dentro de cada laboratorio, los de estrella van arriba aunque el orden
    # elegido sea por columna: el `aa-plain` ordena antes por nombre, pero el
    # destacado abre el bloque (y se lleva el encabezado del grupo).
    test "the starred models open their lab block", %{conn: conn} do
      lab = "lab-pin-#{unique()}"
      plain = create_model(%{name: "aa-plain-#{unique()}", lab_key: lab, pinned: false})

      pinned =
        create_model(%{name: "zz-pinned-#{unique()}", lab_key: lab, pinned: true})

      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/catalog/models")

      # Ordenar por nombre pondría `aa-plain` antes que `zz-pinned`; la estrella
      # gana igual dentro del bloque.
      view
      |> element("button[phx-click='sort_models'][phx-value-field='name']")
      |> render_click()

      # El encabezado del laboratorio viaja en la primera fila del grupo.
      assert has_element?(view, "#model-lab-header-#{pinned.id}")
      refute has_element?(view, "#model-lab-header-#{plain.id}")
    end

    # `?edit=<id>` es el "Configurar modelo" de la página de lanes: abre el
    # formulario sin pasar por la lista.
    test "?edit=<id> opens the model form", %{conn: conn} do
      model = create_model()
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models?edit=#{model.id}")

      assert has_element?(view, "#model-form")
      assert has_element?(view, "#model_name[value='#{model.name}']")
    end

    test "?edit=<id> is a no-op for non-admins", %{conn: conn} do
      model = create_model()
      %{user: user, password: password} = register("user")
      conn = login(conn, user, password)

      # La página es sólo para admins: el redirect gana antes de cualquier form.
      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/catalog/models?edit=#{model.id}")
    end
  end

  describe "context window por tipo" do
    # Una fila histórica de audio puede traer un número guardado de antes de que
    # el campo fuera opcional: el anuncio se decide por TIPO, no por valor.
    test "a type that does not use the window never announces it", %{conn: conn} do
      stt =
        create_model(%{
          name: "legacy-stt-#{unique()}",
          model_type: "stt",
          context_window: 8192
        })

      llm = create_model()

      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models")
      refute has_element?(view, "#model-ctx-#{stt.id}")
      assert has_element?(view, "#model-ctx-#{llm.id}")

      {:ok, page, _html} = live(conn, ~p"/catalog/models/#{stt.id}")
      refute has_element?(page, "#model-ctx")
    end
  end

  describe "marca del modelo" do
    test "con lab vinculado la marca es la del lab y no se ofrece icono propio", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      lab = create_custom_lab(%{"name" => "Mi Lab", "icon" => "hero-fire"})
      model_record = create_model(%{lab_key: lab.key})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models")

      # La card del listado ya lleva la marca del lab.
      assert has_element?(view, "#model-mark-#{model_record.id} .hero-fire")

      view |> element("#edit-model-#{model_record.id}") |> render_click()

      assert has_element?(view, "#model-mark-preview-inner .hero-fire")
      assert has_element?(view, "#model-mark-origin", "Marca del lab Mi Lab.")
      # Con un lab vinculado el icono propio queda en espera: no hay picker.
      refute has_element?(view, "#model-icon-picker")
    end

    test "sin lab la marca es el icono genérico y la paleta fija uno propio", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models")
      view |> element("#new-model-btn") |> render_click()
      view |> element("#pick-type-llm") |> render_click()
      view |> element("#wizard-custom") |> render_click()

      assert has_element?(view, "#model-icon-picker")
      assert has_element?(view, "#model-mark-preview-inner .hero-cpu-chip")
      assert has_element?(view, "#model-mark-origin", "Icono genérico")

      view |> element("#model-icon-choice-hero-bolt") |> render_click()
      assert has_element?(view, "#model-mark-preview-inner .hero-bolt")
      assert has_element?(view, "#model-mark-origin", "Icono propio del modelo.")

      view
      |> form("#model-form", %{
        model: %{name: "marca-propia", context_window: 128_000}
      })
      |> render_submit()

      saved = Tokengate.Providers.get_model_by_name("marca-propia")
      assert saved.icon == "hero-bolt"
      # Y la card del listado la reusa.
      assert has_element?(view, "#model-mark-#{saved.id} .hero-bolt")
    end

    test "un lab_key sin fila en labs se sigue ofreciendo en el select", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      model_record = create_model(%{lab_key: "lab-fantasma", icon: "hero-rocket-launch"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models")
      view |> element("#edit-model-#{model_record.id}") |> render_click()

      # Si el select no pudiera representarlo, guardar borraría el vínculo.
      assert has_element?(view, "#model-form option[value='lab-fantasma']")
      # Un vínculo sin fila no da marca: manda el icono propio del modelo.
      assert has_element?(view, "#model-mark-preview-inner .hero-rocket-launch")
      assert has_element?(view, "#model-icon-picker")
    end
  end

  # -- Provider + API key in one modal ---------------------------------------

  describe "provider then API key" do
    test "picking a provider narrows the credentials to its own keys", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      provider = create_keyed_provider("alpha", %{name: "Alpha Cloud"})
      _ = create_keyed_provider("beta", %{name: "Beta Cloud"})

      {:ok, alpha_cred} =
        Providers.create_credential(%{
          provider_id: provider.id,
          name: "Alpha key",
          api_key_encrypted: "«redacted:sk-…»",
          status: "active"
        })

      model_record = create_model(%{name: "nano"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()
      # La lista de proveedores es la de TODOS los activos (el espejo de models.dev
      # se retiró): el buscador es como el operador llega al suyo.
      view |> element("#provider-search") |> render_change(%{"q" => "Alpha"})
      view |> element("#provider-row-alpha") |> render_click()

      assert has_element?(view, "#selected-provider")

      # The credential select holds only THIS provider's keys.
      html = render(view)
      assert html =~ "Alpha key"
      refute html =~ "Beta key"

      # The one existing key is preselected: nothing to choose.
      assert has_element?(
               view,
               "select[name='model_provider[credential_id]'] option[value='#{alpha_cred.id}'][selected]"
             )
    end

    test "picking the API key derives its provider, and nothing is prefilled from a catalog", %{
      conn: conn
    } do
      %{user: admin, password: password} = register("admin")

      provider = create_keyed_provider("alpha", %{name: "Alpha Cloud"})

      {:ok, cred} =
        Providers.create_credential(%{
          provider_id: provider.id,
          name: "Alpha key",
          api_key_encrypted: "«redacted:sk-…»",
          status: "active"
        })

      model_record = create_model(%{name: "nano-key"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()

      # Nothing picked yet: no provider chip, and the key list is open.
      refute has_element?(view, "#selected-provider")

      # Choosing ONLY the key resolves the provider (no provider click).
      view
      |> form("#model-provider-form", %{model_provider: %{credential_id: cred.id}})
      |> render_change()

      assert has_element?(view, "#selected-provider")
      assert render(view) =~ "Alpha Cloud"

      # El espejo de models.dev se retiró: el id del modelo y los precios son del
      # operador (la lista viva del proveedor es la que sugiere el id), así que
      # aquí no hay NADA prellenado.
      refute has_element?(
               view,
               "input[name='model_provider[provider_model]'][value='openai/gpt-5-nano']"
             )

      refute has_element?(
               view,
               "input[name='model_provider[input_cost_per_million]'][value^='0.5']"
             )
    end

    test "an operator-typed provider model survives picking the API key", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      provider = create_keyed_provider("alpha", %{name: "Alpha Cloud"})

      {:ok, cred} =
        Providers.create_credential(%{
          provider_id: provider.id,
          name: "Alpha key",
          api_key_encrypted: "«redacted:sk-…»",
          status: "active"
        })

      model_record = create_model(%{name: "nano-typed"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()

      typed = %{
        provider_model: "mi-tier-dedicado",
        priority: 7
      }

      view
      |> form("#model-provider-form", %{model_provider: typed})
      |> render_change()

      # Picking the key re-renders the form: what the operator already typed
      # (and phx-change just submitted) must survive.
      view
      |> form("#model-provider-form", %{model_provider: Map.put(typed, :credential_id, cred.id)})
      |> render_change()

      assert has_element?(
               view,
               "input[name='model_provider[provider_model]'][value='mi-tier-dedicado']"
             )

      assert has_element?(view, "input[name='model_provider[priority]'][value='7']")
    end

    test "a provider with no key can get one without leaving the modal", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      provider = create_keyed_provider("alpha", %{name: "Alpha Cloud"})
      model_record = create_model(%{name: "nano3"})

      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()
      # La lista de proveedores es la de TODOS los activos (el espejo de models.dev
      # se retiró): el buscador es como el operador llega al suyo.
      view |> element("#provider-search") |> render_change(%{"q" => "Alpha"})
      view |> element("#provider-row-alpha") |> render_click()

      assert has_element?(view, "#no-credentials-hint")

      view |> element("#new-credential-inline") |> render_click()
      assert has_element?(view, "#inline-credential-form")
      assert has_element?(view, "#inline-credential")

      view
      |> form("#inline-credential", %{
        "credential" => %{
          "name" => "Primera key",
          "api_key_encrypted" => "«redacted:sk-…»"
        }
      })
      |> render_submit()

      # Created, and left selected: the model is one click from routable.
      [credential] = Providers.list_credentials_for_provider(provider.id)
      assert credential.name == "Primera key"
      refute has_element?(view, "#no-credentials-hint")

      assert has_element?(
               view,
               "select[name='model_provider[credential_id]'] option[value='#{credential.id}'][selected]"
             )
    end

    test "the whole flow creates a routable model_provider", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      provider = create_keyed_provider("alpha", %{name: "Alpha Cloud"})
      model_record = create_model(%{name: "nano4"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()
      # La lista de proveedores es la de TODOS los activos (el espejo de models.dev
      # se retiró): el buscador es como el operador llega al suyo.
      view |> element("#provider-search") |> render_change(%{"q" => "Alpha"})
      view |> element("#provider-row-alpha") |> render_click()
      view |> element("#new-credential-inline") |> render_click()

      view
      |> form("#inline-credential", %{
        "credential" => %{"name" => "Prod", "api_key_encrypted" => "sk-prod-9999"}
      })
      |> render_submit()

      view
      |> form("#model-provider-form", %{
        "model_provider" => %{
          "provider_model" => "accounts/alpha/tier-dedicado",
          "enabled" => "true"
        }
      })
      |> render_submit()

      [mp] = Providers.list_model_providers(model_record.id)
      assert mp.provider_model == "accounts/alpha/tier-dedicado"
      assert mp.credential.provider_id == provider.id
      assert mp.enabled == true
    end

    test "a custom model keeps every active provider to choose from", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      _ = create_keyed_provider("alpha", %{name: "Alpha Cloud"})
      _ = create_keyed_provider("beta", %{name: "Beta Cloud"})

      # Sin catálogo no hay nada que acote: se ofrece toda la lista activa y el
      # buscador es como el operador llega al suyo.
      model_record = create_model(%{name: "by-hand"})
      conn = login(conn, admin, password)

      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")
      view |> element("#new-ap-#{model_record.id}") |> render_click()

      assert has_element?(view, "#provider-search")

      view |> element("#provider-search") |> render_change(%{"q" => "Alpha"})
      assert has_element?(view, "#provider-row-alpha")

      view |> element("#provider-search") |> render_change(%{"q" => "Beta"})
      assert has_element?(view, "#provider-row-beta")
    end
  end

  # -- El paso 3: lo que el proveedor publica para el tipo elegido -------------

  describe "el listado del proveedor por tipo" do
    setup do
      %{url: serve_listing!()}
    end

    # El upstream de mentira: el catálogo GENERAL (`/models`) trae un chat y un
    # embedding; el POR SERVICIO (`?output_modalities=…`) trae un id que ningún
    # patrón clasificaría, así que sólo puede llegar por esa puerta. Ephemeral
    # port: the listener lives only for this test.
    defp serve_listing! do
      port = Tokengate.TestPort.free_port()

      start_supervised!({Bandit, plug: &listing_plug/2, scheme: :http, ip: :loopback, port: port})

      "http://127.0.0.1:#{port}/v1"
    end

    defp listing_plug(conn, _opts) do
      body =
        if conn.query_string == "" do
          %{"data" => [%{"id" => "gpt-5-nano"}, %{"id" => "google/gemini-embedding-001"}]}
        else
          %{"data" => [%{"id" => "voz-de-mentira"}]}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(body))
    end

    defp keyed!(provider, name) do
      {:ok, credential} =
        Providers.create_credential(%{
          provider_id: provider.id,
          name: name,
          api_key_encrypted: "sk-#{name}",
          status: "active"
        })

      credential
    end

    test "el catálogo general se acota al TIPO elegido", %{url: url} do
      provider = create_keyed_provider("acme", %{name: "Acme", base_url: url})
      credential = keyed!(provider, "acme")

      # El proveedor publica las dos cosas; el paso 3 ofrece la del tipo.
      assert {:ok, ids} = ModelsLive.list_provider_models(provider, credential, "llm")
      assert ids == ["gpt-5-nano"]

      assert {:ok, ids} = ModelsLive.list_provider_models(provider, credential, "embedding")
      assert ids == ["google/gemini-embedding-001"]
    end

    test "un catálogo POR SERVICIO se usa tal cual, sin filtrar por familia", %{url: url} do
      seed_mirror!()

      provider =
        Tokengate.Providers.Provider
        |> Repo.get_by(key: "openrouter")
        |> Ecto.Changeset.change(base_url: url)
        |> Repo.update!()

      credential = keyed!(provider, "openrouter")

      assert {:ok, ["voz-de-mentira"]} =
               ModelsLive.list_provider_models(provider, credential, "stt")
    end

    test "un proveedor que no publica ese tipo devuelve lista vacía", %{url: url} do
      provider = create_keyed_provider("acme-sin-image", %{name: "Acme 2", base_url: url})
      credential = keyed!(provider, "acme-sin-image")

      assert {:ok, []} = ModelsLive.list_provider_models(provider, credential, "image")
    end

    test "un upstream que no responde es un ERROR, no una lista vacía" do
      provider =
        create_keyed_provider("dead-upstream", %{name: "Dead", base_url: "http://localhost:1"})

      credential = keyed!(provider, "dead-upstream")

      assert {:error, _reason} = ModelsLive.list_provider_models(provider, credential, "llm")
    end
  end

  # TypeSafe publica sólo el endpoint de decisiones y su catálogo no está en
  # models.dev: la semilla curada ES la lista cuando todavía no hay con qué
  # listarlo en vivo.
  test "decision: el paso 3 ofrece la semilla curada de TypeSafe", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()

    # TypeSafe es code-owned (el sync lo materializa); su base URL apunta a un
    # upstream muerto para que el listado en vivo no salga a la red.
    provider =
      Tokengate.Providers.Provider
      |> Repo.get_by(key: "typesafe")
      |> Ecto.Changeset.change(base_url: "http://localhost:1")
      |> Repo.update!()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "jev",
        api_key_encrypted: "sk-jev",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-decision") |> render_click()
    view |> element("#wizard-provider-typesafe") |> render_click()

    # Paso 2: la key (TypeSafe tiene una sola).
    view
    |> element("#wizard-credential-form")
    |> render_change(%{"credential_id" => credential.id})

    view |> element("#wizard-continue") |> render_click()

    # Paso 3: los dos aliases de Jev, de la semilla.
    assert has_element?(view, "#wizard-model-#{ModelsLive.dom_key("jev-latest")}")
    assert has_element?(view, "#wizard-model-#{ModelsLive.dom_key("jev-1.13.0")}")

    # Y elegir uno lleva al paso 4 con el id que viajará al upstream.
    view
    |> element("#wizard-model-#{ModelsLive.dom_key("jev-latest")}")
    |> render_click()

    assert has_element?(view, "#model-form")
    assert has_element?(view, "input#wizard-provider-model[value='jev-latest']")
    assert has_element?(view, "#wizard-chosen-key")
  end

  # El paso 3 tiene TRES estados y cada uno manda al operador a un sitio
  # distinto: sin key (no se preguntó), error (se preguntó y no contestó) y
  # "no publica" (contestó y no trae nada del tipo). Un solo mensaje para los
  # tres manda a teclear a mano un id que sí existía.
  test "sin key elegida el paso 3 lo dice: no se preguntó al proveedor", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    # Un proveedor SIN semilla curada para el tipo (un custom): con la lista
    # vacía, el paso tiene que decir que falta la key — no que el proveedor no
    # publica nada.
    provider =
      create_keyed_provider("acme-sin-key", %{name: "Acme", base_url: "http://localhost:1"})

    # DOS keys: con una sola se preselecciona (no hay nada que elegir), así que
    # este estado necesita una elección real.
    for name <- ["prod", "dev"] do
      {:ok, _} =
        Providers.create_credential(%{
          provider_id: provider.id,
          name: name,
          api_key_encrypted: "prueba-" <> name,
          status: "active"
        })
    end

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-provider-acme-sin-key") |> render_click()

    # Continuar SIN elegir la key: no hay a quién preguntar.
    view |> element("#wizard-continue") |> render_click()

    assert has_element?(view, "#wizard-models-need-key")
    refute has_element?(view, "#wizard-models-empty")
    assert has_element?(view, "#wizard-models-key")
  end

  test "un upstream que no contesta se muestra como error, no como 'no publica'", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()

    provider =
      Tokengate.Providers.Provider
      |> Repo.get_by(key: "openrouter")
      |> Ecto.Changeset.change(base_url: "http://localhost:1")
      |> Repo.update!()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "muerta",
        api_key_encrypted: "sk-muerta",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-image") |> render_click()
    view |> element("#wizard-provider-openrouter") |> render_click()

    view
    |> element("#wizard-credential-form")
    |> render_change(%{"credential_id" => credential.id})

    view |> element("#wizard-continue") |> render_click()

    # El listado falla: el motivo se ve, y NO se dice que el proveedor no
    # publica nada (manda a teclear un id que sí existe).
    assert eventually(fn -> has_element?(view, "#wizard-models-error") end)
    refute has_element?(view, "#wizard-models-empty")
    # La semilla curada del tipo sigue ofreciéndose mientras tanto.
    assert has_element?(view, "#wizard-model-#{ModelsLive.dom_key("openai/gpt-image-2")}")
  end

  # La relación que un modelo TIENE es con sus API keys (cada una de un
  # proveedor), no con un "proveedor" suelto. El modal de edición la muestra, y
  # no inventa un paso de proveedor que en edición no existe.
  test "el modal de edición muestra las keys del modelo y ningún proveedor fantasma", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    provider = create_keyed_provider("acme-lane", %{name: "Acme Cloud"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "Prod",
        api_key_encrypted: "prueba-prod-1234",
        status: "active"
      })

    model_record = create_model(%{name: "con-lane"})

    {:ok, _lane} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "accounts/acme/tier-1",
        priority: 1,
        enabled: true
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#edit-model-#{model_record.id}") |> render_click()

    assert has_element?(view, "#model-serving-lanes")
    lane = element(view, "#model-serving-lanes") |> render()

    # La fila se identifica por la KEY, y nada más: el proveedor que la posee no
    # se pinta en el modelo — no es una relación suya.
    assert lane =~ "Prod"
    assert lane =~ "accounts/acme/tier-1"
    refute lane =~ "Acme Cloud"

    # Y no hay ningún enlace que "vincule el modelo a un proveedor".
    refute has_element?(view, "#model-lanes-providers-link")

    # La edición no tiene pasos de proveedor/key/modelo: ni migas ni chip.
    refute has_element?(view, "#model-wizard-steps")
    refute has_element?(view, "#wizard-chosen-provider")
    refute has_element?(view, "#wizard-lane")
  end

  # La columna «API key» del listado dice QUÉ key sirve al modelo, pero no de
  # quién es: el proveedor dueño viaja como etiqueta dentro de la misma celda.
  test "el listado de API keys etiqueta el proveedor dueño de cada key", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_keyed_provider("acme-owner", %{name: "Acme Cloud Owner"})
    model_record = create_model(%{name: "con-dueno"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "Prod",
        api_key_encrypted: "prueba-owner-1234",
        status: "active"
      })

    {:ok, lane} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        credential_id: credential.id,
        provider_model: "accounts/acme/tier-3",
        priority: 1,
        enabled: true
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model_record.id}")

    # La etiqueta lleva el proveedor que posee la key…
    assert has_element?(view, "#ap-provider-#{lane.id}", "Acme Cloud Owner")

    # …y la fila sigue identificándose por la key (alias + sufijo).
    row = element(view, "#model-provider-#{lane.id}") |> render()
    assert row =~ "Prod"
    assert row =~ "1234"
  end

  test "cambiar un lane desde el modal del modelo navega a su página", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider = create_keyed_provider("acme-lane2", %{name: "Acme Cloud 2"})
    model_record = create_model(%{name: "con-lane-2"})

    _lane =
      create_model_provider(model_record, provider, %{provider_model: "accounts/acme/tier-2"})

    [lane] = Providers.list_model_providers(model_record.id)

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#edit-model-#{model_record.id}") |> render_click()

    # El "Change" del lane ya no abre un modal encima del modal: cierra el del
    # modelo navegando a la página del modelo con el modal del lane abierto.
    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#model-lane-change-#{lane.id}") |> render_click()

    assert to == "/catalog/models/#{model_record.id}?edit=#{lane.id}"

    {:ok, lane_view, _html} = live(conn, to)
    assert has_element?(lane_view, "#model-provider-form")
  end

  # Un proveedor con UNA sola API key no deja nada que elegir: se preselecciona
  # (misma regla que el modal de lane) y el listado arranca al ENTRAR al paso 3.
  # Antes sólo se pedía al cambiar la key, así que una key ya elegida dejaba el
  # paso 3 vacío sin decir nada.
  test "una sola key se preselecciona y el listado se pide al entrar al paso 3", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()

    provider =
      Tokengate.Providers.Provider
      |> Repo.get_by(key: "openrouter")
      |> Ecto.Changeset.change(base_url: "http://localhost:1")
      |> Repo.update!()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "unica",
        api_key_encrypted: "prueba-unica",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-image") |> render_click()
    view |> element("#wizard-provider-openrouter") |> render_click()

    # Paso 2: la key ya viene elegida.
    assert has_element?(
             view,
             "select#wizard-credential option[value='#{credential.id}'][selected]"
           )

    view |> element("#wizard-continue") |> render_click()

    # Paso 3: hay key, así que el mensaje de "falta la key" no aplica y la lista
    # está (la semilla del tipo, mientras el listado en vivo va y vuelve).
    refute has_element?(view, "#wizard-models-need-key")
    assert has_element?(view, "#wizard-models")
    assert has_element?(view, "#wizard-model-#{ModelsLive.dom_key("openai/gpt-image-2")}")
  end

  # El chip de la key decía "no key" con la key ya elegida: el label se calculaba
  # con el socket de ANTES de los assigns del pipe (en un pipe, `socket` es el de
  # fuera). La lista de credenciales es la fuente, no el socket.
  test "el paso 3 muestra la key elegida, no 'no key'", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    provider =
      create_keyed_provider("acme-label", %{name: "Acme Label", base_url: "http://localhost:1"})

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "Produccion",
        api_key_encrypted: "prueba-label-9999",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-provider-acme-label") |> render_click()

    # Paso 2: la única key viene elegida.
    assert has_element?(
             view,
             "select#wizard-credential option[value='#{credential.id}'][selected]"
           )

    view |> element("#wizard-continue") |> render_click()

    # Paso 3: el chip de la key lo dice, con su alias.
    assert has_element?(view, "#wizard-models-key")
    chip = element(view, "#wizard-models-key") |> render()
    assert chip =~ "Produccion"
    refute chip =~ "no key"
  end

  # El paso Data mostraba "Proveedor · modelo" + "no key": el proveedor repetido
  # y el modelo presentado como si estuviera vinculado a él. La relación es la
  # key; el proveedor es su dueño y no se repite.
  test "el paso Data no repite el proveedor: la key es la relación", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    provider =
      create_keyed_provider("acme-data", %{name: "Acme Data", base_url: "http://localhost:1"})

    {:ok, _credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "Prod",
        api_key_encrypted: "prueba-data-1234",
        status: "active"
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-provider-acme-data") |> render_click()
    view |> element("#wizard-continue") |> render_click()
    view |> element("#wizard-write-by-hand") |> render_click()

    # El bloque de la relación lleva la KEY, y el proveedor no se repite.
    assert has_element?(view, "#wizard-lane")
    lane = element(view, "#wizard-lane") |> render()

    assert lane =~ "Prod"
    refute lane =~ "Acme Data"
    assert has_element?(view, "input#wizard-provider-model")
  end

  # Un `phx-change` en un input SIN form ancestro no sale del navegador:
  # LiveView levanta "form events require the input to be inside a form"
  # (`view.ts`, `pushInput/6`) y el evento muere ahí. Los tests no lo ven porque
  # `render_change/3` despacha directo al servidor, así que la clase se pina por
  # ESTRUCTURA (el input dentro de su form) y por comportamiento a través del
  # form.
  test "el buscador de proveedores del paso 1 filtra desde su form", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    seed_mirror!()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()

    # El input vive dentro de un form (sin él, el navegador no manda el evento).
    assert has_element?(view, "form#wizard-provider-search-form input#wizard-provider-search")

    view |> element("#wizard-provider-search-form") |> render_change(%{"q" => "fireworks"})

    assert has_element?(view, "#wizard-provider-fireworks-ai")
    refute has_element?(view, "#wizard-provider-302ai")
  end

  # L37 — el scope "group"/"member" es una frontera de permisos: sin una
  # selección real el lane debe rechazarse. Antes el builder de targets devolvía
  # siempre al menos [ap_params], así que el guard `targets == []` era
  # inalcanzable y un lane "exclusivo" vacío se guardaba GLOBAL (visible para
  # todos).
  describe "lane exclusivo sin selección (L37)" do
    setup %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      provider = create_provider()
      model_record = create_model()

      {:ok, credential} =
        Providers.create_credential(%{
          provider_id: provider.id,
          api_key_encrypted: "sk-test",
          status: "active"
        })

      %{conn: login(conn, admin, password), model_record: model_record, credential: credential}
    end

    test "alta con scope group/member sin selección: flash de error y cero filas", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/catalog/models/#{ctx.model_record.id}")
      view |> element("#new-ap-#{ctx.model_record.id}") |> render_click()

      submit = fn ->
        view
        |> form("#model-provider-form", %{
          model_provider: %{
            credential_id: ctx.credential.id,
            provider_model: "gpt-4o-no-target",
            priority: 1,
            enabled: true
          }
        })
        |> render_submit()
      end

      view |> render_click("change_scope", %{"scope" => "group"})
      assert submit.() =~ "Selecciona al menos un perfil de límites o usuario"

      view |> render_click("change_scope", %{"scope" => "member"})
      assert submit.() =~ "Selecciona al menos un perfil de límites o usuario"

      # El formulario sigue abierto para corregir la selección.
      assert has_element?(view, "#model-provider-form")

      rows =
        Repo.all(
          from mp in Tokengate.Providers.ModelProvider,
            where: mp.model_id == ^ctx.model_record.id
        )

      assert rows == []
    end

    test "edición: cambiar a member sin elegir usuario no degrada el lane a global", ctx do
      {:ok, ap} =
        Providers.create_model_provider(%{
          model_id: ctx.model_record.id,
          credential_id: ctx.credential.id,
          provider_model: "gpt-4o-original",
          priority: 1,
          enabled: true
        })

      {:ok, view, _html} = live(ctx.conn, ~p"/catalog/models/#{ctx.model_record.id}")
      view |> element("#edit-ap-#{ap.id}") |> render_click()
      view |> render_click("change_scope", %{"scope" => "member"})

      html =
        view
        |> form("#model-provider-form", %{
          model_provider: %{
            credential_id: ctx.credential.id,
            provider_model: "gpt-4o-edit",
            priority: 1
          }
        })
        |> render_submit()

      assert html =~ "Selecciona al menos un perfil de límites o usuario"

      ap = Providers.get_model_provider!(ap.id)
      assert ap.exclusive_to_group_id == nil
      assert ap.exclusive_to_group_member_id == nil
      assert ap.provider_model == "gpt-4o-original"
    end

    # El guard no puede dar falsos positivos: editar un lane que YA es
    # exclusivo (el picker viene prellenado desde el row) debe guardar normal.
    test "edición de un lane ya exclusivo conserva su grupo al guardar", ctx do
      {:ok, group} = Accounts.create_group(%{name: "Scope #{unique()}"})

      {:ok, ap} =
        Providers.create_model_provider(%{
          model_id: ctx.model_record.id,
          credential_id: ctx.credential.id,
          provider_model: "gpt-4o-group",
          priority: 1,
          enabled: true,
          exclusive_to_group_id: group.id
        })

      {:ok, view, _html} = live(ctx.conn, ~p"/catalog/models/#{ctx.model_record.id}")
      view |> element("#edit-ap-#{ap.id}") |> render_click()

      view
      |> form("#model-provider-form", %{
        model_provider: %{
          credential_id: ctx.credential.id,
          provider_model: "gpt-4o-group-renamed",
          priority: 2
        }
      })
      |> render_submit()

      ap = Providers.get_model_provider!(ap.id)
      assert ap.provider_model == "gpt-4o-group-renamed"
      assert ap.priority == 2
      assert ap.exclusive_to_group_id == group.id
    end

    # L38 — doble click en Guardar o submit encolado justo detrás de Cancelar
    # llegan con `editing_ap_id` nil. Sin catch-all eso era un
    # FunctionClauseError y el LiveView se perdía.
    test "submit con id de edición stale tras Cancelar: no-op, sin crash", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/catalog/models/#{ctx.model_record.id}")
      view |> element("#new-ap-#{ctx.model_record.id}") |> render_click()
      view |> render_click("cancel_model_provider")

      html =
        render_click(view, "save_model_provider", %{
          "model_provider" => %{
            "credential_id" => ctx.credential.id,
            "provider_model" => "gpt-4o-late",
            "priority" => 1,
            "enabled" => true
          }
        })

      refute html =~ "Something went wrong"
      assert has_element?(view, "#new-ap-#{ctx.model_record.id}")

      rows =
        Repo.all(
          from mp in Tokengate.Providers.ModelProvider,
            where: mp.model_id == ^ctx.model_record.id
        )

      assert rows == []
    end

    test "save_guard_rails con id stale tras Cancelar: no-op, sin crash", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/catalog/models")

      view |> render_click("edit_guard_rails", %{"id" => ctx.model_record.id})
      view |> render_click("cancel_guard_rails")

      html =
        render_click(view, "save_guard_rails", %{
          "model" => %{"guard_rails" => "late-edit", "prompt_cache_enabled" => "true"}
        })

      refute html =~ "Something went wrong"
      assert has_element?(view, "#guard-rails-#{ctx.model_record.id}")
      refute Providers.get_model!(ctx.model_record.id).guard_rails == "late-edit"
    end
  end

  ## Pools en el listado y en el modal -------------------------------------

  test "lane_provider_count cuenta el proveedor del pool (no un nil)", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    provider_a = create_keyed_provider("acme-pool-a", %{name: "Acme Pool A"})
    provider_b = create_keyed_provider("acme-pool-b", %{name: "Acme Pool B"})
    model_record = create_model(%{name: "con-pool"})

    # Un lane de una key del proveedor A …
    _lane_a = create_model_provider(model_record, provider_a)

    # … y un lane montado en un pool del proveedor B: no tiene credential_id.
    pool = create_pool(provider_b, "Pool del índice")
    add_pool_member(pool, create_credential(provider_b, "Key del pool"))

    {:ok, pool_lane} =
      Providers.create_model_provider(%{
        model_id: model_record.id,
        pool_id: pool.id,
        provider_model: "acme/pool",
        priority: 3,
        enabled: true
      })

    lanes = Providers.list_all_model_providers(model_record.id)
    assert ModelsLive.lane_count(%{model_providers: lanes}) == 2
    assert ModelsLive.lane_provider_count(%{model_providers: lanes}) == 2

    # El conteo lee el pool PRECARGADO (el struct crudo del create no lo trae).
    loaded_pool_lane = Enum.find(lanes, &(&1.id == pool_lane.id))
    assert ModelsLive.lane_pool_member_count(loaded_pool_lane) == 1
    assert ModelsLive.lane_pool_member_count(pool_lane) == 0

    # La guarda que evita el colapso: dos lanes de pool de proveedores distintos
    # son DOS. Mapeando `credential_id` a secas ambos serían `nil` y contarían 1.
    assert ModelsLive.lane_provider_count(%{
             model_providers: [
               %{credential_id: nil, pool: %{provider_id: "p1"}},
               %{credential_id: nil, pool: %{provider_id: "p2"}}
             ]
           }) == 2

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    view |> element("#edit-model-#{model_record.id}") |> render_click()

    # El modal de edición identifica el lane por su pool y su conteo, sin
    # reventar por la credencial nil.
    assert has_element?(view, "#lane-pool-name-#{pool_lane.id}", "Pool del índice")
    assert has_element?(view, "#lane-pool-badge-#{pool_lane.id}", "1 key(s)")
    assert has_element?(view, "#model-lane-#{pool_lane.id}")
  end

  ## W5 — ids del cliente, borrado bajo lock y tipos ofrecidos ----------------

  # Todo handler del catálogo recibe ids del socket: un no-UUID y un UUID
  # inexistente son no-ops, nunca CastError/NoResultsError.
  test "forged ids in the model handlers are no-ops, never crashes", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model()
    lane = create_model_provider(model_record, create_provider())

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    for bad <- ["no-es-un-uuid", "2f1c2b1e-0000-4000-8000-000000000000"] do
      render_hook(view, "delete_model", %{"id" => bad})
      render_hook(view, "edit_model", %{"id" => bad})
      render_hook(view, "toggle_pin", %{"id" => bad})
      render_hook(view, "edit_guard_rails", %{"id" => bad})
      render_hook(view, "edit_model_provider_from_modal", %{"id" => bad})
    end

    assert Providers.get_model(model_record.id) != nil
    assert Providers.get_model_provider(lane.id) != nil
    refute has_element?(view, "#model-form")
  end

  # El check-then-delete corre bajo lock y con el estado VIVO: un lane asignado
  # después del render sigue bloqueando el borrado.
  test "a lane assigned after the render still blocks the delete", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    model_record = create_model()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    # El modelo se sirve mientras la página está abierta.
    _lane = create_model_provider(model_record, create_provider())

    view |> element("#delete-model-#{model_record.id}") |> render_click()
    assert has_element?(view, "#delete-model-modal")
    view |> element("#confirm-delete-model") |> render_click()

    assert render(view) =~ "No se puede eliminar"
    assert Providers.get_model(model_record.id) != nil
  end

  test "search, ?q= param, type filter pills, sorting, stats link and modal type-picker", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    u = unique()
    Repo.delete_all(Tokengate.Providers.ModelProvider)
    Repo.delete_all(Providers.Model)

    lab = create_custom_lab(%{"name" => "Anthropic Search #{u}", "key" => "anthropic-#{u}"})

    m_llm =
      create_model(%{
        name: "alpha-llm-#{u}",
        model_type: "llm",
        pinned: false,
        lab_key: lab.key
      })

    # Mismo laboratorio y MISMO `pinned`: la lista agrupa por lab y los
    # destacados abren el bloque, así que el orden de las columnas sólo se
    # ejerce entre iguales (ver el describe de agrupación).
    m_img =
      create_model(%{name: "zeta-img-#{u}", model_type: "image", pinned: false, lab_key: lab.key})

    provider = create_provider()
    create_model_provider(m_img, provider)

    conn = login(conn, admin, password)

    # ?q= query param pre-filters on mount/handle_params
    {:ok, view, _html} = live(conn, ~p"/catalog/models?q=alpha-llm")
    assert has_element?(view, "#model-search[value='alpha-llm']")
    assert has_element?(view, "#model-link-#{m_llm.id}")
    refute has_element?(view, "#model-link-#{m_img.id}")

    # Clearing search brings all back; search by model name works
    view |> element("#search-form") |> render_change(%{"q" => "zeta-img"})
    refute has_element?(view, "#model-link-#{m_llm.id}")
    assert has_element?(view, "#model-link-#{m_img.id}")

    view |> element("#search-form") |> render_change(%{"q" => ""})
    assert has_element?(view, "#model-link-#{m_llm.id}")
    assert has_element?(view, "#model-link-#{m_img.id}")

    # Filter pills show All + active types present
    assert has_element?(view, "#model-filter-pills")
    assert has_element?(view, "#filter-model-type-all")
    assert has_element?(view, "#filter-model-type-llm")
    assert has_element?(view, "#filter-model-type-image")
    refute has_element?(view, "#filter-model-type-stt")

    view |> element("#filter-model-type-image") |> render_click()
    assert has_element?(view, "#filter-model-type-image.btn-primary")
    assert has_element?(view, "#model-link-#{m_img.id}")
    refute has_element?(view, "#model-link-#{m_llm.id}")

    view |> element("#filter-model-type-all") |> render_click()
    assert has_element?(view, "#model-link-#{m_llm.id}")
    assert has_element?(view, "#model-link-#{m_img.id}")

    # Quick stats link in row actions
    assert has_element?(view, "a#stats-model-#{m_llm.id}[href='/stats/models/#{m_llm.id}']")

    # Sortable columns: name (asc -> desc), keys (desc -> asc)
    view |> element("button[phx-click='sort_models'][phx-value-field='name']") |> render_click()
    html_asc = render(view)
    assert order_before?(html_asc, "alpha-llm-#{u}", "zeta-img-#{u}")

    view |> element("button[phx-click='sort_models'][phx-value-field='name']") |> render_click()
    html_desc = render(view)
    assert order_before?(html_desc, "zeta-img-#{u}", "alpha-llm-#{u}")

    view |> element("button[phx-click='sort_models'][phx-value-field='keys']") |> render_click()
    html_keys = render(view)
    assert order_before?(html_keys, "zeta-img-#{u}", "alpha-llm-#{u}")

    # Canonical <.modal> type-picker with Escape + close button
    view |> element("#new-model-btn") |> render_click()

    assert has_element?(
             view,
             "#model-type-picker[phx-window-keydown='cancel_form'][phx-key='Escape']"
           )

    assert has_element?(view, "#model-type-picker button[aria-label]")
    view |> element("#model-type-picker button[aria-label]") |> render_click()
    refute has_element?(view, "#model-type-picker")
  end

  test "wizard step 1 wraps provider logos in canonical bg-white chip", %{conn: conn} do
    seed_mirror!()
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()

    assert has_element?(view, "#wizard-provider-openrouter span.bg-white img[data-logo]")

    assert has_element?(
             view,
             "#wizard-provider-openrouter span.bg-white .hero-server-stack.hidden"
           )
  end

  # El paso 0 no puede ofrecer un tipo que el gateway no sabe servir, y el
  # vocabulario de capabilities es EXACTAMENTE el de las rutas.
  test "every offered type has a /v1 route and matches the catalog vocabulary" do
    alias Tokengate.Providers.Catalog

    routed_types = ModelsLive.type_endpoint_pairs() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    assert Enum.sort(Catalog.served_capabilities()) == routed_types
    assert Enum.sort(Catalog.capabilities()) == routed_types

    for {_label, type, _icon} <- ModelsLive.model_type_choices() do
      assert type in routed_types
      assert ModelsLive.type_endpoint(type)
    end
  end

  test "saves manual informational market prices on model and displays them in table", %{
    conn: conn
  } do
    %{user: admin, password: password} = register("admin")
    model = create_model(%{name: "mkt-manual-#{unique()}"})
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#edit-model-#{model.id}") |> render_click()

    assert has_element?(view, "#model-market-section")
    assert has_element?(view, "#fetch-market-price-btn")

    view
    |> form("#model-form", %{
      "model" => %{
        "market_input_price_per_1m" => "2.50",
        "market_output_price_per_1m" => "10.00",
        "market_cache_price_per_1m" => "1.25"
      }
    })
    |> render_change()

    view
    |> form("#model-form", %{
      "model" => %{
        "market_input_price_per_1m" => "2.50",
        "market_output_price_per_1m" => "10.00",
        "market_cache_price_per_1m" => "1.25"
      }
    })
    |> render_submit()

    updated = Providers.get_model!(model.id)
    assert updated.market_price_source == "manual"
    assert Decimal.equal?(updated.market_input_price_per_1m, Decimal.new("2.5"))
    assert Decimal.equal?(updated.market_output_price_per_1m, Decimal.new("10.0"))
    assert Decimal.equal?(updated.market_cache_price_per_1m, Decimal.new("1.25"))

    assert has_element?(view, "#model-market-price-#{model.id}", "$2.5 / $10")
  end

  # El precio de la lista se lee con la unidad del lane: un TTS en caracteres
  # dice "/1K chars" (ElevenLabs cobra $40/M characters), no "/1K" pelado. Y la
  # referencia de mercado —precios por millón de TOKENS— no se pinta donde el
  # modelo no cobra tokens: sería ruido, o una mentira.
  test "the list reads a voice lane with its own unit and hides the token market ref",
       %{conn: conn} do
    tts =
      create_model(%{
        model_type: "tts",
        context_window: nil,
        market_input_price_per_1m: Decimal.new("2.5"),
        market_output_price_per_1m: Decimal.new("10.0"),
        market_price_source: "manual"
      })

    lane =
      create_model_provider(tts, create_provider(), %{
        pricing_unit: "per_1k_characters",
        unit_cost: Decimal.new("0.04")
      })

    assert lane.pricing_unit == "per_1k_characters"

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    assert has_element?(view, "#model-price-#{tts.id}", "$0.04")
    assert has_element?(view, "#model-price-#{tts.id}", "/1K chars")
    refute has_element?(view, "#model-market-price-#{tts.id}")
  end

  test "fetch from models.dev button prefills market prices from cached index", %{conn: conn} do
    Tokengate.Providers.MarketPrices.clear_index()

    on_exit(fn -> Tokengate.Providers.MarketPrices.clear_index() end)

    u = unique()
    model = create_model(%{name: "gpt-fetch-#{u}"})

    Tokengate.Providers.MarketPrices.extract_index(%{
      "openai" => %{
        "models" => %{
          "gpt-fetch-#{u}" => %{
            "cost" => %{"input" => 1.75, "output" => 7.0, "cache_read" => 0.45}
          }
        }
      }
    })
    |> Tokengate.Providers.MarketPrices.put_index()

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#edit-model-#{model.id}") |> render_click()
    view |> element("#fetch-market-price-btn") |> render_click()
    render_async(view)

    assert has_element?(view, "#market-lookup-status", "models.dev")

    view |> form("#model-form", %{}) |> render_submit()

    updated = Providers.get_model!(model.id)
    assert updated.market_price_source == "models.dev"
    assert Decimal.equal?(updated.market_input_price_per_1m, Decimal.new("1.75"))
    assert Decimal.equal?(updated.market_output_price_per_1m, Decimal.new("7.0"))
    assert Decimal.equal?(updated.market_cache_price_per_1m, Decimal.new("0.45"))
  end

  test "wizard_pick_model prefills lab_key, context_window and market prices from models.dev index",
       %{conn: conn} do
    Tokengate.Providers.MarketPrices.clear_index()
    on_exit(fn -> Tokengate.Providers.MarketPrices.clear_index() end)

    u = unique()
    provider = openrouter_provider!()

    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "or-#{u}",
        api_key_encrypted: "sk-or-#{u}",
        status: "active"
      })

    Tokengate.Providers.MarketPrices.extract_index(%{
      "openrouter" => %{
        "models" => %{
          "anthropic/claude-wizard-#{u}" => %{
            "cost" => %{"input" => 3.0, "output" => 15.0, "cache_read" => 0.3},
            "limit" => %{"context" => 200_000}
          }
        }
      }
    })
    |> Tokengate.Providers.MarketPrices.put_index()

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models")
    view |> element("#new-model-btn") |> render_click()
    view |> element("#pick-type-llm") |> render_click()
    view |> element("#wizard-provider-openrouter") |> render_click()

    view
    |> element("#wizard-credential-form")
    |> render_change(%{"credential_id" => credential.id})

    view |> element("#wizard-continue") |> render_click()

    render_click(view, "wizard_pick_model", %{"model" => "anthropic/claude-wizard-#{u}"})

    assert has_element?(view, "#model_name[value='claude-wizard-#{u}']")
    assert has_element?(view, "#model_context_window[value='200000']")
    assert has_element?(view, "#model_lab_key option[selected][value='anthropic']")
    assert has_element?(view, "#model_market_input_price_per_1m[value='3.000000']")
  end
end
