defmodule Tokengate.Metrics.RollupServiceBreakdownParityTest do
  @moduledoc """
  Parity between the hybrid per-service breakdown and the pure-raw reader
  over the same fixtures (precedent: `Tokengate.SpendRollupParityTest`).

  * P1 — with the rollup populated for the closed hours, `Rollup
    .breakdown_by_service/1` returns the same rows with the same values,
    field by field, as the raw reader.
  * P2 — when the coverage guard does not trust the rollup (no buckets
    aggregated at all, or an hour stamped as a mismatch in
    `rollup_watermarks`), the reader falls back to the raw path and the
    result does not change — including the closed-hour rows, never just the
    fresh tail.

  The raw reference is the same function with `:stats_rollup` hybrid off:
  that switch is exactly what the raw path is, so comparing the two runs of
  one function over the same fixtures pins "the numbers do not move".
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Repo

  @guard_scope "members=-|users=-|model=-|provider=-"

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  # ---------------------------------------------------------------------
  # P1 — hybrid equals raw when the guard trusts the rollup
  # ---------------------------------------------------------------------

  describe "with the rollup populated for the closed hours" do
    test "breakdown_by_service/1 matches the raw reader field by field" do
      service_a = service_fixture("svc-parity-a")
      service_b = service_fixture("svc-parity-b")

      # Closed hours (served from the rollup) and the fresh tail (raw on
      # both reads). Two services, several logs each, an error, a cache
      # read, and one log without latency so the averages carry a nil on
      # both halves.
      service_log(service_a.id, hours_ago(48),
        cost_usd: "1.250000",
        status_code: 200,
        cache_read_tokens: 40
      )

      service_log(service_a.id, hours_ago(30), cost_usd: "0.750000", status_code: 500)
      service_log(service_b.id, hours_ago(25), cost_usd: "2.000000", latency_ms: 900)
      service_log(service_b.id, hours_ago(2), cost_usd: "0.100000", latency_ms: nil)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      assert_parity(Rollup.breakdown_by_service(opts), raw_breakdown(opts), 2)

      # The hybrid path really ran: the coverage guard (only reached from
      # `service_rollup_span/3`) verified the closed span and stamped its
      # hours as matching.
      assert %Postgrex.Result{rows: [[n]]} =
               Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [
                 @guard_scope
               ])

      assert n > 0

      # The hybrid really is two-source: the rollup half alone answers the
      # closed span (same service ids with the same closed-hour totals).
      rollup_rows =
        Rollup.breakdown_by_service_from_rollup(
          from: floor_hour(hours_ago(72)),
          to: floor_hour(hours_ago(3))
        )

      assert Enum.any?(rollup_rows, &(&1.service_id == service_a.id))
      assert Enum.any?(rollup_rows, &(&1.service_id == service_b.id))
      assert Enum.sum(Enum.map(rollup_rows, & &1.request_count)) == 3
    end

    test "an explicit :to bounds both halves to the same instants" do
      service = service_fixture("svc-parity-to")

      service_log(service.id, hours_ago(30), cost_usd: "1.000000", latency_ms: 300)
      # AFTER the window's end: neither half may count it.
      service_log(service.id, hours_ago(1), cost_usd: "9.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), to: hours_ago(5)]
      assert_parity(Rollup.breakdown_by_service(opts), raw_breakdown(opts), 1)

      row = hd(Rollup.breakdown_by_service(opts))
      assert row.request_count == 1
      assert Decimal.compare(row.cost_usd, Decimal.new("1.000000")) == :eq
    end

    test "a window inside the fresh tail answers raw on both reads" do
      service = service_fixture("svc-parity-tail")
      service_log(service.id, hours_ago(1), cost_usd: "0.500000", latency_ms: 250)

      opts = [from: hours_ago(1)]
      assert_parity(Rollup.breakdown_by_service(opts), raw_breakdown(opts), 1)
    end
  end

  # ---------------------------------------------------------------------
  # P2 — the guard does not trust the rollup: raw fallback, same numbers
  # ---------------------------------------------------------------------

  describe "when the guard does not trust the rollup" do
    test "without rollup buckets it falls back to the whole window raw" do
      service = service_fixture("svc-parity-noguard")

      service_log(service.id, hours_ago(96), cost_usd: "3.000000", latency_ms: 600)
      service_log(service.id, hours_ago(2), cost_usd: "0.250000", latency_ms: 150)
      # NO aggregate_hours: the closed span has no buckets, the guard's
      # reconciliation (raw n > rollup 0) must refuse it.

      opts = [from: hours_ago(120)]
      hybrid = Rollup.breakdown_by_service(opts)

      # The fallback covers the closed hours too, not just the tail.
      assert [row] = hybrid
      assert row.request_count == 2
      assert Decimal.compare(row.cost_usd, Decimal.new("3.250000")) == :eq

      # The guard really ran and refused: it stamped the reconciled hours.
      assert %Postgrex.Result{rows: [[n]]} =
               Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [
                 @guard_scope
               ])

      assert n > 0

      assert_parity(hybrid, raw_breakdown(opts), 1)
    end

    test "an hour stamped as discordant forces the raw fallback" do
      service = service_fixture("svc-parity-stamp")

      service_log(service.id, hours_ago(96), cost_usd: "1.500000", latency_ms: 450)
      service_log(service.id, hours_ago(94), cost_usd: "0.500000", latency_ms: nil)
      service_log(service.id, hours_ago(2), cost_usd: "0.750000", latency_ms: 120)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(120), hours_ago(3))

      # Stamp the hour the service's first log falls in as a MISMATCH before
      # the read: the guard must trust stamps over its own reconciliation.
      stamp_discordant_hour(floor_hour(hours_ago(96)))

      opts = [from: hours_ago(120)]
      assert_parity(Rollup.breakdown_by_service(opts), raw_breakdown(opts), 1)

      # And the fallback is the whole window (closed hours included).
      assert hd(Rollup.breakdown_by_service(opts)).request_count == 3
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  defp service_fixture(name) do
    {:ok, service} =
      Accounts.create_service(%{name: "#{name}-#{System.unique_integer([:positive])}"})

    service
  end

  defp service_log(service_id, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "service",
        service_id: service_id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cache_read_tokens: 0,
        cache_creation_tokens: 0,
        cost_usd: Decimal.new("1.000000"),
        latency_ms: 500,
        streaming: false,
        inserted_at: inserted_at
      }
      |> Map.merge(Map.new(overrides))
      |> Map.update!(:cost_usd, fn
        %Decimal{} = cost -> cost
        cost when is_binary(cost) -> Decimal.new(cost)
      end)

    {:ok, _} = Logs.log_request(attrs)
    :ok
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp floor_hour(dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  # The raw reference: the same reader with the hybrid switch off — that is
  # the raw path the numbers must not move from.
  defp raw_breakdown(opts) do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: false)

    try do
      Rollup.breakdown_by_service(opts)
    after
      Application.put_env(:tokengate, :stats_rollup, original)
    end
  end

  defp stamp_discordant_hour(hour_utc) do
    assert {1, nil} =
             Repo.insert_all(
               "rollup_watermarks",
               [
                 %{
                   scope: @guard_scope,
                   hour_utc: hour_utc,
                   raw_count: 7,
                   rollup_count: 0,
                   verified_at: DateTime.utc_now()
                 }
               ],
               on_conflict: :nothing,
               conflict_target: [:scope, :hour_utc]
             )
  end

  # Field-by-field equality (Decimal money compared with compare/2 == :eq,
  # like the precedent), plus the exact same key set so a key that stops
  # being published on one half cannot hide.
  defp assert_parity(hybrid, raw, expected_services) do
    assert length(hybrid) == expected_services
    assert length(raw) == expected_services

    by_id = fn rows -> Enum.sort_by(rows, & &1.service_id) end

    for {h, r} <- Enum.zip(by_id.(hybrid), by_id.(raw)) do
      assert Map.keys(h) |> Enum.sort() == Map.keys(r) |> Enum.sort()

      assert h.service_id == r.service_id
      assert h.service_name == r.service_name
      assert h.request_count == r.request_count
      assert h.error_count == r.error_count
      assert Decimal.compare(h.cost_usd, r.cost_usd) == :eq
      assert h.prompt_tokens == r.prompt_tokens
      assert h.completion_tokens == r.completion_tokens
      assert h.cache_read_tokens == r.cache_read_tokens
      assert h.cache_creation_tokens == r.cache_creation_tokens
      assert h.avg_tps == r.avg_tps
      assert h.avg_latency_ms == r.avg_latency_ms
    end
  end
end
