defmodule TokengateWeb.ProviderModelsLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Providers}
  alias Tokengate.Providers.ProviderLimits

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

  defp create_key(provider, attrs \\ %{}) do
    {:ok, key} =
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

    key
  end

  defp live_models(conn, provider) do
    live(conn, ~p"/catalog/providers/#{provider.id}/models")
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()
    login(conn, admin, password)
  end

  ## Permissions -----------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    provider = create_provider()

    assert {:error, {:redirect, %{to: "/login"}}} = live_models(conn, provider)
  end

  test "non-admin users are redirected to /dashboard", %{conn: conn} do
    provider = create_provider()
    %{user: user, password: password} = register_user()

    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live_models(conn, provider)
  end

  test "an unknown provider id falls back to the providers list", %{conn: conn} do
    conn = admin_session(conn)

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, ~p"/catalog/providers/2f1c2b1e-0000-4000-8000-000000000000/models")

    assert {:error, {:redirect, %{to: "/catalog/providers"}}} =
             live(conn, "/catalog/providers/no-es-un-uuid/models")
  end

  ## The page --------------------------------------------------------------

  test "the page lists the offers of THIS provider only", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100})
    other = create_provider()
    default_key = create_key(provider, %{name: "Default key"})
    {:ok, _} = Providers.set_default_api_key(provider, default_key)

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "gpt-4o-mini",
        display_name: "Mini",
        model_type: "llm"
      })

    {:ok, foreign} =
      Providers.create_provider_model(%{
        provider_id: other.id,
        upstream_model: "ajeno",
        model_type: "llm"
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    assert has_element?(view, "tbody#provider-models")
    assert has_element?(view, "#provider-model-#{pm.id}", "gpt-4o-mini")
    assert has_element?(view, "#provider-model-#{pm.id}", "Mini")
    assert has_element?(view, "#provider-model-status-#{pm.id}", "Active")
    assert has_element?(view, "#provider-model-keys-#{pm.id}", "Default: Default key")
    refute has_element?(view, "#provider-model-#{foreign.id}")

    assert has_element?(view, "#back-to-providers[href='/catalog/providers']")

    assert has_element?(
             view,
             "#provider-keys-link[href='/catalog/providers/#{provider.id}/keys']"
           )

    assert has_element?(view, "#new-provider-model-btn")
  end

  test "a provider with no offers shows the empty state", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    assert has_element?(view, "#provider-models-empty")
    refute has_element?(view, "tbody#provider-models tr")
  end

  test "the type select is limited to the provider's capabilities", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "embedding"]})
    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()

    assert has_element?(view, "#pm-model-type option[value='llm']")
    assert has_element?(view, "#pm-model-type option[value='embedding']")
    refute has_element?(view, "#pm-model-type option[value='image']")
  end

  ## Create ----------------------------------------------------------------

  test "creates an offer that inherits the provider's default key", %{conn: conn} do
    provider = create_provider()
    default_key = create_key(provider, %{name: "Default key"})
    {:ok, _} = Providers.set_default_api_key(provider, default_key)

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()
    assert has_element?(view, "#provider-model-modal")
    assert has_element?(view, "#provider-model-form")
    assert has_element?(view, "#pm-use-default-key")

    html =
      view
      |> form("#provider-model-form",
        provider_model: %{
          upstream_model: "gpt-4o-mini",
          display_name: "Mini",
          model_type: "llm"
        }
      )
      |> render_submit()

    assert html =~ "Modelo guardado."

    [pm] = Providers.list_provider_models(provider.id)
    assert pm.upstream_model == "gpt-4o-mini"
    assert pm.display_name == "Mini"
    assert pm.use_default_api_key
    assert pm.enabled
    assert Providers.effective_api_keys(pm) == [Providers.get_api_key!(default_key.id)]
    assert has_element?(view, "#provider-model-keys-#{pm.id}", "Default: Default key")
  end

  test "creates an offer with an ordered, custom key pool (moved up)", %{conn: conn} do
    provider = create_provider()
    key_a = create_key(provider, %{name: "Key A"})
    key_b = create_key(provider, %{name: "Key B"})

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()

    # Unchecking the default makes the ordered pool the key source.
    view
    |> form("#provider-model-form",
      provider_model: %{upstream_model: "pooled-model", use_default_api_key: "false"}
    )
    |> render_change()

    assert has_element?(view, "#pm-zero-keys-alert")

    view |> element("#pm-add-key-#{key_a.id}") |> render_click()
    view |> element("#pm-add-key-#{key_b.id}") |> render_click()

    # B moves above A: the pool order is the rotation order the router follows.
    view |> element("#pm-key-up-#{key_b.id}") |> render_click()

    assert has_element?(view, "#pm-key-pool li:nth-of-type(1)", "Key B")
    assert has_element?(view, "#pm-key-pool li:nth-of-type(2)", "Key A")

    html = view |> form("#provider-model-form") |> render_submit()
    assert html =~ "Modelo guardado."

    [pm] = Providers.list_provider_models(provider.id)
    refute pm.use_default_api_key
    assert pm.enabled

    assert Providers.effective_api_keys(pm) |> Enum.map(& &1.id) == [key_b.id, key_a.id]

    positions = pm.api_key_links |> Enum.sort_by(& &1.position) |> Enum.map(& &1.api_key_id)
    assert positions == [key_b.id, key_a.id]

    assert has_element?(view, "#provider-model-keys-#{pm.id}", "1. Key B")
    assert has_element?(view, "#provider-model-keys-#{pm.id}", "2. Key A")
  end

  ## Zero keys -------------------------------------------------------------

  test "an offer with no keys is saved disabled and cannot be re-enabled until it has one", %{
    conn: conn
  } do
    provider = create_provider()
    key = create_key(provider, %{name: "Only key"})

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()

    view
    |> form("#provider-model-form",
      provider_model: %{upstream_model: "keyless", use_default_api_key: "false"}
    )
    |> render_change()

    html = view |> form("#provider-model-form") |> render_submit()
    assert html =~ "Modelo guardado."

    [pm] = Providers.list_provider_models(provider.id)
    refute pm.enabled
    assert Providers.effective_api_keys(pm) == []
    assert has_element?(view, "#provider-model-status-#{pm.id}", "0 keys (disabled)")

    # Re-enabling is refused: a lane that cannot authenticate is not a lane.
    html = view |> element("#toggle-pm-#{pm.id}") |> render_click()
    assert html =~ "0 keys"
    refute Providers.get_provider_model!(pm.id).enabled

    # Adding a key is what makes the offer servable; the toggle then works.
    view |> element("#edit-pm-#{pm.id}") |> render_click()
    view |> element("#pm-add-key-#{key.id}") |> render_click()
    view |> form("#provider-model-form") |> render_submit()

    refute Providers.get_provider_model!(pm.id).enabled

    view |> element("#toggle-pm-#{pm.id}") |> render_click()
    assert Providers.get_provider_model!(pm.id).enabled
  end

  ## Limits ----------------------------------------------------------------

  test "limits show whether the value is an override or inherited", %{conn: conn} do
    provider = create_provider(%{max_rpm: 100, max_concurrent: 8})

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "limited",
        model_type: "llm",
        max_rpm: 500
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    assert has_element?(view, "#provider-model-limits-#{pm.id}", "RPM 500 (own)")
    assert has_element?(view, "#provider-model-limits-#{pm.id}", "Conc. 8")

    # The form's placeholders are the inherited values, so "empty = inherit" is
    # visible without opening the provider page.
    view |> element("#edit-pm-#{pm.id}") |> render_click()

    assert has_element?(
             view,
             "#provider_model_max_rpm[value='500']"
           )

    assert has_element?(
             view,
             "#provider_model_max_concurrent[placeholder='8']"
           )

    assert has_element?(
             view,
             "#provider_model_receive_timeout_ms[placeholder='#{ProviderLimits.default_receive_timeout_ms()}']"
           )
  end

  ## Pricing ---------------------------------------------------------------

  test "token pricing renders the three per-million rates", %{conn: conn} do
    provider = create_provider()

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "priced",
        model_type: "llm",
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: Decimal.new("0.15"),
        output_cost_per_million: Decimal.new("0.60")
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    assert has_element?(view, "#provider-model-pricing-#{pm.id}", "1M in 0.15")
    assert has_element?(view, "#provider-model-pricing-#{pm.id}", "out 0.6")

    view |> element("#edit-pm-#{pm.id}") |> render_click()

    assert has_element?(view, "#provider_model_input_cost_per_million[value='0.150000']")
    assert has_element?(view, "#provider_model_output_cost_per_million[value='0.600000']")
    assert has_element?(view, "#provider_model_cache_cost_per_million")
    refute has_element?(view, "#provider_model_unit_cost")
  end

  test "a non-token type prices by unit_cost", %{conn: conn} do
    provider = create_provider(%{capabilities: ["llm", "image"]})

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "flux-1",
        model_type: "image",
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04")
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    assert has_element?(view, "#provider-model-pricing-#{pm.id}", "0.04 / image")

    view |> element("#edit-pm-#{pm.id}") |> render_click()

    assert has_element?(view, "#provider_model_unit_cost[value='0.04']")
    refute has_element?(view, "#provider_model_input_cost_per_million")
  end

  ## Payload overrides -----------------------------------------------------

  test "extra body and omit lists round-trip through the form", %{conn: conn} do
    provider = create_provider()

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "override-me",
        model_type: "llm",
        extra_body: %{"temperature" => 0.2},
        omit_body_fields: ["top_p"],
        omit_headers: ["x-trace"]
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#edit-pm-#{pm.id}") |> render_click()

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

    updated = Providers.get_provider_model!(pm.id)
    assert updated.extra_body == %{"presence_penalty" => 0.1}
    assert Enum.sort(updated.omit_body_fields) == ["temperature", "top_p"]
    assert Enum.sort(updated.omit_headers) == ["x-extra", "x-trace"]
  end

  ## Delete ----------------------------------------------------------------

  test "an offer mounted by a route cannot be deleted", %{conn: conn} do
    provider = create_provider()

    {:ok, model_} = Providers.create_model(%{name: "alias-#{unique()}", context_window: 8_000})

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "routed",
        model_type: "llm"
      })

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model_.id,
        provider_model_id: pm.id,
        priority: 1
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#delete-pm-#{pm.id}") |> render_click()
    assert has_element?(view, "#delete-provider-model-modal")

    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "still mounts this offer"
    assert has_element?(view, "#provider-model-#{pm.id}")
    assert Providers.get_provider_model(pm.id)
  end

  test "an unrouted offer is deleted", %{conn: conn} do
    provider = create_provider()

    {:ok, pm} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "unrouted",
        model_type: "llm"
      })

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#delete-pm-#{pm.id}") |> render_click()
    html = view |> element("#confirm-delete-provider-model") |> render_click()

    assert html =~ "Modelo eliminado."
    refute has_element?(view, "#provider-model-#{pm.id}")
    refute Providers.get_provider_model(pm.id)
    assert has_element?(view, "#provider-models-empty")
  end

  ## Discovery -------------------------------------------------------------

  test "discovery needs a key and says so", %{conn: conn} do
    provider = create_provider()
    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()
    assert has_element?(view, "#discover-provider-models-btn")

    html = view |> element("#discover-provider-models-btn") |> render_click()
    assert html =~ "Add an API key"
  end

  test "discovery failure is reported without crashing", %{conn: conn} do
    provider = create_provider(%{base_url: "http://127.0.0.1:1/v1"})
    create_key(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live_models(conn, provider)

    view |> element("#new-provider-model-btn") |> render_click()
    html = view |> element("#discover-provider-models-btn") |> render_click()

    assert html =~ "Could not list the models"
    assert Process.alive?(view.pid)
  end
end
