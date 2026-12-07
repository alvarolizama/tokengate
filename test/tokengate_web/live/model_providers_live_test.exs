defmodule TokengateWeb.ModelProvidersLiveTest do
  @moduledoc """
  `/catalog/models/:id` is the ROUTES page: an alias mounts offers
  (`provider_models`), each with a priority, a scope and an on/off switch. The
  offer itself (upstream model, pricing, keys) belongs to the provider page.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Providers.ModelRoute

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "routes-#{u}@example.com",
        name: "User #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp admin_conn(conn) do
    %{user: user, password: password} = register("admin")
    login(conn, user, password)
  end

  defp member_conn(conn) do
    %{user: user, password: password} = register("user")
    login(conn, user, password)
  end

  defp create_model(attrs \\ %{}) do
    u = unique()

    {:ok, model} =
      Providers.create_model(
        Map.merge(%{name: "alias-#{u}", context_window: 128_000, model_type: "llm"}, attrs)
      )

    model
  end

  defp create_provider(attrs \\ %{}) do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(
        Map.merge(%{name: "Prov #{u}", base_url: "http://localhost:1"}, attrs)
      )

    provider
  end

  # Una oferta con una key activa: sin key la oferta nace apagada y la ruta no
  # podría estar "activa".
  defp create_offer(attrs \\ %{}) do
    u = unique()
    provider = create_provider()

    {:ok, api_key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "key-#{u}",
        api_key_encrypted: "sk-#{u}",
        status: "active"
      })

    {:ok, _provider} = Providers.set_default_api_key(provider, api_key)

    {:ok, offer} =
      Providers.create_provider_model(
        Map.merge(
          %{
            provider_id: provider.id,
            upstream_model: "upstream-#{u}",
            model_type: "llm",
            use_default_api_key: true,
            enabled: true,
            input_cost_per_million: "1.50",
            output_cost_per_million: "3.00"
          },
          attrs
        )
      )

    offer
  end

  defp create_route(model, offer, attrs \\ %{}) do
    u = unique()

    {:ok, route} =
      Providers.create_route(
        Map.merge(
          %{model_id: model.id, provider_model_id: offer.id, priority: u, enabled: true},
          attrs
        )
      )

    route
  end

  defp create_group(name \\ nil) do
    {:ok, group} = Accounts.create_group(%{name: name || "group-#{unique()}"})
    group
  end

  defp create_member(group) do
    %{user: user} = register("user")

    {:ok, member} =
      Accounts.create_group_member(%{group_id: group.id, user_id: user.id})

    %{member: member, user: user}
  end

  defp create_service(name \\ nil) do
    {:ok, service} = Accounts.create_service(%{name: name || "svc-#{unique()}"})
    service
  end

  ## Mount ---------------------------------------------------------------

  describe "mount" do
    test "an unknown model id redirects to the catalog", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: to}}} =
               live(admin_conn(conn), ~p"/catalog/models/#{Ecto.UUID.generate()}")

      assert to == "/catalog/models"
    end

    test "a non-UUID id redirects instead of crashing", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/catalog/models"}}} =
               live(admin_conn(conn), ~p"/catalog/models/not-a-uuid")
    end

    test "renders the model header with its type and endpoint", %{conn: conn} do
      model = create_model(%{name: "shown-#{unique()}", model_type: "embedding"})

      {:ok, view, html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert html =~ model.name
      assert has_element?(view, "#back-to-models")
      assert has_element?(view, "#configure-model")
    end

    test "an empty model says nothing can serve it", %{conn: conn} do
      model = create_model()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#routes-#{model.id}-empty")
    end

    test "shows the guard rails when the alias carries them", %{conn: conn} do
      model = create_model(%{guard_rails: "Be brief."})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#model-guard-rails", "Be brief.")
    end

    test "a non-admin is redirected away from /catalog/models/:id", %{conn: conn} do
      model = create_model()
      _route = create_route(model, create_offer())

      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(member_conn(conn), ~p"/catalog/models/#{model.id}")
    end
  end

  ## The route form ------------------------------------------------------

  describe "the route modal" do
    test "lists the offers of the model's type only", %{conn: conn} do
      model = create_model(%{model_type: "llm"})
      llm_offer = create_offer(%{model_type: "llm"})
      image_offer = create_offer(%{model_type: "image"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      assert has_element?(view, "#route-modal")
      assert has_element?(view, "#model-provider-form")
      assert has_element?(view, "#route_provider_model_id option[value='#{llm_offer.id}']")
      refute has_element?(view, "#route_provider_model_id option[value='#{image_offer.id}']")
    end

    test "the option shows the upstream model, the price and the state", %{conn: conn} do
      model = create_model()
      offer = create_offer(%{upstream_model: "gpt-4o"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      option =
        view
        |> element("#route_provider_model_id option[value='#{offer.id}']")
        |> render()

      assert option =~ "gpt-4o"
      assert option =~ "$1.5 in"
      assert option =~ "enabled"
    end

    test "says so when there is no offer of that type", %{conn: conn} do
      model = create_model(%{model_type: "tts"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      assert has_element?(view, "#route-no-offers")
    end

    test "creates a global route", %{conn: conn} do
      model = create_model()
      offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", enabled: "true"}
      )
      |> render_submit()

      routes = Providers.list_all_routes(model.id)
      assert [%ModelRoute{provider_model_id: provider_model_id}] = routes
      assert provider_model_id == offer.id

      assert has_element?(view, "#route-#{hd(routes).id}")
      refute has_element?(view, "#route-modal")
    end

    test "a group-exclusive route requires its target", %{conn: conn} do
      model = create_model()
      offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      html =
        view
        |> form("#model-provider-form",
          route: %{provider_model_id: offer.id, priority: "1", scope: "group"}
        )
        |> render_submit()

      assert html =~ "Choose the limit profile"
      assert Providers.list_all_routes(model.id) == []
    end

    test "creates a router-only route", %{conn: conn} do
      model = create_model()
      offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "router"}
      )
      |> render_change()

      # El ruteador no lleva destino: el select del target desaparece.
      refute has_element?(view, "#route-scope-target")

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "router"}
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert Tokengate.Providers.ModelRoute.scope(route) == :router
      assert has_element?(view, "#routes-block-router", "Smart router")
      assert has_element?(view, "#routes-#{model.id}-router #route-#{route.id}")
    end

    test "the target picker is a wrapping chip list, not a native multi-select", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      group = create_group("Ingenieros")

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "group"}
      )
      |> render_change()

      assert has_element?(view, "#route-scope-target")
      assert has_element?(view, "#route-target-pick-#{group.id}", "Ingenieros")
      assert has_element?(view, "#route-target-pick-#{group.id} input[type=checkbox]")

      # El multi-select nativo desbordaba el modal y cortaba el último nombre.
      refute has_element?(view, "#route-scope-target[multiple]")
    end

    test "a route can serve two profiles at once", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      alpha = create_group("Alpha")
      beta = create_group("Beta")

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "group"}
      )
      |> render_change()

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          scope: "group",
          target_ids: [alpha.id, beta.id]
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert Enum.sort(ModelRoute.target_ids(route)) == Enum.sort([alpha.id, beta.id])
      assert route.exclusive_to_group_id in [alpha.id, beta.id]

      # Un solo bloque, con los dos perfiles en el encabezado.
      block_id = "group-" <> Enum.join(Enum.sort([alpha.id, beta.id]), "-")
      assert has_element?(view, "#routes-block-#{block_id}")
      assert has_element?(view, "#routes-block-target-#{block_id}", "Alpha")
      assert has_element?(view, "#routes-block-target-#{block_id}", "Beta")
      assert has_element?(view, "#routes-#{model.id}-#{block_id} #route-#{route.id}")
    end

    test "creates a group-exclusive route", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      group = create_group()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "group"}
      )
      |> render_change()

      assert has_element?(view, "#route-scope-target")

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          scope: "group",
          target_ids: [group.id]
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert route.exclusive_to_group_id == group.id
      assert has_element?(view, "#routes-block-target-group-#{group.id}", group.name)
    end

    test "creates a member-exclusive route", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      group = create_group()
      %{member: member, user: user} = create_member(group)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "member"}
      )
      |> render_change()

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          scope: "member",
          target_ids: [member.id]
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert route.exclusive_to_group_member_id == member.id
      assert has_element?(view, "#routes-block-target-member-#{member.id}", user.email)
    end

    test "creates a service-exclusive route", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      service = create_service()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: offer.id, priority: "1", scope: "service"}
      )
      |> render_change()

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          scope: "service",
          target_ids: [service.id]
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert route.exclusive_to_service_id == service.id
      assert has_element?(view, "#routes-block-target-service-#{service.id}", service.name)
    end

    test "an offer already routed in the scope is not offered again", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      _route = create_route(model, offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      refute has_element?(view, "#route_provider_model_id option[value='#{offer.id}']")
      assert has_element?(view, "#route-no-offers")
    end

    test "the offer mounted on another service is still offered for a different service",
         %{conn: conn} do
      model = create_model()
      shared = create_offer()
      svc_a = create_service()
      svc_b = create_service()
      _route = create_route(model, shared, %{exclusive_to_service_id: svc_a.id})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: shared.id, priority: "1", scope: "service"}
      )
      |> render_change()

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: shared.id,
          priority: "1",
          scope: "service",
          target_ids: [svc_b.id]
        }
      )
      |> render_change()

      # La misma oferta sirve a otro servicio: el único lo prohíbe por target,
      # no por oferta.
      assert has_element?(view, "#route_provider_model_id option[value='#{shared.id}']")
    end

    test "a second offer can be added to the same service's chain", %{conn: conn} do
      model = create_model()
      first_offer = create_offer()
      second_offer = create_offer()
      service = create_service()

      first =
        create_route(model, first_offer, %{exclusive_to_service_id: service.id, priority: 1})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{provider_model_id: second_offer.id, priority: "2", scope: "service"}
      )
      |> render_change()

      # Sin target elegido todavía no hay colisión: las dos ofertas están.
      assert has_element?(view, "#route_provider_model_id option[value='#{second_offer.id}']")
      assert has_element?(view, "#route_provider_model_id option[value='#{first_offer.id}']")

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: second_offer.id,
          priority: "2",
          scope: "service",
          target_ids: [service.id]
        }
      )
      |> render_change()

      # Con el servicio elegido, la oferta que ya está en su cadena sale del select.
      refute has_element?(view, "#route_provider_model_id option[value='#{first_offer.id}']")
      assert has_element?(view, "#route_provider_model_id option[value='#{second_offer.id}']")

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: second_offer.id,
          priority: "2",
          scope: "service",
          target_ids: [service.id]
        }
      )
      |> render_submit()

      # La cadena del servicio quedó con las dos ofertas, en orden de prioridad.
      assert [kept, added] = Providers.list_all_routes(model.id)
      assert kept.id == first.id
      assert added.provider_model_id == second_offer.id
      assert added.exclusive_to_service_id == service.id
      assert has_element?(view, "#routes-#{model.id}-service-#{service.id} #route-#{first.id}")
    end

    test "cancelling closes the modal without saving", %{conn: conn} do
      model = create_model()
      _offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()
      view |> element("#route-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#route-modal")
      assert Providers.list_all_routes(model.id) == []
    end
  end

  ## The route rows ------------------------------------------------------

  describe "route rows" do
    test "shows the provider, upstream model, price and state", %{conn: conn} do
      model = create_model()
      offer = create_offer(%{upstream_model: "gpt-4o-mini"})
      route = create_route(model, offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#route-upstream-#{route.id}", "gpt-4o-mini")
      assert has_element?(view, "#route-price-#{route.id}", "$1.5 in")
      assert has_element?(view, "#route-state-#{route.id}", "Active")
      assert has_element?(view, "#route-keys-#{route.id}", "1 active key")
      assert has_element?(view, "#routes-block-badge-global", "Global")
      assert has_element?(view, "#route-configure-offer-#{route.id}")
    end

    test "splits the table into one block per target", %{conn: conn} do
      model = create_model()
      alpha = create_group("alpha-#{unique()}")
      beta = create_group("beta-#{unique()}")
      service = create_service("svc-#{unique()}")

      global_route = create_route(model, create_offer(), %{priority: 1})

      alpha_route =
        create_route(model, create_offer(), %{priority: 2, exclusive_to_group_id: alpha.id})

      beta_route =
        create_route(model, create_offer(), %{priority: 3, exclusive_to_group_id: beta.id})

      service_route =
        create_route(model, create_offer(), %{priority: 4, exclusive_to_service_id: service.id})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      # Global, un bloque POR PERFIL y otro por servicio: cada target ordena solo.
      assert has_element?(view, "#routes-block-global")
      assert has_element?(view, "#routes-block-group-#{alpha.id}")
      assert has_element?(view, "#routes-block-group-#{beta.id}")
      assert has_element?(view, "#routes-block-service-#{service.id}")
      assert has_element?(view, "#routes-block-badge-group-#{alpha.id}", "Profile exclusive")
      assert has_element?(view, "#routes-block-target-group-#{alpha.id}", alpha.name)
      assert has_element?(view, "#routes-block-target-group-#{beta.id}", beta.name)
      assert has_element?(view, "#routes-block-target-service-#{service.id}", service.name)
      assert has_element?(view, "#routes-block-count-global", "1 route")
      refute has_element?(view, "#routes-block-member")
      refute has_element?(view, "#routes-#{model.id}-member")

      # Cada fila vive en el bloque de SU target, no en la tabla mezclada.
      assert has_element?(view, "#routes-#{model.id}-global #route-#{global_route.id}")
      assert has_element?(view, "#routes-#{model.id}-group-#{alpha.id} #route-#{alpha_route.id}")
      assert has_element?(view, "#routes-#{model.id}-group-#{beta.id} #route-#{beta_route.id}")

      assert has_element?(
               view,
               "#routes-#{model.id}-service-#{service.id} #route-#{service_route.id}"
             )

      refute has_element?(view, "#routes-#{model.id}-group-#{alpha.id} #route-#{beta_route.id}")
      refute has_element?(view, "#routes-#{model.id}-global #route-#{alpha_route.id}")
    end

    test "a disabled offer shows the effective warning", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer)

      {:ok, offer} = Providers.update_provider_model(offer, %{enabled: false})
      assert offer.enabled == false

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#route-state-#{route.id}", "Offer disabled")
    end

    test "an offer without active keys shows the warning", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer)

      api_key = Providers.active_api_key(offer.provider_id)
      {:ok, _} = Providers.update_api_key(api_key, %{status: "disabled"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#route-state-#{route.id}", "No active keys")
      assert has_element?(view, "#route-keys-#{route.id}", "0 active keys")
    end

    test "toggles a route off and on", %{conn: conn} do
      model = create_model()
      route = create_route(model, create_offer())

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      view |> element("#toggle-route-#{route.id}") |> render_click()
      refute Providers.get_route!(route.id).enabled
      assert has_element?(view, "#route-state-#{route.id}", "Route off")

      view |> element("#toggle-route-#{route.id}") |> render_click()
      assert Providers.get_route!(route.id).enabled
    end

    test "edits the priority of a route", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer, %{priority: 5})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      view |> element("#edit-route-#{route.id}") |> render_click()
      assert has_element?(view, "#route-modal")
      assert has_element?(view, "#route_priority[value='5']")

      view
      |> form("#model-provider-form", route: %{provider_model_id: offer.id, priority: "9"})
      |> render_submit()

      assert Providers.get_route!(route.id).priority == 9
    end

    test "moves a route up and down", %{conn: conn} do
      model = create_model()
      first = create_route(model, create_offer(), %{priority: 1})
      second = create_route(model, create_offer(), %{priority: 2})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      view |> element("#route-up-#{second.id}") |> render_click()

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [second.id, first.id]

      view |> element("#route-down-#{second.id}") |> render_click()

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [first.id, second.id]
    end

    test "moving a route only swaps with the neighbour of its own scope", %{conn: conn} do
      model = create_model()
      group = create_group()
      top = create_route(model, create_offer(), %{priority: 1})

      middle =
        create_route(model, create_offer(), %{priority: 2, exclusive_to_group_id: group.id})

      bottom = create_route(model, create_offer(), %{priority: 3})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      # `bottom` salta por encima de la ruta del perfil: su vecino es `top`, no
      # la fila que está en medio de la tabla. La ruta del perfil no se mueve.
      view |> element("#route-up-#{bottom.id}") |> render_click()

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [
               bottom.id,
               top.id,
               middle.id
             ]

      view |> element("#route-down-#{bottom.id}") |> render_click()

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [
               top.id,
               bottom.id,
               middle.id
             ]
    end

    test "a route alone in its block shows no reorder arrows", %{conn: conn} do
      model = create_model()
      group = create_group()
      top = create_route(model, create_offer(), %{priority: 1})

      solo = create_route(model, create_offer(), %{priority: 2, exclusive_to_group_id: group.id})

      bottom = create_route(model, create_offer(), %{priority: 3})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      # Un perfil sólo admite una ruta: su bloque no tiene nada que ordenar.
      refute has_element?(view, "#route-up-#{solo.id}")
      refute has_element?(view, "#route-down-#{solo.id}")
      assert has_element?(view, "#route-priority-#{solo.id}")

      # El bloque global sí tiene dos filas y sí ofrece flechas.
      assert has_element?(view, "#route-up-#{bottom.id}")

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [
               top.id,
               solo.id,
               bottom.id
             ]
    end

    test "deletes a route after confirming", %{conn: conn} do
      model = create_model()
      route = create_route(model, create_offer())

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      view |> element("#delete-route-#{route.id}") |> render_click()
      assert has_element?(view, "#delete-route-modal")

      view |> element("#confirm-delete-route") |> render_click()

      assert Providers.list_all_routes(model.id) == []
      refute has_element?(view, "#route-#{route.id}")
    end
  end

  ## Pure helpers --------------------------------------------------------

  describe "route state helpers" do
    setup do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer)

      {:ok,
       model: model,
       offer: offer,
       route:
         Tokengate.Repo.preload(route,
           provider_model: [provider: :default_api_key, api_key_links: :api_key]
         )}
    end

    test "an enabled route over an enabled keyed offer is active", %{route: route} do
      assert TokengateWeb.ModelProvidersLive.route_state(route) == :active
      assert TokengateWeb.ModelProvidersLive.active_key_count(route) == 1

      assert TokengateWeb.ModelProvidersLive.provider_name(route) ==
               route.provider_model.provider.name
    end

    test "a disabled route is not active even with a healthy offer", %{offer: offer} do
      model = create_model()
      route = create_route(model, offer, %{enabled: false})

      loaded =
        Tokengate.Repo.preload(route,
          provider_model: [provider: :default_api_key, api_key_links: :api_key]
        )

      assert TokengateWeb.ModelProvidersLive.route_state(loaded) == :route_disabled
    end

    test "the price summary is read-only and shows both token rates", %{offer: offer} do
      assert TokengateWeb.ModelProvidersLive.offer_price_summary(offer) =~ "$1.5 in"
      assert TokengateWeb.ModelProvidersLive.offer_price_summary(offer) =~ "$3 out"
    end

    test "a route whose offer is missing reads as offer disabled" do
      assert TokengateWeb.ModelProvidersLive.route_state(%ModelRoute{}) == :offer_disabled
    end
  end
end
