defmodule Tokengate.Metrics.RollupTailRefreshTest do
  @moduledoc """
  The periodic tail refresh of `request_metrics_hourly`.

  `RollupWorker.refresh_range/1` rewrites the last CLOSED bucket plus the OPEN
  one, so one tick no longer deletes and re-inserts four hours of buckets the
  readers already serve from the rollup. `aggregate_hours/3` publishes the
  `INSERT` tag as `rows_written` and can skip the watermark sweep for those
  hours — no reader can have stamped them.
  """

  use Tokengate.DataCase, async: true

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.RollupWorker
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Repo

  @hour 3_600

  test "refresh_range/1 covers the last closed bucket plus the open one" do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    {span_from, span_to} = RollupWorker.refresh_range(now)

    assert span_to == now
    assert span_from == now |> floor_hour() |> DateTime.add(-@hour, :second)

    # Two buckets at most — never the four the readers' cutoff made it.
    assert DateTime.diff(span_to, span_from, :second) in @hour..(2 * @hour)

    # The invariant: the writer never rewrites an hour the readers serve.
    assert DateTime.compare(span_from, Rollup.reader_tail_floor(now)) != :lt
  end

  test "rows_written is the INSERT tag, the same set the range ends up holding" do
    {_user, member} = user_and_member()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    for h <- 1..3, do: log(member, DateTime.add(now, -h * @hour, :second))

    span_from = now |> floor_hour() |> DateTime.add(-4 * @hour, :second)

    assert {:ok, rows} = HourlyAggregate.aggregate_hours(span_from, now)

    count =
      Repo.aggregate(
        Ecto.Query.from(m in RequestMetricsHourly,
          where: m.hour_utc >= ^span_from and m.hour_utc < ^now
        ),
        :count,
        :id
      )

    assert rows > 0
    assert rows == count
  end

  test "the cheap coverage probe answers the hour coverage/0 reports" do
    assert Rollup.newest_hour() == nil
    assert %{last_hour_utc: nil, buckets: 0} = Rollup.coverage()

    {_user, member} = user_and_member()
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    logged_at = DateTime.add(now, -@hour, :second)
    log(member, logged_at)

    span_from = now |> floor_hour() |> DateTime.add(-2 * @hour, :second)
    assert {:ok, _rows} = HourlyAggregate.aggregate_hours(span_from, now)

    assert Rollup.newest_hour() == Rollup.coverage().last_hour_utc
    assert Rollup.newest_hour() == floor_hour(logged_at)
  end

  test "the tail refresh can skip the watermark sweep its hours cannot need" do
    {span_from, span_to} = window()

    assert {:ok, _rows} = HourlyAggregate.aggregate_hours(span_from, span_to)
    assert StatsQueries.rollup_trusted?([from: span_from, to: span_to], span_from, span_to)
    assert stamps() == 4

    # Rewriting the SAME hours without the sweep leaves the stamps alone...
    assert {:ok, _rows} =
             HourlyAggregate.aggregate_hours(span_from, span_to, forget_watermarks: false)

    assert stamps() == 4

    # ...while the default (backfill / dimension repair) still drops them.
    assert {:ok, _rows} = HourlyAggregate.aggregate_hours(span_from, span_to)

    assert stamps() == 0
  end

  # Four CLOSED hours a day behind the tail, so they sit inside the reader span.
  defp window do
    span_to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(span_to, -4 * @hour, :second), span_to}
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp stamps, do: Repo.aggregate("rollup_watermarks", :count, :hour_utc)

  defp user_and_member do
    {:ok, group} =
      Accounts.create_group(%{name: "Tail Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "tail-#{System.unique_integer([:positive])}@example.com",
        name: "Tail User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {user, member}
  end

  defp log(member, inserted_at) do
    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("0.800000"),
        latency_ms: 500,
        inserted_at: inserted_at
      })
  end
end
