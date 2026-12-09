defmodule Tokengate.Metrics.RollupGuardWatermarkTest do
  @moduledoc """
  The hybrid reader's coverage guard, after the watermarks.

  Before: answering "does the rollup cover this closed span?" meant a
  `COUNT(id)` over the whole span of `request_logs` — 2.2M rows and ~500MB of
  buffers per verification on a 30-day window at production volume.

  Now: one `rollup_watermarks` row per `(scope, hour)` says that hour was
  reconciled. This suite pins the three properties that make the swap safe:
  a covered span is stamped hour by hour, an hour the rollup does not cover is
  never stamped, and a stamp for one scope never answers for another.
  """

  # async: false — shares the metrics tables with the rest of the suite.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Repo

  @hour 3_600

  # A window of four CLOSED hours, well behind the rollup worker's 3-hour fresh
  # tail, aligned to the hour as the guard requires.
  defp window do
    to = DateTime.utc_now() |> DateTime.add(-24 * @hour, :second) |> floor_hour()
    {DateTime.add(to, -4 * @hour, :second), to}
  end

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp at_hour(%DateTime{} = from, hour), do: DateTime.add(from, hour * @hour, :second)

  defp stamps do
    Repo.aggregate("rollup_watermarks", :count, :hour_utc)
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

  defp user_and_member do
    {:ok, group} =
      Accounts.create_group(%{name: "Guard Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "guard-#{System.unique_integer([:positive])}@example.com",
        name: "Guard User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {user, member}
  end

  test "a covered span is trusted and stamped one row per hour" do
    {from, to} = window()
    {_user, member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(from, hour))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)
    assert stamps() == 4

    # Each stamp carries the count it reconciled: a stamp of 0 == 0 would mean
    # the hour was never really compared.
    %{rows: [[raw_total, rollup_total]]} =
      Repo.query!("SELECT sum(raw_count), sum(rollup_count) FROM rollup_watermarks")

    assert Decimal.equal?(raw_total, 4)
    assert Decimal.equal?(rollup_total, 4)
  end

  test "the second read is answered by the watermarks, not by a recount" do
    {from, to} = window()
    {_user, member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(from, hour))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)

    # Borrar el crudo después de sellar demuestra que la segunda respuesta NO
    # vuelve a contar `request_logs`: si contara, el veredicto se caería.
    Repo.delete_all(from rl in Tokengate.Logs.RequestLog, where: rl.group_member_id == ^member.id)

    assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)
    assert stamps() == 4
  end

  test "an hour the rollup does not cover is stamped AS a mismatch and the span stays untrusted" do
    {from, to} = window()
    {_user, member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(from, hour))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    # Un log que llega DESPUÉS de agregar: el rollup de esa hora queda corto.
    log(member, at_hour(from, 1))

    refute StatsQueries.rollup_trusted?([from: from, to: to], from, to)

    # Las CUATRO horas quedan selladas — las tres que cuadran y la que no. El
    # sello de la mala guarda los DOS conteos, así que la próxima pregunta
    # contesta `false` desde `rollup_watermarks` sin volver a contar nada: sin
    # ese memo negativo, una sola hora rota re-escaneaba la ventana en cada
    # carga. Un sello con conteos distintos nunca se lee como "cubierta".
    assert stamps() == 4

    %{rows: [[mismatched]]} =
      Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE raw_count <> rollup_count")

    assert Decimal.equal?(mismatched, 1)
  end

  test "a scope's watermarks never vouch for another scope" do
    {from, to} = window()
    {user, member} = user_and_member()
    {_other_user, other_member} = user_and_member()

    for hour <- 0..3, do: log(member, at_hour(from, hour))
    log(other_member, at_hour(from, 0))
    {:ok, _} = HourlyAggregate.aggregate_hours(from, to)

    assert StatsQueries.rollup_trusted?([from: from, to: to], from, to)
    org_wide = stamps()

    assert StatsQueries.rollup_trusted?([from: from, to: to, user_ids: [user.id]], from, to)

    # El alcance filtrado tiene su propio juego de sellos.
    assert stamps() == org_wide + 4
  end
end
