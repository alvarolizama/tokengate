defmodule Tokengate.Metrics.RollupGuardMemoTest do
  @moduledoc """
  The coverage guard remembers what it already learned.

  Two things used to make a 30-day window fall back to the raw logs on every
  load, forever: a mismatching hour was never recorded (so the next ask
  reconciled it again) and one grouped pass covered the whole span between the
  earliest and the latest unverified hour (so two bad hours far apart made the
  scan cover everything in between).

  The probe is the `[:tokengate, :metrics, :rollup_coverage_reconcile]` event:
  it is emitted only when a reconciliation really runs, and it carries how many
  hours were looked at and how many grouped passes that took. A second load of
  the same span must emit nothing.
  """

  # async: false — flips the global :stats_rollup hybrid flag and shares tables.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.RollupWatermark
  alias Tokengate.Metrics.StatsQueries

  @hour 3_600
  @reconcile [:tokengate, :metrics, :rollup_coverage_reconcile]

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  test "a mismatching hour is remembered, so the second ask never reconciles" do
    {from, to} = window()
    {_user, member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(from, hour))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    # Un log que llega DESPUÉS de agregar: esa hora no reconcilia.
    log(member, at_hour(from, 1))

    events =
      collect(fn -> refute StatsQueries.rollup_trusted?([from: from, to: to], from, to) end)

    assert [%{hours: 4, scans: 1}] = events

    # Segunda carga del MISMO span: el sello con los dos conteos distintos ya
    # está escrito, así que no se vuelve a contar nada.
    assert collect(fn -> refute StatsQueries.rollup_trusted?([from: from, to: to], from, to) end) ==
             []
  end

  test "a rewritten range drops the verdict, so the next load reconciles again" do
    Application.put_env(:tokengate, :stats_structural_cache, enabled: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_structural_cache, enabled: false) end)

    {from, to} = window()
    {_user, member} = user_and_member()
    for hour <- 0..3, do: log(member, at_hour(from, hour))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    assert [_one] =
             collect(fn ->
               assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)
             end)

    # Cacheado: la segunda carga no reconcilia.
    assert collect(fn -> assert StatsQueries.rollup_trusted?([from: from, to: to], from, to) end) ==
             []

    # El escritor re-agrega una hora del span: el veredicto cacheado es una
    # afirmación sobre filas que cambiaron, así que se cae con el sello.
    RollupWatermark.forget(at_hour(from, 1), at_hour(from, 2))

    assert [_again] =
             collect(fn ->
               assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)
             end)
  end

  test "two unverified hours far apart are two scans, not one that spans them" do
    {from, to} = window()
    hour = fn n -> at_hour(from, n) end

    # Sin logs, cada hora cuadra 0 == 0. Sellar el sub-span del medio deja la
    # primera y la última sin verificar, y NO son contiguas.
    assert StatsQueries.rollup_trusted?([from: hour.(1), to: hour.(3)], hour.(1), hour.(3))

    events =
      collect(fn -> assert StatsQueries.rollup_trusted?([from: from, to: to], from, to) end)

    assert [%{hours: 2, scans: 2}] = events
  end

  # A window of four CLOSED hours, well behind the rollup worker's fresh tail.
  defp window do
    to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(to, -4 * @hour, :second), to}
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp at_hour(%DateTime{} = from, hour), do: DateTime.add(from, hour * @hour, :second)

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
      Accounts.create_group(%{name: "Memo Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "memo-#{System.unique_integer([:positive])}@example.com",
        name: "Memo User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {user, member}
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
