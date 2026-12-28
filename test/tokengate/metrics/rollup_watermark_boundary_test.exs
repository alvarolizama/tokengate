defmodule Tokengate.Metrics.RollupWatermarkBoundaryTest do
  @moduledoc """
  The boundary between the rollup WRITER and the rollup READERS.

  The readers serve the hourly rollup strictly before `Rollup.reader_tail_floor/1`;
  the worker's tail refresh re-aggregates INSIDE that unserved tail (the last
  closed bucket plus the open one). The two halves are adjacent but must never
  overlap, because `RollupWatermark.forget/2` drops the coverage stamp of every
  hour the writer touches — and a stamp that disappears is a span that has to be
  reconciled against `request_logs` again.

  Both sides used to carry their own `3` in different modules and agreed only by
  arithmetic coincidence. These cases pin the invariant and show the damage when
  it breaks.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.RollupWorker
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Repo

  @hour 3_600

  test "the writer's refresh stops short of the span the readers serve" do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    {from, to} = RollupWorker.refresh_range(now)

    assert to == now

    # The LAST CLOSED bucket plus the OPEN one: two buckets, not the four the
    # readers' cutoff used to make one tick rewrite.
    assert from == now |> floor_hour() |> DateTime.add(-@hour, :second)
    assert DateTime.diff(to, from, :second) in @hour..(2 * @hour)

    # Invariant: the writer must never rewrite an hour the readers serve from
    # the rollup, so `from` can never fall below the readers' cutoff.
    assert DateTime.compare(from, Rollup.reader_tail_floor(now)) != :lt

    # The readers' cutoff is still the SAME definition the writer floors at.
    assert StatsQueries.rollup_bound(nil) == Rollup.reader_tail_floor()
  end

  test "a tail refresh leaves the stamps of the span the readers serve untouched" do
    {from, _to} = window()
    assert StatsQueries.rollup_trusted?([from: from, to: span_to(from)], from, span_to(from))
    assert stamps() == 4

    # The worker's own refresh range: the last closed bucket plus the open
    # one, none of them inside the closed span that was just stamped.
    {refresh_from, refresh_to} = RollupWorker.refresh_range(DateTime.utc_now())
    {:ok, _rows} = HourlyAggregate.aggregate_hours(refresh_from, refresh_to)

    assert stamps() == 4
  end

  test "moving the cutoff INTO the span is what destroys the stamps" do
    {from, _to} = window()
    {:ok, _} = HourlyAggregate.aggregate_hours(from, span_to(from))
    assert StatsQueries.rollup_trusted?([from: from, to: span_to(from)], from, span_to(from))
    assert stamps() == 4

    # A writer whose cutoff drifted inside the reader span re-aggregates those
    # hours and forgets their stamps: the next load pays a full reconciliation.
    # This is the regression the shared definition prevents.
    {:ok, _} = HourlyAggregate.aggregate_hours(from, span_to(from))

    assert stamps() == 0
  end

  # Four CLOSED hours, a day behind the tail so they sit inside the reader span.
  defp window do
    to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(to, -4 * @hour, :second), to}
  end

  defp span_to(%DateTime{} = from), do: DateTime.add(from, 4 * @hour, :second)

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp stamps, do: Repo.aggregate("rollup_watermarks", :count, :hour_utc)
end
