defmodule Tokengate.Metrics.TtftRollupParityTest do
  @moduledoc """
  Parity of the TTFT served by `StatsQueries.provider_metrics/2` against the
  raw `Logs.cost_summary/1` it replaces, now that the rollup carries the two
  additive TTFT measures (`ttft_count`, `ttft_ms_total`).

  * P4 — on a closed span whose buckets carry the measures, `provider_metrics/2`
    equals `cost_summary/1` field by field, `avg_ttft_ms` included: the mean
    over EVERY sample of the window, the classifier's own call included.
  * P5 — a bucket written before the columns existed (`ttft_count` NULL) makes
    `HourlyAggregate.ttft_populated?/2` answer `false` and the read falls back
    to the whole-window raw TTFT, never to a partial mean or a zero.

  The served half of the map keeps excluding `router_decision` rows (the
  rollup measures filter them out); the TTFT measures are the ONE exception.
  Both boundaries are pinned here.
  """

  # async: false — this test flips the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers
  alias Tokengate.Repo

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  # ---------------------------------------------------------------------
  # P4 — TTFT samples in the closed hours AND in the fresh tail: every
  # field equals Logs.cost_summary/1 over the same fixtures.
  # ---------------------------------------------------------------------

  test "TTFT from the rollup plus the raw edges matches cost_summary/1 field by field" do
    provider = provider_fixture()

    # Closed hour (served from the rollup) and fresh tail (raw on both reads).
    provider_log(provider.id, hours_ago(48),
      provider_cost_usd: "1.250000",
      latency_ms: 500,
      streaming: true,
      ttft_ms: 400
    )

    provider_log(provider.id, hours_ago(1),
      provider_cost_usd: "0.100000",
      latency_ms: 300,
      streaming: true,
      ttft_ms: 900
    )

    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

    opts = [from: hours_ago(72)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    reference = cost_summary(provider.id, opts)

    assert_parity(hybrid, reference)

    # One sample from the closed span, one from the tail: a read that only
    # saw the edges would publish 900.0, and one that only saw the rollup
    # would publish 400.0.
    assert hybrid.ttft_count == 2
    assert hybrid.avg_ttft_ms == 650.0
  end

  # ---------------------------------------------------------------------
  # P4, the load-bearing half: the closed span is answered from the two
  # rollup measures, not from the raw rows of that span.
  # ---------------------------------------------------------------------

  test "the closed span's TTFT measures are the ones served" do
    provider = provider_fixture()

    provider_log(provider.id, hours_ago(48),
      provider_cost_usd: "1.000000",
      streaming: true,
      ttft_ms: 400
    )

    provider_log(provider.id, hours_ago(1),
      provider_cost_usd: "0.100000",
      streaming: true,
      ttft_ms: 900
    )

    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

    # A measure that does NOT match the raw rows of its hour: only a read
    # that sums the rollup's `ttft_count`/`ttft_ms_total` can produce this
    # mean. (The two measures are the rollup's, written by the aggregation;
    # rewriting them here is the cheapest way to tell the two sources apart.)
    Repo.update_all(
      from(m in RequestMetricsHourly,
        where: m.provider_id == ^provider.id and m.hour_utc < ^hours_ago(3)
      ),
      set: [ttft_count: 1, ttft_ms_total: 9_999]
    )

    opts = [from: hours_ago(72)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    reference = cost_summary(provider.id, opts)

    assert hybrid.ttft_count == 2
    # (9_999 from the rollup + 900 from the tail) / 2 samples.
    assert hybrid.avg_ttft_ms == 5449.5

    # The raw reader still sees 400 and 900.
    assert reference.ttft_count == 2
    assert reference.avg_ttft_ms == 650.0
  end

  # ---------------------------------------------------------------------
  # P4 — the classifier's own billed call: served measures exclude it,
  # the TTFT measures count it, on both readers.
  # ---------------------------------------------------------------------

  test "a router_decision row carrying TTFT counts the same in both readers" do
    provider = provider_fixture()

    provider_log(provider.id, hours_ago(40), provider_cost_usd: "2.000000", latency_ms: 600)

    provider_log(provider.id, hours_ago(40),
      provider_cost_usd: "0.500000",
      prompt_tokens: 30,
      completion_tokens: 20,
      latency_ms: 100,
      streaming: true,
      ttft_ms: 50,
      request_type: "router_decision"
    )

    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

    opts = [from: hours_ago(72)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    reference = cost_summary(provider.id, opts)

    # Served counts keep leaving the decision out.
    assert hybrid.request_count == reference.request_count - 1

    # The TTFT mean does not: it is the mean over every sample the window
    # measured, exactly like the raw reader.
    assert hybrid.ttft_count == reference.ttft_count
    assert hybrid.ttft_count == 1
    assert hybrid.avg_ttft_ms == 50.0
    assert hybrid.avg_ttft_ms == reference.avg_ttft_ms
  end

  # ---------------------------------------------------------------------
  # P5 — a bucket older than the columns: the read falls back to the
  # whole-window raw TTFT instead of answering a partial mean or a zero.
  # ---------------------------------------------------------------------

  test "a pre-column bucket in the closed span falls back to the whole-window raw read" do
    provider = provider_fixture()

    provider_log(provider.id, hours_ago(48),
      provider_cost_usd: "1.250000",
      latency_ms: 500,
      streaming: true,
      ttft_ms: 400
    )

    provider_log(provider.id, hours_ago(1),
      provider_cost_usd: "0.100000",
      latency_ms: 300,
      streaming: true,
      ttft_ms: 900
    )

    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

    # A bucket written before the columns existed: NULL, not zero.
    Repo.update_all(
      from(m in RequestMetricsHourly,
        where: m.provider_id == ^provider.id and m.hour_utc < ^hours_ago(3)
      ),
      set: [ttft_count: nil, ttft_ms_total: nil]
    )

    span_from = StatsQueries.ceil_hour(hours_ago(72))
    span_to = hours_ago(3)

    refute HourlyAggregate.ttft_populated?(span_from, span_to)

    opts = [from: hours_ago(72)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    reference = cost_summary(provider.id, opts)

    # Not zero, not the tail alone: the whole window, both samples.
    assert hybrid.ttft_count == 2
    assert hybrid.avg_ttft_ms == 650.0
    assert_parity(hybrid, reference)

    # Re-aggregating the hour repairs the measures and the probe agrees.
    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))
    assert HourlyAggregate.ttft_populated?(span_from, span_to)
    assert StatsQueries.provider_metrics(provider.id, opts).avg_ttft_ms == 650.0
  end

  # ---------------------------------------------------------------------
  # P4 — the other edge: TTFT samples ONLY in the tail. The closed span
  # contributes zeros (not NULLs) and the mean is the tail's.
  # ---------------------------------------------------------------------

  test "a window whose TTFT samples sit only in the tail" do
    provider = provider_fixture()

    # Closed hour without a TTFT sample: its bucket is written with 0/0.
    provider_log(provider.id, hours_ago(30), provider_cost_usd: "0.750000", latency_ms: 700)

    provider_log(provider.id, hours_ago(1),
      provider_cost_usd: "0.100000",
      latency_ms: 300,
      streaming: true,
      ttft_ms: 900
    )

    {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

    span_from = StatsQueries.ceil_hour(hours_ago(72))
    span_to = hours_ago(3)

    assert HourlyAggregate.ttft_populated?(span_from, span_to)

    opts = [from: hours_ago(72)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    reference = cost_summary(provider.id, opts)

    assert_parity(hybrid, reference)
    assert hybrid.ttft_count == 1
    assert hybrid.avg_ttft_ms == 900.0
    assert reference.avg_ttft_ms == 900.0
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "ttft-parity-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp service_fixture do
    {:ok, service} =
      Accounts.create_service(%{name: "ttft-svc-#{System.unique_integer([:positive])}"})

    service
  end

  defp provider_log(provider_id, inserted_at, overrides) do
    service = service_fixture()

    attrs =
      %{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider_id,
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

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp cost_summary(provider_id, opts) do
    Logs.cost_summary(%{provider_id: provider_id, from: opts[:from], to: opts[:to]})
  end

  # Field-by-field equality over the whole map (Decimal money with
  # compare/2, floats and integers with ==): every key the raw reader
  # publishes must survive the hybrid split.
  defp assert_parity(hybrid, raw) do
    assert Map.keys(hybrid) |> Enum.sort() == Map.keys(raw) |> Enum.sort()

    for {key, raw_value} <- raw do
      hybrid_value = Map.fetch!(hybrid, key)

      case raw_value do
        %Decimal{} -> assert Decimal.compare(hybrid_value, raw_value) == :eq
        value -> assert hybrid_value == value
      end
    end
  end
end
