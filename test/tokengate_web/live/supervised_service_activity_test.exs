defmodule TokengateWeb.SupervisedServiceActivityTest do
  @moduledoc """
  The supervised service page as a product: the service's OWN consumption first,
  then how it compares, then the other services — the same order and the same
  building blocks as the personal dashboard.

  Every figure is checked against the bundle the page reads
  (`Activity.for_subject({:service, id}, …)`), never against a number typed
  into the test. The access rules live in `SupervisedServiceStatsLiveTest`;
  here they only have to keep holding.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Periods, Providers}
  alias Tokengate.Metrics.Activity
  alias Tokengate.Repo
  alias TokengateWeb.StatsHelpers, as: Stats

  defp unique, do: System.unique_integer([:positive])

  defp svc_group_id do
    {:ok, group} = Accounts.create_group(%{name: "Svc Group #{unique()}"})
    group.id
  end

  # The page asserts Spanish wording: the UI default is English, so the
  # supervisor starts in Spanish.
  defp register do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "svcactivity-#{u}@example.com",
        name: "Supervisor #{u}",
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

  defp service(attrs \\ %{}) do
    base = %{"name" => "Svc #{unique()}", "group_id" => svc_group_id()}
    {:ok, service} = Accounts.create_service(Map.merge(base, attrs))
    service
  end

  defp supervised(service, user) do
    {:ok, _} = Accounts.add_service_supervisor(service.id, user.id)
    service
  end

  # A request a few seconds old: the bundle's window is half-open, `[from, to)`
  # with `to` taken when the page loads, so a row written in that same second
  # could land outside it. Real traffic is always a bit old by the time someone
  # opens the page.
  defp log_for(service, attrs \\ %{}) do
    inserted_at =
      DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)

    Logs.log_request(
      Map.merge(
        %{
          subject_type: "service",
          service_id: service.id,
          model_requested: "gpt-4o-svc",
          status_code: 200,
          prompt_tokens: 1_000,
          completion_tokens: 500,
          provider_cost_usd: Decimal.new("0.25"),
          latency_ms: 400,
          inserted_at: inserted_at
        },
        attrs
      )
    )
  end

  defp key_fixture(service, attrs) do
    {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    {:ok, api_key} =
      Accounts.create_api_key(
        Map.merge(
          %{
            "subject_type" => "service",
            "service_id" => service.id,
            "key_hash" => key_hash,
            "key_prefix" => key_prefix,
            "status" => "active"
          },
          attrs
        )
      )

    api_key
  end

  defp bundle(service, period) do
    %{from: from, to: to} = Periods.period_bounds(period, "Etc/UTC")

    Activity.for_subject({:service, service.id}, from: from, to: to)
  end

  defp cell_text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  defp grant_model(service) do
    {:ok, model_} =
      Providers.create_model(%{name: "svc-model-#{unique()}", context_window: 128_000})

    {:ok, _} = Providers.grant_model_to_service(service.id, model_.id)
    model_
  end

  # ----------------------------------------------------------------------
  # One: the service's consumption first, the comparison after
  # ----------------------------------------------------------------------

  test "the service's consumption comes first, then the comparison", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service(%{"name" => "Bot de Telegram"}) |> supervised(user)
    {:ok, _} = log_for(service)

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    html = render(view)

    # The service's own consumption: the SHARED totals band, the SHARED chart
    # and the two breakdowns — one visual language with Live/Overview and with
    # the personal dashboard.
    assert has_element?(view, "#service-consumption")
    assert has_element?(view, "#service-totals")
    assert has_element?(view, "#service-chart")
    assert has_element?(view, "#service-models")
    assert has_element?(view, "#service-by-key")

    # Then the comparison: position, then the other services.
    assert has_element?(view, "#service-position")
    assert has_element?(view, "#service-top")

    # And in that order on the page, own consumption above the comparison, and
    # the shared stats body below all of it.
    at = fn marker -> elem(:binary.match(html, marker), 0) end
    consumption = at.(~s(id="service-consumption"))
    position = at.(~s(id="service-position"))
    top = at.(~s(id="service-top"))
    stats_body = at.(~s(id="service-stats-toolbar"))

    assert consumption < position
    assert position < top
    assert top < stats_body

    # The read-only badge and the period selector are in the header.
    assert has_element?(view, "#supervised-service-readonly")
    assert has_element?(view, "#activity-period-selector")
  end

  # ----------------------------------------------------------------------
  # Two: the total is the bundle's total
  # ----------------------------------------------------------------------

  test "the totals band renders the bundle's totals for the period", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service() |> supervised(user)
    {:ok, _} = log_for(service)
    {:ok, _} = log_for(service)

    expected = bundle(service, "week")
    assert expected.totals.requests == 2

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}?period=week")
    render_async(view)

    assert has_element?(
             view,
             "#service-totals-requests-value",
             Stats.format_number(expected.totals.requests)
           )

    assert has_element?(
             view,
             "#service-totals-cost-value",
             Stats.money(expected.totals.cost_usd)
           )

    assert has_element?(view, "#service-totals-tokens-value")
  end

  # ----------------------------------------------------------------------
  # Three: the rank among services and the share of the instance
  # ----------------------------------------------------------------------

  test "the position strip shows the rank among services and the share of the instance", %{
    conn: conn
  } do
    %{user: user, password: password} = register()
    service = service() |> supervised(user)
    model_ = grant_model(service)
    {:ok, _} = log_for(service, %{model_id: model_.id})

    # A second service with more traffic: the rank is a real position, not a
    # 1 of 1.
    other = service(%{"name" => "Otro #{unique()}"})
    {:ok, _} = log_for(other, %{provider_cost_usd: Decimal.new("0.90")})

    expected = bundle(service, "today")
    {position, total} = expected.position.rank_requests
    assert total >= 2
    assert position >= 1

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    assert has_element?(view, "#service-position")
    # The strip speaks about services, never about "los usuarios".
    assert has_element?(view, "#service-position-hint", "entre los servicios de la instancia")

    assert has_element?(
             view,
             "#service-position-requests-rank",
             "#{position} de #{total} servicios"
           )

    assert has_element?(view, "#service-position-cost-rank")

    # The share is the service's part of the instance, rendered as a percentage.
    share = expected.position.share_requests
    assert share > 0.0 and share < 1.0
    assert has_element?(view, "#service-position-requests-share", "%")

    # One row per model, with its cost, its rank among the services and its
    # share of that model's traffic.
    assert has_element?(view, "#service-position-models")
    assert has_element?(view, "#service-position-model-#{model_.id}", model_.name)
    assert has_element?(view, "#service-position-model-#{model_.id}-rank")
    assert has_element?(view, "#service-position-model-#{model_.id}-share")
  end

  # ----------------------------------------------------------------------
  # Four: the other services, with this one's row highlighted
  # ----------------------------------------------------------------------

  test "the top table lists another service and highlights this one", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service(%{"name" => "Mío"}) |> supervised(user)
    {:ok, _} = log_for(service)

    other = service(%{"name" => "Servicio vecino"})
    {:ok, _} = log_for(other, %{provider_cost_usd: Decimal.new("0.80")})

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    assert has_element?(view, "#service-top")
    # The other service is listed WITH its name…
    assert has_element?(view, "#service-top-row-#{other.id}", "Servicio vecino")
    # …and this service's own row is highlighted and labelled as such.
    assert has_element?(view, "#service-top-row-#{service.id}[data-subject='true']")
    assert has_element?(view, "#service-top-row-#{service.id}-you", "Este servicio")

    # Sorted by cost by default, with the toggle to requests in place — and the
    # toggle is a view-only event the read-only hook lets through.
    assert has_element?(view, "#service-top-sort-cost[aria-pressed='true']")

    view |> element("#service-top-sort-requests") |> render_click()
    assert has_element?(view, "#service-top-sort-requests[aria-pressed='true']")

    # The chart's metric selector is view-only too.
    view |> element("#service-chart-metric-requests") |> render_click()
    assert has_element?(view, "#service-chart-metric-requests[aria-pressed='true']")
  end

  # ----------------------------------------------------------------------
  # Five: switching the period recomputes the cards
  # ----------------------------------------------------------------------

  test "switching the period recomputes from the new window", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service() |> supervised(user)

    # Inside the week and inside 30 days, and only inside 30 days.
    {:ok, _} = log_for(service)
    {:ok, _} = log_for(service, %{inserted_at: DateTime.add(DateTime.utc_now(), -10 * 86_400)})

    week = bundle(service, "week")
    month = bundle(service, "30d")
    assert week.totals.requests == 1
    assert month.totals.requests == 2

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}?period=week")
    render_async(view)

    assert has_element?(view, "#service-totals-cost-value", Stats.money(week.totals.cost_usd))

    # Every period is a patch link: no event, nothing to halt.
    assert has_element?(
             view,
             "#period-30d[href='/services/supervised/#{service.id}?period=30d']"
           )

    view |> element("#period-30d") |> render_click()
    render_async(view)

    assert has_element?(view, "#service-totals-cost-value", Stats.money(month.totals.cost_usd))

    refute has_element?(
             view,
             "#service-totals-cost-value",
             Stats.money(week.totals.cost_usd)
           )
  end

  # ----------------------------------------------------------------------
  # Six: a service without traffic
  # ----------------------------------------------------------------------

  test "a service without traffic shows the empty wording", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service() |> supervised(user)

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    assert has_element?(view, "#service-empty-state")

    assert has_element?(
             view,
             "#service-empty-state",
             "Este servicio no tiene requests en este período."
           )

    # No rank means no rank: the strip says so in words instead of printing a
    # zero that would read as a measured position, and no share is invented.
    assert has_element?(view, "#service-position-requests-rank", "Sin consumo en este período")
    assert has_element?(view, "#service-position-cost-rank", "Sin consumo en este período")
    refute has_element?(view, "#service-position-requests-share")
    refute has_element?(view, "#service-position-cost-share")

    # The comparison still works: the own row carries the service's name, never
    # an empty cell.
    assert has_element?(view, "#service-top-row-#{service.id}[data-subject='true']")
    assert has_element?(view, "#service-top-row-#{service.id}", service.name)
  end

  # ----------------------------------------------------------------------
  # Seven: the keys of the service
  # ----------------------------------------------------------------------

  test "the by-key table lists the service's keys and their consumption", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service() |> supervised(user)
    key = key_fixture(service, %{"label" => "Clave del bot"})
    {:ok, _} = log_for(service, %{api_key_id: key.id, provider_cost_usd: Decimal.new("0.40")})

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    assert has_element?(view, "#service-by-key")
    assert has_element?(view, "#service-by-key-rows")

    assert cell_text(view, "#service-by-key-row-#{key.id} td:nth-child(1)") == "Clave del bot"
    assert cell_text(view, "#service-by-key-row-#{key.id} td:nth-child(2)") == "1"

    assert cell_text(view, "#service-by-key-row-#{key.id} td:nth-child(5)") ==
             Stats.money(Decimal.new("0.40"))
  end

  # The access rules are pinned in SupervisedServiceStatsLiveTest; this is the
  # one that matters most for the new cards: another service's supervisor never
  # sees this one's consumption.
  test "a supervisor of ANOTHER service never opens these cards", %{conn: conn} do
    %{user: user, password: password} = register()
    supervised(service(%{"name" => "Mío"}), user)

    other = service(%{"name" => "Ajeno"})
    {:ok, _} = log_for(other, %{provider_cost_usd: Decimal.new("9.99")})

    conn = login(conn, user, password)

    assert {:error, {:live_redirect, %{to: "/services/supervised"}}} =
             live(conn, ~p"/services/supervised/#{other.id}")
  end

  # The cards do not turn the read-only page into a management screen.
  test "the activity cards render no mutating control", %{conn: conn} do
    %{user: user, password: password} = register()
    service = service(%{"name" => "Intacto"}) |> supervised(user)
    {:ok, _} = log_for(service)

    conn = login(conn, user, password)
    {:ok, view, _html} = live(conn, ~p"/services/supervised/#{service.id}")
    render_async(view)

    assert has_element?(view, "#service-consumption")
    refute has_element?(view, "#keys-card")
    refute has_element?(view, "#service-consumption form")
    assert Repo.get(Tokengate.Accounts.Service, service.id) != nil
  end
end
