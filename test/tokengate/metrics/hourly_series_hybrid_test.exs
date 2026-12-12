defmodule Tokengate.Metrics.HourlySeriesHybridTest do
  @moduledoc """
  Parity of the hybrid hourly series (`StatsQueries.hourly_series/1`) against
  the raw `Rollup.hourly_series/2` it replaces, over the same fixtures
  (precedent: `Tokengate.Metrics.ProviderMetricsParityTest`).

  * The closed hours served from the rollup plus the raw edges equal the raw
    reader bucket by bucket, with the same Decimal shape for the cost.
  * A discordant hour stamp keeps the WHOLE window on the raw reader, read
    from the stamp on every later load.
  * The series answers SERVED traffic: the classifier's own billed call is
    not in the rollup's measures, and the last test pins that boundary.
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

  @org_wide_scope "members=-|users=-|model=-|provider=-"

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  describe "with the rollup populated for the closed hours" do
    test "hourly_series/1 matches Rollup.hourly_series/2 bucket by bucket" do
      # Two requests inside one closed hour (the bucket sums), another closed
      # hour on its own and the fresh tail (raw on both reads).
      log(hour_ago(48, 15),
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      log(hour_ago(48, 45),
        provider_cost_usd: "0.250000",
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 250
      )

      log(hour_ago(30, 20),
        provider_cost_usd: "0.750000",
        prompt_tokens: 40,
        completion_tokens: 20,
        latency_ms: 300
      )

      log(minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.hourly_series(opts)
      raw = Rollup.hourly_series(nil, opts)

      assert_series_parity(hybrid, raw)

      assert Enum.map(hybrid, & &1.request_count) == [2, 1, 1]

      # The bucket answered by the rollup alone carries the six-decimal
      # shape of a raw numeric(12,6) sum, not the "1.5" of integer micro-USD.
      assert Decimal.compare(hd(hybrid).cost_usd, Decimal.new("1.500000")) == :eq
      assert hd(hybrid).cost_usd == Decimal.new("1.500000")

      # The hybrid path really ran: the coverage guard reconciled the closed
      # span and stamped its hours under the org-wide scope.
      assert_stamped(@org_wide_scope)
    end

    test "an explicit :to bounds the served half and the raw edge alike" do
      log(hour_ago(60, 15), provider_cost_usd: "1.000000", latency_ms: 800)
      log(hour_ago(48, 45), provider_cost_usd: "2.000000", latency_ms: 400)

      # After the window's end: neither half may count it.
      log(minutes_ago(30), provider_cost_usd: "9.000000", latency_ms: 100)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), to: hour_ago(48, 50)]
      hybrid = StatsQueries.hourly_series(opts)
      assert_series_parity(hybrid, Rollup.hourly_series(nil, opts))

      assert Enum.map(hybrid, & &1.request_count) == [1, 1]
    end

    test "the classifier's own billed call stays out of the series" do
      log(hour_ago(40, 15), provider_cost_usd: "2.000000", latency_ms: 600)

      # The router decision: a real billed call that the raw reader counts
      # and the rollup keeps in its own measures (decision_count and
      # decision_cost_micro), out of every measure this series sums.
      log(hour_ago(40, 45),
        provider_cost_usd: "0.500000",
        prompt_tokens: 30,
        completion_tokens: 20,
        latency_ms: 100,
        request_type: "router_decision"
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      [hybrid] = StatsQueries.hourly_series(opts)
      [raw] = Rollup.hourly_series(nil, opts)

      assert hybrid.request_count == raw.request_count - 1
      assert Decimal.compare(hybrid.cost_usd, Decimal.new("2.000000")) == :eq
      assert Decimal.compare(raw.cost_usd, Decimal.new("2.500000")) == :eq
      assert hybrid.prompt_tokens == raw.prompt_tokens - 30
      assert hybrid.completion_tokens == raw.completion_tokens - 20
      assert hybrid.total_latency_ms == raw.total_latency_ms - 100
    end
  end

  describe "without a trusted rollup" do
    test "a discordant hour stamp keeps the whole window on the raw reader" do
      log(hour_ago(40, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      log(minutes_ago(30), provider_cost_usd: "0.250000", latency_ms: 400)

      # NO aggregate_hours: the closed span has no buckets.
      opts = [from: hours_ago(72)]

      # The first load reconciles the hours and stamps the discord.
      assert_series_parity(StatsQueries.hourly_series(opts), Rollup.hourly_series(nil, opts))

      assert %Postgrex.Result{rows: [[short]]} =
               Repo.query!(
                 "SELECT count(*) FROM rollup_watermarks WHERE scope = $1 AND raw_count <> rollup_count",
                 [@org_wide_scope]
               )

      assert short > 0

      stamped_at = last_verification(@org_wide_scope)

      # The next load answers from the stamp: still raw, and no hour is
      # reconciled again.
      hybrid = StatsQueries.hourly_series(opts)
      assert_series_parity(hybrid, Rollup.hourly_series(nil, opts))
      assert last_verification(@org_wide_scope) == stamped_at

      # The fallback covers the closed hours too, not just the tail.
      assert Enum.sum(Enum.map(hybrid, & &1.request_count)) == 2
      assert total_cost(hybrid) == Decimal.new("3.250000")
    end

    test "with the hybrid flag off the series is the raw reader" do
      log(hour_ago(40, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      Application.put_env(:tokengate, :stats_rollup, hybrid: false)

      opts = [from: hours_ago(72)]
      assert StatsQueries.hourly_series(opts) == Rollup.hourly_series(nil, opts)
    end
  end

  describe "scoped by member" do
    test "the member scope reaches the rollup half and the raw edges" do
      {member_a, user_a, _group_a} = member_fixture()
      {member_b, _user_b, _group_b} = member_fixture()

      log(hour_ago(40, 15),
        provider_cost_usd: "1.000000",
        latency_ms: 600,
        subject_type: "user",
        group_member_id: member_a.id,
        user_id: user_a.id
      )

      # The fresh tail, raw on both reads.
      log(minutes_ago(30),
        provider_cost_usd: "0.500000",
        latency_ms: 400,
        subject_type: "user",
        group_member_id: member_a.id,
        user_id: user_a.id
      )

      log(hour_ago(40, 45),
        provider_cost_usd: "7.000000",
        latency_ms: 100,
        subject_type: "user",
        group_member_id: member_b.id
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), member_ids: [member_a.id]]
      series = StatsQueries.hourly_series(opts)

      assert Enum.sum(Enum.map(series, & &1.request_count)) == 2
      assert total_cost(series) == Decimal.new("1.500000")
      assert_stamped("members=#{member_a.id}|users=-|model=-|provider=-")

      # The other member sees only its own request.
      other = StatsQueries.hourly_series(from: hours_ago(72), member_ids: [member_b.id])
      assert Enum.map(other, & &1.request_count) == [1]
      assert total_cost(other) == Decimal.new("7.000000")
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "hs-parity-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp member_fixture do
    {:ok, group} =
      Accounts.create_group(%{name: "HS Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "hs-#{System.unique_integer([:positive])}@example.com",
        name: "HS User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user, group}
  end

  defp log(inserted_at, overrides) do
    {:ok, service} =
      Accounts.create_service(%{name: "hs-svc-#{System.unique_integer([:positive])}"})

    provider = provider_fixture()

    attrs =
      %{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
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

  # Bucket-by-bucket equality: same instants, same measures, and the cost
  # equal as a Decimal struct so the published shape does not move either.
  defp assert_series_parity(hybrid, raw) do
    assert Enum.map(hybrid, & &1.hour) == Enum.map(raw, & &1.hour)

    Enum.zip(hybrid, raw)
    |> Enum.each(fn {h, r} ->
      assert Map.keys(h) |> Enum.sort() == Map.keys(r) |> Enum.sort()
      assert h.request_count == r.request_count
      assert Decimal.compare(h.cost_usd, r.cost_usd) == :eq
      assert h.prompt_tokens == r.prompt_tokens
      assert h.completion_tokens == r.completion_tokens
      assert h.total_latency_ms == r.total_latency_ms
    end)
  end

  defp total_cost(series),
    do: Enum.reduce(series, Decimal.new(0), &Decimal.add(&1.cost_usd, &2))

  defp assert_stamped(scope) do
    assert %Postgrex.Result{rows: [[n]]} =
             Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [scope])

    assert n > 0
  end

  defp last_verification(scope) do
    %Postgrex.Result{rows: [[at]]} =
      Repo.query!("SELECT max(verified_at) FROM rollup_watermarks WHERE scope = $1", [scope])

    at
  end
end
