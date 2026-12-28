defmodule Tokengate.Metrics.SubjectCubeSharedTest do
  @moduledoc """
  The org-wide cube of a span is shared by every subject that reads it.

  `Activity.Subject.for_subject/2` aggregates the whole window (grouped by
  subject_type / user_id / service_id / model_id) to derive `instance`, the
  peers, the models and the position, and every one of those is a pivot of
  those rows cut in memory. Keying that read by SPAN instead of by subject is
  what keeps N subject pages of the same window from running N org-wide
  aggregates.

  The rules these tests pin:

    * one cube answers every subject of the same span — the second reader gets
      the rows the first one left, not a second statement;
    * a different span never inherits another span's rows, so the numbers keep
      matching what the instance reader (`Period.totals/1`) reports.
  """

  # async: false — shares the database with the rest of the metrics suite.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Period
  alias Tokengate.Metrics.DashboardCache

  @hour 3_600

  test "one org-wide cube serves every subject of the same window" do
    {a_member, a_user} = user_with_member()
    {b_member, b_user} = user_with_member()
    {from, to} = window()

    log(a_member, at(from, 5), cost_usd: "3.000000")
    log(b_member, at(from, 6), cost_usd: "1.000000")

    a = Activity.for_subject({:user, a_user.id}, from: from, to: to)

    assert a.totals.requests == 1
    assert Decimal.equal?(a.totals.cost_usd, Decimal.new("3.000000"))
    assert a.position.instance.requests == 2
    assert a.position.rank_cost == {1, 2}

    # A row written into the SAME span after that read. The cube is keyed by
    # span and never by subject, so the second subject reads the rows the
    # FIRST subject left: the instance it reports does not grow and no new
    # org-wide statement runs.
    log(b_member, at(from, 7), cost_usd: "5.000000")

    b = Activity.for_subject({:user, b_user.id}, from: from, to: to)

    assert b.totals.requests == 1
    assert Decimal.equal?(b.totals.cost_usd, Decimal.new("1.000000"))
    assert b.position.instance.requests == 2
    assert b.position.instance.requests == a.position.instance.requests
    assert b.position.rank_cost == {2, 2}

    # The entry that answers them is the shared cube of the span.
    assert DashboardCache.invalidate_matching(&match?({:subject_cube, _kind, _from, _to}, &1)) >=
             1
  end

  test "a span of its own computes its own cube and keeps the instance numbers" do
    {a_member, a_user} = user_with_member()
    {b_member, b_user} = user_with_member()
    {from, to} = window()

    log(a_member, at(from, 5), cost_usd: "3.000000")
    log(b_member, at(from, 6), cost_usd: "1.000000")

    _wide = Activity.for_subject({:user, a_user.id}, from: from, to: to)

    # The narrower span was never read, so nothing of the wide entry answers
    # it: every row of THIS window is read, including the one written after
    # the wide read.
    narrow_to = DateTime.add(to, -24 * @hour, :second)
    log(b_member, at(from, 7), cost_usd: "5.000000")

    narrow = Activity.for_subject({:user, b_user.id}, from: from, to: narrow_to)
    instance = Period.totals(from: from, to: narrow_to)

    assert narrow.totals.requests == 2
    assert Decimal.equal?(narrow.totals.cost_usd, Decimal.new("6.000000"))

    # Parity with the instance reader of the same window.
    assert narrow.position.instance.requests == instance.totals.requests
    assert Decimal.equal?(narrow.position.instance.cost_usd, instance.totals.cost_usd)
    assert narrow.position.rank_cost == {1, 2}
  end

  # -------------------------------------------------------------------------
  # Fixtures (the same shape `activity_subject_test.exs` uses)
  # -------------------------------------------------------------------------

  defp window do
    base = floor_to_hour(DateTime.utc_now())
    {DateTime.add(base, -48 * @hour, :second), base}
  end

  defp at(from, hours), do: DateTime.add(from, hours * @hour + 60, :second)

  defp log(member, inserted_at, overrides) do
    attrs =
      %{
        group_member_id: member.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("0.800000"),
        latency_ms: 500
      }
      |> Map.merge(Map.new(overrides, fn {key, value} -> {key, cast(key, value)} end))
      |> Map.put(:inserted_at, inserted_at)

    {:ok, _log} = Logs.log_request(attrs)
  end

  defp cast(:cost_usd, value) when is_binary(value), do: Decimal.new(value)
  defp cast(_key, value), do: value

  defp user_with_member do
    {:ok, group} =
      Accounts.create_group(%{name: "Cube Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "cube-#{System.unique_integer([:positive])}@example.com",
        name: "Cube User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user}
  end

  defp floor_to_hour(%DateTime{} = dt),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}
end
