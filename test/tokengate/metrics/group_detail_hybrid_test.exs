defmodule Tokengate.Metrics.GroupDetailHybridTest do
  @moduledoc """
  Parity of the limit-profile detail readers of `/stats` — the per-member and
  per-model breakdowns — against the raw `Tokengate.Metrics.Rollup` readers that
  receive a `group_id`, over the same fixtures (precedent:
  `Tokengate.Metrics.ModelDetailHybridTest`).

  The hybrid read does NOT accept a profile: `StatsQueries` has no `group_id`
  scope, so `StatsLive.group_detail_tasks/4` translates the profile to its LIVE
  memberships (`Accounts.list_member_ids_for_group/1`) — the same population the
  raw readers resolve through their `INNER JOIN` onto `group_members` — and
  hands those ids as `:member_ids`. These tests pin that translation:

  * the closed hours served from the rollup plus the raw edges equal the raw
    reader that receives `group_id`, FIELD BY FIELD, with rows in closed hours
    AND in the fresh tail;
  * a second membership of the same profile counts on both sides, and a
    membership of ANOTHER profile never leaks into the first profile's rows;
  * a rotated membership (the log lost its `group_member_id`) belongs to no
    profile on either side;
  * without a trusted rollup the guard refuses and the WHOLE window answers the
    raw reader.
  """

  # async: false — these tests flip the global :stats_rollup hybrid flag.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers
  alias Tokengate.Repo

  # The generic hybrid merge (`StatsQueries.sum_row/2`) publishes the
  # cost-coverage cubos plus the latency/error measures ON TOP of the raw
  # reader's keys on the rows it actually merges (a row that lives in ONE arm
  # only comes through untouched). Every consumer reads those cubos with
  # `Map.get/3`, so the hybrid row is the raw row plus at most these keys —
  # everything `Rollup.breakdown_by_member/2` publishes must be present and
  # equal, never a missing field.
  @merge_only_keys [
    :error_count,
    :total_latency_ms,
    :cache_creation_tokens,
    :billable_request_count,
    :zero_cost_request_count,
    :unpriced_request_count,
    :billable_prompt_tokens,
    :billable_completion_tokens,
    :zero_cost_prompt_tokens,
    :zero_cost_completion_tokens,
    :unpriced_prompt_tokens,
    :unpriced_completion_tokens
  ]

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)

    unique = System.unique_integer([:positive])

    {:ok, model} =
      Providers.create_model(%{"name" => "gd-parity-#{unique}", "context_window" => 128_000})

    {member, user, group} = member_fixture("a")
    {partner, partner_user, _group} = same_profile_fixture(group, "b")
    {other_member, other_user, other_group} = member_fixture("other")

    %{
      model: model,
      member: member,
      user: user,
      group: group,
      partner: partner,
      partner_user: partner_user,
      other_member: other_member,
      other_user: other_user,
      other_group: other_group,
      provider: provider_fixture("a")
    }
  end

  describe "with the rollup populated for the closed hours" do
    test "breakdown_by_member/2 with the profile's memberships matches the raw reader", ctx do
      # The window's own start, a closed hour, a second membership of the SAME
      # profile in its own closed hour, the fresh tail, and a membership of
      # ANOTHER profile whose rows must never reach this profile.
      log(ctx, hours_ago(72), provider_cost_usd: "0.010000", latency_ms: 10)

      log(ctx, hour_ago(48, 15),
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.250000",
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 250
      )

      log(ctx, hour_ago(30, 20),
        group_member_id: ctx.partner.id,
        user_id: ctx.partner_user.id,
        provider_cost_usd: "0.750000",
        latency_ms: 300
      )

      log(ctx, hour_ago(30, 40),
        group_member_id: ctx.other_member.id,
        user_id: ctx.other_user.id,
        provider_cost_usd: "9.000000",
        latency_ms: 900
      )

      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      member_ids = member_ids(ctx.group)

      hybrid = StatsQueries.breakdown_by_member(nil, Keyword.put(opts, :member_ids, member_ids))
      raw = Rollup.breakdown_by_member(ctx.group.id, opts)

      assert_parity(hybrid, raw, &{&1.group_member_id, &1.user_id}, @merge_only_keys)

      # Same row shape as the raw reader: the latency sum the merge needs to
      # re-derive `avg_tps` is internal to the hybrid and never reaches a row.
      assert Enum.map(hybrid, &Enum.sort(Map.keys(&1))) ==
               Enum.map(raw, &Enum.sort(Map.keys(&1)))

      # Both memberships of the profile answer; every row of the first member
      # (the window's start, two closed hours and the fresh tail) sums into ONE
      # row, and the other profile's spend is nowhere.
      assert Enum.sort(Enum.map(hybrid, & &1.request_count)) == [1, 4]
      assert Enum.all?(hybrid, &(&1.group_name == ctx.group.name))
      refute Enum.any?(hybrid, &(&1.group_member_id == ctx.other_member.id))

      assert Decimal.compare(total_cost(hybrid), Decimal.new("2.360000")) == :eq
      assert_trusted(member_scope(member_ids))
    end

    test "breakdown_by_model/2 with the profile's memberships matches the raw reader", ctx do
      log(ctx, hours_ago(72), provider_cost_usd: "0.010000", latency_ms: 10)

      log(ctx, hour_ago(48, 15),
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      log(ctx, hour_ago(30, 20),
        group_member_id: ctx.partner.id,
        user_id: ctx.partner_user.id,
        provider_cost_usd: "0.750000",
        latency_ms: 300
      )

      log(ctx, hour_ago(30, 40),
        group_member_id: ctx.other_member.id,
        user_id: ctx.other_user.id,
        provider_cost_usd: "9.000000",
        latency_ms: 900
      )

      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      member_ids = member_ids(ctx.group)

      hybrid = StatsQueries.breakdown_by_model(nil, Keyword.put(opts, :member_ids, member_ids))
      raw = Rollup.breakdown_by_model(ctx.group.id, opts)

      assert_parity(hybrid, raw, & &1.model_id)

      assert [row] = hybrid
      assert row.request_count == 4
      assert Decimal.compare(row.cost_usd, Decimal.new("2.110000")) == :eq
      assert_trusted(member_scope(member_ids))
    end

    test "a rotated membership belongs to no profile on either side", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "1.250000", latency_ms: 500)

      # A third membership that logs and is then let go: `request_logs` nulls
      # its `group_member_id` (the FK is `ON DELETE SET NULL`), so the spend
      # stays under the user in `breakdown_by_user/1` but no profile owns it.
      {rotated, rotated_user, _group} = same_profile_fixture(ctx.group, "rotated")

      log(ctx, hour_ago(48, 20),
        provider_cost_usd: "3.000000",
        latency_ms: 100,
        group_member_id: rotated.id,
        user_id: rotated_user.id
      )

      {:ok, _} = Accounts.delete_group_member(rotated)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      member_ids = member_ids(ctx.group)
      member_opts = Keyword.put(opts, :member_ids, member_ids)

      refute rotated.id in member_ids

      assert_parity(
        StatsQueries.breakdown_by_member(nil, member_opts),
        Rollup.breakdown_by_member(ctx.group.id, opts),
        &{&1.group_member_id, &1.user_id},
        @merge_only_keys
      )

      assert_parity(
        StatsQueries.breakdown_by_model(nil, member_opts),
        Rollup.breakdown_by_model(ctx.group.id, opts),
        & &1.model_id
      )

      assert Decimal.compare(
               total_cost(StatsQueries.breakdown_by_member(nil, member_opts)),
               Decimal.new("1.250000")
             ) == :eq
    end
  end

  describe "without a trusted rollup" do
    test "the guard refuses and both readers answer the raw window", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      log(ctx, hour_ago(54, 40), provider_cost_usd: "1.500000", latency_ms: 300)
      log(ctx, minutes_ago(30), provider_cost_usd: "0.250000", latency_ms: 400)

      # NO aggregate_hours: the closed span has no buckets at all.
      opts = [from: hours_ago(72)]
      member_ids = member_ids(ctx.group)
      member_opts = Keyword.put(opts, :member_ids, member_ids)

      hybrid = StatsQueries.breakdown_by_member(nil, member_opts)

      assert_parity(
        hybrid,
        Rollup.breakdown_by_member(ctx.group.id, opts),
        &{&1.group_member_id, &1.user_id}
      )

      assert Enum.sum(Enum.map(hybrid, & &1.request_count)) == 3

      assert_parity(
        StatsQueries.breakdown_by_model(nil, member_opts),
        Rollup.breakdown_by_model(ctx.group.id, opts),
        & &1.model_id
      )

      # The fallback covers the closed hours, and the reason is on the stamps.
      assert Decimal.compare(total_cost(hybrid), Decimal.new("4.750000")) == :eq
      assert mismatched_stamps(member_scope(member_ids)) > 0
    end

    test "with the hybrid flag off the readers are the raw readers", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      Application.put_env(:tokengate, :stats_rollup, hybrid: false)

      opts = [from: hours_ago(72)]
      member_opts = Keyword.put(opts, :member_ids, member_ids(ctx.group))

      assert StatsQueries.breakdown_by_member(nil, member_opts) ==
               Rollup.breakdown_by_member(ctx.group.id, opts)

      assert StatsQueries.breakdown_by_model(nil, member_opts) ==
               Rollup.breakdown_by_model(ctx.group.id, opts)
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp provider_fixture(tag) do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "gd-provider-#{tag}-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp user_fixture(tag) do
    {:ok, user} =
      Accounts.register_user(%{
        email: "gd-#{tag}-#{System.unique_integer([:positive])}@example.com",
        name: "GD User #{tag}",
        password: "ValidPassword123"
      })

    user
  end

  defp member_fixture(tag) do
    {:ok, group} =
      Accounts.create_group(%{name: "GD Group #{tag} #{System.unique_integer([:positive])}"})

    user = user_fixture(tag)
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user, group}
  end

  # A SECOND membership of an existing profile (another user, same group).
  defp same_profile_fixture(group, tag) do
    user = user_fixture(tag)
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user, group}
  end

  # The rows the profile is made of: the ids of its LIVE memberships, exactly
  # what `StatsLive.group_detail_tasks/4` hands to the hybrid readers.
  defp member_ids(group), do: Accounts.list_member_ids_for_group(group.id)

  defp log(ctx, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "user",
        group_member_id: ctx.member.id,
        user_id: ctx.user.id,
        model_id: ctx.model.id,
        provider_id: ctx.provider.id,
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

  # `h` whole hours ago, at the given minute of that hour.
  defp hour_ago(h, minute) do
    DateTime.utc_now()
    |> DateTime.add(-h * 3600, :second)
    |> Map.put(:minute, minute)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 0})
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp minutes_ago(m),
    do: DateTime.add(DateTime.utc_now(), -m * 60, :second) |> DateTime.truncate(:second)

  # The guard's own scope string for a member-scoped read: sorted ids.
  defp member_scope(ids) do
    "members=" <>
      (ids |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(",")) <>
      "|users=-|model=-|provider=-"
  end

  # Field by field: same identities, same keys, and every value equal — the
  # cost as a Decimal STRUCT (the six-decimal shape must not move either).
  defp assert_parity(hybrid, raw, identity, merge_only_keys \\ []) do
    assert Enum.map(hybrid, identity) |> Enum.sort() == Enum.map(raw, identity) |> Enum.sort()

    hybrid
    |> Enum.sort_by(identity)
    |> Enum.zip(Enum.sort_by(raw, identity))
    |> Enum.each(fn {h, r} ->
      missing_keys = Map.keys(r) -- Map.keys(h)
      extra_keys = (Map.keys(h) -- Map.keys(r)) -- merge_only_keys

      assert missing_keys == [],
             "raw keys missing from the hybrid row: #{inspect(missing_keys)}"

      assert extra_keys == [],
             "hybrid row publishes keys the raw reader does not: #{inspect(extra_keys)}"

      Enum.each(r, fn {key, value} ->
        assert same_value?(h[key], value),
               "field #{inspect(key)} differs: hybrid=#{inspect(h[key])} raw=#{inspect(value)}"
      end)
    end)
  end

  # Money by VALUE, everything else by identity. The generic merge re-scales the
  # cost it merges (`Decimal.round/2` to the six decimals of the raw
  # `numeric(12,6)` sum), but a row that lives in ONE arm only comes through
  # untouched — and the rollup stores integer micro-USD, so that row reads
  # `1.25` where the raw reader reads `1.250000`. Same number, same rendering
  # (`Stats.money/1` goes through `Decimal.to_float/1`); the parity this reader
  # owes is the VALUE, pinning the struct exponent here would pin an artifact of
  # which arm happened to answer.
  defp same_value?(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b) == :eq
  defp same_value?(a, b), do: a == b

  defp total_cost(rows),
    do: Enum.reduce(rows, Decimal.new(0), &Decimal.add(&1.cost_usd, &2))

  # The evidence the hybrid path RAN and was TRUSTED for the closed span: the
  # guard reconciled every hour under the member scope and agreed on all of
  # them, so the rollup half answered instead of the full-window fallback.
  defp assert_trusted(scope) do
    assert %Postgrex.Result{rows: [[n]]} =
             Repo.query!("SELECT count(*) FROM rollup_watermarks WHERE scope = $1", [scope])

    assert n > 0
    assert mismatched_stamps(scope) == 0
  end

  defp mismatched_stamps(scope) do
    %Postgrex.Result{rows: [[n]]} =
      Repo.query!(
        "SELECT count(*) FROM rollup_watermarks WHERE scope = $1 AND raw_count <> rollup_count",
        [scope]
      )

    n
  end
end
