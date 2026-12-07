defmodule TokengateWeb.ModelsLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Repo
  alias Tokengate.Providers.{Model, ModelRoute}
  alias TokengateWeb.ModelsLive

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "model-#{u}@example.com",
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
        Map.merge(
          %{name: "alias-#{u}", context_window: 128_000, model_type: "llm"},
          attrs
        )
      )

    model
  end

  # Una oferta con key efectiva: sin key la oferta nace apagada y la ruta no
  # sería "activa".
  defp create_offer(attrs \\ %{}) do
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
      Providers.create_provider_model(
        Map.merge(
          %{
            provider_id: provider.id,
            upstream_model: "upstream-#{u}",
            model_type: "llm",
            use_default_api_key: true,
            enabled: true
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
          %{
            model_id: model.id,
            provider_model_id: offer.id,
            priority: u,
            enabled: true
          },
          attrs
        )
      )

    route
  end

  ## Listing -------------------------------------------------------------

  describe "listing" do
    test "renders the empty state when there are no models", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#models-empty")
      assert has_element?(view, "#new-model-btn")
    end

    test "renders a row per model with its type and endpoint", %{conn: conn} do
      model = create_model(%{model_type: "embedding", name: "embed-#{unique()}"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-link-#{model.id}", model.name)
      assert has_element?(view, "#model-badge-#{model.id}", "Embedding")
      assert has_element?(view, "#model-endpoint-#{model.id}", "POST /v1/embeddings")
    end

    test "searches by name", %{conn: conn} do
      yes = create_model(%{name: "findme-#{unique()}"})
      no = create_model(%{name: "other-#{unique()}"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view
      |> element("#search-form")
      |> render_change(%{"q" => "findme"})

      assert has_element?(view, "#model-link-#{yes.id}")
      refute has_element?(view, "#model-link-#{no.id}")
    end

    test "filters by model type with the pills", %{conn: conn} do
      llm = create_model(%{name: "llm-#{unique()}", model_type: "llm"})
      embedding = create_model(%{name: "emb-#{unique()}", model_type: "embedding"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#filter-model-type-embedding") |> render_click()

      assert has_element?(view, "#model-link-#{embedding.id}")
      refute has_element?(view, "#model-link-#{llm.id}")
    end

    test "a non-admin is redirected away from /catalog/models", %{conn: conn} do
      create_model()

      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(member_conn(conn), ~p"/catalog/models")
    end
  end

  ## Pricing status -------------------------------------------------------

  describe "pricing status in the table" do
    test "a model with a fully priced route is Paid", %{conn: conn} do
      model = create_model(%{name: "paid-#{unique()}"})
      offer = create_offer(%{input_cost_per_million: "0.15", output_cost_per_million: "0.6"})
      create_route(model, offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-pricing-status-#{model.id}", "Paid")
    end

    test "a model without routes is Unpriced", %{conn: conn} do
      model = create_model(%{name: "lonely-#{unique()}"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-pricing-status-#{model.id}", "Unpriced")
    end

    test "rates explicitly at zero are Free, missing rates are Unpriced", %{conn: conn} do
      free_model = create_model(%{name: "free-#{unique()}"})

      free_offer =
        create_offer(%{input_cost_per_million: "0", output_cost_per_million: "0"})

      create_route(free_model, free_offer)

      hole_model = create_model(%{name: "hole-#{unique()}"})
      hole_offer = create_offer(%{input_cost_per_million: "0.15"})
      create_route(hole_model, hole_offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      # token_pricing/3 needs input AND output: one missing rate is not a zero.
      assert has_element?(view, "#model-pricing-status-#{free_model.id}", "Free")
      assert has_element?(view, "#model-pricing-status-#{hole_model.id}", "Unpriced")
    end

    test "a non-token offer bills by unit_cost, and it counts as Paid", %{conn: conn} do
      model = create_model(%{name: "image-#{unique()}"})

      offer =
        create_offer(%{pricing_unit: "per_image", input_cost_per_million: "", unit_cost: "0.01"})

      create_route(model, offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-pricing-status-#{model.id}", "Paid")
    end

    test "a disabled route or offer cannot make the model Paid", %{conn: conn} do
      # Todo se crea antes del mount: el DOM de la vista es del momento del
      # mount y un modelo creado después no entra en la tabla.
      disabled_route_model = create_model(%{name: "off-1-#{unique()}"})
      offer = create_offer(%{input_cost_per_million: "0.15", output_cost_per_million: "0.6"})
      create_route(disabled_route_model, offer, %{enabled: false})

      disabled_offer_model = create_model(%{name: "off-2-#{unique()}"})
      off_offer = create_offer(%{enabled: false})
      create_route(disabled_offer_model, off_offer)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-pricing-status-#{disabled_route_model.id}", "Unpriced")
      assert has_element?(view, "#model-pricing-status-#{disabled_offer_model.id}", "Unpriced")
    end

    test "a paid offer next to a free offer is Mixed", %{conn: conn} do
      model = create_model(%{name: "mix-#{unique()}"})
      paid = create_offer(%{input_cost_per_million: "0.15", output_cost_per_million: "0.6"})
      free = create_offer(%{input_cost_per_million: "0", output_cost_per_million: "0"})

      create_route(model, paid)
      create_route(model, free)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-pricing-status-#{model.id}", "Mixed")
    end
  end

  ## Creating ------------------------------------------------------------

  describe "creating a model" do
    test "the modal only asks for the alias fields", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#new-model-btn") |> render_click()

      assert has_element?(view, "#model-modal")
      assert has_element?(view, "#model-form")
      # The provider wizard is gone: no step indicator, no type picker.
      refute has_element?(view, "#model-wizard-steps")
      refute has_element?(view, "#model-type-picker")
      assert has_element?(view, "#model_name")
      assert has_element?(view, "#model_model_type")
    end

    test "creates the model and points to its routes page", %{conn: conn} do
      name = "fresh-#{unique()}"

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#new-model-btn") |> render_click()

      html =
        view
        |> form("#model-form",
          model: %{name: name, model_type: "llm", context_window: "128000"}
        )
        |> render_submit()

      model = Providers.get_model_by_name(name)
      assert model

      assert html =~ "Model created"
      assert has_element?(view, "#model-created-banner")
      assert has_element?(view, "#model-created-add-routes")
      assert has_element?(view, "#model-link-#{model.id}")
    end

    test "a new model appears in the table immediately", %{conn: conn} do
      name = "table-#{unique()}"

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#new-model-btn") |> render_click()

      view
      |> form("#model-form", model: %{name: name, model_type: "llm", context_window: "64000"})
      |> render_submit()

      model = Providers.get_model_by_name(name)
      assert has_element?(view, "#model-link-#{model.id}", name)
    end

    test "the form shows validation errors without saving", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#new-model-btn") |> render_click()

      html =
        view
        |> form("#model-form", model: %{name: "", model_type: "llm", context_window: "1000"})
        |> render_submit()

      assert html =~ "blank"
    end

    test "a non-admin cannot open the modal", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(member_conn(conn), ~p"/catalog/models")
    end
  end

  ## Editing -------------------------------------------------------------

  describe "editing a model" do
    test "opens the modal with the stored values", %{conn: conn} do
      model = create_model(%{name: "edit-#{unique()}", context_window: 64_000})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#edit-model-#{model.id}") |> render_click()

      assert has_element?(view, "#model-modal")
      assert has_element?(view, "#model_name[value='#{model.name}']")
      assert has_element?(view, "#model_context_window[value='64000']")
    end

    test "?edit=<id> opens the modal from a link", %{conn: conn} do
      model = create_model()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models?edit=#{model.id}")

      assert has_element?(view, "#model-modal")
      assert has_element?(view, "#model_name[value='#{model.name}']")
    end

    test "saves the changed alias and updates the row", %{conn: conn} do
      model = create_model(%{name: "before-#{unique()}"})
      renamed = "after-#{unique()}"

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#edit-model-#{model.id}") |> render_click()

      view
      |> form("#model-form",
        model: %{
          name: renamed,
          model_type: "llm",
          context_window: "128000"
        }
      )
      |> render_submit()

      assert Providers.get_model!(model.id).name == renamed
      assert has_element?(view, "#model-link-#{model.id}", renamed)
    end

    test "cancelling leaves the model untouched", %{conn: conn} do
      model = create_model(%{name: "keep-#{unique()}"})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#edit-model-#{model.id}") |> render_click()
      view |> element("#model-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#model-modal")
      assert Providers.get_model!(model.id).name == model.name
    end

    test "pins and unpins from the row", %{conn: conn} do
      model = create_model(%{pinned: false})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#pin-model-#{model.id}") |> render_click()
      assert Providers.get_model!(model.id).pinned
      assert has_element?(view, "#model-pinned-#{model.id}")

      view |> element("#pin-model-#{model.id}") |> render_click()
      refute Providers.get_model!(model.id).pinned
    end

    test "saves guard rails from the dedicated modal", %{conn: conn} do
      model = create_model()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#guard-rails-#{model.id}") |> render_click()
      assert has_element?(view, "#guard-rails-form")

      view
      |> form("#guard-rails-form", model: %{guard_rails: "Answer in Spanish."})
      |> render_submit()

      assert Providers.get_model!(model.id).guard_rails == "Answer in Spanish."
    end
  end

  ## Routes summary ------------------------------------------------------

  describe "routes summary" do
    test "counts routes, active routes and distinct providers", %{conn: conn} do
      model = create_model()
      offer_a = create_offer()
      offer_b = create_offer()

      _route_a = create_route(model, offer_a, %{priority: 1})
      _route_b = create_route(model, offer_b, %{priority: 2})
      _off = create_route(model, create_offer(), %{priority: 3, enabled: false})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-routes-#{model.id}")
      assert has_element?(view, "#model-routes-#{model.id}", "3")
      assert has_element?(view, "#model-routes-active-#{model.id}", "2 active")
      assert has_element?(view, "#model-providers-#{model.id}", "3")
    end

    test "a model with no routes shows zero", %{conn: conn} do
      model = create_model()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-routes-#{model.id}", "0")
    end

    test "shows the cheapest active global route price", %{conn: conn} do
      model = create_model()

      create_route(model, create_offer(%{input_cost_per_million: "3.0"}), %{priority: 1})
      create_route(model, create_offer(%{input_cost_per_million: "1.5"}), %{priority: 2})

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      assert has_element?(view, "#model-price-#{model.id}", "$1.5")
    end
  end

  ## Deleting ------------------------------------------------------------

  describe "deleting a model" do
    test "is blocked while the model has routes", %{conn: conn} do
      model = create_model()
      _route = create_route(model, create_offer())

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#delete-model-#{model.id}") |> render_click()
      assert has_element?(view, "#delete-model-modal")

      html = view |> element("#confirm-delete-model") |> render_click()

      assert html =~ "Cannot delete"
      assert Providers.get_model(model.id)
    end

    test "deletes a model without routes", %{conn: conn} do
      model = create_model()

      {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")

      view |> element("#delete-model-#{model.id}") |> render_click()
      view |> element("#confirm-delete-model") |> render_click()

      refute Providers.get_model(model.id)
      refute has_element?(view, "#model-link-#{model.id}")
    end
  end

  ## Pure helpers --------------------------------------------------------

  describe "route counters" do
    setup do
      model = create_model()
      offer_a = create_offer(%{input_cost_per_million: "2.0"})
      offer_b = create_offer(%{input_cost_per_million: "1.0"})
      _ = create_route(model, offer_a, %{priority: 1})
      _ = create_route(model, offer_b, %{priority: 2})

      {:ok, model: preload_routes(model.id)}
    end

    test "lane_count/1 counts the routes", %{model: model} do
      assert ModelsLive.lane_count(model) == 2
    end

    test "active_route_count/1 counts the effective routes", %{model: model} do
      assert ModelsLive.active_route_count(model) == 2
    end

    test "lane_provider_count/1 counts distinct providers", %{model: model} do
      assert ModelsLive.lane_provider_count(model) == 2
    end

    test "price_summary/1 returns the cheapest token price", %{model: model} do
      assert {"per_1m_tokens", amount} = ModelsLive.price_summary(model)
      assert Decimal.equal?(amount, Decimal.new("1.0"))
    end

    test "price_summary/1 is nil when no route carries a price" do
      assert ModelsLive.price_summary(%{routes: [%ModelRoute{}]}) == nil
      assert ModelsLive.price_summary(%{}) == nil
    end

    test "lane_count/1 on a model without routes is 0" do
      assert ModelsLive.lane_count(%{routes: []}) == 0
      assert ModelsLive.lane_provider_count(%{routes: []}) == 0
      assert ModelsLive.active_route_count(%{routes: []}) == 0
    end
  end

  defp preload_routes(model_id) do
    Model
    |> Repo.get!(model_id)
    |> Repo.preload(
      routes:
        from(r in ModelRoute,
          order_by: [asc: r.priority, asc: r.id],
          preload: [provider_model: [provider: :default_api_key, api_key_links: :api_key]]
        )
    )
  end

  ## Contract ------------------------------------------------------------

  describe "contract" do
    test "type_endpoint_pairs/0 covers every type the picker offers" do
      routed_types =
        ModelsLive.type_endpoint_pairs() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

      types = ModelsLive.model_type_choices() |> Enum.map(&elem(&1, 1)) |> Enum.sort()

      assert routed_types == types

      for {_label, type, _icon} <- ModelsLive.model_type_choices() do
        assert ModelsLive.type_endpoint(type)
      end
    end

    test "type_endpoint/1 is nil for an unknown type" do
      assert ModelsLive.type_endpoint(nil) == nil
      assert ModelsLive.type_endpoint("hologram") == nil
    end

    test "dom_key/1 stays injective for ids with separators" do
      assert ModelsLive.dom_key("fireworks-ai") == "fireworks-ai"
      refute ModelsLive.dom_key("openai/gpt-5-nano") == ModelsLive.dom_key("openai-gpt-5-nano")
    end

    test "model_type_for/1 resolves the model's type (llm when unknown)" do
      embedding = create_model(%{model_type: "embedding"})
      llm = create_model(%{model_type: "llm"})

      assert ModelsLive.model_type_for(embedding.id) == "embedding"
      assert ModelsLive.model_type_for(llm.id) == "llm"
      assert ModelsLive.model_type_for(nil) == "llm"
      assert ModelsLive.model_type_for(Ecto.UUID.generate()) == "llm"
    end
  end
end
