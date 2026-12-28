defmodule Tokengate.Metrics.GuardSingleFlightTest do
  @moduledoc """
  The coverage verdict is resolved through `DashboardCache.fetch_or_compute/3`,
  so concurrent viewers that miss the same (scope, closed span) reconcile it
  ONCE: the first one runs the grouped pass over `request_logs`, the rest wait
  for its answer instead of running the identical reconciliation.

  The probe is the `[:tokengate, :metrics, :rollup_coverage_reconcile]` event,
  emitted only when a reconciliation really runs.
  """

  # async: false — flips the global `:stats_structural_cache` switch and shares
  # the sandbox with the concurrent tasks.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries

  @hour 3_600
  @reconcile [:tokengate, :metrics, :rollup_coverage_reconcile]

  setup do
    previous_cache = Application.get_env(:tokengate, :stats_structural_cache, [])
    previous_hybrid = Application.get_env(:tokengate, :stats_rollup, [])

    Application.put_env(:tokengate, :stats_structural_cache, enabled: true)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    DashboardCache.invalidate_all()

    on_exit(fn ->
      Application.put_env(:tokengate, :stats_structural_cache, previous_cache)
      Application.put_env(:tokengate, :stats_rollup, previous_hybrid)
      DashboardCache.invalidate_all()
    end)

    :ok
  end

  test "five viewers missing the same span reconcile it once" do
    assert DashboardCache.available?()

    {span_from, span_to} = window()
    {_user, member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(span_from, hour))
    assert {:ok, _rows} = HourlyAggregate.aggregate_hours(span_from, span_to)

    events =
      collect(fn ->
        tasks =
          for _ <- 1..5 do
            Task.async(fn ->
              StatsQueries.rollup_trusted?([from: span_from, to: span_to], span_from, span_to)
            end)
          end

        assert Enum.all?(Task.await_many(tasks, 60_000))
      end)

    assert length(events) == 1
  end

  # A window of four CLOSED hours, well behind the rollup worker's fresh tail.
  defp window do
    span_to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(span_to, -4 * @hour, :second), span_to}
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp at_hour(%DateTime{} = base, hour), do: DateTime.add(base, hour * @hour, :second)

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

  defp user_and_member do
    {:ok, group} =
      Accounts.create_group(%{name: "Flight Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "flight-#{System.unique_integer([:positive])}@example.com",
        name: "Flight User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {user, member}
  end

  # Runs `fun` with a handler attached and returns every reconcile event it
  # emitted.
  defp collect(fun) do
    parent = self()
    ref = make_ref()
    id = :"single_flight_#{System.unique_integer([:positive])}"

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
