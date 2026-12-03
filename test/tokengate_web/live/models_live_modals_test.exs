defmodule TokengateWeb.ModelsLiveModalsTest do
  @moduledoc """
  The model modal is the ALIAS form and nothing else: no provider wizard, no
  lane step. These tests pin the modal's own surface — which fields it asks
  for, how the brand preview follows the form, and that cancelling touches
  nothing.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "modal-#{u}@example.com",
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

  defp create_model(attrs) do
    u = unique()

    {:ok, model} =
      Providers.create_model(
        Map.merge(%{name: "alias-#{u}", context_window: 128_000, model_type: "llm"}, attrs)
      )

    model
  end

  defp create_lab do
    u = unique()

    {:ok, lab} =
      Providers.create_custom_lab(%{
        "key" => "lab-#{u}",
        "name" => "Lab #{u}",
        "icon" => "hero-beaker"
      })

    lab
  end

  defp open_create_modal(conn) do
    {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")
    view |> element("#new-model-btn") |> render_click()
    view
  end

  test "the create modal asks only for the alias fields", %{conn: conn} do
    view = open_create_modal(conn)

    assert has_element?(view, "#model_name")
    assert has_element?(view, "#model_model_type")
    assert has_element?(view, "#model_context_window")
    assert has_element?(view, "#model_lab_key")
    assert has_element?(view, "#model-icon-picker")
    assert has_element?(view, "#model-market-section")
    assert has_element?(view, "#model-reasoning-section")

    # No provider step: the modal opens on the alias form itself.
    refute has_element?(view, "#model-wizard-steps")
    refute has_element?(view, "#model-type-picker")
    refute has_element?(view, "#wizard-provider-results")
  end

  test "the form starts on the llm type with its context window", %{conn: conn} do
    view = open_create_modal(conn)

    assert has_element?(view, "#model_model_type option[selected][value='llm']")
    assert has_element?(view, "#model_context_window")
  end

  test "the context window disappears for a type that never reads it", %{conn: conn} do
    view = open_create_modal(conn)

    view
    |> form("#model-form", model: %{name: "tts-#{unique()}", model_type: "tts"})
    |> render_change()

    refute has_element?(view, "#model_context_window")
  end

  test "the icon palette rewrites the form's icon", %{conn: conn} do
    view = open_create_modal(conn)

    assert has_element?(view, "#model-icon-choice-hero-bolt")
    view |> element("#model-icon-choice-hero-bolt") |> render_click()

    assert has_element?(view, "#model_icon[value='hero-bolt']")
  end

  test "a linked lab wins the preview and hides the palette", %{conn: conn} do
    lab = create_lab()
    view = open_create_modal(conn)

    view
    |> form("#model-form",
      model: %{name: "labbed-#{unique()}", model_type: "llm", lab_key: lab.key}
    )
    |> render_change()

    assert has_element?(view, "#model-mark-preview-inner")
    assert has_element?(view, "#model-mark-origin", lab.name)
    refute has_element?(view, "#model-icon-picker")
  end

  test "cancelling closes the modal and creates nothing", %{conn: conn} do
    view = open_create_modal(conn)
    before = length(Providers.list_models())

    view
    |> form("#model-form",
      model: %{name: "ghost-#{unique()}", model_type: "llm", context_window: "1000"}
    )
    |> render_change()

    view |> element("#model-modal button", "Cancel") |> render_click()

    refute has_element?(view, "#model-modal")
    assert length(Providers.list_models()) == before
  end

  test "the edit modal carries the stored market reference prices", %{conn: conn} do
    model =
      create_model(%{
        market_input_price_per_1m: Decimal.new("2.5"),
        market_output_price_per_1m: Decimal.new("10.0"),
        market_price_source: "manual"
      })

    {:ok, view, _html} = live(admin_conn(conn), ~p"/catalog/models")
    view |> element("#edit-model-#{model.id}") |> render_click()

    assert has_element?(view, "#model_market_input_price_per_1m[value='2.500000']")
    assert has_element?(view, "#model_market_output_price_per_1m[value='10.000000']")
    refute has_element?(view, "#market-lookup-status")
  end

  test "the pinned switch is part of the alias form", %{conn: conn} do
    view = open_create_modal(conn)
    assert has_element?(view, "#model-section-pinned")

    name = "pinned-#{unique()}"

    view
    |> form("#model-form",
      model: %{name: name, model_type: "llm", context_window: "8000", pinned: "true"}
    )
    |> render_submit()

    assert Providers.get_model_by_name(name).pinned
  end

  test "a member cannot open the model modal", %{conn: conn} do
    %{user: user, password: password} = register("user")
    conn = login(conn, user, password)

    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/catalog/models")
  end
end
