defmodule Tokengate.Logs.TotalSpendByServiceParityTest do
  @moduledoc """
  Parity between the hybrid windowed per-service spend read
  (`Logs.total_spend_by_service/1` with an explicit `:from`/`:to` window) and
  the raw GROUP BY over the same fixtures (precedent:
  `Tokengate.Metrics.RollupServiceBreakdownParityTest`).

  * P3 — with the rollup populated for the closed hours, the windowed hybrid
    read returns the same per-service totals as the raw reader, and the
    rollup half really answers the closed span (absolute values asserted).
  * P4 — without a window the read keeps answering from the durable counters
    when they are populated; the strong assertion (zero queries against
    `request_logs`) lives in `Tokengate.ConsumptionCountersTest` and runs in
    the same gate.
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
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
  # P3 — hybrid equals the raw GROUP BY over the same fixtures
  # ---------------------------------------------------------------------

  describe "with the rollup populated for the closed hours" do
    test "a windowed total_spend_by_service/1 matches the raw GROUP BY" do
      service_a = service_fixture("tsbs-parity-a")
      service_b = service_fixture("tsbs-parity-b")

      # Closed hours (served from the rollup) and the fresh tail (raw on
      # both reads). Six decimals at most: `provider_cost_usd` is
      # numeric(12,6), so the rollup's integer `cost_micro` sum is exact.
      service_log(service_a.id, hours_ago(48), provider_cost_usd: "1.250000")
      service_log(service_a.id, hours_ago(30), provider_cost_usd: "0.750000")
      service_log(service_b.id, hours_ago(47), provider_cost_usd: "2.000000")
      service_log(service_b.id, hours_ago(1), provider_cost_usd: "0.100000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = Logs.total_spend_by_service(opts)
      assert_parity(hybrid, raw_total_spend_by_service(opts))

      # Absolute values, not just parity: the hybrid really merged the
      # rollup half (closed hours) with the raw tail.
      assert Decimal.compare(hybrid[service_a.id], Decimal.new("2.000000")) == :eq
      assert Decimal.compare(hybrid[service_b.id], Decimal.new("2.100000")) == :eq

      # The hybrid path really ran: the coverage guard (only reached from
      # `service_spend_rollup_span/2`) reconciled the closed span and
      # stamped its hours — with the rollup counts matching the raw ones,
      # a stamp is a verified hour, so the rollup half supplied it.
      assert %Postgrex.Result{rows: [[n]]} =
               Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [
                 @guard_scope
               ])

      assert n > 0
    end

    test "an explicit :to bounds both halves to the same instants" do
      service = service_fixture("tsbs-parity-to")

      service_log(service.id, hours_ago(30), provider_cost_usd: "1.000000")
      # AFTER the window's end: neither half may count it.
      service_log(service.id, hours_ago(1), provider_cost_usd: "9.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), to: hours_ago(5)]
      hybrid = Logs.total_spend_by_service(opts)
      assert_parity(hybrid, raw_total_spend_by_service(opts))

      assert map_size(hybrid) == 1
      assert Decimal.compare(hybrid[service.id], Decimal.new("1.000000")) == :eq
    end

    test ":only_ids narrows both halves to the caller's subjects" do
      service_a = service_fixture("tsbs-parity-ids-a")
      service_b = service_fixture("tsbs-parity-ids-b")

      service_log(service_a.id, hours_ago(40), provider_cost_usd: "1.500000")
      service_log(service_b.id, hours_ago(40), provider_cost_usd: "4.000000")

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), only_ids: [service_a.id]]
      hybrid = Logs.total_spend_by_service(opts)
      assert_parity(hybrid, raw_total_spend_by_service(opts))

      assert Map.keys(hybrid) == [service_a.id]
      assert Decimal.compare(hybrid[service_a.id], Decimal.new("1.500000")) == :eq
    end

    test "without rollup buckets the guard refuses and the window stays raw" do
      service = service_fixture("tsbs-parity-noguard")

      service_log(service.id, hours_ago(96), provider_cost_usd: "3.000000")
      service_log(service.id, hours_ago(2), provider_cost_usd: "0.250000")
      # NO aggregate_hours: the closed span has no buckets, the guard's
      # reconciliation (raw n > rollup 0) must refuse it.

      opts = [from: hours_ago(120)]
      hybrid = Logs.total_spend_by_service(opts)

      # The fallback covers the closed hours too, not just the tail.
      assert Decimal.compare(hybrid[service.id], Decimal.new("3.250000")) == :eq
      assert_parity(hybrid, raw_total_spend_by_service(opts))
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
        latency_ms: 500,
        streaming: false,
        provider_cost_usd: Decimal.new("1.000000"),
        inserted_at: inserted_at
      }
      |> Map.merge(Map.new(overrides))
      |> Map.update!(:provider_cost_usd, fn
        %Decimal{} = cost -> cost
        cost when is_binary(cost) -> Decimal.new(cost)
      end)

    {:ok, _} = Logs.log_request(attrs)
    :ok
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  # The raw reference: the same reader with the hybrid switch off — that is
  # the raw GROUP BY the windowed numbers must not move from.
  defp raw_total_spend_by_service(opts) do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: false)

    try do
      Logs.total_spend_by_service(opts)
    after
      Application.put_env(:tokengate, :stats_rollup, original)
    end
  end

  # Exact same key set (a service that stops being published on one half
  # cannot hide), and every total compared with Decimal.compare so the
  # integer-micro rollup half and the numeric raw half agree on value.
  defp assert_parity(hybrid, raw) do
    assert Enum.sort(Map.keys(hybrid)) == Enum.sort(Map.keys(raw))

    for {service_id, cost} <- hybrid do
      assert Decimal.compare(cost, Map.fetch!(raw, service_id)) == :eq
    end
  end
end
