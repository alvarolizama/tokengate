defmodule TokengateWeb.ServicesDegradedPageTest do
  @moduledoc """
  `/access/services` must always render, and the granted-models column (the one
  listing read that used to run on EVERY warm load) must keep its 5s cache
  consistent with the model toggle.

  The read-failure → notice path is pinned by `ServicesTransientDbRetryTest`
  (the `run_part/1` primitive) and by asserting the notice element is absent on
  a healthy load here: injecting a real Postgres failure into a sandboxed
  LiveView would take the shared test connection down with it, so the primitive
  is tested in isolation instead.

  DOM ids asserted:
    * `#services-degraded-notice` — the discreet degraded banner (absent when
      every part loaded).
    * `#edit-models-<id>` — the row button that renders "<n> modelos".
    * `#model-picker-<service_id>-<model_id>` — the toggle inside the models
      modal.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.Accounts
  alias Tokengate.Providers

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

    # The badge text is asserted in Spanish ("%{count} modelos"), the same
    # locale the rest of the /access/services tests assert.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp service_fixture do
    {:ok, group} = Accounts.create_group(%{name: "Svc Group #{unique()}"})

    {:ok, service} =
      Accounts.create_service(%{
        name: "Service #{unique()}",
        group_id: group.id,
        monthly_budget_usd: "100.00",
        concurrency_limit: 5,
        rpm_limit: 60
      })

    service
  end

  test "a healthy load renders the row and no degraded notice", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    service = service_fixture()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/services")

    assert has_element?(view, "#service-#{service.id}")
    refute has_element?(view, "#services-degraded-notice")
  end

  test "granted models are cached per page and stay correct after a toggle", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    service = service_fixture()
    {:ok, model} = Providers.create_model(%{name: "model-#{unique()}", context_window: 8192})
    {:ok, _} = Providers.grant_model_to_service(service.id, model.id)

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/services")

    # Cold load reads the grant.
    assert has_element?(view, "#edit-models-#{service.id}", "1 modelos")

    # Open the models modal and revoke the grant.
    view |> element("#edit-models-#{service.id}") |> render_click()
    view |> element("#model-picker-#{service.id}-#{model.id}") |> render_click()

    # A reload INSIDE the 5s granted-models cache window must reflect the
    # toggle, not the stale pre-toggle entry. Without the cache write in
    # `toggle_service_model/3` this reload would still say "1 modelos".
    prefix = String.slice(service.name, 0, 12)
    view |> element("#search-form") |> render_change(%{"q" => prefix})

    assert has_element?(view, "#edit-models-#{service.id}", "0 modelos")
  end
end
