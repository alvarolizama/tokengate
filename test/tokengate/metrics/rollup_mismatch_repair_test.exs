defmodule Tokengate.Metrics.RollupMismatchRepairTest do
  use Tokengate.DataCase, async: false

  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.RollupWatermark
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Repo

  setup do
    unique = System.unique_integer([:positive])

    {:ok, group} = Accounts.create_group(%{name: "mismatch-group-#{unique}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "mismatch-#{unique}@example.com",
        name: "Mismatch User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    %{member: member}
  end

  defp closed_hour(hours_ago) do
    DateTime.utc_now()
    |> DateTime.add(-hours_ago * 3600, :second)
    |> Map.replace!(:minute, 0)
    |> Map.replace!(:second, 0)
    |> Map.update!(:microsecond, fn _ -> {0, 0} end)
  end

  defp log(member, at) do
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "mismatch-model",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        cost_usd: Decimal.new("0.100000"),
        latency_ms: 100,
        inserted_at: at
      })

    :ok
  end

  defp mismatch_stamp(at, scope \\ "members=-|users=-|model=-|provider=-") do
    Repo.insert_all(
      "rollup_watermarks",
      [
        %{
          scope: scope,
          hour_utc: at,
          raw_count: 2,
          rollup_count: 1,
          verified_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing,
      conflict_target: [:scope, :hour_utc]
    )
  end

  test "backfill_gap heals a stamped interior mismatch and forgets the stamp", %{member: member} do
    hour = closed_hour(48)
    hour_next = DateTime.add(hour, 3600, :second)

    for i <- 1..5, do: log(member, DateTime.add(hour, i * 60, :second))
    {:ok, _} = HourlyAggregate.aggregate_hours(hour, hour_next)

    # Late rows arrive after the hour closed: raw now has 7, rollup still 5.
    for i <- 6..7, do: log(member, DateTime.add(hour, i * 60, :second))
    refute StatsQueries.rollup_trusted?([from: hour, to: hour_next], hour, hour_next)

    {:ok, result} = HourlyAggregate.backfill_gap()
    assert result.mismatch_hours >= 1

    assert Repo.aggregate(
             from(w in RollupWatermark,
               where: w.hour_utc >= ^hour and w.hour_utc < ^hour_next
             ),
             :count,
             :scope
           ) == 0

    assert StatsQueries.rollup_trusted?([from: hour, to: hour_next], hour, hour_next)
  end

  test "repair is bounded oldest-first and dedupes scopes", %{member: member} do
    h1 = closed_hour(50)
    h2 = closed_hour(49)

    for h <- [h1, h2] do
      log(member, DateTime.add(h, 60, :second))
      {:ok, _} = HourlyAggregate.aggregate_hours(h, DateTime.add(h, 3600, :second))
      mismatch_stamp(h)
      mismatch_stamp(h, "members=x|users=-|model=-|provider=-")
    end

    {:ok, %{hours: 1}} = HourlyAggregate.repair_mismatched_watermarks(mismatch_limit: 1)

    assert Repo.aggregate(
             from(w in RollupWatermark,
               where: w.raw_count != w.rollup_count and w.hour_utc == ^h1
             ),
             :count,
             :scope
           ) == 0

    assert Repo.aggregate(
             from(w in RollupWatermark,
               where: w.raw_count != w.rollup_count and w.hour_utc == ^h2
             ),
             :count,
             :scope
           ) > 0

    {:ok, %{hours: 1}} = HourlyAggregate.repair_mismatched_watermarks(mismatch_limit: 1)
    {:ok, %{hours: 0, rows: 0}} = HourlyAggregate.repair_mismatched_watermarks()
  end
end
