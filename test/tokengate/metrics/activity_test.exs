defmodule Tokengate.Metrics.ActivityTest do
  @moduledoc """
  The activity bundle must equal a direct aggregation over the raw logs.
  """

  # async: false — the period reads flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Logs.Inflight
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Alert
  alias Tokengate.Metrics.Activity.Consumer
  alias Tokengate.Metrics.Activity.Series
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods
  alias Tokengate.Providers
  alias Tokengate.Repo
  alias Tokengate.Routing.BreakerEvent
  alias Tokengate.Routing.CircuitBreakerManager

  import Ecto.Query

  @minute 60

  setup do
    _ =
      Process.whereis(Tokengate.Routing.CircuitBreakerRegistry) ||
        start_supervised!(
          {Registry, keys: :unique, name: Tokengate.Routing.CircuitBreakerRegistry}
        )

    _ = Process.whereis(CircuitBreakerManager) || start_supervised!(CircuitBreakerManager)
    :ok
  end

  describe "now/1" do
    test "totals of the window split by subject equal a direct aggregation" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-svc"})
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      log(member, minutes_ago(now, 1), cost_usd: "1.500000")

      log(member, minutes_ago(now, 2),
        cost_usd: "0.500000",
        status_code: 500,
        prompt_tokens: 7,
        completion_tokens: 3
      )

      service_log(service, minutes_ago(now, 3), cost_usd: "2.000000")

      # The window right before, and one request outside both windows.
      log(member, minutes_ago(now, 8), cost_usd: "1.000000")
      log(member, minutes_ago(now, 20), cost_usd: "9.000000")

      # The classifier's own call: not served traffic.
      log(member, minutes_ago(now, 1), cost_usd: "0.010000", request_type: "router_decision")

      bundle = Activity.now(now: now)
      totals = bundle.totals

      assert totals.requests == 3
      assert totals.by_subject[:user].requests == 2
      assert totals.by_subject[:service].requests == 1
      assert Decimal.equal?(totals.cost_usd, Decimal.new("4.000000"))
      assert Decimal.equal?(totals.by_subject[:user].cost_usd, Decimal.new("2.000000"))
      assert Decimal.equal?(totals.by_subject[:service].cost_usd, Decimal.new("2.000000"))
      assert totals.shares[:user] == 0.5
      assert totals.shares[:service] == 0.5
      assert totals.errors == 1
      assert totals.error_rate == 33.3
      assert totals.prompt_tokens == 207
      assert totals.completion_tokens == 103
      assert totals.avg_latency_ms == 500.0

      assert bundle.previous.requests == 1
      assert bundle.deltas.requests == 200.0
      assert bundle.deltas.cost_usd == 300.0

      # The same window summed row by row, without SQL aggregates.
      from = DateTime.add(now, -5 * @minute, :second)

      raw =
        Repo.all(
          from rl in RequestLog,
            where: rl.inserted_at >= ^from and rl.inserted_at < ^now,
            select: %{
              subject_type: rl.subject_type,
              request_type: rl.request_type,
              status_code: rl.status_code,
              prompt_tokens: rl.prompt_tokens,
              completion_tokens: rl.completion_tokens,
              provider_cost_usd: rl.provider_cost_usd
            }
        )
        |> Enum.filter(fn row -> row.request_type != "router_decision" end)

      assert length(raw) == totals.requests

      raw_cost =
        Enum.reduce(raw, Decimal.new(0), fn row, acc ->
          Decimal.add(acc, row.provider_cost_usd)
        end)

      assert Decimal.equal?(raw_cost, totals.cost_usd)

      assert Enum.count(raw, &(&1.status_code >= 400)) == totals.errors
      assert Enum.sum(Enum.map(raw, & &1.prompt_tokens)) == totals.prompt_tokens
    end

    test "an empty window reports zeros and nothing to compare against" do
      bundle = Activity.now(now: DateTime.add(DateTime.utc_now(), 86_400, :second))

      assert bundle.totals.requests == 0
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new(0))
      assert bundle.totals.by_subject == %{}
      assert bundle.totals.shares == %{}
      assert bundle.previous.requests == 0
      assert bundle.deltas == %{requests: nil, tokens: nil, errors: nil, cost_usd: nil}
    end
  end

  describe "now/1 series" do
    test "equals a direct aggregation by minute and by subject" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-series-svc"})
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      # Two different minutes for the user and two for the service.
      log(member, minutes_ago(now, 1),
        cost_usd: "1.000000",
        prompt_tokens: 10,
        completion_tokens: 5
      )

      log(member, minutes_ago(now, 3),
        cost_usd: "2.000000",
        prompt_tokens: 20,
        completion_tokens: 7
      )

      service_log(service, minutes_ago(now, 1),
        cost_usd: "0.500000",
        prompt_tokens: 100,
        completion_tokens: 50
      )

      service_log(service, minutes_ago(now, 9), cost_usd: "0.250000")

      # The classifier's own call, in a minute that already has served traffic.
      log(member, minutes_ago(now, 1),
        cost_usd: "0.010000",
        request_type: "router_decision"
      )

      series = Activity.now(now: now).series

      assert length(series) == 60

      direct = direct_series(hd(series).minute, now)
      # Three minutes carry traffic: minute 1 (user + service), 3 and 9.
      assert map_size(direct) == 3

      # Every bucket, minute by minute, is the direct aggregation of its rows:
      # zeros where the direct aggregation found no traffic.
      for bucket <- series do
        expected =
          Map.merge(
            %{user: zero_subject(), service: zero_subject()},
            Map.get(direct, bucket.minute, %{})
          )

        assert bucket.by_subject == expected,
               "minute #{inspect(bucket.minute)} != #{inspect(expected)}"
      end

      # The hour adds up to the window, tokens included, with no router row.
      assert series_total(series, :requests) == 4
      assert series_total(series, :tokens) == 342
      assert Decimal.equal?(series_cost(series), Decimal.new("3.750000"))
    end

    test "a router_decision row is never served traffic" do
      {member, _group} = group_member_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      minute = minutes_ago(now, 2) |> truncate_to_minute()

      log(member, minutes_ago(now, 2),
        cost_usd: "0.010000",
        prompt_tokens: 900,
        request_type: "router_decision"
      )

      log(member, minutes_ago(now, 2),
        cost_usd: "1.000000",
        prompt_tokens: 10,
        completion_tokens: 5
      )

      series = Activity.now(now: now).series
      bucket = Enum.find(series, &(&1.minute == minute))

      assert bucket.by_subject[:user] == %{
               requests: 1,
               tokens: 15,
               cost_usd: Decimal.new("1.000000")
             }

      assert series_total(series, :requests) == 1
      assert series_total(series, :tokens) == 15
    end

    test "the series is 60 consecutive minutes, zero-filled where there is no traffic" do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      series = Activity.now(now: now).series

      minutes = Enum.map(series, & &1.minute)

      assert length(minutes) == 60
      assert minutes == Enum.sort(minutes)
      assert minutes == Enum.uniq(minutes)

      assert Enum.all?(
               Enum.chunk_every(minutes, 2, 1, :discard),
               fn [earlier, later] -> NaiveDateTime.diff(later, earlier, :second) == 60 end
             )

      expected_last = now |> DateTime.to_naive() |> truncate_to_minute()
      assert List.last(minutes) == expected_last

      # No traffic at all: every bucket carries both subjects, at zero.
      for bucket <- series do
        assert bucket.by_subject == %{user: zero_subject(), service: zero_subject()}
      end
    end
  end

  describe "period/1 series" do
    test "the series of today is one bucket per hour, split by subject" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-period-series-svc"})
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      %{from: from, to: to} = Periods.period_bounds("today", "Etc/UTC", now: now)

      # One minute into the day, so no run of the clock can push it out.
      early = DateTime.add(from, 60, :second)
      log(member, early, cost_usd: "1.000000", prompt_tokens: 10, completion_tokens: 5)
      service_log(service, early, cost_usd: "2.000000")
      log(member, early, cost_usd: "0.010000", request_type: "router_decision")

      series = Activity.period(from: from, to: to).series

      assert Enum.all?(series, &(&1.interval == :hour))
      assert length(series) == DateTime.diff(floor_to_hour(to), from, :hour) + 1

      bucket = Enum.find(series, &(&1.at == DateTime.to_naive(from)))

      assert bucket.by_subject[:user].requests == 1
      assert bucket.by_subject[:user].tokens == 15
      assert Decimal.equal?(bucket.by_subject[:user].cost_usd, Decimal.new("1.000000"))

      assert bucket.by_subject[:service].requests == 1
      assert Decimal.equal?(bucket.by_subject[:service].cost_usd, Decimal.new("2.000000"))

      # A minute without traffic is a bucket of zeros, never a gap.
      quiet = DateTime.add(from, 3600, :second)

      if length(series) > 1 do
        zero = Enum.find(series, &(&1.at == DateTime.to_naive(quiet)))
        assert zero.by_subject[:user] == zero_subject()
        assert zero.by_subject[:service] == zero_subject()
      end
    end

    test "a period longer than a week is one bucket per day" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-period-days-svc"})

      from =
        Date.utc_today()
        |> Date.add(-30)
        |> DateTime.new!(~T[00:00:00], "Etc/UTC")

      to = DateTime.add(from, 30 * 86_400, :second)
      at = DateTime.add(from, 2 * 86_400 + 3_600, :second)

      log(member, at, cost_usd: "3.000000")
      service_log(service, at, cost_usd: "5.000000")

      series = Activity.period(from: from, to: to).series

      assert length(series) == 30
      assert Enum.all?(series, &(&1.interval == :day))

      assert Enum.map(series, &NaiveDateTime.to_iso8601(&1.at)) ==
               series |> Enum.map(&NaiveDateTime.to_iso8601(&1.at)) |> Enum.sort()

      bucket =
        Enum.find(series, &(&1.at == DateTime.to_naive(DateTime.add(from, 2 * 86_400, :second))))

      assert bucket.by_subject[:user].requests == 1
      assert bucket.by_subject[:service].requests == 1
      assert Decimal.equal?(bucket.by_subject[:user].cost_usd, Decimal.new("3.000000"))
    end

    test "the series adds up to the package totals" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-period-parity-svc"})
      base = floor_to_hour(DateTime.utc_now())

      log(member, hours_before(base, 30), cost_usd: "1.000000", prompt_tokens: 10)
      log(member, minutes_ago(base, 90), cost_usd: "2.000000", status_code: 500)
      service_log(service, hours_before(base, 5), cost_usd: "4.000000", completion_tokens: 30)
      log(member, hours_before(base, 5), cost_usd: "0.010000", request_type: "router_decision")

      bundle = Activity.period(from: hours_before(base, 48), to: base)

      assert series_total(bundle.series, :requests) == bundle.totals.requests

      assert series_total(bundle.series, :tokens) ==
               bundle.totals.prompt_tokens + bundle.totals.completion_tokens

      assert Decimal.equal?(series_cost(bundle.series), bundle.totals.cost_usd)
    end
  end

  describe "period/1 series on the rollup" do
    setup do
      original = Application.get_env(:tokengate, :stats_rollup)
      Application.put_env(:tokengate, :stats_rollup, hybrid: true)
      on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    end

    test "a trusted rollup and the raw logs return the same buckets" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-series-source-svc"})
      base = floor_to_hour(DateTime.utc_now())

      # The window starts mid-hour: its first, partial hour can only come from
      # the raw logs, exactly like the last hours after the rollup cutoff.
      from = DateTime.add(hours_before(base, 48), 20 * 60, :second)
      to = base

      # Raw first half: ten minutes into the partial hour.
      log(member, DateTime.add(from, 10 * 60, :second), cost_usd: "0.500000")

      # Rolled up: one hour of user traffic and one of service traffic, plus
      # the classifier's own call, which is never served traffic.
      log(member, hours_before(base, 40), cost_usd: "1.000000")
      service_log(service, hours_before(base, 30), cost_usd: "3.000000")
      log(member, hours_before(base, 30), cost_usd: "0.010000", request_type: "router_decision")

      # Raw tail: after the rollup cutoff, so always the raw logs.
      log(member, minutes_ago(base, 90), cost_usd: "2.000000", status_code: 500)

      opts = [from: from, to: to]

      # Without a rollup behind the window the guard refuses it and the whole
      # series comes from the raw logs.
      raw_series = Series.fetch_period(opts)
      assert Series.period_source(opts) == :raw

      {:ok, _rows} = HourlyAggregate.aggregate_hours(from, to)

      # With the rollup reconciled against the logs for the closed span, the
      # series is served from it and the edges stay raw.
      rollup_series = Series.fetch_period(opts)
      assert Series.period_source(opts) == :rollup

      assert_series_equal(rollup_series, raw_series)
      assert series_total(rollup_series, :requests) == 4

      # What the rollup aggregated is really in the bucket.
      rolled = Enum.find(rollup_series, &(&1.at == DateTime.to_naive(hours_before(base, 40))))
      assert rolled.by_subject[:user].requests == 1
      assert rolled.by_subject[:user].tokens == 150
      assert Decimal.equal?(rolled.by_subject[:user].cost_usd, Decimal.new("1.000000"))

      # Removing the rollup sends the same window back to the raw logs, which
      # answer with the same buckets. The stamps go with it: a coverage stamp is
      # a claim about these rows, and `HourlyAggregate` would have dropped it in
      # the same breath (see `RollupWatermark.forget/2`).
      Repo.delete_all(RequestMetricsHourly)
      Tokengate.Metrics.RollupWatermark.forget(from, to)

      untrusted_series = Series.fetch_period(opts)
      assert Series.period_source(opts) == :raw
      assert_series_equal(untrusted_series, rollup_series)
    end
  end

  describe "period/1" do
    # The Overview compares against the window of the SAME LENGTH right before
    # the period (`Period.previous_window/3`), never a calendar bucket: a 30
    # day view is the last 30 days and its baseline is the 30 days before
    # those, glued to the left edge. Pinned here because the whole bundle
    # (chart overlay, "what changed", spend deltas) reads the same number.
    test "the comparison window of 30 days is the same span right before it" do
      now = ~U[2026-12-08 18:30:00Z]
      %{from: from, to: to} = Periods.period_bounds("30d", "Etc/UTC", now: now)

      previous = Activity.Period.previous_window([from: from, to: to], from, to)

      # Same length, glued to the window and exclusive on its right edge.
      assert previous.to == from

      assert DateTime.diff(previous.to, previous.from, :second) ==
               DateTime.diff(to, from, :second)

      # Current + previous tile the whole stretch with no gap and no overlap:
      # two contiguous windows of the same length.
      assert DateTime.diff(to, previous.from, :second) ==
               2 * DateTime.diff(to, from, :second)

      # For a rolling period this is the same answer the calendar helper gave,
      # so the Overview's baseline did not move when it moved to this helper.
      calendar = Periods.previous_period_bounds("30d", "Etc/UTC", now: now)
      assert previous.from == calendar.from
      assert previous.to == calendar.to
    end

    setup do
      original = Application.get_env(:tokengate, :stats_rollup)
      Application.put_env(:tokengate, :stats_rollup, hybrid: true)
      on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    end

    test "totals of the period and of the one before match the Stats summary" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-period-svc"})
      base = floor_to_hour(DateTime.utc_now())

      # Previous period: between 72 and 48 hours ago.
      log(member, hours_before(base, 70), cost_usd: "1.000000")
      service_log(service, hours_before(base, 60), cost_usd: "2.000000")

      # Current period: between 48 hours ago and now.
      log(member, hours_before(base, 40), cost_usd: "3.000000", status_code: 502)
      log(member, hours_before(base, 30), cost_usd: "0.010000", request_type: "router_decision")
      service_log(service, hours_before(base, 20), cost_usd: "4.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_before(base, 72), hours_before(base, 3))

      opts = [from: hours_before(base, 48), to: base]
      bundle = Activity.period(opts)
      summary = StatsQueries.summary(opts)

      assert bundle.source == :rollup
      assert bundle.totals.requests == 2
      assert bundle.totals.by_subject[:user].requests == 1
      assert bundle.totals.by_subject[:service].requests == 1
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new("7.000000"))

      # Served traffic only, on every measure: the same numbers as the summary.
      assert bundle.totals.requests == summary.request_count
      assert Decimal.equal?(bundle.totals.cost_usd, summary.total_cost_usd)
      assert bundle.totals.prompt_tokens == summary.total_prompt_tokens
      assert bundle.totals.completion_tokens == summary.total_completion_tokens
      assert bundle.totals.errors == summary.error_count

      assert bundle.previous.requests == 2
      assert Decimal.equal?(bundle.previous.cost_usd, Decimal.new("3.000000"))
      assert bundle.deltas.requests == 0.0
      assert bundle.deltas.cost_usd == 133.3
    end

    test "the period is half-open: a request logged exactly at its end belongs to the next one" do
      {member, _group} = group_member_fixture()
      base = floor_to_hour(DateTime.utc_now())

      log(member, hours_before(base, 40), cost_usd: "3.000000")
      log(member, base, cost_usd: "7.000000")

      opts = [from: hours_before(base, 48), to: base]
      bundle = Activity.period(opts)

      assert bundle.totals.requests == 1
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new("3.000000"))

      # Stats closes its raw windows at `to`, inclusive: there the same request
      # counts both in this period and in the next one.
      assert StatsQueries.summary(opts).request_count == 2
    end

    test "falls back to the raw logs when the rollup does not cover the period" do
      {member, _group} = group_member_fixture()
      base = floor_to_hour(DateTime.utc_now())

      log(member, hours_before(base, 40), cost_usd: "3.000000")
      # No rollup bucket behind it.

      opts = [from: hours_before(base, 48), to: base]
      bundle = Activity.period(opts)

      assert bundle.source == :raw
      assert bundle.totals.requests == 1
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new("3.000000"))
      assert bundle.totals.requests == StatsQueries.summary(opts).request_count
    end
  end

  describe "consumers/2" do
    test "period rows match the Stats rankings request for request" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-consumers-svc"})
      base = floor_to_hour(DateTime.utc_now())

      log(member, hours_before(base, 40), cost_usd: "3.000000")
      log(member, hours_before(base, 30), cost_usd: "1.000000")
      service_log(service, hours_before(base, 20), cost_usd: "4.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_before(base, 72), hours_before(base, 3))

      opts = [from: hours_before(base, 48), to: base]

      users = Activity.consumers(:users, opts)
      services = Activity.consumers(:services, opts)
      models = Activity.consumers(:models, opts)

      assert [
               %Consumer{
                 dimension: :users,
                 id: user_id,
                 subject_type: :user,
                 label: "Activity User",
                 requests: 2
               }
             ] = users

      assert user_id == member.user_id

      assert Map.new(users, &{&1.id, &1.requests}) ==
               Map.new(StatsQueries.breakdown_by_user(opts), &{&1.user_id, &1.request_count})

      assert Map.new(services, &{&1.id, &1.requests}) ==
               Map.new(Rollup.breakdown_by_service(opts), &{&1.service_id, &1.request_count})

      # Model rows sum both subjects: the service's request ran on a model too.
      assert [%Consumer{dimension: :models, subject_type: nil, requests: 3}] = models

      assert Map.new(models, &{&1.id, &1.requests}) ==
               Map.new(
                 StatsQueries.breakdown_by_model(nil, opts),
                 &{&1.model_id, &1.request_count}
               )
    end

    test "the live window returns the same row shape with the previous window attached" do
      {member, _group} = group_member_fixture()
      {late_member, _late_group} = group_member_fixture()
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      from = DateTime.add(now, -900, :second)

      log(member, DateTime.add(now, -60, :second), cost_usd: "2.000000")
      log(member, DateTime.add(now, -120, :second), cost_usd: "1.000000")

      # The window before: between 30 and 15 minutes ago.
      log(member, DateTime.add(now, -1200, :second), cost_usd: "1.000000")

      # A consumer with no traffic in the previous window.
      log(late_member, DateTime.add(now, -30, :second), cost_usd: "5.000000")

      rows = Activity.consumers(:users, from: from, to: now)
      [late, current] = rows
      assert late.id == late_member.user_id
      assert late.requests == 1
      assert late.previous == nil
      assert late.deltas == nil

      assert current.id == member.user_id
      assert current.requests == 2
      assert current.previous == %{requests: 1, cost_usd: Decimal.new("1.000000")}
      assert current.deltas == %{requests: 100.0, cost_usd: 200.0}

      assert [%Consumer{dimension: :models}] = Activity.consumers(:models, from: from, to: now)
    end

    test "fetch_with_previous/2 answers both halves in one call, deltas included" do
      {member, _group} = group_member_fixture()
      {:ok, service} = Accounts.create_service(%{name: "activity-fetch-with-previous-svc"})
      base = floor_to_hour(DateTime.utc_now())

      # Current window: 40h and 30h ago. Previous window: 40h before that.
      log(member, hours_before(base, 40), cost_usd: "3.000000")
      log(member, hours_before(base, 30), cost_usd: "1.000000")
      service_log(service, hours_before(base, 20), cost_usd: "4.000000")
      log(member, hours_before(base, 88), cost_usd: "2.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_before(base, 120), hours_before(base, 3))

      opts = [from: hours_before(base, 48), to: base]

      {current, previous} = Activity.Consumers.fetch_with_previous(:users, opts)

      # Same rows, same figures and same change as `fetch/2`, which reads the
      # previous window on its own.
      by_id = Map.new(Activity.consumers(:users, opts), &{&1.id, &1})

      assert Map.new(current, &{&1.id, &1.requests}) ==
               Map.new(by_id, fn {id, row} -> {id, row.requests} end)

      [row] = current
      assert row.deltas == by_id[row.id].deltas
      assert row.previous == by_id[row.id].previous

      # The previous half is the raw ranking of the window right before it,
      # without a comparison of its own.
      assert [%Consumer{id: id, requests: 1, previous: nil, deltas: nil}] = previous
      assert id == member.user_id

      # Every dimension answers the same pair shape (the services half is
      # empty in the previous window on purpose: the log is inside the
      # current one).
      assert {[%Consumer{dimension: :services}], []} =
               Activity.Consumers.fetch_with_previous(:services, opts)
    end
  end

  describe "now/1 with providers" do
    test "provider rows carry the breaker state and the in-flight requests from memory" do
      {member, _group} = group_member_fixture()

      {:ok, provider} =
        Providers.create_provider(%{
          name: "Activity Prov",
          base_url: "https://activity.example.com/v1"
        })

      {:ok, open_key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          name: "B open",
          api_key_encrypted: "***",
          status: "active"
        })

      {:ok, busy_key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          name: "A busy",
          api_key_encrypted: "***",
          status: "active"
        })

      open_breaker(open_key.id)
      entry = Inflight.start_request(inflight_attrs(busy_key.id))
      on_exit(fn -> Inflight.finish_request(entry.id) end)

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      log(member, minutes_ago(now, 1),
        cost_usd: "2.000000",
        provider_id: provider.id,
        status_code: 502
      )

      log(member, DateTime.add(now, -30, :second),
        cost_usd: "1.000000",
        provider_id: provider.id
      )

      bundle = Activity.now(now: now)
      [row] = Enum.filter(bundle.providers, &(&1.id == provider.id))

      assert row.state == :degraded

      assert [
               %{id: busy_id, breaker: :closed, inflight: 1},
               %{id: open_id, breaker: :open, inflight: 0}
             ] = row.credentials

      assert busy_id == busy_key.id
      assert open_id == open_key.id
      assert row.requests == 2
      assert row.errors == 1
      assert row.error_rate == 50.0
      assert Decimal.equal?(row.cost_usd, Decimal.new("3.000000"))

      assert [
               %Alert{
                 kind: :breaker_open,
                 severity: :high,
                 id: provider_id,
                 details: %{credential_id: credential_id}
               }
             ] = Enum.filter(bundle.attention, &(&1.kind == :breaker_open))

      assert provider_id == provider.id
      assert credential_id == open_key.id
      assert bundle.source == :raw
      assert bundle.window.seconds == 300
    end

    test "only providers with an enabled API key are listed" do
      {:ok, provider} =
        Providers.create_provider(%{
          name: "Activity Empty Prov",
          base_url: "https://activity-empty.example.com/v1"
        })

      {:ok, _disabled_key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          name: "Old",
          api_key_encrypted: "***",
          status: "disabled"
        })

      # A disabled key cannot serve traffic: the provider stays out of the list.
      refute Enum.any?(Activity.now().providers, &(&1.id == provider.id))

      {:ok, enabled_key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          name: "New",
          api_key_encrypted: "***"
        })

      [row] = Enum.filter(Activity.now().providers, &(&1.id == provider.id))

      assert [%{id: credential_id}] = row.credentials
      assert credential_id == enabled_key.id
    end
  end

  describe "period/1 with providers" do
    test "provider rows match the provider ranking and count the rescued fallbacks" do
      {member, _group} = group_member_fixture()

      {:ok, provider} =
        Providers.create_provider(%{
          name: "Activity Period Prov",
          base_url: "https://activity-period.example.com/v1"
        })

      base = floor_to_hour(DateTime.utc_now())

      log(member, hours_before(base, 40),
        cost_usd: "3.000000",
        provider_id: provider.id,
        status_code: 500
      )

      # A fallback-rescued row always carries `routed_via_router: true` in
      # production: both keys are written by the same branch
      # (`ProxyController.router_log_attrs/4`). The fallback count filters on
      # it so the partial index on routed rows can prune the window.
      log(member, hours_before(base, 30),
        cost_usd: "1.000000",
        provider_id: provider.id,
        routed_via_router: true,
        router_decision_source: "fallback_error"
      )

      opts = [from: hours_before(base, 48), to: base]
      bundle = Activity.period(opts)
      [row] = bundle.providers

      assert row.id == provider.id
      assert row.requests == 2
      assert row.errors == 1
      assert row.fallbacks == 1
      # Traffic but no credential to serve it with.
      assert row.state == :down

      ranked = List.first(Rollup.provider_ranking(nil, opts))

      assert row.requests == ranked.request_count
      assert row.errors == ranked.error_count
      assert Decimal.equal?(row.cost_usd, ranked.cost_usd)

      # Two requests are not enough traffic to call the provider failing.
      refute Enum.any?(bundle.attention, &(&1.kind == :provider_failing))
      assert bundle.window.seconds == nil
    end

    test "provider rows carry the breaker opens and open minutes of the period" do
      {member, _group} = group_member_fixture()

      {:ok, provider} =
        Providers.create_provider(%{
          name: "Breaker History Prov",
          base_url: "https://breaker-history.example.com/v1"
        })

      {:ok, key} =
        Providers.create_api_key(%{
          provider_id: provider.id,
          name: "History key",
          api_key_encrypted: "***",
          status: "active"
        })

      {:ok, other} =
        Providers.create_provider(%{
          name: "Breaker History Other",
          base_url: "https://breaker-history-other.example.com/v1"
        })

      {:ok, other_key} =
        Providers.create_api_key(%{
          provider_id: other.id,
          name: "Other key",
          api_key_encrypted: "***",
          status: "active"
        })

      # The provider rows only carry providers with traffic in the period.
      base = floor_to_hour(DateTime.utc_now())
      from = hours_before(base, 1)

      log(member, minutes_ago(base, 50), provider_id: provider.id)
      log(member, minutes_ago(base, 50), provider_id: other.id)

      # A provider with traffic but no breaker transition: zero outages, not
      # an unknown value.
      {:ok, quiet} =
        Providers.create_provider(%{
          name: "Breaker History Quiet",
          base_url: "https://breaker-history-quiet.example.com/v1"
        })

      log(member, minutes_ago(base, 50), provider_id: quiet.id)

      at = fn minutes -> DateTime.add(from, minutes * @minute, :second) end

      # Already open when the period starts: the interval is clipped to the
      # window and the opening itself does not count for the period.
      breaker_event(key.id, :closed, :open, minutes_ago(from, 10))
      breaker_event(key.id, :open, :closed, at.(5))

      # Two openings inside the period; the second is still open at its end.
      breaker_event(key.id, :closed, :open, at.(20))
      breaker_event(key.id, :open, :closed, at.(35))
      breaker_event(key.id, :closed, :open, at.(40))

      # Another provider opens once.
      breaker_event(other_key.id, :closed, :open, at.(10))
      breaker_event(other_key.id, :open, :closed, at.(20))

      bundle = Activity.period(from: from, to: base)
      rows = Map.new(bundle.providers, &{&1.id, &1})

      # 5 clipped + 15 + 20 minutes still open at the end of the period.
      assert %{outages: %{opens: 2, minutes_open: 40.0}} = rows[provider.id]
      assert %{outages: %{opens: 1, minutes_open: 10.0}} = rows[other.id]

      # A provider without any breaker event reports zeroes, not nil.
      assert rows[quiet.id].outages == %{opens: 0, minutes_open: 0.0}

      # Now mode has no durable breaker history to read.
      now_bundle = Activity.now(now: base)
      now_row = Enum.find(now_bundle.providers, &(&1.id == provider.id))

      assert now_row.outages == nil
    end
  end

  describe "Attention.build/2" do
    alias Tokengate.Metrics.Activity.Attention
    alias Tokengate.Metrics.Activity.Provider, as: ActivityProvider

    test "flags a provider failing over the threshold with enough requests behind it" do
      provider = %ActivityProvider{
        id: "p1",
        name: "Prov",
        credentials: [],
        requests: 10,
        errors: 1,
        error_rate: 10.0
      }

      assert [
               %Alert{
                 kind: :provider_failing,
                 severity: :high,
                 dimension: :providers,
                 id: "p1",
                 details: %{error_rate: 10.0, errors: 1, requests: 10}
               }
             ] = Attention.build([provider], [])
    end

    test "stays quiet without enough requests behind the numbers" do
      provider = %ActivityProvider{
        id: "p1",
        credentials: [],
        requests: 4,
        errors: 4,
        error_rate: 100.0
      }

      assert Attention.build([provider], []) == []
    end

    test "flags a consumer spending several times what it spent before" do
      jumping = %Consumer{
        dimension: :users,
        id: "u1",
        label: "Jumping",
        subject_type: :user,
        cost_usd: Decimal.new("9"),
        previous: %{requests: 1, cost_usd: Decimal.new("2")}
      }

      # Under the minimum spend: a jump, but of pocket change.
      small = %Consumer{
        dimension: :users,
        id: "u2",
        label: "Small",
        cost_usd: Decimal.new("0.50"),
        previous: %{requests: 1, cost_usd: Decimal.new("0.10")}
      }

      # Nothing to compare against: no alert, never an invented baseline.
      fresh = %Consumer{dimension: :users, id: "u3", label: "Fresh", previous: nil}

      # Spending where there was none is the biggest jump there is.
      started = %Consumer{
        dimension: :services,
        id: "s1",
        label: "Started",
        subject_type: :service,
        cost_usd: Decimal.new("5"),
        previous: %{requests: 0, cost_usd: Decimal.new(0)}
      }

      alerts = Attention.build([], users: [fresh, small, jumping], services: [started])

      assert [
               %Alert{
                 kind: :consumer_spending,
                 id: "u1",
                 subject_type: :user,
                 details: %{factor: 4.5}
               },
               %Alert{
                 kind: :consumer_spending,
                 id: "s1",
                 subject_type: :service,
                 details: %{factor: :infinity}
               }
             ] = alerts
    end

    test "sorts high severity first" do
      provider = %ActivityProvider{
        id: "p1",
        name: "Prov",
        credentials: [],
        requests: 10,
        errors: 5,
        error_rate: 50.0
      }

      spender = %Consumer{
        dimension: :users,
        id: "u1",
        label: "Spender",
        cost_usd: Decimal.new("9"),
        previous: %{requests: 1, cost_usd: Decimal.new("1")}
      }

      assert [%Alert{severity: :high}, %Alert{severity: :warning}] =
               Attention.build([provider], users: [spender])
    end
  end

  describe "delta_pct/2" do
    test "is nil without a baseline" do
      assert Activity.delta_pct(5, nil) == nil
      assert Activity.delta_pct(5, 0) == nil
      assert Activity.delta_pct(Decimal.new(5), Decimal.new(0)) == nil
    end

    test "is the percent change against the absolute baseline" do
      assert Activity.delta_pct(3, 1) == 200.0
      assert Activity.delta_pct(1, 4) == -75.0
      assert Activity.delta_pct(Decimal.new("4.0"), Decimal.new("1.0")) == 300.0
    end
  end

  defp minutes_ago(%DateTime{} = base, minutes),
    do: DateTime.add(base, -minutes * @minute, :second)

  defp breaker_event(credential_id, previous_state, new_state, at) do
    {:ok, _event} =
      BreakerEvent.create_event(%{
        credential_id: credential_id,
        previous_state: previous_state,
        new_state: new_state,
        reason: :server_error,
        inserted_at: at
      })
  end

  defp truncate_to_minute(%DateTime{} = dt),
    do: %{dt | second: 0, microsecond: {0, 0}} |> DateTime.to_naive()

  defp truncate_to_minute(%NaiveDateTime{} = dt),
    do: %{dt | second: 0, microsecond: {0, 0}}

  defp zero_subject, do: %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}

  # The same window aggregated row by row in Elixir: minute -> subject -> figures.
  defp direct_series(from, to) do
    Repo.all(
      from rl in RequestLog,
        where: rl.inserted_at >= ^from and rl.inserted_at < ^to,
        where: is_nil(rl.request_type) or rl.request_type != "router_decision",
        select: %{
          inserted_at: rl.inserted_at,
          subject_type: rl.subject_type,
          prompt_tokens: rl.prompt_tokens,
          completion_tokens: rl.completion_tokens,
          provider_cost_usd: rl.provider_cost_usd
        }
    )
    |> Enum.reduce(%{}, fn row, acc ->
      minute = minute_of(row.inserted_at)
      subject = if row.subject_type == "service", do: :service, else: :user
      value = %{requests: 1, tokens: row.prompt_tokens + row.completion_tokens}
      entry = Map.put(value, :cost_usd, row.provider_cost_usd)

      Map.update(acc, minute, %{subject => entry}, fn bucket ->
        Map.update(bucket, subject, entry, fn current ->
          %{
            requests: current.requests + 1,
            tokens: current.tokens + value.tokens,
            cost_usd: Decimal.add(current.cost_usd, row.provider_cost_usd)
          }
        end)
      end)
    end)
  end

  # The loaded `inserted_at` is a `DateTime`; the buckets are naive UTC.
  defp minute_of(%DateTime{} = dt), do: dt |> DateTime.to_naive() |> minute_of()

  defp minute_of(%NaiveDateTime{} = dt),
    do: %{dt | second: 0, microsecond: {0, 0}}

  defp series_total(series, key) do
    Enum.reduce(series, 0, fn bucket, acc ->
      acc + bucket.by_subject[:user][key] + bucket.by_subject[:service][key]
    end)
  end

  # Same buckets, whatever produced them: the rollup's cost comes out of a
  # numeric division, so the `Decimal` is compared by value, not structurally.
  defp assert_series_equal(left, right) do
    assert length(left) == length(right)

    Enum.zip(left, right)
    |> Enum.each(fn {a, b} ->
      assert a.at == b.at
      assert a.interval == b.interval

      for subject <- [:user, :service] do
        assert a.by_subject[subject].requests == b.by_subject[subject].requests
        assert a.by_subject[subject].tokens == b.by_subject[subject].tokens
        assert Decimal.equal?(a.by_subject[subject].cost_usd, b.by_subject[subject].cost_usd)
      end
    end)
  end

  defp series_cost(series) do
    Enum.reduce(series, Decimal.new(0), fn bucket, acc ->
      Decimal.add(
        acc,
        Decimal.add(bucket.by_subject[:user].cost_usd, bucket.by_subject[:service].cost_usd)
      )
    end)
  end

  defp hours_before(base, hours), do: DateTime.add(base, -hours * 3600, :second)

  defp floor_to_hour(%DateTime{} = dt),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  # Failures until the breaker opens: the threshold is configuration.
  defp open_breaker(credential_id) do
    Enum.reduce_while(1..50, :closed, fn _, _state ->
      CircuitBreakerManager.record_failure(credential_id, :server_error)

      case CircuitBreakerManager.status(credential_id) do
        :open -> {:halt, :open}
        other -> {:cont, other}
      end
    end)
    |> then(fn state ->
      assert state == :open
      state
    end)
  end

  defp inflight_attrs(credential_id) do
    %{
      credential_id: credential_id,
      group_member_id: Ecto.UUID.generate(),
      user_email: "user@example.com",
      group_name: "Platform",
      model_requested: "gpt-4o",
      agent_type: "api",
      streaming: true,
      think: false,
      effort: nil,
      provider_name: "Activity Prov",
      api_key_prefix: "sk-test-",
      credential_name: "A busy"
    }
  end

  defp log(member, inserted_at, overrides) do
    attrs =
      %{
        group_member_id: member.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("0.800000"),
        latency_ms: 500
      }
      |> Map.merge(Map.new(overrides, fn {key, value} -> {key, cast(key, value)} end))
      |> Map.put(:inserted_at, inserted_at)

    {:ok, _log} = Logs.log_request(attrs)
  end

  defp service_log(service, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "service",
        service_id: service.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("0.500000"),
        latency_ms: 500
      }
      |> Map.merge(Map.new(overrides, fn {key, value} -> {key, cast(key, value)} end))
      |> Map.put(:inserted_at, inserted_at)

    {:ok, _log} = Logs.log_request(attrs)
  end

  # Costs are written as strings in the tests and stored as `Decimal`.
  defp cast(:cost_usd, value) when is_binary(value), do: Decimal.new(value)
  defp cast(_key, value), do: value

  defp group_member_fixture do
    {:ok, group} =
      Accounts.create_group(%{name: "Activity Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "activity-#{System.unique_integer([:positive])}@example.com",
        name: "Activity User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, group}
  end
end
