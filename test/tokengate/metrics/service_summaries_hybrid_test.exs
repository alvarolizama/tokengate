defmodule Tokengate.Metrics.ServiceSummariesHybridTest do
  @moduledoc """
  Parity of `StatsQueries.service_summaries/2` — the per-service read behind the
  supervised services list and the services page — against
  `Rollup.service_summaries/3`, the raw reader it replaces, over the same
  fixtures (precedent: `Tokengate.Metrics.EfficiencyHybridTest`).

  * The closed hours served from the rollup plus the raw edges equal the raw map
    FIELD BY FIELD, with rows in closed hours AND in the fresh tail: requests,
    errors, money, tokens, cache reads and the two derived means
    (`avg_latency_ms` weighted by the requests that measured a latency,
    `avg_tps` from the summed completion tokens and latency).
  * A service without traffic in the window is absent from the map, exactly
    like the raw reader.
  * Without a trusted rollup the guard refuses and the WHOLE window answers the
    raw reader (the map is the raw map, not the ≤3h tail).
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers
  alias Tokengate.Repo

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)

    unique = System.unique_integer([:positive])

    {:ok, model} =
      Providers.create_model(%{"name" => "ss-parity-#{unique}", "context_window" => 128_000})

    {:ok, service_a} = Accounts.create_service(%{name: "ss-a-#{unique}"})
    {:ok, service_b} = Accounts.create_service(%{name: "ss-b-#{unique}"})
    {:ok, service_silent} = Accounts.create_service(%{name: "ss-silent-#{unique}"})

    %{
      model: model,
      service_a: service_a,
      service_b: service_b,
      service_silent: service_silent,
      provider: provider_fixture()
    }
  end

  describe "with the rollup populated for the closed hours" do
    test "service_summaries/2 matches the raw reader field by field", ctx do
      # The window's own start, two closed hours of the first service (one of
      # them a failure), a closed hour of the second and the fresh tail.
      log(ctx, hours_ago(72), ctx.service_a.id, provider_cost_usd: "0.010000", latency_ms: 10)

      log(ctx, hour_ago(48, 15), ctx.service_a.id,
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        cache_read_tokens: 20,
        latency_ms: 500
      )

      log(ctx, hour_ago(48, 45), ctx.service_a.id,
        provider_cost_usd: "0.250000",
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 250,
        status_code: 503
      )

      log(ctx, hour_ago(30, 20), ctx.service_b.id,
        provider_cost_usd: "0.750000",
        prompt_tokens: 40,
        completion_tokens: 20,
        latency_ms: 300
      )

      log(ctx, minutes_ago(30), ctx.service_a.id, provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      ids = [ctx.service_a.id, ctx.service_b.id, ctx.service_silent.id]
      opts = [from: hours_ago(72)]

      hybrid = StatsQueries.service_summaries(ids, opts)
      raw = Rollup.service_summaries(ids, opts)

      assert Map.keys(hybrid) |> Enum.sort() == Map.keys(raw) |> Enum.sort()
      assert_parity(hybrid, raw)

      # The silent service answers nothing, exactly like the raw reader.
      refute Map.has_key?(hybrid, ctx.service_silent.id)

      row = hybrid[ctx.service_a.id]
      assert row.request_count == 4
      assert row.error_count == 1
      assert row.prompt_tokens == 310
      assert row.completion_tokens == 155
      assert row.cache_read_tokens == 20
      # Mean over the requests that measured a latency: (10+500+250+200)/4.
      assert row.avg_latency_ms == 240.0
      assert Decimal.compare(row.cost_usd, Decimal.new("1.610000")) == :eq

      assert_trusted(org_scope())
    end
  end

  describe "without a trusted rollup" do
    test "the guard refuses and the whole window answers the raw reader", ctx do
      log(ctx, hour_ago(48, 15), ctx.service_a.id, provider_cost_usd: "3.000000", latency_ms: 600)
      log(ctx, hour_ago(54, 40), ctx.service_b.id, provider_cost_usd: "1.500000", latency_ms: 300)
      log(ctx, minutes_ago(30), ctx.service_a.id, provider_cost_usd: "0.250000", latency_ms: 400)

      # NO aggregate_hours: the closed span has no buckets at all.
      ids = [ctx.service_a.id, ctx.service_b.id]
      opts = [from: hours_ago(72)]

      hybrid = StatsQueries.service_summaries(ids, opts)

      assert hybrid == Rollup.service_summaries(ids, opts)
      assert hybrid[ctx.service_a.id].request_count == 2
      assert Decimal.compare(hybrid[ctx.service_a.id].cost_usd, Decimal.new("3.250000")) == :eq
      assert mismatched_stamps(org_scope()) > 0
    end

    test "with the hybrid flag off the summaries are the raw reader", ctx do
      log(ctx, hour_ago(48, 15), ctx.service_a.id, provider_cost_usd: "3.000000", latency_ms: 600)
      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      Application.put_env(:tokengate, :stats_rollup, hybrid: false)

      ids = [ctx.service_a.id]
      opts = [from: hours_ago(72)]

      assert StatsQueries.service_summaries(ids, opts) == Rollup.service_summaries(ids, opts)
    end

    test "an empty id list answers an empty map without touching the database" do
      assert StatsQueries.service_summaries([], from: hours_ago(72)) == %{}
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "ss-provider-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp log(ctx, inserted_at, service_id, overrides) do
    attrs =
      %{
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: service_id,
        model_id: ctx.model.id,
        provider_id: ctx.provider.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500,
        streaming: false,
        provider_cost_usd: Decimal.new("1.000000"),
        inserted_at: inserted_at
      }
      |> Map.merge(Map.new(overrides))

    {:ok, _} = Logs.log_request(attrs)
    :ok
  end

  # `h` whole hours ago, at the given minute of that hour.
  defp hour_ago(h, minute) do
    DateTime.utc_now()
    |> DateTime.add(-h * 3600, :second)
    |> Map.put(:minute, minute)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 0})
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp minutes_ago(m),
    do: DateTime.add(DateTime.utc_now(), -m * 60, :second) |> DateTime.truncate(:second)

  defp org_scope, do: "members=-|users=-|model=-|provider=-"

  # Field by field over the map: same services and every published field equal —
  # money by VALUE (the raw `numeric(12,6)` sum and the summed micro-USD total
  # are the same number), the rest by identity.
  defp assert_parity(hybrid, raw) do
    Enum.each(raw, fn {service_id, raw_row} ->
      hybrid_row = Map.fetch!(hybrid, service_id)

      assert Map.keys(hybrid_row) |> Enum.sort() == Map.keys(raw_row) |> Enum.sort()

      Enum.each(raw_row, fn {key, value} -> assert same_value?(hybrid_row[key], value) end)
    end)
  end

  defp same_value?(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b) == :eq
  defp same_value?(a, b), do: a == b

  defp assert_trusted(scope) do
    assert %Postgrex.Result{rows: [[n]]} =
             Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [scope])

    assert n > 0
    assert mismatched_stamps(scope) == 0
  end

  defp mismatched_stamps(scope) do
    %Postgrex.Result{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM rollup_watermarks WHERE scope = $1 AND raw_count <> rollup_count",
        [scope]
      )

    n
  end
end
