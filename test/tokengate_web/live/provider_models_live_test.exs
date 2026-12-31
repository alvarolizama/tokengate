defmodule TokengateWeb.ProviderModelsLiveTest do
  @moduledoc """
  `/catalog/providers/:id/models` is the Models tab of the provider detail
  page. The tab mounts the shared `ProviderModelsSection`, so the offers CRUD,
  the ordered key pool, the pricing, the upstream discover and the guards are
  exercised here against the real route.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Providers.ProviderLimits

  # Upstream local que publica dos modelos en /models: el picker del alta se
  # llena EN VIVO con la key default, sin tocar la red real.
  defmodule ModelsPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body = Jason.encode!(%{"data" => [%{"id" => "alpha-model"}, %{"id" => "beta-model"}]})
      conn |> put_resp_content_type("application/json") |> send_resp(200, body)
    end
  end

  defp unique, do: System.unique_integer([:positive])

  # Upstream discovery runs in an async task; wait for the loading status to
  # settle and render the resulting flash/markup.
  defp wait_discovery(view, attempts \\ 300)

  defp wait_discovery(view, attempts) when attempts > 0 do
    assigns = :sys.get_state(view.pid).socket.assigns

    if assigns[:pm_discovery_status] == :loading do
      Process.sleep(10)
      wait_discovery(view, attempts - 1)
    else
      render(view)
    end
  end

  defp wait_discovery(_view, 0), do: raise("discovery async never settled")

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-models-#{u}@example.com",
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
        email: "user-models-#{u}@example.com",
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
        Map.merge(%{name: "Prov #{u}", base_url: "https://api-#{u}.example.com/v1"}, attrs)
      )

    provider
  end

  defp create_key(provider, attrs) do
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

  # Los proveedores del catálogo pueden ya existir en la base de pruebas (su
  # key tiene índice único): se reutilizan y, si faltan, se dan de alta.
  defp catalog_provider(key) do
    case Tokengate.Repo.get_by(Providers.Provider, key: key) do
      nil -> create_provider(%{key: key})
      provider -> provider
    end
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()
    login(conn, admin, password)
  end

  defp models_path(provider), do: ~p"/catalog/providers/#{provider.id}/models"
  defp detail_path(provider), do: ~p"/catalog/providers/#{provider.id}"

  ## Permissions -----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, models_path(provider))
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, models_path(provider))
  end

  test "an unknown or malformed provider id falls back to the providers list", %{conn: conn} do
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: "/catalog/providers", flash: flash}}} =
             live(conn, ~p"/catalog/providers/2f1c2b1e-0000-4000-8000-000000000000/models")

    assert flash["error"] == "El proveedor ya no existe."

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, "/catalog/providers/no-es-un-uuid/models")
  end

  ## Tab -------------------------------------------------------------------

  test "the tab lists the provider's offers and marks itself in the nav", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    offer = create_offer(provider, %{upstream_model: "gpt-4o-mini", display_name: "Mini"})
    foreign = create_offer(other, %{upstream_model: "ajeno"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    assert has_element?(view, "#detail-nav-models[aria-current='page']")
    assert has_element?(view, "#detail-tab-panel-models")
    assert has_element?(view, "#provider-models-section-#{provider.id}")
    assert has_element?(view, "#provider-model-#{offer.id}", "gpt-4o-mini")
    assert has_element?(view, "#provider-model-#{offer.id}", "Mini")
    refute has_element?(view, "#provider-model-#{foreign.id}")
    assert has_element?(view, "#detail-models-count", "1")
    assert has_element?(view, "#detail-nav-models", "1")
  end

  test "a provider without offers shows the empty state", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)

    {:ok, view, _html} = live(conn, models_path(provider))

    assert has_element?(view, "#provider-models-empty")
    refute has_element?(view, "ul#provider-models")
  end

  ## CRUD ------------------------------------------------------------------

  test "creating an offer from the tab updates the list and the counters", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    assert has_element?(view, "#detail-nav-models", "0")

    view |> element("#detail-new-model") |> render_click()
    assert has_element?(view, "#provider-model-form")
    assert has_element?(view, "#pm-model-type option[value='llm']")

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{upstream_model: "gpt-4o-mini", display_name: "Mini", model_type: "llm"}
      )
      |> render_submit()

    assert html =~ "Modelo guardado."
    refute has_element?(view, "#provider-model-form")

    [offer] = Providers.list_provider_models(provider.id)
    assert offer.upstream_model == "gpt-4o-mini"
    assert offer.use_default_api_key
    assert offer.enabled

    assert has_element?(view, "#provider-model-#{offer.id}", "gpt-4o-mini")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "Default: Default")
    assert has_element?(view, "#detail-models-count", "1")
    assert has_element?(view, "#detail-nav-models", "1")
  end

  test "saving an enabled offer without complete pricing warns without blocking", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{upstream_model: "unpriced-model-#{unique()}"}
      )
      |> render_submit()

    # No bloquea: el guardado landed y el aviso viaja al lado del éxito.
    assert html =~ "Modelo guardado."
    assert html =~ "sin tarifas completas"

    [offer] = Providers.list_provider_models(provider.id)
    assert offer.upstream_model =~ "unpriced-model-"
    assert offer.enabled
  end

  test "a complete or zeroed pricing does not warn", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{upstream_model: "priced-model-#{unique()}"}
      )
      |> render_change()

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{input_cost_per_million: "0.15", output_cost_per_million: "0.6"}
      )
      |> render_submit()

    # Cobrada; también el free-tier (todas las tarifas en 0) no avisa.
    assert html =~ "Modelo guardado."
    refute html =~ "sin tarifas completas"

    view |> element("#detail-new-model") |> render_click()

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{
          upstream_model: "free-model-#{unique()}",
          input_cost_per_million: "0",
          output_cost_per_million: "0"
        }
      )
      |> render_submit()

    assert html =~ "Modelo guardado."
    refute html =~ "sin tarifas completas"
  end

  test "editing an offer saves the form and the picker fills the id", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    offer = create_offer(provider, %{upstream_model: "old-model", display_name: "Viejo"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#edit-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#provider-model-form")
    assert has_element?(view, "#provider_model_upstream_model[value='old-model']")

    # El chip del discover solo escribe el id en el form: es el picker.
    render_click(view, "pm_pick_discovered", %{"model" => "upstream/chosen"})
    assert has_element?(view, "#provider_model_upstream_model[value='upstream/chosen']")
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

  test "the ordered key pool and the pricing are saved from the tab", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100})
    key_a = create_key(provider, %{name: "Key A"})
    key_b = create_key(provider, %{name: "Key B"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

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

    assert has_element?(view, "#provider-model-pricing-#{offer.id}", "1M in 0.15")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "1. Key B")
    assert has_element?(view, "#provider-model-keys-#{offer.id}", "2. Key A")
  end

  test "toggling and deleting an offer from the tab", %{conn: conn} do
    provider = create_provider()
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    offer = create_offer(provider, %{upstream_model: "toggle-me"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    html = view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert html =~ "Modelo desactivado."
    refute Providers.get_provider_model!(offer.id).enabled

    html = view |> element("#toggle-pm-#{offer.id}") |> render_click()
    assert html =~ "Modelo activado."
    assert Providers.get_provider_model!(offer.id).enabled

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#delete-provider-model-modal")

    view |> element("#cancel-delete-provider-model") |> render_click()
    refute has_element?(view, "#delete-provider-model-modal")
    assert Providers.get_provider_model(offer.id)

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "Modelo eliminado."
    refute has_element?(view, "#provider-model-#{offer.id}")
    assert has_element?(view, "#provider-models-empty")
    refute Providers.get_provider_model(offer.id)
    assert has_element?(view, "#detail-nav-models", "0")
  end

  ## Tabs & picker ---------------------------------------------------------

  test "las pestañas del modal navegan sin perder lo escrito", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))
    view |> element("#detail-new-model") |> render_click()

    # La pestaña activa es Model; las demás siguen montadas pero ocultas.
    refute has_element?(view, "#pm-pane-model.hidden")
    assert has_element?(view, "#pm-pane-pricing.hidden")

    view
    |> form("#provider-model-form", provider_model: %{upstream_model: "escrito-a-mano"})
    |> render_change()

    view |> element("#wizard-crumb-pricing") |> render_click()
    refute has_element?(view, "#pm-pane-pricing.hidden")
    assert has_element?(view, "#pm-pane-model.hidden")

    view |> element("#wizard-crumb-model") |> render_click()
    assert has_element?(view, "#provider_model_upstream_model[value='escrito-a-mano']")
  end

  test "sin key el picker avisa y no llama al upstream", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))
    html = view |> element("#detail-new-model") |> render_click()

    assert html =~ "Este proveedor todavía no tiene API keys."
    refute has_element?(view, "#pm-model-picker")
  end

  test "el picker se llena solo con la key default y elegir escribe el id", %{conn: conn} do
    port = Tokengate.TestPort.free_port()
    start_supervised!({Bandit, plug: ModelsPlug, scheme: :http, ip: :loopback, port: port})
    provider = create_provider(%{base_url: "http://127.0.0.1:#{port}/v1"})
    key = create_key(provider, %{name: "Default"})
    {:ok, _provider} = Providers.set_default_api_key(provider, key)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))
    view |> element("#detail-new-model") |> render_click()
    _html = render_async(view)

    assert has_element?(view, "#pm-model-picker option[value='alpha-model']")
    assert has_element?(view, "#pm-model-picker option[value='beta-model']")

    view |> element("#pm-model-picker") |> render_change(%{"model" => "beta-model"})
    assert has_element?(view, "#provider_model_upstream_model[value='beta-model']")
  end

  ## Guards ----------------------------------------------------------------

  # El discover es una llamada autenticada al upstream: sin key avisa y no
  # llama.
  test "discover without a key asks for one and keeps the form", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()
    html = view |> element("#discover-provider-models-btn") |> render_click()

    assert html =~ "Agrega primero una API key a este proveedor"
    assert has_element?(view, "#provider-model-form")
  end

  test "an offer of another provider is not touched from the tab", %{conn: conn} do
    provider = create_provider()
    other = create_provider()
    foreign = create_offer(other, %{upstream_model: "ajena"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    html = render_click(view, "pm_toggle", %{"id" => foreign.id})

    assert html =~ "Este modelo no pertenece a este proveedor."
    assert Providers.get_provider_model!(foreign.id).upstream_model == "ajena"
  end

  test "switching tabs closes the offer form", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()
    assert has_element?(view, "#provider-model-form")

    view |> render_patch(detail_path(provider))
    refute has_element?(view, "#provider-model-form")

    view |> render_patch(models_path(provider))
    refute has_element?(view, "#provider-model-form")
  end

  # El discover es una llamada autenticada al upstream: la llamada puede
  # fallar, y eso se reporta sin tumbar el tab.
  test "un discover fallido se reporta sin cerrar el form", %{conn: conn} do
    provider = create_provider(%{base_url: "http://127.0.0.1:1/v1"})
    create_key(provider, %{name: "Prod"})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()
    html = view |> element("#discover-provider-models-btn") |> render_click()

    # The explicit Refresh is async: the flash lands from `handle_async`.
    html = wait_discovery(view)
    assert html =~ "No se pudieron listar los modelos de este proveedor."
    assert has_element?(view, "#provider-model-form")
    assert Process.alive?(view.pid)
  end

  # El lookup de precio de mercado también es async y de red: sin nombre en el
  # upstream avisa en vez de llamar.
  test "el lookup de precio de mercado exige el upstream model", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

    html = view |> element("#lookup-pm-market-price") |> render_click()
    assert html =~ "Escribe primero el modelo upstream"
  end

  # El select de tipo no ofrece tipos que el proveedor no sirve.
  test "el select de tipo se limita a las capabilities del provider", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding"]})
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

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
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#detail-new-model") |> render_click()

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
    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    assert has_element?(view, "#provider-model-limits-#{offer.id}", "RPM 500 (propio)")
    assert has_element?(view, "#provider-model-limits-#{offer.id}", "Conc. 8")

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    assert has_element?(view, "#provider_model_max_rpm[value='500']")
    assert has_element?(view, "#provider_model_max_concurrent[placeholder='8']")

    assert has_element?(
             view,
             "#provider_model_receive_timeout_ms[placeholder='#{ProviderLimits.default_receive_timeout_ms()}']"
           )

    assert has_element?(
             view,
             "#provider_model_first_token_timeout_ms[placeholder='#{ProviderLimits.default_first_token_timeout_ms()}']"
           )

    assert has_element?(view, "#pm-best-effort-tier")
  end

  test "best_effort_tier y first_token_timeout_ms se guardan desde el form", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100})
    key = create_key(provider, %{name: "Default"})
    {:ok, _} = Providers.set_default_api_key(provider, key)
    offer = create_offer(provider, %{upstream_model: "flexy"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#edit-pm-#{offer.id}") |> render_click()

    view
    |> form("#provider-model-form",
      provider_model: %{best_effort_tier: "true", first_token_timeout_ms: "45000"}
    )
    |> render_submit()

    updated = Providers.get_provider_model!(offer.id)
    assert updated.best_effort_tier
    assert updated.first_token_timeout_ms == 45_000

    view |> element("#edit-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#provider_model_first_token_timeout_ms[value='45000']")
    assert has_element?(view, "#pm-best-effort-tier[checked]")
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

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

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

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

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

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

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

  # El select de service tier ofrece los tiers DEL proveedor
  # (`ServiceTiers`) y es dueño de `extra_body["service_tier"]`.
  describe "service tier" do
    test "Fireworks ofrece Priority y Spot; el elegido se guarda y Standard lo borra", %{
      conn: conn
    } do
      provider = catalog_provider("fireworks-ai")

      offer =
        create_offer(provider, %{
          upstream_model: "tier-#{unique()}",
          extra_body: %{"service_tier" => "priority", "temperature" => 0.2}
        })

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      assert has_element?(view, "#pm-service-tier option[selected][value='priority']")
      assert has_element?(view, "#pm-service-tier option[value='spot']")
      # El Flex de Fireworks es un model ID, no un tier.
      refute has_element?(view, "#pm-service-tier option[value='flex']")

      # El select es dueño de la key: el JSON sólo muestra los demás overrides.
      refute has_element?(view, "#provider_model_extra_body_json", "service_tier")
      assert has_element?(view, "#provider_model_extra_body_json", "temperature")

      html =
        view
        |> form("#provider-model-form", provider_model: %{service_tier: "spot"})
        |> render_submit()

      assert html =~ "Modelo guardado."

      updated = Providers.get_provider_model!(offer.id)
      assert updated.extra_body == %{"service_tier" => "spot", "temperature" => 0.2}

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      assert has_element?(view, "#pm-service-tier option[selected][value='spot']")

      view
      |> form("#provider-model-form", provider_model: %{service_tier: ""})
      |> render_submit()

      assert Providers.get_provider_model!(offer.id).extra_body == %{"temperature" => 0.2}
    end

    test "OpenRouter ofrece sus propios tiers y la ayuda sigue al elegido", %{conn: conn} do
      provider = catalog_provider("openrouter")
      offer = create_offer(provider, %{upstream_model: "tier-#{unique()}"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      for tier <- ~w(flex priority ultrafast) do
        assert has_element?(view, "#pm-service-tier option[value='#{tier}']")
      end

      refute has_element?(view, "#pm-service-tier option[value='spot']")
      # Lo guardado es Standard: nada viaja en el body extra.
      assert has_element?(view, "#pm-service-tier option[selected][value='']")
      assert has_element?(view, "#pm-service-tier", ":nitro")

      view
      |> form("#provider-model-form", provider_model: %{service_tier: "flex"})
      |> render_change()

      assert has_element?(view, "#pm-service-tier", "prioridad de procesamiento")

      view
      |> form("#provider-model-form", provider_model: %{service_tier: "flex"})
      |> render_submit()

      assert Providers.get_provider_model!(offer.id).extra_body == %{"service_tier" => "flex"}
    end

    test "un proveedor sin tiers no ve el select y conserva el tier escrito en el JSON", %{
      conn: conn
    } do
      provider = create_provider()
      offer = create_offer(provider, %{extra_body: %{"service_tier" => "priority"}})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      refute has_element?(view, "#pm-service-tier")
      # Nadie más edita esa key: el JSON la sigue mostrando.
      assert has_element?(view, "#provider_model_extra_body_json", "service_tier")

      html =
        view
        |> form("#provider-model-form", provider_model: %{display_name: "Renamed"})
        |> render_submit()

      assert html =~ "Modelo guardado."
      assert Providers.get_provider_model!(offer.id).extra_body == %{"service_tier" => "priority"}
    end

    test "una oferta nueva arranca en Standard, también en Fireworks", %{conn: conn} do
      conn = admin_session(conn)

      for key <- ["fireworks-ai", "openrouter"] do
        {:ok, view, _html} = live(conn, models_path(catalog_provider(key)))

        view |> element("#detail-new-model") |> render_click()

        # Standard preseleccionado y NINGÚN tier pago: `priority` en Fireworks
        # cuesta más y se sirve antes que Standard, así que va a elegirse a mano.
        assert has_element?(view, "#pm-service-tier option[selected][value='']")
        refute has_element?(view, "#pm-service-tier option[selected][value='priority']")
      end
    end

    test "un tier fuera del catálogo no se guarda", %{conn: conn} do
      provider = catalog_provider("fireworks-ai")
      offer = create_offer(provider, %{upstream_model: "glm-5p3"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      # LiveViewTest already refuses a select value that is not among the
      # rendered options, so a forged submit goes straight to the event.
      html =
        render_submit(view, "pm_save", %{
          "provider_model" => %{
            "upstream_model" => offer.upstream_model,
            "model_type" => "llm",
            "enabled" => "true",
            "use_default_api_key" => "true",
            "service_tier" => "turbo"
          }
        })

      refute html =~ "Modelo guardado."
      assert html =~ "service_tier: is invalid"
      assert Providers.get_provider_model!(offer.id).extra_body == %{}
    end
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

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, models_path(provider))

    view |> element("#delete-pm-#{offer.id}") |> render_click()
    assert has_element?(view, "#delete-provider-model-modal")

    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "No se puede eliminar: una ruta de modelo aún usa esta oferta."
    assert has_element?(view, "#provider-model-#{offer.id}")
    assert Providers.get_provider_model(offer.id)
  end
end
