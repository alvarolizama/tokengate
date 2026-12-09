defmodule TokengateWeb.ModelRouteDemandGateTest do
  @moduledoc """
  El gate de demanda de una ruta, por la pantalla: se configura en el modal de
  la ruta (`#route-modal`) y se lee en su propia sección, "Routes by demand",
  con su umbral, su lease y cuántos sujetos lo tienen tomado ahora.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Providers.ModelRoute

  defp unique, do: System.unique_integer([:positive])

  defp admin_conn(conn) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "demand-#{u}@example.com",
        name: "Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    conn
    |> post(~p"/login", %{email: user.email, password: "password-secret-#{u}1"})
    |> recycle()
  end

  defp create_model do
    u = unique()

    {:ok, model} =
      Providers.create_model(%{name: "alias-#{u}", context_window: 128_000, model_type: "llm"})

    model
  end

  # Una oferta con key activa: sin key la oferta nace apagada y no se puede
  # montar en una ruta.
  defp create_offer do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, api_key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "key-#{u}",
        api_key_encrypted: "sk-#{u}",
        status: "active"
      })

    {:ok, _provider} = Providers.set_default_api_key(provider, api_key)

    {:ok, offer} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "upstream-#{u}",
        model_type: "llm",
        use_default_api_key: true,
        enabled: true
      })

    offer
  end

  defp create_route(model, offer, attrs \\ %{}) do
    {:ok, route} =
      Providers.create_route(
        Map.merge(
          %{model_id: model.id, provider_model_id: offer.id, priority: unique(), enabled: true},
          attrs
        )
      )

    route
  end

  describe "configuring the gate (P2)" do
    test "a route saves the threshold and the lease default", %{conn: conn} do
      model = create_model()
      offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      # El bloque de demanda vive en el modal de la ruta, junto a prioridad y
      # sticky TTL.
      assert has_element?(view, "#route_demand_min_requests")
      assert has_element?(view, "#route_demand_min_tokens")
      assert has_element?(view, "#route_demand_lease_seconds")

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          enabled: "true",
          demand_min_requests: "10"
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert ModelRoute.demand?(route)
      assert route.demand_min_requests == 10
      assert route.demand_min_tokens == nil
      # El lease vacío es 5 minutos: el default del gate.
      assert route.demand_lease_seconds == 300
    end

    test "the optional token floor is stored when given", %{conn: conn} do
      model = create_model()
      offer = create_offer()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      view |> element("#new-route-btn") |> render_click()

      view
      |> form("#model-provider-form",
        route: %{
          provider_model_id: offer.id,
          priority: "1",
          enabled: "true",
          demand_min_requests: "25",
          demand_min_tokens: "50000",
          demand_lease_seconds: "60"
        }
      )
      |> render_submit()

      assert [route] = Providers.list_all_routes(model.id)
      assert route.demand_min_requests == 25
      assert route.demand_min_tokens == 50_000
      assert route.demand_lease_seconds == 60
    end

    test "a route without the gate does not appear in the section", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      refute ModelRoute.demand?(route)
      refute has_element?(view, "#demand-routes")
    end
  end

  describe "the section table (P3)" do
    test "lists only the gated routes with their threshold, lease and holders", %{conn: conn} do
      model = create_model()
      plain_offer = create_offer()
      gated_offer = create_offer()

      _plain = create_route(model, plain_offer)

      gated =
        create_route(model, gated_offer, %{
          demand_min_requests: 10,
          demand_lease_seconds: 300
        })

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      assert has_element?(view, "#demand-routes")
      assert has_element?(view, "#demand-route-#{gated.id}")
      assert has_element?(view, "#demand-min-requests-#{gated.id}", "> 10")
      assert has_element?(view, "#demand-leases-#{gated.id}", "0")
      assert has_element?(view, "#demand-routes-count", "1")

      # La ruta sin gate no se cuela en la tabla.
      refute has_element?(view, "#demand-route-#{_plain.id}")
    end

    test "removing the gate takes the row out of the section", %{conn: conn} do
      model = create_model()
      offer = create_offer()
      route = create_route(model, offer, %{demand_min_requests: 10})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")
      assert has_element?(view, "#demand-route-#{route.id}")

      {:ok, _route} =
        Providers.update_route(route, %{demand_min_requests: nil, demand_min_tokens: nil})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models/#{model.id}")

      refute has_element?(view, "#demand-route-#{route.id}")
      refute has_element?(view, "#demand-routes")
    end
  end
end
