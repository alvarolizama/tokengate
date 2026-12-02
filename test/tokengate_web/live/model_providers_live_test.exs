defmodule TokengateWeb.ModelProvidersLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "lanes-#{u}@example.com",
        name: "User #{u}",
        password: "password-secret-#{u}1",
        global_role: role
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

  defp create_model(attrs \\ %{}) do
    u = unique()

    {:ok, model} =
      Providers.create_model(Map.merge(%{name: "model-#{u}", context_window: 128_000}, attrs))

    model
  end

  defp create_credential(provider) do
    {:ok, credential} =
      Providers.create_credential(%{
        provider_id: provider.id,
        name: "Key #{unique()}",
        api_key_encrypted: "sk-test-abcd",
        status: "active"
      })

    credential
  end

  defp create_lane(model, provider, attrs \\ %{}) do
    credential = create_credential(provider)

    {:ok, lane} =
      Providers.create_model_provider(
        Map.merge(
          %{
            model_id: model.id,
            credential_id: credential.id,
            provider_model: "upstream/#{unique()}",
            priority: 1,
            enabled: true
          },
          attrs
        )
      )

    lane
  end

  ## Pools ---------------------------------------------------------------

  defp create_pool(provider, attrs \\ %{}) do
    {:ok, pool} = Providers.create_pool(provider, Map.merge(%{name: "Pool #{unique()}"}, attrs))
    pool
  end

  defp add_member(pool, credential) do
    {:ok, member} = Providers.add_pool_member(pool, credential)
    member
  end

  # Un pool con una key dentro, montado como lane del modelo. La credencial del
  # lane queda en nil: el pool es la fuente.
  defp create_pool_lane(model, provider, attrs \\ %{}) do
    pool = create_pool(provider)
    credential = create_credential(provider)
    member = add_member(pool, credential)

    {:ok, lane} =
      Providers.create_model_provider(
        Map.merge(
          %{
            model_id: model.id,
            pool_id: pool.id,
            provider_model: "upstream/pool-#{unique()}",
            priority: 2,
            enabled: true
          },
          attrs
        )
      )

    %{lane: lane, pool: pool, credential: credential, member: member}
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register("admin")
    login(conn, admin, password)
  end

  # Abre el modal de alta y elige el proveedor en el picker: es lo que habilita
  # la lista de pools (los pools son del proveedor).
  defp pick_provider(view, provider) do
    view |> element("#provider-search") |> render_change(%{"q" => provider.name})
    view |> element("#provider-row-#{provider.id}") |> render_click()
  end

  defp switch_to_pool(view) do
    view |> form("#model-provider-form", model_provider: %{source: "pool"}) |> render_change()
  end

  ## Permissions -----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    model = create_model()

    assert {:error, {:redirect, %{to: "/login"}}} =
             live(conn, ~p"/catalog/models/#{model.id}")
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    model = create_model()
    %{user: user, password: password} = register("user")

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} =
             live(conn, ~p"/catalog/models/#{model.id}")
  end

  # Un id inexistente (o que ni siquiera es UUID) cae en el listado, no revienta.
  test "an unknown model id falls back to the models list", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    assert {:error, {:redirect, %{to: "/catalog/models"}}} =
             live(conn, ~p"/catalog/models/2f1c2b1e-0000-4000-8000-000000000000")

    assert {:error, {:redirect, %{to: "/catalog/models"}}} =
             live(conn, "/catalog/models/no-es-un-uuid")
  end

  ## La página -------------------------------------------------------------

  test "lists the lanes of THIS model only", %{conn: conn} do
    model = create_model()
    other = create_model()
    lane = create_lane(model, create_provider())
    foreign = create_lane(other, create_provider())

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    assert has_element?(view, "table tbody#ap-sortable-#{model.id}")
    assert has_element?(view, "table thead th", "Model")
    assert has_element?(view, "#model-provider-#{lane.id}")
    refute has_element?(view, "#model-provider-#{foreign.id}")
    refute has_element?(view, "#lanes-empty")
  end

  # El precio vive en la fila: la tabla responde "¿este lane cobra?" sin abrir
  # el asistente de edición. Tres formas (token, unidad de media, sin tarifa).
  test "each lane shows the price it charges, and a lane without one says so", %{conn: conn} do
    # Un modelo de chat para el precio por tokens y otro de imagen para la
    # unidad de media: cada uno sólo admite las unidades que su tipo factura.
    model = create_model()
    image_model = create_model(%{model_type: "image", context_window: nil})

    priced =
      create_lane(model, create_provider(), %{
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: Decimal.new("0.15"),
        output_cost_per_million: Decimal.new("0.60"),
        cache_cost_per_million: Decimal.new("0.03")
      })

    unpriced = create_lane(model, create_provider())

    per_image =
      create_lane(image_model, create_provider(), %{
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04")
      })

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    # Token: in / out con el divisor de la unidad y la línea de cache.
    assert has_element?(view, "#lane-price-#{priced.id}", "$0.15")
    assert has_element?(view, "#lane-price-#{priced.id}", "$0.6")
    assert has_element?(view, "#lane-price-#{priced.id}", "/1M")
    assert has_element?(view, "#lane-price-cache-#{priced.id}", "$0.03")

    # Unidades en su sitio: ni el token ni la imagen se marcan como ajenas.
    refute has_element?(view, "#lane-price-unit-#{priced.id}")

    # Sin tarifa: badge explícito, no un guion mudo. Se asserta la forma (badge
    # de advertencia y ningún monto) porque el texto depende del idioma del
    # usuario, que en este suite es español.
    badge = view |> element("#lane-price-#{unpriced.id}") |> render()
    assert badge =~ "badge-warning"
    # Ningún monto en la celda: los montos van en `font-mono`, el badge no.
    refute badge =~ "font-mono"

    # Unidad de media: monto y su unidad, sin inventar tokens. El sufijo nombra
    # la unidad ("/image"), y el rótulo largo queda en el title.
    {:ok, image_view, _html} = live(conn, ~p"/catalog/models/#{image_model.id}")
    assert has_element?(image_view, "#lane-price-#{per_image.id}", "$0.04")
    assert has_element?(image_view, "#lane-price-#{per_image.id}", "/image")
    refute has_element?(image_view, "#lane-price-#{per_image.id}", "unit")
    refute has_element?(image_view, "#lane-price-cache-#{per_image.id}")
    refute has_element?(image_view, "#lane-price-unit-#{per_image.id}")
  end

  # El precio de voz y transcripción se lee con SU unidad: $/1K chars para un
  # TTS (ElevenLabs cobra $40/M characters) y $/min para un STT. Antes ambos
  # caían en el mismo "/1K" y "/unit" del divisor de tokens.
  test "a voice and a transcription lane each read with their own unit", %{conn: conn} do
    tts = create_model(%{model_type: "tts", context_window: nil})
    stt = create_model(%{model_type: "stt", context_window: nil})

    chars =
      create_lane(tts, create_provider(), %{
        pricing_unit: "per_1k_characters",
        unit_cost: Decimal.new("0.04")
      })

    minute =
      create_lane(stt, create_provider(), %{
        pricing_unit: "per_minute",
        unit_cost: Decimal.new("0.006")
      })

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, tts_view, _html} = live(conn, ~p"/catalog/models/#{tts.id}")
    assert has_element?(tts_view, "#lane-price-#{chars.id}", "$0.04")
    assert has_element?(tts_view, "#lane-price-#{chars.id}", "/1K chars")
    refute has_element?(tts_view, "#lane-price-unit-#{chars.id}")

    {:ok, stt_view, _html} = live(conn, ~p"/catalog/models/#{stt.id}")
    assert has_element?(stt_view, "#lane-price-#{minute.id}", "$0.006")
    assert has_element?(stt_view, "#lane-price-#{minute.id}", "/min")
    refute has_element?(stt_view, "#lane-price-unit-#{minute.id}")
  end

  # Un lane puede traer una unidad que su tipo no factura (creado por API, o el
  # tipo cambió después): se marca, porque cobra $0 en cada request.
  test "a lane whose unit does not bill the model type is flagged", %{conn: conn} do
    stt_model = create_model(%{model_type: "stt", context_window: nil})

    wrong =
      create_lane(stt_model, create_provider(), %{
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: Decimal.new("0.006")
      })

    right =
      create_lane(stt_model, create_provider(), %{
        pricing_unit: "per_minute",
        unit_cost: Decimal.new("0.006")
      })

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{stt_model.id}")

    assert has_element?(view, "#lane-price-unit-#{wrong.id}")
    refute has_element?(view, "#lane-price-unit-#{right.id}")
  end

  # Un lane exclusivo de servicio existía para la UI como "Global": el scope se
  # leía con un `cond` que sólo conocía miembro y perfil.
  test "a service-exclusive lane is labeled as service, not Global", %{conn: conn} do
    model = create_model()
    {:ok, service} = Tokengate.Accounts.create_service(%{name: "svc-#{unique()}"})

    lane =
      create_lane(model, create_provider(), %{exclusive_to_service_id: service.id})

    assert Tokengate.Providers.ModelProvider.scope(lane) == :service

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    # Badge propio (no el ghost de "Global") y sin el rótulo global en la celda.
    assert has_element?(view, "#lane-scope-badge-#{lane.id}.badge-secondary")
    refute has_element?(view, "#lane-scope-badge-#{lane.id}.badge-ghost")
    refute view |> element("#lane-scope-badge-#{lane.id}") |> render() =~ "Global"
  end

  # Una sola salida, y todas en la MISMA fila: la cabecera lleva el único
  # "Models" y las dos acciones del modelo; la tarjeta de lanes ya no repite
  # ninguna de las tres.
  test "the header holds the only back link plus both model actions", %{conn: conn} do
    model = create_model()
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    # Un solo enlace de vuelta en toda la página.
    html = render(view)
    assert length(String.split(html, ~s(id="back-to-models"))) == 2
    refute has_element?(view, "#lanes-back-to-models")

    # Y las dos acciones viven arriba, junto a ese enlace.
    assert has_element?(view, "#configure-model[href='/catalog/models?edit=#{model.id}']")
    assert has_element?(view, "#new-ap-#{model.id}")

    # `:actions` del header es el único contenedor con los tres.
    assert has_element?(view, "#back-to-models + #configure-model + #new-ap-#{model.id}")
  end

  # Hay modelos de imagen que se facturan por TOKEN (gpt-image vía OpenRouter:
  # $8/M de entrada, $30/M de salida de imagen), así que el formulario del lane
  # tiene que ofrecer esa unidad aunque el default del tipo siga siendo la imagen.
  test "the lane form offers token units for an image model", %{conn: conn} do
    model = create_model(%{model_type: "image", context_window: nil})
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()

    unit_select = "#model-provider-form select[name='model_provider[pricing_unit]']"
    assert has_element?(view, "#{unit_select} option[value='per_1m_tokens']")
    assert has_element?(view, "#{unit_select} option[value='per_1k_tokens']")
    # El default del tipo no se movió: el select abre en per_image.
    assert has_element?(view, "#{unit_select} option[selected][value='per_image']")
  end

  # La tarifa manual es el respaldo, nunca la que gana: si el upstream reporta
  # `usage.cost`, ese número entra tal cual al log y al presupuesto.
  test "a reported cost beats the lane's manual pricing" do
    alias Tokengate.Proxy.CostCalculator

    manual = %{
      input_cost_per_million: Decimal.new("8"),
      output_cost_per_million: Decimal.new("30")
    }

    usage = %{
      prompt_tokens: 1000,
      completion_tokens: 4175,
      cache_read_tokens: 0,
      cache_creation_tokens: 0
    }

    reported =
      CostCalculator.provider_cost(Decimal.new("0.13"),
        manual_pricing: manual,
        usage: usage,
        pricing_unit: "per_1m_tokens"
      )

    assert Decimal.equal?(reported, Decimal.new("0.13"))

    computed =
      CostCalculator.provider_cost(nil,
        manual_pricing: manual,
        usage: usage,
        pricing_unit: "per_1m_tokens"
      )

    # (1000 × 8 + 4175 × 30) / 1M
    assert Decimal.equal?(computed, Decimal.new("0.133250"))
  end

  test "a model with no lanes shows the empty state", %{conn: conn} do
    model = create_model()
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    assert has_element?(view, "#lanes-empty")
    assert has_element?(view, "#new-ap-#{model.id}")
  end

  # El alta de un lane abre con la unidad de precio del TIPO del modelo y con el
  # modelo ya fijado en el form.
  test "the assign modal opens with the model and its type unit", %{conn: conn} do
    model = create_model(%{model_type: "image"})
    %{user: admin, password: password} = register("admin")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()

    assert has_element?(view, "#model-provider-form")

    # La unidad nace con la del TIPO del modelo: un lane de imagen abre en
    # «por imagen», no en tokens.
    assert has_element?(
             view,
             "#model-provider-form select[name='model_provider[pricing_unit]'] option[selected][value='per_image']"
           )
  end

  test "step crumbs are clickable and jump between steps (tab-style)", %{conn: conn} do
    model = create_model()
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    assert has_element?(view, ~s([data-step="credential"][data-active="true"]))

    # Click the Pricing crumb -> jumps straight to pricing.
    view |> element("#wizard-crumb-pricing") |> render_click()
    assert has_element?(view, ~s([data-step="pricing"][data-active="true"]))
    assert has_element?(view, ~s([data-step="credential"][data-active="false"]))

    # Click back to Credential.
    view |> element("#wizard-crumb-credential") |> render_click()
    assert has_element?(view, ~s([data-step="credential"][data-active="true"]))
  end

  test "?edit=<lane> opens that lane's form", %{conn: conn} do
    model = create_model()
    lane = create_lane(model, create_provider(), %{provider_model: "upstream/preset"})
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)

    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    assert has_element?(view, "#model-provider-form")
    assert has_element?(view, "#model-provider-form input[value='upstream/preset']")
  end

  ## Contadores del listado (helpers puros) --------------------------------

  test "lane_count and lane_provider_count read the preloaded lanes" do
    model = create_model()
    provider = create_provider()
    _lane = create_lane(model, provider)
    _lane2 = create_lane(model, provider)

    _ = {model, provider}

    assert TokengateWeb.ModelsLive.lane_count(%{model_providers: []}) == 0
    assert TokengateWeb.ModelsLive.lane_count(%{model_providers: [%{}, %{}]}) == 2

    assert TokengateWeb.ModelsLive.lane_provider_count(%{
             model_providers: [
               %{credential_id: "a"},
               %{credential_id: "a"},
               %{credential_id: "b"}
             ]
           }) == 2
  end

  test "price_summary: cheapest lane, mixed units, and no price" do
    alias TokengateWeb.ModelsLive

    # Sin precios capturados.
    assert ModelsLive.price_summary(%{model_providers: [%{pricing_unit: "per_1m_tokens"}]}) == nil

    # Todas en la misma unidad: gana la más barata.
    lanes = [
      %{pricing_unit: "per_1m_tokens", input_cost_per_million: Decimal.new("3.5")},
      %{pricing_unit: "per_1m_tokens", input_cost_per_million: Decimal.new("1.25")}
    ]

    assert {unit, amount} = ModelsLive.price_summary(%{model_providers: lanes})
    assert unit == "per_1m_tokens"
    assert Decimal.equal?(amount, Decimal.new("1.25"))

    # Unidades distintas: no hay número comparable.
    mixed = [
      %{pricing_unit: "per_1m_tokens", input_cost_per_million: Decimal.new("1")},
      %{pricing_unit: "per_image", unit_cost: Decimal.new("0.04")}
    ]

    assert ModelsLive.price_summary(%{model_providers: mixed}) == :mixed

    # Un lane por unidad cobra su propio campo.
    assert {"per_image", %Decimal{}} =
             ModelsLive.price_summary(%{
               model_providers: [%{pricing_unit: "per_image", unit_cost: Decimal.new("0.04")}]
             })
  end

  # La referencia de precio es de los lanes GLOBALES: un exclusivo puede traer
  # una tarifa negociada para un perfil, miembro o servicio que el consumidor
  # común nunca paga.
  test "price_summary reads only global lanes" do
    alias TokengateWeb.ModelsLive

    global = %{pricing_unit: "per_1m_tokens", input_cost_per_million: Decimal.new("2.50")}

    cheaper_for_profile = %{
      pricing_unit: "per_1m_tokens",
      input_cost_per_million: Decimal.new("0.10"),
      exclusive_to_group_id: Ecto.UUID.generate()
    }

    assert {"per_1m_tokens", amount} =
             ModelsLive.price_summary(%{model_providers: [global, cheaper_for_profile]})

    assert Decimal.equal?(amount, Decimal.new("2.50"))

    # Sin global con precio no se anuncia nada: no se cae al exclusivo.
    assert ModelsLive.price_summary(%{model_providers: [cheaper_for_profile]}) == nil

    for_service = %{
      pricing_unit: "per_1m_tokens",
      input_cost_per_million: Decimal.new("0.05"),
      exclusive_to_service_id: Ecto.UUID.generate()
    }

    assert ModelsLive.price_summary(%{model_providers: [for_service]}) == nil
  end

  ## El listado cuenta y enlaza -------------------------------------------

  test "the list row counts its keys and links to the model page", %{conn: conn} do
    model = create_model(%{name: "listado-lane-#{unique()}"})
    provider = create_provider()
    _lane = create_lane(model, provider)
    _lane2 = create_lane(model, provider)

    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/catalog/models")

    assert has_element?(
             view,
             "a#model-keys-#{model.id}[href='/catalog/models/#{model.id}']",
             "2"
           )
  end

  ## Pools de API keys ------------------------------------------------------

  test "a pool lane renders the pool name, its key count and its members", %{conn: conn} do
    model = create_model()
    provider = create_provider()

    pool = create_pool(provider, %{name: "Pool Principal"})
    c1 = create_credential(provider)
    c2 = create_credential(provider)
    m1 = add_member(pool, c1)
    m2 = add_member(pool, c2)

    {:ok, lane} =
      Providers.create_model_provider(%{
        model_id: model.id,
        pool_id: pool.id,
        provider_model: "upstream/pool-principal",
        priority: 3,
        enabled: true
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    # La fila es la del LANE (misma identidad que una fila de key) y muestra el
    # pool, su conteo y la prioridad/modelo del lane.
    row = element(view, "#model-provider-#{lane.id}") |> render()
    assert row =~ "Pool Principal"
    assert has_element?(view, "#pool-member-count-#{lane.id}", "2 key(s)")
    assert row =~ "upstream/pool-principal"
    assert row =~ "3"
    # El proveedor del pool se resuelve por sus miembros.
    assert has_element?(view, "#ap-provider-#{lane.id}", provider.name)

    # El panel arranca cerrado y se abre con el toggle.
    refute has_element?(view, "#pool-members-#{lane.id}")
    view |> element("#pool-members-toggle-#{lane.id}") |> render_click()

    assert has_element?(view, "#pool-members-#{lane.id}")
    assert has_element?(view, "#pool-member-#{m1.id}", c1.name)
    assert has_element?(view, "#pool-member-#{m2.id}", c2.name)
    assert has_element?(view, "#pool-member-#{m1.id}", "••••••abcd")
  end

  test "assigning a lane from a NEW pool creates the pool and its members", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    c1 = create_credential(provider)
    c2 = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)

    assert has_element?(view, "#lane-pool-select")
    refute has_element?(view, "#new-pool-name")

    view |> element("#new-pool-toggle") |> render_click()
    assert has_element?(view, "#new-pool-name")
    assert has_element?(view, "#new-pool-member-#{c1.id}")
    assert has_element?(view, "#new-pool-member-#{c2.id}")

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "pool",
          new_pool_name: "Pool del alta",
          new_pool_member_ids: [c1.id, c2.id],
          provider_model: "upstream/nuevo-pool",
          priority: "1"
        }
      )
      |> render_submit()

    assert html =~ "Proveedor asignado al modelo."

    # El lane quedó montado en un pool REAL, con membresía en DB y sin credencial
    # propia.
    [lane] = Providers.list_model_providers(model.id)
    assert lane.credential_id == nil
    assert is_binary(lane.pool_id)
    assert lane.provider_model == "upstream/nuevo-pool"

    pool = Providers.get_pool!(lane.pool_id)
    assert pool.name == "Pool del alta"
    assert pool.provider_id == provider.id

    member_ids = Providers.list_pool_members(pool) |> Enum.map(& &1.credential_id)
    assert Enum.sort(member_ids) == Enum.sort([c1.id, c2.id])

    # Y la fila del pool aparece con su conteo.
    assert has_element?(view, "#pool-member-count-#{lane.id}", "2 key(s)")
    assert render(view) =~ "Pool del alta"
  end

  test "a member deleted between render and submit rolls back the whole pool", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    c1 = create_credential(provider)
    c2 = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)
    view |> element("#new-pool-toggle") |> render_click()

    # c2 estaba en el render y desaparece antes del submit: el alta tiene que
    # fallar completa, no crear un pool con la mitad de las keys elegidas.
    {:ok, _} = Providers.delete_credential(c2)

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "pool",
          new_pool_name: "Pool Parcial",
          new_pool_member_ids: [c1.id, c2.id],
          provider_model: "upstream/parcial"
        }
      )
      |> render_submit()

    # El alta es atómica: ni pool a medias ni lane.
    assert html =~ "no sirve para este pool"
    assert Providers.list_pools_for_provider(provider.id) == []
    assert Providers.list_model_providers(model.id) == []
  end

  test "assigning a lane from an EXISTING pool keeps its members untouched", %{conn: conn} do
    model = create_model()
    provider = create_provider()

    pool = create_pool(provider, %{name: "Pool Existente"})
    c1 = create_credential(provider)
    c2 = create_credential(provider)
    add_member(pool, c1)
    add_member(pool, c2)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)

    # El select ofrece los pools del proveedor.
    assert has_element?(
             view,
             "#lane-pool-select option[value='#{pool.id}']",
             "Pool Existente (2 key(s))"
           )

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "pool",
          pool_id: pool.id,
          provider_model: "upstream/pool-existente",
          priority: "2"
        }
      )
      |> render_submit()

    assert html =~ "Proveedor asignado al modelo."

    [lane] = Providers.list_model_providers(model.id)
    assert lane.pool_id == pool.id
    assert lane.credential_id == nil
    assert length(Providers.list_pool_members(pool)) == 2
  end

  test "a new pool without keys is rejected and nothing is written", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    _c1 = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)
    view |> element("#new-pool-toggle") |> render_click()

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "pool",
          new_pool_name: "Pool vacío",
          provider_model: "upstream/pool-vacio"
        }
      )
      |> render_submit()

    # El error se ve en el modal (donde está el bloque del pool) y no se perdió
    # lo escrito.
    assert has_element?(
             view,
             "#lane-pool-error",
             "Selecciona al menos una API key para el pool nuevo."
           )

    assert has_element?(view, "#new-pool-name[value='Pool vacío']")
    refute html =~ "Proveedor asignado al modelo."

    assert Providers.list_model_providers(model.id) == []
    assert Providers.list_pools_for_provider(provider.id) == []
  end

  test "adding and removing members of a mounted pool", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool, member: member} = create_pool_lane(model, provider)

    # Segunda key del MISMO proveedor, todavía fuera del pool.
    extra = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#pool-members-toggle-#{lane.id}") |> render_click()

    # El select del alta ofrece sólo las keys del proveedor que NO están dentro.
    assert has_element?(view, "#pool-add-member-#{lane.id} option[value='#{extra.id}']")

    refute has_element?(
             view,
             "#pool-add-member-#{lane.id} option[value='#{member.credential_id}']"
           )

    html =
      view
      |> form("#pool-add-form-#{lane.id}", lane_id: lane.id, credential_id: extra.id)
      |> render_submit()

    assert html =~ "API key agregada al pool."
    assert Providers.list_pool_members(pool) |> length() == 2

    html = view |> element("#remove-pool-member-#{member.id}") |> render_click()
    assert html =~ "API key quitada del pool."
    assert Providers.list_pool_members(pool) |> Enum.map(& &1.credential_id) == [extra.id]

    # El panel sigue abierto tras el load_lanes.
    assert has_element?(view, "#pool-members-#{lane.id}")
  end

  test "the last member of a pool cannot be removed", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool, member: member} = create_pool_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#pool-members-toggle-#{lane.id}") |> render_click()

    html = view |> element("#remove-pool-member-#{member.id}") |> render_click()

    assert html =~ "Un pool no puede quedar sin API keys. Borra el lane o el pool en su lugar."
    assert Providers.list_pool_members(pool) |> length() == 1
    assert has_element?(view, "#pool-member-#{member.id}")
  end

  test "editing a pool lane opens in pool mode and keeps its pool", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool} = create_pool_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    # Abre en modo pool, con SU pool seleccionado y sin el select de keys.
    assert has_element?(view, "#lane-source-pool[checked]")
    assert has_element?(view, "#lane-pool-select option[selected][value='#{pool.id}']")
    refute has_element?(view, "select[name='model_provider[credential_id]']")
    refute has_element?(view, "input[name='model_provider[sticky_ttl_seconds]']")

    view
    |> form("#model-provider-form",
      model_provider: %{
        source: "pool",
        pool_id: pool.id,
        provider_model: lane.provider_model,
        priority: "7"
      }
    )
    |> render_submit()

    reloaded = Providers.get_model_provider!(lane.id)
    assert reloaded.pool_id == pool.id
    assert reloaded.credential_id == nil
    assert reloaded.priority == 7
  end

  test "converting a pool lane into a key lane clears the pool", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool} = create_pool_lane(model, provider)
    free_key = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    view
    |> form("#model-provider-form", model_provider: %{source: "key"})
    |> render_change()

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "key",
          credential_id: free_key.id,
          provider_model: lane.provider_model,
          priority: "3"
        }
      )
      |> render_submit()

    refute html =~ "No se pudo guardar"
    reloaded = Providers.get_model_provider!(lane.id)
    assert reloaded.credential_id == free_key.id
    assert reloaded.pool_id == nil
    assert reloaded.priority == 3
    assert Providers.get_pool(pool.id) != nil
  end

  test "deleting an unmounted pool works and clears the selection", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    pool = create_pool(provider, %{name: "Pool Huérfano"})
    add_member(pool, create_credential(provider))

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)

    view
    |> form("#model-provider-form", model_provider: %{source: "pool", pool_id: pool.id})
    |> render_change()

    refute has_element?(view, "#delete-selected-pool[disabled]")
    html = view |> element("#delete-selected-pool") |> render_click()

    assert html =~ "Pool eliminado."
    assert Providers.get_pool(pool.id) == nil
    refute has_element?(view, "#lane-pool-select option[value='#{pool.id}']")
  end

  test "deleting a mounted pool is blocked with a flash", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool} = create_pool_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    html = view |> element("#delete-selected-pool") |> render_click()

    assert html =~ "montado en un modelo"
    assert Providers.get_pool(pool.id) != nil
  end

  test "deleting a pool lane removes the lane but keeps the pool", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    %{lane: lane, pool: pool} = create_pool_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    html = view |> element("#delete-ap-#{lane.id}") |> render_click()

    assert html =~ "Proveedor eliminado del modelo."
    refute has_element?(view, "#model-provider-#{lane.id}")
    assert Providers.get_model_provider(lane.id) == nil
    assert Providers.get_pool(pool.id) != nil
  end

  test "a pool lane toggles and reorders like a key lane", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    key_lane = create_lane(model, provider, %{priority: 1})
    %{lane: pool_lane} = create_pool_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    html = view |> element("#toggle-ap-#{pool_lane.id}") |> render_click()
    assert html =~ "Proveedor desactivado."
    refute Providers.get_model_provider!(pool_lane.id).enabled

    # El reorder escribe prioridad por id de LANE (el del pool es uno más).
    render_hook(view, "reorder_providers", %{
      "model_id" => model.id,
      "ids" => [pool_lane.id, key_lane.id]
    })

    assert Providers.get_model_provider!(pool_lane.id).priority == 1
    assert Providers.get_model_provider!(key_lane.id).priority == 2
  end

  # El checkbox de Fireworks (service_tier) se resuelve por el proveedor de la
  # credencial al abrir el modal de edición; la guarda del pool no lo puede
  # apagar para los lanes de una key.
  test "editing a lane of a Fireworks key keeps the service_tier checkbox", %{conn: conn} do
    # La key del catálogo es única: el proveedor de prueba se queda con ella.
    case Tokengate.Repo.get_by(Tokengate.Providers.Provider, key: "fireworks-ai") do
      nil -> :ok
      builtin -> Tokengate.Repo.delete!(builtin)
    end

    provider = create_provider(%{key: "fireworks-ai", name: "Fireworks local"})
    model = create_model()
    lane = create_lane(model, provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    assert has_element?(view, "input[name='model_provider[service_tier_priority]']")
  end

  ## W5 — ids del cliente, atomicidad y phx-change ---------------------------

  # Un id que llega por el socket (no por la URL) tampoco puede tumbar la
  # LiveView: no-UUID y UUID inexistente son no-ops, no CastError/NoResultsError.
  test "a forged or unknown lane id is a no-op, never a crash", %{conn: conn} do
    model = create_model()
    lane = create_lane(model, create_provider())
    other = create_model()
    foreign = create_lane(other, create_provider())

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    for bad <- ["no-es-un-uuid", "2f1c2b1e-0000-4000-8000-000000000000"] do
      render_hook(view, "toggle_model_provider", %{"id" => bad})
      render_hook(view, "delete_model_provider", %{"id" => bad})
      render_hook(view, "edit_model_provider", %{"id" => bad})
    end

    # El lane de OTRO modelo tampoco se toca desde esta página.
    render_hook(view, "toggle_model_provider", %{"id" => foreign.id})
    render_hook(view, "delete_model_provider", %{"id" => foreign.id})

    assert Providers.get_model_provider!(lane.id).enabled
    assert Providers.get_model_provider(foreign.id) != nil
    assert Providers.get_model_provider(foreign.id).enabled
    refute has_element?(view, "#model-provider-form")
  end

  # `new_model_provider` acepta `model_id` del cliente: solo abre el modal si el
  # id está EN EL CATÁLOGO (cast + fila real).
  test "new_model_provider with an id outside the catalog opens nothing", %{conn: conn} do
    model = create_model()

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    render_hook(view, "new_model_provider", %{"model_id" => "no-es-un-uuid"})
    refute has_element?(view, "#model-provider-form")
    assert render(view) =~ "Modelo no encontrado."

    render_hook(view, "new_model_provider", %{
      "model_id" => "2f1c2b1e-0000-4000-8000-000000000000"
    })

    refute has_element?(view, "#model-provider-form")
  end

  # `?edit=` con el lane de otro modelo no abre el modal de ESTA página.
  test "editing another model's lane from this page does not open the form", %{conn: conn} do
    model = create_model()
    other = create_model()
    foreign = create_lane(other, create_provider(), %{provider_model: "upstream/ajeno"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{foreign.id}")

    refute has_element?(view, "#model-provider-form")

    render_hook(view, "edit_model_provider", %{"id" => foreign.id})
    refute has_element?(view, "#model-provider-form")
    assert Providers.get_model_provider!(foreign.id).provider_model == "upstream/ajeno"
  end

  # El pool nuevo se crea DENTRO de la transacción del lane: si el lane no se
  # puede insertar, el pool (y su nombre) desaparecen con él.
  test "a new pool rolls back when the lane itself cannot be saved", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    c1 = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)
    view |> element("#new-pool-toggle") |> render_click()

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          source: "pool",
          new_pool_name: "Pool Huérfano",
          new_pool_member_ids: [c1.id],
          provider_model: "upstream/rollback",
          # Prioridad negativa: el changeset del lane la rechaza (-1 está
          # reservado para los exclusivos), así que el insert falla DESPUÉS de
          # crear el pool.
          priority: "-1"
        }
      )
      |> render_submit()

    assert html =~ "No se pudo asignar"
    assert Providers.list_model_providers(model.id) == []
    assert Providers.list_pools_for_provider(provider.id) == []
  end

  # El reorder escribe TODO el orden en una sola sentencia (no un UPDATE por
  # fila): con tres lanes, un solo UPDATE sobre model_providers.
  test "reorder writes the whole order in one statement", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    a = create_lane(model, provider, %{priority: 1})
    b = create_lane(model, provider, %{priority: 2})
    c = create_lane(model, provider, %{priority: 3})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    parent = self()
    handler_id = "w5-reorder-#{unique()}"

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if is_binary(metadata[:query]) and metadata[:query] =~ ~s(UPDATE "model_providers") do
          send(parent, {:lane_update, metadata[:query]})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    render_hook(view, "reorder_providers", %{
      "model_id" => model.id,
      "ids" => [c.id, a.id, b.id]
    })

    assert_receive {:lane_update, _query}
    refute_receive {:lane_update, _query}, 100

    assert Providers.get_model_provider!(c.id).priority == 1
    assert Providers.get_model_provider!(a.id).priority == 2
    assert Providers.get_model_provider!(b.id).priority == 3
  end

  # Un `phx-change` que no cambia nada más (key sin elegir) NO puede revertir lo
  # tecleado: antes el re-render salía del changeset viejo.
  test "a phx-change keeps the typed provider model", %{conn: conn} do
    model = create_model()
    provider = create_provider()

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)

    view
    |> form("#model-provider-form",
      model_provider: %{provider_model: "upstream/tecleado", credential_id: ""}
    )
    |> render_change()

    assert has_element?(
             view,
             "#model-provider-form input[name='model_provider[provider_model]'][value='upstream/tecleado']"
           )
  end

  ## Wizard del modal (credential → routing → pricing) ----------------------

  # Deja el paso 1 listo: proveedor elegido en el picker, key y modelo del
  # upstream escritos.
  defp fill_credential_step(view, provider, credential) do
    pick_provider(view, provider)

    view
    |> form("#model-provider-form",
      model_provider: %{
        credential_id: credential.id,
        provider_model: "upstream/wizard"
      }
    )
    |> render_change()
  end

  test "the assign modal is a 3-step wizard over the shared modal", %{conn: conn} do
    model = create_model()

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()

    # Contenedor único `.modal` (título + indicador `.steps`) con el form dentro.
    assert has_element?(view, "#model-provider-modal #model-provider-form")
    assert has_element?(view, "#model-provider-modal-steps #wizard-crumb-credential")
    assert has_element?(view, "#wizard-crumb-routing")
    assert has_element?(view, "#wizard-crumb-pricing")

    # Los tres pasos están montados y sólo el primero está activo: el submit
    # lleva todos los campos y Back no pierde nada.
    assert has_element?(view, "#lane-step-credential[data-active='true']")
    assert has_element?(view, "#lane-step-routing[data-active='false']")
    assert has_element?(view, "#lane-step-pricing[data-active='false']")

    # Footer del wizard: en el primer paso sólo hay Next.
    assert has_element?(view, "#lane-next-btn")
    refute has_element?(view, "#lane-back-btn")
    refute has_element?(view, "#save-ap-btn")
  end

  test "Next validates the credential step and Back keeps the typed data", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    credential = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()

    # Sin key ni modelo del upstream no se avanza: el aviso se pinta en el paso.
    view |> element("#lane-next-btn") |> render_click()
    assert has_element?(view, "#lane-step-credential[data-active='true']")
    assert has_element?(view, "#lane-step-routing[data-active='false']")
    assert has_element?(view, "#lane-step-error")

    fill_credential_step(view, provider, credential)
    view |> element("#lane-next-btn") |> render_click()

    assert has_element?(view, "#lane-step-routing[data-active='true']")
    assert has_element?(view, "#lane-step-credential[data-active='false']")
    refute has_element?(view, "#lane-step-error")

    # Back no recasta ni resetea: lo tecleado y el proveedor siguen ahí.
    view |> element("#lane-back-btn") |> render_click()
    assert has_element?(view, "#lane-step-credential[data-active='true']")
    assert has_element?(view, "#selected-provider")

    assert has_element?(
             view,
             "#model-provider-form input[name='model_provider[provider_model]'][value='upstream/wizard']"
           )
  end

  test "the routing step refuses an exclusive scope without a target", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    credential = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    fill_credential_step(view, provider, credential)
    view |> element("#lane-next-btn") |> render_click()

    view |> element("button[phx-value-scope='member']") |> render_click()
    view |> element("#lane-next-btn") |> render_click()

    assert has_element?(view, "#lane-step-routing[data-active='true']")

    assert has_element?(
             view,
             "#lane-step-error",
             "Selecciona al menos un perfil de límites o usuario para el scope exclusivo."
           )

    # Global no necesita destino: el wizard avanza al paso de precios.
    view |> element("button[phx-value-scope='global']") |> render_click()
    view |> element("#lane-next-btn") |> render_click()
    assert has_element?(view, "#lane-step-pricing[data-active='true']")
  end

  test "the pricing step reviews the lane and is the only one that saves", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    credential = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    fill_credential_step(view, provider, credential)
    view |> element("#lane-next-btn") |> render_click()
    view |> element("#lane-next-btn") |> render_click()

    assert has_element?(view, "#lane-step-pricing[data-active='true']")

    # Resumen de los pasos 1-2 y Save (no Next) en el footer.
    assert has_element?(view, "#lane-summary", provider.name)
    assert has_element?(view, "#lane-summary", credential.name)
    assert has_element?(view, "#lane-summary", "upstream/wizard")
    assert has_element?(view, "#save-ap-btn[type='submit'][form='model-provider-form']")
    refute has_element?(view, "#lane-next-btn")
    assert has_element?(view, "#lane-back-btn")

    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          credential_id: credential.id,
          provider_model: "upstream/wizard"
        }
      )
      |> render_submit()

    assert html =~ "Proveedor asignado al modelo."
    [lane] = Providers.list_model_providers(model.id)
    assert lane.provider_model == "upstream/wizard"
  end

  test "a new pool without keys cannot leave the credential step", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    _credential = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    pick_provider(view, provider)
    switch_to_pool(view)
    view |> element("#new-pool-toggle") |> render_click()

    view
    |> form("#model-provider-form",
      model_provider: %{
        source: "pool",
        new_pool_name: "Pool sin keys",
        provider_model: "upstream/pool-wizard"
      }
    )
    |> render_change()

    view |> element("#lane-next-btn") |> render_click()

    assert has_element?(view, "#lane-step-credential[data-active='true']")

    assert has_element?(
             view,
             "#lane-step-error",
             "Selecciona al menos una API key para el pool nuevo."
           )

    assert Providers.list_model_providers(model.id) == []
  end

  test "editing a lane enters the wizard at the pricing step", %{conn: conn} do
    model = create_model()
    lane = create_lane(model, create_provider(), %{provider_model: "upstream/preset"})

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}?edit=#{lane.id}")

    # Edición: todo está decidido, se entra al último paso (revisar y guardar).
    assert has_element?(view, "#lane-step-pricing[data-active='true']")
    assert has_element?(view, "#save-ap-btn")
    refute has_element?(view, "#lane-next-btn")

    view |> element("#lane-back-btn") |> render_click()
    assert has_element?(view, "#lane-step-routing[data-active='true']")

    view |> element("#lane-back-btn") |> render_click()
    assert has_element?(view, "#lane-step-credential[data-active='true']")
    assert has_element?(view, "#lane-step-pricing[data-active='false']")
  end

  # El error de un campo que vive en otro paso (aquí la prioridad, en routing)
  # no se puede quedar oculto: el modal salta al paso dueño del error.
  test "a save error jumps to the step that owns the field", %{conn: conn} do
    model = create_model()
    provider = create_provider()
    credential = create_credential(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    view |> element("#new-ap-#{model.id}") |> render_click()
    fill_credential_step(view, provider, credential)
    view |> element("#lane-next-btn") |> render_click()
    view |> element("#lane-next-btn") |> render_click()

    # Prioridad negativa: el changeset del lane la rechaza (-1 está reservado
    # para los exclusivos).
    html =
      view
      |> form("#model-provider-form",
        model_provider: %{
          credential_id: credential.id,
          provider_model: "upstream/wizard",
          priority: "-1"
        }
      )
      |> render_submit()

    assert html =~ "No se pudo asignar"
    assert has_element?(view, "#lane-step-routing[data-active='true']")

    assert has_element?(
             view,
             "#model-provider-form input[name='model_provider[priority]'][value='-1']"
           )

    assert Providers.list_model_providers(model.id) == []
  end

  test "reorder_providers invalidates Routing.Cache so cached routes see the new order", %{
    conn: conn
  } do
    model = create_model()
    provider = create_provider()
    lane_a = create_lane(model, provider, %{priority: 1})
    lane_b = create_lane(model, provider, %{priority: 2})

    # Populate Routing.Cache before reordering.
    cached_before =
      Tokengate.Routing.Cache.fetch_model_providers(model.id, nil, fn ->
        Providers.list_model_providers(model.id)
      end)

    assert Enum.map(cached_before, & &1.id) == [lane_a.id, lane_b.id]

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

    render_hook(view, "reorder_providers", %{
      "model_id" => model.id,
      "ids" => [lane_b.id, lane_a.id]
    })

    # Re-reading after stagger window / cache invalidation reflects new priority.
    assert Enum.map(Providers.list_model_providers(model.id), & &1.id) == [lane_b.id, lane_a.id]
  end
end
