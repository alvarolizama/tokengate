defmodule TokengateWeb.StatsModelsProviderTokensLiveTest do
  @moduledoc """
  End-to-end tests for Run 3 (`models-provider-paid-free-tokens`):
  - Provider attribution per model on `/stats/models` (`Model` view)
  - `Model × Provider` view toggle (`#models-view-toggle` / `#model-provider-table`)
  - `provider_id` filter (`#models-provider-select`) narrowing both views
  - Paid, free, and unpriced token totals on `/stats/models` and `/stats/models/:id` (`#model-providers`)
  - Preserved `request_count`-based `Price status` badge (`#model-price-status-*`)
  - CSV exports (`type=models`, `type=models&view=model_provider`, `type=model`)
  - Hybrid parity between raw logs and hourly rollup (`StatsQueries.breakdown_by_model_and_providers/2`)
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Providers}
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "models-tok-#{u}@example.com",
        name: "Models Admin #{u}",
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

  defp seed_models_and_providers do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "mprov-grp-#{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "mprov-owner-#{u}@example.com",
        name: "Models Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, prov_paid} =
      Providers.create_provider(%{
        name: "PaidProv #{u}",
        base_url: "http://localhost:1"
      })

    {:ok, prov_free} =
      Providers.create_provider(%{
        name: "FreeProv #{u}",
        base_url: "http://localhost:2"
      })

    {:ok, model_shared} =
      Providers.create_model(%{
        name: "shared-model-#{u}",
        context_window: 128_000
      })

    {:ok, model_unpriced} =
      Providers.create_model(%{
        name: "unpriced-model-#{u}",
        context_window: 32_000
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # PaidProv serves shared-model with paid tokens (1000 + 500 = 1500)
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: prov_paid.id,
        model_id: model_shared.id,
        model_requested: model_shared.name,
        model_responded: model_shared.name,
        status_code: 200,
        prompt_tokens: 1000,
        completion_tokens: 500,
        provider_cost_usd: Decimal.new("0.2500"),
        cost_source: "upstream",
        latency_ms: 120,
        streaming: false,
        inserted_at: DateTime.add(now, -40, :second)
      })

    # FreeProv serves shared-model with free tokens (300 + 200 = 500)
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: prov_free.id,
        model_id: model_shared.id,
        model_requested: model_shared.name,
        model_responded: model_shared.name,
        status_code: 200,
        prompt_tokens: 300,
        completion_tokens: 200,
        provider_cost_usd: Decimal.new("0"),
        cost_source: "manual",
        latency_ms: 90,
        streaming: false,
        inserted_at: DateTime.add(now, -30, :second)
      })

    # FreeProv also serves unpriced-model with unpriced tokens (200 + 100 = 300)
    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: prov_free.id,
        model_id: model_unpriced.id,
        model_requested: model_unpriced.name,
        model_responded: model_unpriced.name,
        status_code: 200,
        prompt_tokens: 200,
        completion_tokens: 100,
        provider_cost_usd: Decimal.new("0"),
        cost_source: "unpriced",
        latency_ms: 60,
        streaming: false,
        inserted_at: DateTime.add(now, -20, :second)
      })

    %{
      prov_paid: prov_paid,
      prov_free: prov_free,
      model_shared: model_shared,
      model_unpriced: model_unpriced,
      owner: owner,
      member: member
    }
  end

  test "StatsQueries.breakdown_by_model_and_providers preserves hybrid parity between raw and rollup",
       %{} do
    %{
      prov_paid: prov_paid,
      prov_free: prov_free,
      model_shared: model_shared,
      owner: owner,
      member: member
    } = seed_models_and_providers()

    closed_hour =
      DateTime.utc_now()
      |> DateTime.add(-5 * 3600, :second)
      |> DateTime.truncate(:second)
      |> Map.put(:minute, 30)
      |> Map.put(:second, 0)

    {:ok, _} =
      Logs.log_request(%{
        subject_type: "user",
        user_id: owner.id,
        group_member_id: member.id,
        provider_id: prov_paid.id,
        model_id: model_shared.id,
        model_requested: model_shared.name,
        model_responded: model_shared.name,
        status_code: 200,
        prompt_tokens: 400,
        completion_tokens: 100,
        provider_cost_usd: Decimal.new("0.1000"),
        cost_source: "upstream",
        latency_ms: 80,
        streaming: false,
        inserted_at: closed_hour
      })

    bucket_start = %{closed_hour | minute: 0, second: 0}

    {:ok, _} =
      HourlyAggregate.aggregate_hours(bucket_start, DateTime.add(bucket_start, 3600, :second))

    from = DateTime.add(bucket_start, -3600, :second)
    to = DateTime.add(DateTime.utc_now(), 60, :second)

    {models, model_providers} =
      StatsQueries.breakdown_by_model_and_providers(nil, from: from, to: to)

    shared = Enum.find(models, &(&1.model_id == model_shared.id))
    assert shared.billable_prompt_tokens + shared.billable_completion_tokens == 2000
    assert shared.zero_cost_prompt_tokens + shared.zero_cost_completion_tokens == 500

    assert Enum.map(shared.providers, & &1.provider_id) |> Enum.sort() ==
             Enum.sort([prov_paid.id, prov_free.id])

    paid_slice =
      Enum.find(
        model_providers,
        &(&1.model_id == model_shared.id and &1.provider_id == prov_paid.id)
      )

    assert paid_slice.billable_prompt_tokens + paid_slice.billable_completion_tokens == 2000
    assert paid_slice.request_count == 2
  end

  test "/stats/models shows providers, paid/free/unpriced tokens, view toggle, and provider filter",
       %{conn: conn} do
    %{user: admin, password: password} = register_admin()

    %{
      prov_paid: prov_paid,
      prov_free: prov_free,
      model_shared: model_shared,
      model_unpriced: model_unpriced
    } = seed_models_and_providers()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models?period=today")
    _ = render_async(view)

    # Default Model view keeps row ID and request-based price status badge
    assert has_element?(view, "#model-table")
    assert has_element?(view, "#model-ranking-row-#{model_shared.id}", prov_paid.name)
    assert has_element?(view, "#model-ranking-row-#{model_shared.id}", prov_free.name)
    assert has_element?(view, "#model-ranking-row-#{model_shared.id}", "1,500")
    assert has_element?(view, "#model-ranking-row-#{model_shared.id}", "500")
    assert has_element?(view, "#model-price-status-#{model_shared.id}")

    # Toggle to Model × Provider view
    view
    |> element("#models-view-btn-model-provider")
    |> render_click()

    assert has_element?(view, "#model-provider-table")

    assert has_element?(
             view,
             "#model-provider-row-#{model_shared.id}-#{prov_paid.id}",
             "1,500"
           )

    assert has_element?(
             view,
             "#model-provider-row-#{model_shared.id}-#{prov_free.id}",
             "500"
           )

    assert has_element?(
             view,
             "#model-provider-row-#{model_unpriced.id}-#{prov_free.id}",
             "300"
           )

    # Filter by PaidProv narrows Model × Provider table
    view
    |> form("#models-provider-filter-form", %{"provider_id" => prov_paid.id})
    |> render_change()

    assert has_element?(view, "#model-provider-row-#{model_shared.id}-#{prov_paid.id}")
    refute has_element?(view, "#model-provider-row-#{model_shared.id}-#{prov_free.id}")
    refute has_element?(view, "#model-provider-row-#{model_unpriced.id}-#{prov_free.id}")

    # Switch back to Model view while provider filter is active: only PaidProv totals remain
    view
    |> element("#models-view-btn-model")
    |> render_click()

    assert has_element?(view, "#model-ranking-row-#{model_shared.id}", "1,500")
    refute has_element?(view, "#model-ranking-row-#{model_unpriced.id}")
  end

  test "/stats/models/:id shows paid/free/unpriced tokens and price coverage per provider", %{
    conn: conn
  } do
    %{user: admin, password: password} = register_admin()

    %{prov_paid: prov_paid, prov_free: prov_free, model_shared: model_shared} =
      seed_models_and_providers()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models/#{model_shared.id}?period=today")
    _ = render_async(view)

    assert has_element?(view, "#model-providers", prov_paid.name)
    assert has_element?(view, "#model-providers", "1,500")
    assert has_element?(view, "#model-providers", prov_free.name)
    assert has_element?(view, "#model-providers", "500")
  end

  test "CSV exports for models, model_provider view, and model detail include provider and token columns",
       %{conn: conn} do
    %{user: admin, password: password} = register_admin()

    %{prov_paid: prov_paid, prov_free: prov_free, model_shared: model_shared} =
      seed_models_and_providers()

    conn = login(conn, admin, password)

    # Default models CSV preserves protected prefix and appends providers + token breakdown
    models_csv = response(get(conn, ~p"/stats/export?type=models&period=today"), 200)

    assert models_csv =~
             "tokens_total,pagadas,gratis,sin_precio,proveedores,tokens_pagados,tokens_gratis,tokens_sin_precio"

    assert models_csv =~ prov_paid.name
    assert models_csv =~ prov_free.name

    # Model × Provider CSV view
    mp_csv =
      response(
        get(conn, ~p"/stats/export?type=models&view=model_provider&period=today"),
        200
      )

    assert mp_csv =~
             "modelo,proveedor,requests,costo,tokens_in,tokens_out,tps,tokens_total,pagadas,gratis,sin_precio,tokens_pagados,tokens_gratis,tokens_sin_precio"

    assert mp_csv =~ "#{model_shared.name},#{prov_paid.name}"
    assert mp_csv =~ "#{model_shared.name},#{prov_free.name}"

    # Model detail CSV preserves protected prefix and appends token breakdown
    detail_csv =
      response(
        get(conn, ~p"/stats/export?type=model&model_id=#{model_shared.id}&period=today"),
        200
      )

    assert detail_csv =~
             "proveedor,modelo_desplegado,requests,costo_usd,tokens_in,tokens_out,latencia_ms,errores,tokens_total,tokens_pagados,tokens_gratis,tokens_sin_precio"

    assert detail_csv =~ prov_paid.name
    assert detail_csv =~ prov_free.name
  end
end
