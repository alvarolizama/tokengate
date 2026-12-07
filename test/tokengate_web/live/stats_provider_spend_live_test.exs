defmodule TokengateWeb.StatsProviderSpendLiveTest do
  @moduledoc """
  Tests for highlighting USD spend and cost share per provider across `/stats`
  Live and Overview (`ActivityTotals`, `ActivityProviders`, `DayHourChart`,
  and `#overview-provider-spend`).
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "prov-spend-#{u}@example.com",
        name: "Spend Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp seed_two_providers do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "spend-grp-#{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "spend-owner-#{u}@example.com",
        name: "Spend Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, cheap_provider} =
      Providers.create_provider(%{
        name: "Cheap Prov #{u}",
        base_url: "http://localhost:1"
      })

    {:ok, _} =
      Providers.create_api_key(%{
        provider_id: cheap_provider.id,
        name: "cheap-key-#{u}",
        api_key_encrypted: "sk-cheap-#{u}"
      })

    {:ok, pricey_provider} =
      Providers.create_provider(%{
        name: "Pricey Prov #{u}",
        base_url: "http://localhost:2"
      })

    {:ok, _} =
      Providers.create_api_key(%{
        provider_id: pricey_provider.id,
        name: "pricey-key-#{u}",
        api_key_encrypted: "sk-pricey-#{u}"
      })

    {:ok, model} =
      Providers.create_model(%{
        name: "spend-model-#{u}",
        context_window: 128_000
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: cheap_provider.id,
        model_id: model.id,
        model_requested: model.name,
        model_responded: model.name,
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.0500"),
        latency_ms: 80,
        streaming: false,
        inserted_at: DateTime.add(now, -30, :second)
      })

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: pricey_provider.id,
        model_id: model.id,
        model_requested: model.name,
        model_responded: model.name,
        status_code: 200,
        prompt_tokens: 500,
        completion_tokens: 250,
        provider_cost_usd: Decimal.new("1.2000"),
        latency_ms: 150,
        streaming: false,
        inserted_at: DateTime.add(now, -20, :second)
      })

    %{
      cheap_provider: cheap_provider,
      pricey_provider: pricey_provider,
      model: model
    }
  end

  test "Live view highlights provider spend in totals, table, and DayHourChart cost default", %{
    conn: conn
  } do
    %{user: admin, password: password} = register_admin()
    %{cheap_provider: cheap, pricey_provider: pricey} = seed_two_providers()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats")
    _ = render_async(view)

    # Top providers by spend strip inside Live totals
    assert has_element?(view, "#live-totals-top-providers")
    assert has_element?(view, "#live-totals-top-provider-0", pricey.name)
    assert has_element?(view, "#live-totals-top-provider-0", "$1.2000")
    assert has_element?(view, "#live-totals-top-provider-0", "96.0%")
    assert has_element?(view, "#live-totals-top-provider-1", cheap.name)

    # Live providers table sorted by spend desc with Cost and Share columns
    assert has_element?(view, "#live-providers-provider-0", pricey.name)
    assert has_element?(view, "#live-providers-provider-0-cost", "$1.2000")
    assert has_element?(view, "#live-providers-provider-0-share", "96.0%")
    assert has_element?(view, "#live-providers-provider-1", cheap.name)
    assert has_element?(view, "#live-providers-provider-1-cost", "$0.0500")
    assert has_element?(view, "#live-providers-provider-1-share", "4.0%")

    # DayHourChart defaults to USD cost
    assert has_element?(
             view,
             "#live-day-hour-chart-metric-toggle button.btn-primary[phx-value-metric='cost']"
           )
  end

  test "Overview highlights provider spend card, totals strip, and providers table columns", %{
    conn: conn
  } do
    %{user: admin, password: password} = register_admin()
    %{cheap_provider: cheap, pricey_provider: pricey} = seed_two_providers()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/overview?period=today")
    _ = render_async(view)

    # Overview totals strip
    assert has_element?(view, "#overview-totals-top-providers")
    assert has_element?(view, "#overview-totals-top-provider-0", pricey.name)
    assert has_element?(view, "#overview-totals-top-provider-0", "$1.2000")

    # Overview providers table sorted by spend desc
    assert has_element?(view, "#overview-providers-provider-0", pricey.name)
    assert has_element?(view, "#overview-providers-provider-0-cost", "$1.2000")
    assert has_element?(view, "#overview-providers-provider-0-share", "96.0%")
    assert has_element?(view, "#overview-providers-provider-1", cheap.name)

    # Dedicated Overview provider spend share card
    assert has_element?(view, "#overview-provider-spend", "$1.2500")
    assert has_element?(view, "#overview-provider-spend-0", pricey.name)
    assert has_element?(view, "#overview-provider-spend-0", "$1.2000")
    assert has_element?(view, "#overview-provider-spend-0", "96.0%")
    assert has_element?(view, "#overview-provider-spend-1", cheap.name)
    assert has_element?(view, "#overview-provider-spend-1", "4.0%")
  end
end
