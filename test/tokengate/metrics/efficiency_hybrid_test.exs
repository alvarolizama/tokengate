defmodule Tokengate.Metrics.EfficiencyHybridTest do
  @moduledoc """
  Parity of `StatsQueries.efficiency_summary/1` — the read behind the MCP
  `efficiency` and `errors` tools — against `Rollup.efficiency_summary/1`, the
  raw reader it replaces, over the same fixtures (precedent:
  `Tokengate.Metrics.ModelDetailHybridTest`).

  * The closed hours served from the rollup plus the raw edges equal the raw
    map FIELD BY FIELD, with rows in closed hours AND in the fresh tail: the
    errors, the recovered fallbacks, the local cache hits, the thinking tax and
    the human-versus-service split.
  * The split by `subject_type` is a rollup dimension, so the closed span is
    only trusted when every bucket carries it (a bucket written before the
    FinOps migration holds a NULL `subject_type` and the six FinOps measures at
    their `DEFAULT 0` — summing them would undercount in silence).
  * The classifier's own billed call is NOT served traffic: the hybrid answers
    one request — and that decision's cost — less, and that boundary is pinned
    here instead of hidden.
  * Without a trusted rollup the guard refuses and the WHOLE window answers the
    raw reader.
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.RequestMetricsHourly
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
      Providers.create_model(%{"name" => "eff-parity-#{unique}", "context_window" => 128_000})

    {:ok, service} = Accounts.create_service(%{name: "eff-svc-#{unique}"})
    {member, user} = member_fixture()

    %{
      model: model,
      service: service,
      member: member,
      user: user,
      provider: provider_fixture()
    }
  end

  describe "with the rollup populated for the closed hours" do
    test "efficiency_summary/1 matches the raw reader field by field", ctx do
      # A recovered fallback that hit the local cache and paid the thinking tax.
      log(ctx, hours_ago(72), provider_cost_usd: "0.010000", latency_ms: 10)

      log(ctx, hour_ago(48, 15),
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500,
        status_code: 200,
        provider_status_code: 502,
        cache_hit: true,
        think: true,
        effort_applied: "high",
        subject_type: "user"
      )

      # A failure of the same window: error count and error cost.
      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.250000",
        latency_ms: 250,
        status_code: 503
      )

      # Service traffic: the other half of the human/service split.
      log(ctx, hour_ago(30, 20),
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: ctx.service.id,
        provider_cost_usd: "0.500000",
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 100
      )

      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.efficiency_summary(opts)
      raw = Rollup.efficiency_summary(opts)

      assert_parity(hybrid, raw)

      assert hybrid.total_requests == 5
      assert hybrid.error_requests == 1
      assert hybrid.fallback_recovered_count == 1
      assert hybrid.local_cache_hits == 1
      assert hybrid.think_requests == 1
      assert hybrid.think_completion_tokens == 50
      assert hybrid.human_requests == 4
      assert hybrid.service_requests == 1
      assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("2.110000")) == :eq
      assert Decimal.compare(hybrid.error_cost_usd, Decimal.new("0.250000")) == :eq
      assert Decimal.compare(hybrid.service_cost_usd, Decimal.new("0.500000")) == :eq

      assert_trusted(org_scope())
    end

    test "a bucket without the FinOps dimensions sends the summary to the raw logs", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "1.250000", status_code: 503, latency_ms: 500)
      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      # A bucket aggregated before the rollup carried `subject_type` — and, in
      # the same migration, `error_cost_micro` and the rest of the FinOps
      # measures, which it holds at their `DEFAULT 0`. Its counts still
      # reconcile with the raw rows, so ONLY the readiness probe can tell.
      Repo.update_all(RequestMetricsHourly, set: [subject_type: nil])

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.efficiency_summary(opts)

      # The whole window raw: the closed error is counted, not the rollup zero.
      assert_parity(hybrid, Rollup.efficiency_summary(opts))
      assert hybrid.error_requests == 1
      assert Decimal.compare(hybrid.error_cost_usd, Decimal.new("1.250000")) == :eq
      assert_trusted(org_scope())
    end

    test "the classifier's own billed call is served traffic only", ctx do
      log(ctx, hour_ago(48, 15),
        provider_cost_usd: "2.000000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      # The router decision: a real billed call the raw reader counts and the
      # rollup keeps out of every measure this summary sums.
      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.500000",
        prompt_tokens: 30,
        completion_tokens: 20,
        latency_ms: 100,
        request_type: "router_decision"
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.efficiency_summary(opts)
      raw = Rollup.efficiency_summary(opts)

      assert hybrid.total_requests == raw.total_requests - 1
      assert hybrid.human_requests == raw.human_requests - 1
      assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("2.000000")) == :eq
      assert Decimal.compare(raw.total_cost_usd, Decimal.new("2.500000")) == :eq
      assert Decimal.compare(hybrid.human_cost_usd, Decimal.new("2.000000")) == :eq
    end
  end

  describe "without a trusted rollup" do
    test "the guard refuses and the whole window answers the raw reader", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", status_code: 503, latency_ms: 600)
      log(ctx, hour_ago(54, 40), provider_cost_usd: "1.500000", latency_ms: 300)
      log(ctx, minutes_ago(30), provider_cost_usd: "0.250000", latency_ms: 400)

      # NO aggregate_hours: the closed span has no buckets at all.
      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.efficiency_summary(opts)

      assert hybrid == Rollup.efficiency_summary(opts)
      assert hybrid.total_requests == 3
      assert hybrid.error_requests == 1
      assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("4.750000")) == :eq
      assert mismatched_stamps(org_scope()) > 0
    end

    test "with the hybrid flag off the summary is the raw reader", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      Application.put_env(:tokengate, :stats_rollup, hybrid: false)

      opts = [from: hours_ago(72)]
      assert StatsQueries.efficiency_summary(opts) == Rollup.efficiency_summary(opts)
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "eff-provider-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp member_fixture do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: "eff-#{unique}@example.com",
        name: "EFF User",
        password: "ValidPassword123"
      })

    {:ok, group} = Accounts.create_group(%{name: "EFF Group #{unique}"})
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user}
  end

  defp log(ctx, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "user",
        group_member_id: ctx.member.id,
        user_id: ctx.user.id,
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

  # Field by field: same keys and every value equal (the money as a Decimal
  # STRUCT — the six-decimal shape must not move either).
  defp assert_parity(hybrid, raw) do
    assert Map.keys(hybrid) |> Enum.sort() == Map.keys(raw) |> Enum.sort()

    Enum.each(raw, fn {key, value} ->
      assert hybrid[key] == value,
             "field #{inspect(key)} differs: hybrid=#{inspect(hybrid[key])} raw=#{inspect(value)}"
    end)
  end

  # The evidence the hybrid path RAN and was TRUSTED for the closed span: the
  # guard reconciled every hour under the org scope and agreed on all of them.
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
