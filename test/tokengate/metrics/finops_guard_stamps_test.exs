defmodule Tokengate.Metrics.FinopsGuardStampsTest do
  @moduledoc """
  The FinOps coverage guard decides from the per-hour stamps, not from a whole
  span count over `request_logs`.

  Until now every expiry of the guard's verdict cache paid a `COUNT(id)` over
  the raw logs of the whole closed span. Now the guard reads the per-hour
  stamps under its OWN scope string, answers `false` straight from the table
  when an hour is stamped as a disagreement, and counts `request_logs` — hour
  by hour, with the served-rows predicate — only for the hours that have no
  stamp yet.

  The probe is the shared `[:tokengate, :metrics, :rollup_coverage_reconcile]`
  event: it is emitted only when an hour-by-hour reconciliation really runs.
  The first load of a span MUST emit it (negative control: without it,
  "the second load counts nothing" would pass vacuously), and a second load
  over a fully stamped span must emit nothing at all.
  """

  # async: false — flips the global :stats_rollup hybrid flag and shares tables.
  use Tokengate.DataCase, async: false

  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.RollupWatermark
  alias Tokengate.Repo

  import Ecto.Query

  @hour 3_600
  @reconcile [:tokengate, :metrics, :rollup_coverage_reconcile]

  # ---------------------------------------------------------------------
  # The second load of a stamped span counts nothing
  # ---------------------------------------------------------------------

  describe "a covered span" do
    test "reconciles and stamps on the first load, answers from the table on the second" do
      {from, to} = window()
      seed_hours(from, 0..3)
      {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # Negative control: the FIRST load really reconciles — the guard runs,
      # so the next assertion cannot pass vacuously.
      assert [_one] = collect(fn -> Rollup.finops_overview([from: from, to: to]) end)

      first = Rollup.finops_overview([from: from, to: to])
      assert first.overall.requests == 4

      stamps = span_stamps(from, to)
      assert length(stamps) == 4
      assert Enum.all?(stamps, &(&1.raw_count == &1.rollup_count))

      # Second load of the SAME span: every hour is stamped, so nothing
      # counts `request_logs` — no reconcile event at all.
      assert collect(fn -> Rollup.finops_overview([from: from, to: to]) end) == []
      assert Rollup.finops_overview([from: from, to: to]).overall == first.overall
      assert first.overall.requests == 4
    end
  end

  # ---------------------------------------------------------------------
  # A stamped disagreement answers false from the table
  # ---------------------------------------------------------------------

  describe "an interior discordant hour" do
    test "is stamped, answers false, and the second load recounts nothing" do
      {from, to} = window()
      seed_hours(from, 0..3)
      {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # Late-arriving row inside hour 1: the rollup cannot have it, so that
      # hour disagrees — same thing the old whole-span count caught.
      log!(at_hour(from, 1) |> DateTime.add(1800, :second), %{cost_usd: dec!("2.000000")})

      assert [_reconciled] = collect(fn -> Rollup.finops_overview([from: from, to: to]) end)

      # The disagreement is ON THE TABLE: hour 1 carries both counts.
      # (`diff/2`, not struct equality: the column is `utc_datetime_usec`, so
      # the stamp read back carries a different microsecond precision — the
      # same trap `StatsQueries.hour_key/1` exists for.)
      assert %{raw_count: 2, rollup_count: 1} =
               Enum.find(span_stamps(from, to), fn stamp ->
                 NaiveDateTime.diff(stamp.hour_utc, hour_key(at_hour(from, 1))) == 0
               end)

      # Falls back to the raw window (5 served rows, cost including the
      # late row) — the answer the old span count produced as well.
      result = Rollup.finops_overview([from: from, to: to])
      assert result.overall.requests == 5
      assert Decimal.to_string(result.overall.cost_usd) == "6.000000"
      assert result.overall == with_hybrid(false, fn -> Rollup.finops_overview([from: from, to: to]) end).overall

      # Second load: the verdict now comes from the stamp itself — no
      # reconciliation, still false.
      assert collect(fn -> Rollup.finops_overview([from: from, to: to]) end) == []
      assert Rollup.finops_overview([from: from, to: to]).overall == result.overall
    end
  end

  # ---------------------------------------------------------------------
  # Compensated drift: the span count passes, the per-hour verdict falls
  # ---------------------------------------------------------------------

  describe "compensated drift (+1 in one hour, -1 in another)" do
    test "passes the span total but falls back to the raw window" do
      {from, to} = window()
      hours = seed_hours(from, 0..3)
      {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # +1: a late row inside hour 0. -1: a raw row deleted after the
      # aggregation, in hour 2. The SPAN total still passes — the drift
      # cancels out — but the per-hour verdict catches each hour.
      log!(at_hour(from, 0) |> DateTime.add(1800, :second), %{cost_usd: dec!("1.000000")})
      Repo.delete!(Enum.at(hours, 2))

      raw_span =
        Repo.aggregate(
          from(rl in RequestLog,
            where: rl.inserted_at >= ^from and rl.inserted_at < ^to,
            select: count(rl.id)
          ),
          :count
        )

      rollup_span =
        Repo.one(
          from(m in RequestMetricsHourly,
            where: m.hour_utc >= ^from and m.hour_utc < ^to,
            select: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count)
          )
        )

      assert raw_span == rollup_span

      # Tamper a measure the reconciliation does not look at: if the guard
      # (wrongly) trusted the rollup, the answer would carry this +1.
      {1, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly, where: m.hour_utc == ^hour_key(at_hour(from, 1))),
          inc: [cost_micro: 1_000_000]
        )

      result = Rollup.finops_overview([from: from, to: to])
      raw = with_hybrid(false, fn -> Rollup.finops_overview([from: from, to: to]) end)

      # The per-hour verdict fell back to the raw window: the tampered hour
      # is invisible, and the raw edge (the late hour-0 row, inside the span)
      # IS counted — the rollup-backed answer would have dropped it.
      assert result.overall == raw.overall
      assert result.overall.requests == 4
      assert Decimal.to_string(result.overall.cost_usd) == "4.000000"
    end
  end

  # ---------------------------------------------------------------------
  # Pre-migration buckets: NULL FinOps dimensions force the raw path
  # ---------------------------------------------------------------------

  describe "buckets written before the FinOps dimensions existed" do
    test "with a NULL subject and service reconcile but still answer false" do
      {from, to} = window()
      seed_hours(from, 0..3)
      {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # Pre-20261205061633 shape: the counts reconcile (the stamps would pass),
      # but the buckets carry no subject kind and no service, so only the
      # dimension condition can catch them.
      Repo.update_all(
        from(m in RequestMetricsHourly, where: m.hour_utc >= ^from and m.hour_utc < ^to),
        set: [subject_type: nil, service_id: nil]
      )

      # Tamper a measure: if the guard trusted the rollup, this +1 would show.
      {1, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly, where: m.hour_utc == ^hour_key(at_hour(from, 1))),
          inc: [cost_micro: 1_000_000]
        )

      result = Rollup.finops_overview([from: from, to: to])
      raw = with_hybrid(false, fn -> Rollup.finops_overview([from: from, to: to]) end)

      assert result.overall == raw.overall
      assert Decimal.to_string(result.overall.cost_usd) == "4.000000"
    end
  end

  # ---------------------------------------------------------------------
  # Service scope: a discordant hour in ONE service (P4)
  # ---------------------------------------------------------------------

  describe "two services, a discordant hour in one of them" do
    test "the discordant service falls back to raw and the clean one stays rollup-backed" do
      {from, to} = window()
      service_1 = service("P4 Service One")
      service_2 = service("P4 Service Two")

      for hour <- 0..3 do
        service_log!(service_1, at_hour(from, hour), dec!("1.000000"))
        service_log!(service_2, at_hour(from, hour), dec!("1.000000"))
      end

      assert {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # A late row for service 2 inside hour 1: only ITS hour disagrees —
      # service 1's hours all reconcile.
      service_log!(service_2, at_hour(from, 1) |> DateTime.add(1800, :second), dec!("2.000000"))

      # Tamper a measure the reconciliation does not look at, in the CLEAN
      # service's rollup: if its guard (wrongly) fell back, the +1 would hide.
      {1, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly,
            where: m.hour_utc == ^hour_key(at_hour(from, 2)) and m.service_id == ^service_1.id
          ),
          inc: [cost_micro: 1_000_000]
        )

      raw =
        with_hybrid(false, fn ->
          Rollup.finops_overview(from: from, to: to, service_id: service_2.id)
        end)

      discordant = Rollup.finops_overview(from: from, to: to, service_id: service_2.id)

      # Service 2's window fell back to the raw logs: its stamp answers false
      # even though every OTHER service's hours square.
      assert discordant.overall == raw.overall
      assert discordant.overall.requests == 5
      assert Decimal.to_string(discordant.overall.cost_usd) == "6.000000"

      # Service 1's window answered from the rollup: the tamper shows.
      clean = Rollup.finops_overview(from: from, to: to, service_id: service_1.id)
      assert clean.overall.requests == 4
      assert Decimal.to_string(clean.overall.cost_usd) == "5.000000"
    end
  end

  # ---------------------------------------------------------------------
  # Invalidation: a rewritten rollup span drops the FinOps verdict (P5)
  # ---------------------------------------------------------------------

  describe "a rewritten rollup span" do
    test "drops the cached FinOps verdict, so the next load reconciles again" do
      Application.put_env(:tokengate, :stats_structural_cache, enabled: true)
      on_exit(fn -> Application.put_env(:tokengate, :stats_structural_cache, enabled: false) end)

      {from, to} = window()
      seed_hours(from, 0..3)
      assert {:ok, _} = aggregate!(from, to)
      enable_hybrid!()

      # First load: reconciles, caches the verdict, stamps the hours.
      assert [_first] = collect(fn -> Rollup.finops_overview([from: from, to: to]) end)
      assert length(span_stamps(from, to)) == 4

      # Second load: answers from the cached verdict — no reconciliation.
      assert collect(fn -> Rollup.finops_overview([from: from, to: to]) end) == []

      # The writer re-aggregates the span: forget/2 drops the stamps of the
      # range AND, with them, the FinOps verdict that claims about it.
      assert RollupWatermark.forget(from, to) >= 4
      assert span_stamps(from, to) == []

      # The next load cannot inherit the dead verdict: it reconciles again.
      assert [_reconciled] = collect(fn -> Rollup.finops_overview([from: from, to: to]) end)
      assert length(span_stamps(from, to)) == 4
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  # A window of four CLOSED hours, well behind the rollup worker's fresh tail.
  defp window do
    to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(to, -4 * @hour, :second), to}
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp at_hour(%DateTime{} = from, hour), do: DateTime.add(from, hour * @hour, :second)

  defp hour_key(%DateTime{} = dt),
    do: dt |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)

  # One served log per hour, cost 1.000000 each.
  defp seed_hours(from, range) do
    Enum.map(range, fn hour ->
      log!(at_hour(from, hour), %{cost_usd: dec!("1.000000")})
    end)
  end

  defp log!(inserted_at, attrs) do
    {:ok, log} =
      attrs
      |> Map.new()
      |> Map.put_new(:subject_type, "user")
      |> Map.put_new(:group_member_id, member().id)
      |> Map.put_new(:model_requested, "gpt-4")
      |> Map.put(:inserted_at, inserted_at)
      |> Logs.log_request()

    log
  end

  defp dec!(value), do: Decimal.new(value)

  # Every log in the test runs belongs to one member: the FinOps reads are
  # unscoped, so the guard reconciles over the whole window regardless.
  defp member do
    {:ok, group} =
      Tokengate.Accounts.create_group(%{
        name: "FinOps Guard Stamps #{System.unique_integer([:positive])}"
      })

    {:ok, user} =
      Tokengate.Accounts.register_user(%{
        email: "finops-stamps-#{System.unique_integer([:positive])}@example.com",
        name: "FinOps Stamps User",
        password: "ValidPassword123"
      })

    {:ok, member} = Tokengate.Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    member
  end

  defp service(name) do
    {:ok, service} =
      Tokengate.Accounts.create_service(%{
        name: "#{name} #{System.unique_integer([:positive])}"
      })

    service
  end

  # A service-scoped log: `subject_type: "service"` + `service_id`.
  defp service_log!(service, inserted_at, cost) do
    log!(inserted_at, %{subject_type: "service", service_id: service.id, cost_usd: cost})
  end

  defp aggregate!(from, to) do
    assert {:ok, _} = HourlyAggregate.aggregate_hours(from, to)
  end

  defp enable_hybrid! do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  defp with_hybrid(hybrid?, fun) do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: hybrid?)

    try do
      fun.()
    after
      Application.put_env(:tokengate, :stats_rollup, original)
    end
  end

  # The watermark rows of the span, whatever scope stamped them: inside these
  # tests only the FinOps guard writes stamps, so every row is a FinOps stamp.
  defp span_stamps(from, to) do
    Repo.all(
      from(w in RollupWatermark,
        where: w.hour_utc >= ^from and w.hour_utc < ^to,
        order_by: w.hour_utc
      )
    )
  end

  # Runs `fun` with a handler attached and returns the measurements+metadata of
  # every reconcile event it emitted.
  defp collect(fun) do
    parent = self()
    ref = make_ref()
    id = :"reconcile_#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @reconcile,
      fn _event, measurements, metadata, _config ->
        send(parent, {ref, Map.merge(measurements, metadata)})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    drain(ref, [])
  end

  defp drain(ref, acc) do
    receive do
      {^ref, event} -> drain(ref, [event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
