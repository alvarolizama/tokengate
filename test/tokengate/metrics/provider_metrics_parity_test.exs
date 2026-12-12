defmodule Tokengate.Metrics.ProviderMetricsParityTest do
  @moduledoc """
  Parity of the hybrid provider-detail read (`StatsQueries.provider_metrics/2`)
  against the raw `Logs.cost_summary/1` it replaces, over the same fixtures
  (precedent: `Tokengate.Metrics.RollupServiceBreakdownParityTest`).

  * P5 — cost, tokens, requests and latency of the provider come from the
    rollup (closed hours, behind the coverage guard) plus the raw edges, and
    every field equals `Logs.cost_summary/1` on the same window.
  * P6 — `avg_ttft_ms` is the mean over EVERY sample of the window: the
    closed span's two rollup measures (`ttft_count` / `ttft_ms_total`) plus
    the raw edges, averaged in one step (see
    `Tokengate.Metrics.TtftRollupParityTest` for that reader); `avg_tps` is
    served from the rollup's summed completion tokens and latency through the
    one shared formula (`Logs.compute_tps/2`), and its parity against the raw
    derivation is pinned here.

  The read answers SERVED traffic (the classifier's own billed call is not
  in the rollup's request_count/tokens/latency, so a decision-inclusive
  hybrid is impossible) — the last test pins that boundary explicitly.
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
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
  # P5 — every field equals Logs.cost_summary/1 over the same fixtures
  # ---------------------------------------------------------------------

  describe "with the rollup populated for the closed hours" do
    test "provider_metrics/2 matches cost_summary/1 field by field" do
      provider = provider_fixture()

      # Closed hours (served from the rollup) and the fresh tail (raw on
      # both reads). Latencies divide exactly so the rounded averages are
      # float-identical on both sides; TTFT samples sit in BOTH the closed
      # hours and the tail so only a whole-window raw average can match.
      provider_log(provider.id, hours_ago(48),
        provider_cost_usd: "1.250000",
        latency_ms: 500,
        streaming: true,
        ttft_ms: 400
      )

      provider_log(provider.id, hours_ago(30),
        provider_cost_usd: "0.750000",
        status_code: 500,
        latency_ms: 700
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
      assert_parity(hybrid, cost_summary(provider.id, opts))

      # P6, first half: the TTFT mean covers the WHOLE window, NOT the tail
      # alone. Mean of the closed-hour sample (400) and the tail sample
      # (900): a tail-only average would publish 900.0 instead.
      assert hybrid.avg_ttft_ms == 650.0

      # P6, second half: avg_tps comes from the rollup's summed completion
      # tokens and total latency through the shared formula.
      assert hybrid.avg_tps ==
               Logs.compute_tps(hybrid.total_completion_tokens, hybrid.total_latency_ms)

      # The hybrid path really ran: the coverage guard (only reached in the
      # hybrid branch of `summary/1`) reconciled the closed span and
      # stamped its hours.
      assert %Postgrex.Result{rows: [[n]]} =
               Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [
                 "members=-|users=-|model=-|provider=#{provider.id}"
               ])

      assert n > 0
    end

    test "an explicit :to bounds the served halves and the TTFT read alike" do
      provider = provider_fixture()

      provider_log(provider.id, hours_ago(30), provider_cost_usd: "1.000000", latency_ms: 800)
      # AFTER the window's end: neither the served halves nor the TTFT
      # overlay may count it.
      provider_log(provider.id, hours_ago(1),
        provider_cost_usd: "9.000000",
        streaming: true,
        ttft_ms: 5000
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72), to: hours_ago(5)]
      hybrid = StatsQueries.provider_metrics(provider.id, opts)
      assert_parity(hybrid, cost_summary(provider.id, opts))

      assert hybrid.request_count == 1
      assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("1.000000")) == :eq
    end
  end

  # ---------------------------------------------------------------------
  # P6 — without a trusted rollup everything falls back to raw, TTFT
  # included: the numbers do not move.
  # ---------------------------------------------------------------------

  test "when the guard does not trust the rollup the whole window answers raw" do
    provider = provider_fixture()

    provider_log(provider.id, hours_ago(96),
      provider_cost_usd: "3.000000",
      latency_ms: 600,
      streaming: true,
      ttft_ms: 200
    )

    provider_log(provider.id, hours_ago(2), provider_cost_usd: "0.250000", latency_ms: 400)
    # NO aggregate_hours: the closed span has no buckets, the guard's
    # reconciliation must refuse it and fall back to the raw window.

    opts = [from: hours_ago(120)]
    hybrid = StatsQueries.provider_metrics(provider.id, opts)
    assert_parity(hybrid, cost_summary(provider.id, opts))

    # The fallback covers the closed hours too, not just the tail — and the
    # TTFT overlay still sees the whole window (it always did).
    assert hybrid.request_count == 2
    assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("3.250000")) == :eq
    assert hybrid.avg_ttft_ms == 200.0
  end

  # ---------------------------------------------------------------------
  # Served semantics — the boundary the rollup forces, pinned so nobody
  # "fixes" it into a silent under-count later.
  # ---------------------------------------------------------------------

  test "the classifier's own billed call stays out of the served KPIs" do
    provider = provider_fixture()

    provider_log(provider.id, hours_ago(40), provider_cost_usd: "2.000000", latency_ms: 600)

    # The router decision: a real billed call (cost, tokens, latency, TTFT)
    # that today's cost_summary folds into every KPI but the rollup keeps in
    # its own measures (decision_count/decision_cost_micro) — no measure
    # keeps its tokens or latency, so the hybrid cannot reproduce it.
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

    # Served counts exclude the decision; the raw reference includes it.
    assert hybrid.request_count == reference.request_count - 1
    assert Decimal.compare(hybrid.total_cost_usd, Decimal.new("2.000000")) == :eq
    assert Decimal.compare(reference.total_cost_usd, Decimal.new("2.500000")) == :eq
    assert hybrid.total_prompt_tokens == reference.total_prompt_tokens - 30
    assert hybrid.total_completion_tokens == reference.total_completion_tokens - 20

    # avg_ttft_ms never moves: the TTFT measures count every sample of the
    # bucket, decisions included, so the decision's sample still counts on
    # both sides.
    assert hybrid.ttft_count == reference.ttft_count
    assert hybrid.avg_ttft_ms == reference.avg_ttft_ms
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "pm-parity-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp service_fixture do
    {:ok, service} =
      Accounts.create_service(%{name: "pm-svc-#{System.unique_integer([:positive])}"})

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
