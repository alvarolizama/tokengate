defmodule Tokengate.Metrics.ActivityBundleCoverageTest do
  @moduledoc """
  The rollup-coverage verdict of a period bundle is resolved ONCE per span.

  Before this, `Period.totals/1` asked the guard for the current window and for
  the previous one, `Series.fetch_period/1` asked again for both, and every
  consumer breakdown asked for its own — five or more asks per load, each of
  them able to fall back to reconciling the whole span against `request_logs`.

  The probe is the telemetry the guard emits: one `asked: true` per real
  reconciliation and one `asked: false` per section that read the bundle's
  answer. A 30-day bundle must emit exactly two `asked: true`.
  """

  # async: false — flips the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods

  @event [:tokengate, :metrics, :rollup_coverage]

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  test "a 30d bundle asks the guard once per span, not once per section" do
    %{from: from, to: to} = Periods.period_bounds("30d", "Etc/UTC")

    events = collect(fn -> Activity.period_with_previous_series(from: from, to: to) end)

    asks = Enum.filter(events, &(&1.asked == true))
    reused = Enum.filter(events, &(&1.asked == false))

    # Current window + previous window: exactly two reconciliations.
    assert length(asks) == 2
    # ...and every section that asked the same span read that answer.
    assert reused != []
  end

  test "a bundle without the previous series also resolves two spans once" do
    %{from: from, to: to} = Periods.period_bounds("30d", "Etc/UTC")

    events = collect(fn -> Activity.period(from: from, to: to) end)

    assert Enum.count(events, &(&1.asked == true)) == 2
    assert Enum.any?(events, &(&1.asked == false))
  end

  test "a verdict resolved for one span never answers a different one" do
    %{from: from, to: to} = Periods.period_bounds("30d", "Etc/UTC")
    opts = [from: from, to: to]

    coverage = StatsQueries.resolve_coverage(opts, [{from, to}])
    assert map_size(coverage) == 1

    [{span_from, span_to}] = Map.keys(coverage)

    events =
      collect(fn ->
        # Same window, so the span matches: the bundle's verdict answers.
        assert StatsQueries.rollup_trusted?(
                 Keyword.put(opts, :coverage, coverage),
                 span_from,
                 span_to
               )

        # A wider span is a different question and must be asked.
        StatsQueries.rollup_trusted?(
          Keyword.put(opts, :coverage, coverage),
          DateTime.add(span_from, -3600, :second),
          span_to
        )
      end)

    # Resolved first (the span matches), asked afterwards (a different span).
    assert Enum.map(events, & &1.asked) == [false, true]
  end

  # Attaches a handler for the coverage event for the duration of `fun` and
  # returns the metadata of every event it emitted.
  defp collect(fun) do
    parent = self()
    ref = make_ref()
    id = :"coverage_#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      @event,
      fn _event, _measurements, metadata, _config ->
        send(parent, {ref, metadata})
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
      {^ref, metadata} -> drain(ref, [metadata | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
