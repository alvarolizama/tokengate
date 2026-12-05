defmodule TokengateWeb.DashboardPersonalTest do
  @moduledoc """
  The personal dashboard as a page: the owner's five product rules, each one
  pinned through a section id instead of the shape of the markup.

  1. the user's own consumption comes first;
  2. then the comparison — position and what the others consumed;
  3. every user sees the others by name and their own row highlighted;
  4. the page speaks the Live/Overview language (the `activity_*` components);
  5. the API keys live on the page, compact and always visible.

  Every figure is checked against the bundle the page reads
  (`Activity.for_subject/2`), never against a number typed into the test.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Periods, Providers}
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Collector
  alias TokengateWeb.StatsHelpers, as: Stats

  defp unique, do: System.unique_integer([:positive])

  # A user with a limit profile (the page needs one), the UI in Spanish — the
  # wording of the empty states is part of the contract.
  defp user_with_profile(role \\ "user") do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "personal-#{u}@example.com",
        name: "Personal #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    {:ok, group} = Accounts.create_group(%{name: "Group #{u}"})
    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "P #{u}", base_url: "http://localhost:1"})

    %{
      user: user,
      group: group,
      member: member,
      provider: provider,
      password: "password-secret-#{u}1"
    }
  end

  defp log_request(fixture, cost, inserted_at \\ nil, model_id \\ nil) do
    u = unique()

    {:ok, log} =
      Logs.log_request(%{
        group_member_id: fixture.member.id,
        user_id: fixture.user.id,
        provider_id: fixture.provider.id,
        model_id: model_id,
        model_requested: "gpt-4o-#{u}",
        model_responded: "gpt-4o-#{u}",
        agent_type: "claude-code",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new(cost),
        latency_ms: 42,
        streaming: false,
        # The bundle's window is half-open, `[from, to)` with `to` taken when the
        # page loads: a request written in that same second would land outside
        # it. Real traffic is always a few seconds old by the time someone opens
        # the dashboard.
        inserted_at:
          inserted_at ||
            DateTime.add(DateTime.utc_now() |> DateTime.truncate(:second), -5, :second)
      })

    log
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp bounds(period) do
    Periods.period_bounds(period, "Etc/UTC")
  end

  defp bundle(fixture, period) do
    %{from: from, to: to} = bounds(period)

    Activity.for_subject({:user, fixture.user.id}, from: from, to: to)
  end

  ## R1 + R2 + R4 — what is on the page and in what order -------------------

  test "the user's own consumption comes first, then the comparison", %{conn: conn} do
    fixture = user_with_profile()
    Collector.reset()
    log_request(fixture, "0.005")

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)
    html = render(view)

    # The user's own consumption: the SHARED totals band, the SHARED chart and
    # the two breakdowns — one visual language with Live/Overview.
    assert has_element?(view, "#personal-consumption")
    assert has_element?(view, "#personal-totals")
    assert has_element?(view, "#personal-chart")
    assert has_element?(view, "#personal-models")
    assert has_element?(view, "#personal-by-key")

    # Then the comparison: position, then the others' ranking.
    assert has_element?(view, "#personal-position")
    assert has_element?(view, "#personal-top")

    # And in that order on the page, own consumption above the comparison.
    at = fn marker -> elem(:binary.match(html, marker), 0) end
    consumption = at.(~s(id="personal-consumption"))
    position = at.(~s(id="personal-position"))
    top = at.(~s(id="personal-top"))

    assert consumption < position
    assert position < top

    # Nothing from the old layout came back.
    refute has_element?(view, "#kpi-cost")
    refute has_element?(view, "#charts-grid")
    refute has_element?(view, "#breakdown-tabs")
  end

  ## R1 — the totals are the bundle's totals --------------------------------

  test "the totals band renders the bundle's totals for the period", %{conn: conn} do
    fixture = user_with_profile()
    Collector.reset()
    log_request(fixture, "0.005")
    log_request(fixture, "0.0075")

    expected = bundle(fixture, "week")
    assert expected.totals.requests == 2

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(
             view,
             "#personal-totals-requests-value",
             Stats.format_number(expected.totals.requests)
           )

    assert has_element?(
             view,
             "#personal-totals-cost-value",
             Stats.money(expected.totals.cost_usd)
           )

    assert has_element?(view, "#personal-totals-tokens-value")
  end

  ## R2 — the position strip ------------------------------------------------

  test "the position strip shows the rank among users and the share of the instance", %{
    conn: conn
  } do
    fixture = user_with_profile()
    Collector.reset()

    # A real catalog model: the per-model rows of the strip need an id to rank.
    {:ok, model} =
      Providers.create_model(%{name: "modelo-#{unique()}", context_window: 128_000})

    log_request(fixture, "0.005", nil, model.id)

    # A second user with more traffic: the rank is a real position, not a 1 of 1.
    other = user_with_profile()
    log_request(other, "0.05")

    expected = bundle(fixture, "week")
    {position, total} = expected.position.rank_requests
    # Ranked among the peers that had traffic, so there is at least one other.
    assert total >= 2
    assert position >= 1

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#personal-position")

    assert has_element?(
             view,
             "#personal-position-requests-rank",
             "#{position} de #{total} usuarios"
           )

    assert has_element?(view, "#personal-position-cost-rank")

    # The share is the subject's part of the instance, rendered as a percentage.
    share = expected.position.share_requests
    assert share > 0.0 and share < 1.0
    assert has_element?(view, "#personal-position-requests-share", "%")

    # One row per model, with my cost, my rank among the users and my share.
    assert has_element?(view, "#personal-position-models")
    assert has_element?(view, "#personal-position-model-#{model.id}", model.name)
    assert has_element?(view, "#personal-position-model-#{model.id}-rank")
    assert has_element?(view, "#personal-position-model-#{model.id}-share")
  end

  ## R3 — the others, by name, with my own row highlighted ------------------

  test "the top table names the other users and highlights my own row", %{conn: conn} do
    fixture = user_with_profile()
    Collector.reset()
    log_request(fixture, "0.005")

    other = user_with_profile()
    log_request(other, "0.05")

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#personal-top")
    # The other user is listed WITH their name…
    assert has_element?(view, "#personal-top-row-#{other.user.id}", other.user.name)
    # …and my own row is highlighted and reads "Tú".
    assert has_element?(view, "#personal-top-row-#{fixture.user.id}[data-subject='true']")
    assert has_element?(view, "#personal-top-row-#{fixture.user.id}-you", "Tú")
    # Sorted by cost by default, with the toggle to requests in place.
    assert has_element?(view, "#personal-top-sort-cost[aria-pressed='true']")
    assert has_element?(view, "#personal-top-sort-requests")

    view |> element("#personal-top-sort-requests") |> render_click()
    assert has_element?(view, "#personal-top-sort-requests[aria-pressed='true']")
  end

  ## — switching the period recomputes --------------------------------------

  test "switching the period recomputes the page from the new window", %{conn: conn} do
    fixture = user_with_profile()
    Collector.reset()

    # Inside the week and inside 30 days, and only inside 30 days.
    log_request(fixture, "0.005")
    log_request(fixture, "0.25", DateTime.add(DateTime.utc_now(), -10 * 86_400, :second))

    week = bundle(fixture, "week")
    month = bundle(fixture, "30d")
    assert week.totals.requests == 1
    assert month.totals.requests == 2

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#personal-totals-cost-value", Stats.money(week.totals.cost_usd))

    view |> element("#period-30d") |> render_click()
    render_async(view)

    assert has_element?(view, "#personal-totals-cost-value", Stats.money(month.totals.cost_usd))
    refute has_element?(view, "#personal-totals-cost-value", Stats.money(week.totals.cost_usd))
  end

  ## R1 + R2 — a user without traffic --------------------------------------

  test "a user without traffic sees the empty wording and no broken numbers", %{conn: conn} do
    fixture = user_with_profile()
    Collector.reset()

    # Traffic exists in the instance, but none of it is this user's.
    other = user_with_profile()
    log_request(other, "0.05")

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    render_async(view)

    assert has_element?(view, "#empty-state")
    assert has_element?(view, "#empty-state", "Aún no hay requests")

    # No rank means no rank: the strip says so in words instead of printing a
    # zero that would read as a measured position, and no share is invented.
    assert has_element?(view, "#personal-position-requests-rank", "Sin consumo en este período")
    assert has_element?(view, "#personal-position-cost-rank", "Sin consumo en este período")
    refute has_element?(view, "#personal-position-requests-share")
    refute has_element?(view, "#personal-position-cost-share")

    # The comparison still works, with my row labelled "Tú" and never empty.
    assert has_element?(view, "#personal-top-row-#{fixture.user.id}[data-subject='true']")
    assert has_element?(view, "#personal-top-row-#{fixture.user.id}", "Tú")
  end

  ## R5 — the keys card is on the page -------------------------------------

  test "the keys card is visible without opening a modal and lists the user's keys", %{
    conn: conn
  } do
    fixture = user_with_profile()
    Collector.reset()

    {:ok, api_key, _token} = Accounts.replace_api_key(fixture.member)

    conn = login(conn, fixture.user, fixture.password)
    {:ok, view, _html} = live(conn, ~p"/dashboard")

    # Visible without clicking anything: the table, the key row and the count.
    assert has_element?(view, "#keys-card")
    assert has_element?(view, "#keys-card-row-#{api_key.id}")
    assert has_element?(view, "#keys-card-key-text-#{api_key.id}", api_key.key_prefix <> "••••")
    assert has_element?(view, "#keys-card-count", "1")

    # The full panel — sticky routing and the long form — stays one click away.
    refute has_element?(view, "#user-keys-modal")
    assert has_element?(view, "#keys-card-manage")

    view |> element("#keys-card-manage") |> render_click()
    assert has_element?(view, "#user-keys-modal")
  end
end
