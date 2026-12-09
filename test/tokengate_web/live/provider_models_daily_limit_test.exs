defmodule TokengateWeb.ProviderModelsDailyLimitTest do
  @moduledoc """
  Pantalla del tope diario por oferta: se EDITA en la pestaña Limits de la
  oferta (`/catalog/providers/:id/models`), se LEE ahí y en la tabla de rutas
  del modelo (`/catalog/models/:id`), y una oferta sin tope se muestra
  ilimitada sin inventarle una barra de consumo.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-daily-#{u}@example.com",
        name: "Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    %{user: user, password: "password-secret-#{u}1"}
  end

  defp admin_session(conn) do
    %{user: admin, password: password} = register_admin()

    conn
    |> post(~p"/login", %{email: admin.email, password: password})
    |> recycle()
  end

  defp create_provider do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "https://api-#{u}.example.com/v1"})

    provider
  end

  defp create_offer(provider, attrs \\ %{}) do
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

  defp capped_offer(provider) do
    create_offer(provider, %{daily_limit_unit: "tokens", daily_limit_amount: "5000000"})
  end

  defp models_path(provider), do: ~p"/catalog/providers/#{provider.id}/models"

  describe "editing the cap (P12)" do
    test "the Limits tab takes millions and stores tokens", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider, %{upstream_model: "gpt-4o-mini"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view
      |> element("#edit-pm-#{offer.id}")
      |> render_click()

      render_click(view, "pm_tab", %{"step" => "limits"})

      # El select vive en la pestaña Limits, junto a RPM y concurrencia.
      assert has_element?(view, "#pm-daily-limit-unit")

      # Con la unidad en tokens, el campo que se pinta es el de MILLONES.
      html =
        view
        |> element("#provider-model-form")
        |> render_change(%{
          "provider_model" => %{"daily_limit_unit" => "tokens", "daily_limit_millions" => "5"}
        })

      assert html =~ "pm-daily-limit-millions"

      view
      |> element("#provider-model-form")
      |> render_submit(%{
        "provider_model" => %{"daily_limit_unit" => "tokens", "daily_limit_millions" => "5"}
      })

      saved = Providers.get_provider_model!(offer.id)
      assert saved.daily_limit_unit == "tokens"
      assert Decimal.equal?(saved.daily_limit_amount, 5_000_000)
    end

    test "the Limits tab offers a counter reset and it moves the start stamp", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider, %{upstream_model: "gpt-4o-mini-reset"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      # Sin tope no hay nada que reiniciar: el botón no está.
      refute has_element?(view, "#pm-reset-daily-counter")

      # Con tope, sí.
      view
      |> element("#provider-model-form")
      |> render_submit(%{
        "provider_model" => %{"daily_limit_unit" => "tokens", "daily_limit_millions" => "1"}
      })

      capped = Providers.get_provider_model!(offer.id)

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      assert has_element?(view, "#pm-reset-daily-counter")

      view |> element("#pm-reset-daily-counter") |> render_click()

      reset = Providers.get_provider_model!(offer.id)

      # El arranque se movió (o se quedó en el mismo segundo) y el tope no cambió.
      assert DateTime.compare(reset.daily_limit_since, capped.daily_limit_since) in [:gt, :eq]
      assert reset.daily_limit_unit == "tokens"
      assert Decimal.equal?(reset.daily_limit_amount, 1_000_000)
      assert has_element?(view, "#pm-daily-usage")
    end

    test "a fractional cap in millions stores exact tokens", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider, %{upstream_model: "gpt-4o-mini-cheap"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      # 0.28 millones = 280 000 tokens: el caso real de una oferta barata.
      view
      |> element("#provider-model-form")
      |> render_submit(%{
        "provider_model" => %{"daily_limit_unit" => "tokens", "daily_limit_millions" => "0.28"}
      })

      saved = Providers.get_provider_model!(offer.id)
      assert saved.daily_limit_unit == "tokens"
      assert Decimal.equal?(saved.daily_limit_amount, 280_000)
      refute Decimal.equal?(saved.daily_limit_amount, 0)
    end

    test "reopening the form shows the fractional cap it was saved with", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider, %{daily_limit_unit: "tokens", daily_limit_amount: "280000"})

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      # El espejo del form no puede redondear a entero: 280 000 tokens es
      # `0.28` millones, y guardar un 0 aquí habría borrado el tope.
      html = view |> element("#provider-model-form") |> render()

      assert html =~ "pm-daily-limit-millions"
      assert html =~ ~s(value="0.28")
    end

    test "a cap below one token is rejected instead of becoming unlimited" do
      provider = create_provider()

      # 0.0000001 millones = 0.1 tokens → redondea a 0. Rechazar es la
      # respuesta correcta: aceptar `nil` habría quitado el tope en silencio.
      assert {:error, changeset} =
               Providers.create_provider_model(%{
                 provider_id: provider.id,
                 upstream_model: "tiny-#{unique()}",
                 model_type: "llm",
                 daily_limit_unit: "tokens",
                 daily_limit_millions: "0.0000001"
               })

      assert changeset.errors[:daily_limit_amount]
    end

    test "clearing the cap from the form leaves the offer uncapped", %{conn: conn} do
      provider = create_provider()
      offer = capped_offer(provider)

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      # "No cap" manda la unidad vacía y el input de millones deja de existir en
      # el DOM, así que no viaja: el monto anterior tiene que irse con ella.
      view
      |> element("#provider-model-form")
      |> render_submit(%{"provider_model" => %{"daily_limit_unit" => ""}})

      saved = Providers.get_provider_model!(offer.id)

      assert is_nil(saved.daily_limit_unit)
      assert is_nil(saved.daily_limit_amount)
      assert is_nil(saved.daily_limit_since)
      assert Tokengate.Providers.ProviderLimits.daily_limit(saved) == :none
    end

    test "a dollar cap stores the amount as typed", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider)

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      view |> element("#edit-pm-#{offer.id}") |> render_click()
      render_click(view, "pm_tab", %{"step" => "limits"})

      view
      |> element("#provider-model-form")
      |> render_change(%{
        "provider_model" => %{"daily_limit_unit" => "usd", "daily_limit_amount" => "3.5"}
      })

      assert has_element?(view, "#pm-daily-limit-usd")

      view
      |> element("#provider-model-form")
      |> render_submit(%{
        "provider_model" => %{"daily_limit_unit" => "usd", "daily_limit_amount" => "3.5"}
      })

      saved = Providers.get_provider_model!(offer.id)
      assert saved.daily_limit_unit == "usd"
      assert Decimal.equal?(saved.daily_limit_amount, "3.5")
    end
  end

  describe "reading the cap (P12, P13)" do
    test "the offer row shows the cap with today's consumption", %{conn: conn} do
      provider = create_provider()
      offer = capped_offer(provider)

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      html = view |> element("#provider-model-limits-#{offer.id}") |> render()

      # `Diario 0 / 5M · reinicia en Xh Ym`: el número del tope y el consumo del
      # día, en la misma línea de límites que ya existía.
      assert html =~ "Diario"
      assert html =~ "5M"
      assert html =~ "0 / 5M"
    end

    test "the modal shows today's consumption of the offer being edited", %{conn: conn} do
      provider = create_provider()
      offer = capped_offer(provider)

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      refute has_element?(view, "#pm-daily-usage")

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      assert has_element?(view, "#pm-daily-usage")
      assert view |> element("#pm-daily-usage") |> render() =~ "5M"
    end

    test "an offer without a cap reads unlimited and grows no usage line", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider)

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, models_path(provider))

      row = view |> element("#provider-model-limits-#{offer.id}") |> render()
      refute row =~ "Diario"

      view |> element("#edit-pm-#{offer.id}") |> render_click()

      # Nada de barra de consumo para una oferta que no tiene tope.
      refute has_element?(view, "#pm-daily-usage")
      assert has_element?(view, "#pm-daily-limit-unit")
    end

    test "the route table of a model shows the shared cap of its offer", %{conn: conn} do
      provider = create_provider()
      offer = capped_offer(provider)

      {:ok, model} =
        Providers.create_model(%{
          name: "alias-#{unique()}",
          context_window: 8_000,
          model_type: "llm"
        })

      {:ok, route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: offer.id,
          priority: 1,
          enabled: true
        })

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

      html = view |> element("#route-daily-cap-#{route.id}") |> render()
      assert html =~ "5M"
    end

    test "a route whose offer has no cap shows no cap badge", %{conn: conn} do
      provider = create_provider()
      offer = create_offer(provider)

      {:ok, model} =
        Providers.create_model(%{
          name: "alias-#{unique()}",
          context_window: 8_000,
          model_type: "llm"
        })

      {:ok, route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: offer.id,
          priority: 1,
          enabled: true
        })

      conn = admin_session(conn)
      {:ok, view, _html} = live(conn, ~p"/catalog/models/#{model.id}")

      refute has_element?(view, "#route-daily-cap-#{route.id}")
    end
  end
end
