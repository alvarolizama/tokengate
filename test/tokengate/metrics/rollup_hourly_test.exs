defmodule Tokengate.Metrics.RollupHourlyTest do
  @moduledoc """
  Parity tests for the `request_metrics_hourly` rollup: the rollup-backed
  reads must return the same numbers as the equivalent `request_logs`
  aggregations, and the aggregation itself must be idempotent.
  """

  use Tokengate.DataCase, async: true
  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Repo

  import Ecto.Query

  @base_attrs %{
    model_requested: "gpt-4",
    model_responded: "gpt-4-turbo",
    agent_type: "api",
    status_code: 200,
    prompt_tokens: 100,
    completion_tokens: 50,
    cost_usd: Decimal.new("0.800000"),
    latency_ms: 500,
    streaming: false
  }

  defp group_fixture(attrs \\ %{}) do
    {:ok, group} =
      Accounts.create_group(
        Map.merge(
          %{
            "name" => "Platform Group",
            "monthly_budget_per_user_usd" => "100.00",
            "default_concurrency_limit" => 10,
            "default_rpm_limit" => 120
          },
          attrs
        )
      )

    group
  end

  defp user_fixture(attrs \\ %{}) do
    {:ok, user} =
      Accounts.register_user(
        Map.merge(
          %{
            "email" => "user#{System.unique_integer([:positive])}@example.com",
            "name" => "Test User",
            "password" => "ValidPassword123"
          },
          attrs
        )
      )

    user
  end

  defp group_member_fixture(_attrs \\ %{}) do
    group = group_fixture()
    user = user_fixture()

    {:ok, group_member} =
      Accounts.create_group_member(%{
        "group_id" => group.id,
        "user_id" => user.id
      })

    {group_member, group}
  end

  defp log_request(group_member_id, inserted_at, overrides) do
    attrs =
      Map.merge(@base_attrs, Map.new(overrides))
      |> Map.put(:group_member_id, group_member_id)
      |> Map.put(:inserted_at, inserted_at)

    {:ok, _log} = Logs.log_request(attrs)
    :ok
  end

  defp hours_ago(hours) do
    DateTime.utc_now()
    |> DateTime.add(-hours * 3600, :second)
    |> DateTime.truncate(:second)
  end

  # Aggregate the whole visible past (well beyond the fixture timestamps)
  # so every inserted log is captured by the rollup.
  defp aggregate_all! do
    from = DateTime.add(DateTime.utc_now(), -7 * 24 * 3600, :second)
    {:ok, _rows} = HourlyAggregate.aggregate_hours(from, DateTime.utc_now())
    :ok
  end

  describe "aggregate_hours/2 + summary parity" do
    test "summary_from_rollup matches Logs.cost_summary_for_members" do
      {tm, _group} = group_member_fixture()

      log_request(tm.id, DateTime.add(DateTime.utc_now(), -3600, :second), %{
        cost_usd: Decimal.new("1.500000")
      })

      log_request(tm.id, DateTime.add(DateTime.utc_now(), -3660, :second), %{
        cost_usd: Decimal.new("2.250000"),
        status_code: 500,
        prompt_tokens: 300,
        completion_tokens: 150,
        latency_ms: 1500
      })

      aggregate_all!()

      from = hours_ago(24)

      expected = Logs.cost_summary_for_members([tm.id], %{from: from})
      actual = Rollup.summary_for_members(from: from, member_ids: [tm.id])

      assert actual.request_count == expected.request_count
      assert actual.total_prompt_tokens == expected.total_prompt_tokens
      assert actual.total_completion_tokens == expected.total_completion_tokens
      assert Decimal.round(actual.total_cost_usd, 5) == Decimal.round(expected.total_cost_usd, 5)
      # The rollup additionally tracks errors and avg latency.
      assert actual.error_count == 1
      assert actual.avg_latency_ms == 1000.0
    end

    test "empty member list returns zeroes without querying" do
      summary = Rollup.summary_for_members(from: hours_ago(24), member_ids: [])
      assert summary.request_count == 0
      assert summary.total_cost_usd == Decimal.new(0)
    end
  end

  describe "aggregate_hours/2 + series parity" do
    test "hourly_series_for_members matches the request_logs fallback numbers" do
      {tm, _group} = group_member_fixture()

      now = DateTime.utc_now()
      floored = %{now | minute: 0, second: 0, microsecond: {0, 0}}
      latest_hour = DateTime.add(floored, -3600, :second)

      # Adjacent UTC buckets by construction. now-3600 and now-3660 share an
      # hour once the clock is past :01, which made this fixture depend on
      # the wall-clock minute the suite happened to run in.
      log_request(tm.id, DateTime.add(latest_hour, 5, :second), %{
        cost_usd: Decimal.new("1.500000")
      })

      log_request(tm.id, DateTime.add(latest_hour, -5, :second), %{
        cost_usd: Decimal.new("2.500000"),
        prompt_tokens: 7,
        completion_tokens: 3,
        latency_ms: 200
      })

      log_request(tm.id, DateTime.add(latest_hour, -7200, :second), %{
        cost_usd: Decimal.new("0.250000")
      })

      aggregate_all!()

      # Rollup read (no fallback possible — data exists):
      rollup_series =
        Rollup.hourly_series_from_rollup(
          from: hours_ago(24),
          timezone: "Etc/UTC",
          member_ids: [tm.id]
        )

      # Fallback (request_logs) read via the same entry point, computing
      # against a clean rollup for the same range is impossible without
      # deleting rows — instead assert against the raw request_logs query
      # by calling the private fallback indirectly: run the read BEFORE
      # aggregating in a second fixture set is covered by the "no rollup
      # data" test below. Here: compare rollup numbers directly.
      assert length(rollup_series) == 3

      [oldest, previous, latest] = rollup_series

      # UTC ascending, with the three fixture logs kept in distinct buckets.
      assert DateTime.compare(oldest.hour, previous.hour) == :lt
      assert DateTime.compare(previous.hour, latest.hour) == :lt

      latest = List.last(rollup_series)

      # One row per explicit bucket: verify the newest and previous rows instead
      # of summing a count fixture that never shared a bucket.
      assert Enum.map(rollup_series, & &1.request_count) == [1, 1, 1]
      assert latest.request_count == 1
      assert latest.prompt_tokens == 100
      assert latest.completion_tokens == 50
      assert latest.total_latency_ms == 500
      assert Decimal.equal?(latest.cost_usd, Decimal.new("1.500000"))
      assert previous.prompt_tokens == 7
      assert previous.completion_tokens == 3
      assert previous.total_latency_ms == 200
      assert Decimal.equal?(previous.cost_usd, Decimal.new("2.500000"))
    end

    test "hourly_series_for_members falls back to request_logs when rollup is empty" do
      {tm, _group} = group_member_fixture()

      log_request(tm.id, DateTime.add(DateTime.utc_now(), -3600, :second), %{
        cost_usd: Decimal.new("1.500000")
      })

      # No aggregate_all!() — the rollup is empty for this range.
      series = Rollup.hourly_series_for_members([tm.id], [from: hours_ago(24)], "Etc/UTC")

      assert length(series) == 1
      [row] = series
      assert row.request_count == 1
      assert Decimal.round(row.cost_usd, 5) == Decimal.round(Decimal.new("1.500000"), 5)
    end
  end

  describe "rollup covering indexes (F37)" do
    # The nine counters `Rollup.summary_from_rollup/1` sums.
    @measures ~w(
      request_count error_count prompt_tokens completion_tokens
      cache_read_tokens cache_creation_tokens cost_micro
      total_latency_ms latency_count
    )

    test "every rollup index carries the full measure set" do
      for index <- ~w(
            request_metrics_hourly_hour_idx
            request_metrics_hourly_member_idx
            request_metrics_hourly_user_idx
            request_metrics_hourly_model_idx
            request_metrics_hourly_provider_idx
          ) do
        [[def]] =
          Tokengate.Repo.query!("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [index]).rows

        include_list = def |> String.split("INCLUDE") |> List.last()

        assert def =~ "INCLUDE", "#{index} has no INCLUDE list: #{def}"

        for measure <- @measures do
          assert include_list =~ measure,
                 "#{index} is missing #{measure} in its INCLUDE list: #{def}"
        end
      end
    end

    test "the rollup's covering keys are the window the summary bounds" do
      # The summary bounds `(day, hour_utc)` — every rollup index is prefixed by
      # that pair, which is what lets the window prune the table at all. The
      # plan itself is not asserted here: the test fixture is a handful of
      # rows, so the planner legitimately prefers a seq scan and an EXPLAIN
      # would only measure that. The measure set above is the mechanical part;
      # the production plan (`Heap Fetches` with real volume) is the
      # owner-gated W15 measurement.
      for index <- ~w(
            request_metrics_hourly_hour_idx
            request_metrics_hourly_member_idx
            request_metrics_hourly_user_idx
            request_metrics_hourly_model_idx
            request_metrics_hourly_provider_idx
          ) do
        [[def]] =
          Tokengate.Repo.query!("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [index]).rows

        key_list =
          def |> String.split("USING btree") |> List.last() |> String.split("INCLUDE") |> hd()

        assert key_list =~ "day"
        assert key_list =~ "hour_utc"
      end
    end
  end

  describe "aggregate_hours/2 idempotency" do
    test "re-running the aggregation does not double-count" do
      {tm, _group} = group_member_fixture()

      log_request(tm.id, DateTime.add(DateTime.utc_now(), -3600, :second), %{
        cost_usd: Decimal.new("1.000000")
      })

      aggregate_all!()
      summary_after_first = Rollup.summary_for_members(from: hours_ago(24), member_ids: [tm.id])

      aggregate_all!()
      summary_after_second = Rollup.summary_for_members(from: hours_ago(24), member_ids: [tm.id])

      assert summary_after_second.request_count == summary_after_first.request_count
      assert summary_after_second.total_prompt_tokens == summary_after_first.total_prompt_tokens

      assert Decimal.round(summary_after_second.total_cost_usd, 5) ==
               Decimal.round(summary_after_first.total_cost_usd, 5)
    end
  end

  # ---------------------------------------------------------------------
  # Cost-coverage measures (F2/F3): the rollup buckets served traffic by
  # `request_logs.cost_source` — free at a known price, unpriced, or "the
  # resto" (no call to bill: `none` and legacy NULL rows) — without
  # touching the bucket key.
  # ---------------------------------------------------------------------

  describe "aggregate_hours/2 + cost-coverage measures" do
    test "sums the six measures per provenance and leaves decisions out" do
      {tm, _group} = group_member_fixture()
      base = DateTime.add(DateTime.utc_now(), -3600, :second)

      # Known $0 price, priced upstream and manually → zero-cost bucket.
      log_request(tm.id, base, %{cost_source: "upstream", cost_usd: Decimal.new("0.000000")})

      log_request(tm.id, base, %{
        cost_source: "manual",
        cost_usd: Decimal.new("0.000000"),
        completion_tokens: 25
      })

      # Unknown price → unpriced bucket. (An explicit nil cost is dropped
      # by cast and the legacy `cost_usd` in @base_attrs folds in; $0.00
      # exercises the same `COALESCE(cost, 0) = 0` filter.)
      log_request(tm.id, base, %{
        cost_source: "unpriced",
        cost_usd: Decimal.new("0.000000"),
        prompt_tokens: 111,
        completion_tokens: 22
      })

      # Spent traffic → only `billable_request_count`, neither bucket.
      log_request(tm.id, base, %{cost_source: "upstream", cost_usd: Decimal.new("1.000000")})

      # No call to bill (cache hit) and a legacy NULL row → resto: neither
      # matches the zero-cost nor the unpriced filter.
      log_request(tm.id, base, %{cost_source: "none", cost_usd: Decimal.new("0.000000")})
      log_request(tm.id, base, %{cost_source: nil, cost_usd: Decimal.new("0.000000")})

      # The classifier's own billed call is NOT served traffic: its $0
      # upstream row must stay out of the coverage measures.
      log_request(tm.id, base, %{
        request_type: "router_decision",
        cost_source: "upstream",
        cost_usd: Decimal.new("0.000000")
      })

      aggregate_all!()

      # `request_type` is part of the bucket key, so the classifier's own
      # call rounds into its own bucket — its coverage measures stay zero.
      buckets =
        Repo.all(
          from m in RequestMetricsHourly,
            where: m.group_member_id == ^tm.id
        )

      assert length(buckets) == 2

      served = Enum.find(buckets, &(&1.request_type != "router_decision"))
      decision = Enum.find(buckets, &(&1.request_type == "router_decision"))

      assert served.request_count == 6
      assert served.billable_request_count == 1

      assert served.zero_cost_request_count == 2
      assert served.zero_cost_prompt_tokens == 200
      assert served.zero_cost_completion_tokens == 75

      assert served.unpriced_request_count == 1
      assert served.unpriced_prompt_tokens == 111
      assert served.unpriced_completion_tokens == 22

      assert decision.request_count == 0
      assert decision.billable_request_count == 0
      assert decision.zero_cost_request_count == 0
      assert decision.unpriced_request_count == 0
    end
  end

  # ---------------------------------------------------------------------
  # TTFT measures: the one pair that counts EVERY sample of the bucket,
  # the classifier's own call included, so `avg_ttft_ms` keeps meaning the
  # mean over the whole window.
  # ---------------------------------------------------------------------

  describe "aggregate_hours/2 + TTFT measures" do
    test "counts every sample of the bucket, the classifier's call included" do
      {tm, _group} = group_member_fixture()
      base = DateTime.add(DateTime.utc_now(), -3600, :second)

      # Served traffic: one row measured a TTFT, the other did not.
      log_request(tm.id, base, %{ttft_ms: 320})
      log_request(tm.id, base, %{})

      # The classifier's own billed call is NOT served traffic, but its TTFT
      # sample is part of the mean `avg_ttft_ms` publishes.
      log_request(tm.id, base, %{request_type: "router_decision", ttft_ms: 180})

      aggregate_all!()

      buckets =
        Repo.all(
          from m in RequestMetricsHourly,
            where: m.group_member_id == ^tm.id
        )

      assert length(buckets) == 2

      served = Enum.find(buckets, &(&1.request_type != "router_decision"))
      decision = Enum.find(buckets, &(&1.request_type == "router_decision"))

      assert served.request_count == 2
      assert served.ttft_count == 1
      assert served.ttft_ms_total == 320

      assert decision.request_count == 0
      assert decision.ttft_count == 1
      assert decision.ttft_ms_total == 180

      # Additive over the span: the two measures rebuild the mean over every
      # sample the window measured, decisions included.
      total = Enum.sum(Enum.map(buckets, &(&1.ttft_ms_total || 0)))
      count = Enum.sum(Enum.map(buckets, &(&1.ttft_count || 0)))

      assert count == 2
      assert Float.round(total / count, 1) == 250.0
    end

    test "ttft_populated?/2 reports a span with a pre-column bucket as stale" do
      {tm, _group} = group_member_fixture()
      log_request(tm.id, DateTime.add(DateTime.utc_now(), -3600, :second), %{ttft_ms: 250})

      aggregate_all!()

      from = hours_ago(24)
      to = DateTime.add(DateTime.utc_now(), 60, :second)

      assert HourlyAggregate.ttft_populated?(from, to)

      # A bucket written before the column existed: NULL, not zero. The span
      # must report itself stale so the readers keep the raw read.
      [bucket] =
        Repo.all(
          from m in RequestMetricsHourly,
            where: m.group_member_id == ^tm.id
        )

      Repo.update_all(
        from(m in RequestMetricsHourly, where: m.id == ^bucket.id),
        set: [ttft_count: nil]
      )

      refute HourlyAggregate.ttft_populated?(from, to)

      # Re-aggregating the hour repairs it — the same path a backfill takes.
      aggregate_all!()
      assert HourlyAggregate.ttft_populated?(from, to)
    end
  end

  describe "HourlyAggregate.backfill/3 + coverage identity" do
    # Five rows per day, each its own bucket within the day: spent, free at
    # a known $0 price, unpriced (unknown price), none (no call to bill)
    # and a legacy NULL item.
    @provenances [
      %{cost_source: "upstream", cost_usd: Decimal.new("0.500000")},
      %{cost_source: "manual", cost_usd: Decimal.new("0.000000")},
      # $0.00 stands in for a NULL price: cast drops explicit nils and
      # `merge_legacy_cost_keys` folds @base_attrs' cost back in, and the
      # coverage filters only read `COALESCE(cost, 0) = 0` anyway.
      %{cost_source: "unpriced", cost_usd: Decimal.new("0.000000")},
      %{cost_source: "none", cost_usd: Decimal.new("0.000000")},
      %{cost_source: nil, cost_usd: Decimal.new("0.000000")}
    ]

    test "per-day identity holds over a multi-day seeded window" do
      {tm, _group} = group_member_fixture()

      days = for offset <- [4, 3, 2], do: Date.add(Date.utc_today(), -offset)

      for day <- days,
          {provenance, row_index} <- Enum.with_index(@provenances) do
        at =
          DateTime.new!(day, Time.add(~T[00:00:00], 3600 * (row_index + 1)), "Etc/UTC")

        log_request(tm.id, at, Map.merge(@base_attrs, provenance))
      end

      from = DateTime.new!(List.first(days), ~T[00:00:00], "Etc/UTC")
      to = DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00], "Etc/UTC")

      {:ok, result} = HourlyAggregate.backfill(from, to)
      # Each seeded row is its own (day, hour) bucket; the range is today-4
      # through tomorrow, six days, only the first three carry rows.
      assert result.days == 6
      assert result.rows == length(days) * length(@provenances)
      assert result.remaining_days == 0

      {:ok, result_again} = HourlyAggregate.backfill(from, to)
      assert result_again.rows == result.rows

      buckets =
        Repo.all(
          from m in RequestMetricsHourly,
            where: m.group_member_id == ^tm.id
        )

      assert length(buckets) == result.rows

      # Per-day identity: request_count = billable + zero_cost + unpriced +
      # resto, where resto counts the seeded `none`/NULL rows (2 per day).
      for day <- days do
        day_rows = Enum.filter(buckets, &(&1.day == day))

        request_count = Enum.sum(Enum.map(day_rows, & &1.request_count))
        billable = Enum.sum(Enum.map(day_rows, & &1.billable_request_count))
        zero_cost = Enum.sum(Enum.map(day_rows, & &1.zero_cost_request_count))
        unpriced = Enum.sum(Enum.map(day_rows, & &1.unpriced_request_count))
        resto = Enum.count(@provenances, &(&1.cost_source in [nil, "none"]))

        assert request_count == length(@provenances)
        assert billable == 1
        assert zero_cost == 1
        assert unpriced == 1
        assert request_count == billable + zero_cost + unpriced + resto
      end
    end
  end
end
