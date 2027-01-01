defmodule Tokengate.Metrics.ModelDetailHybridTest do
  @moduledoc """
  Parity of the model detail readers of `/stats` — the per-member, per-group and
  per-service breakdowns and the daily series by provider — against the raw
  `Tokengate.Metrics.Rollup` readers they replace, over the same fixtures
  (precedent: `Tokengate.Metrics.HourlySeriesHybridTest`).

  * The closed hours served from the rollup plus the raw edges equal the raw
    reader FIELD BY FIELD, with rows in closed hours AND in the fresh tail.
  * A SERVICE row that still carries a `group_member_id` counts the same on
    both sides: the raw readers join the live membership without filtering
    `subject_type`, and so does the rollup half.
  * The classifier's own billed call is NOT served traffic: the hybrid reads
    answer one request — and that decision's cost — less, and that boundary is
    pinned here instead of hidden.
  * Without a trusted rollup the guard refuses and the WHOLE window answers the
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

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)

    unique = System.unique_integer([:positive])

    {:ok, model} =
      Providers.create_model(%{"name" => "md-parity-#{unique}", "context_window" => 128_000})

    {:ok, service} = Accounts.create_service(%{name: "md-svc-#{unique}"})

    {member, user, group} = member_fixture("a")
    {other_member, other_user, other_group} = member_fixture("b")

    %{
      model: model,
      service: service,
      member: member,
      user: user,
      group: group,
      other_member: other_member,
      other_user: other_user,
      other_group: other_group,
      provider_a: provider_fixture("a"),
      provider_b: provider_fixture("b")
    }
  end

  describe "with the rollup populated for the closed hours" do
    test "breakdown_by_member_for_model/2 matches the raw reader field by field", ctx do
      # The window's own start, exactly on `from`: the PARTIAL first hour when
      # `from` is not hour-aligned (the rollup half only starts at the next
      # hour), and the first whole bucket when it is.
      from = hours_ago(72)

      log(ctx, from, provider_cost_usd: "0.010000", latency_ms: 10)

      # Two closed hours for the same membership (the bucket sums both rows),
      # a second membership on its own closed hour and the fresh tail, which is
      # raw on both reads.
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
        provider_cost_usd: "0.750000",
        group_member_id: ctx.other_member.id,
        user_id: ctx.other_user.id,
        provider_id: ctx.provider_b.id
      )

      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: from]
      hybrid = StatsQueries.breakdown_by_member_for_model(ctx.model.id, opts)
      raw = Rollup.breakdown_by_member_for_model(ctx.model.id, opts)

      assert_parity(hybrid, raw, &{&1.group_member_id, &1.user_id, &1.group_id})

      # Both memberships answer, and every row of the first member (two closed
      # hours, the window's own start and the fresh tail) sums into ONE row.
      assert Enum.sort(Enum.map(hybrid, & &1.request_count)) == [1, 4]
      assert_trusted(model_scope(ctx.model.id))
    end

    test "breakdown_by_group_for_model/2 matches the raw reader field by field", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "1.250000", latency_ms: 500)

      # A second membership of the SAME profile: the group row sums both.
      {:ok, partner} =
        Accounts.create_group_member(%{group_id: ctx.group.id, user_id: user_fixture("c").id})

      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.500000",
        group_member_id: partner.id,
        latency_ms: 400
      )

      log(ctx, hour_ago(30, 20),
        provider_cost_usd: "0.750000",
        group_member_id: ctx.other_member.id,
        user_id: ctx.other_user.id
      )

      log(ctx, minutes_ago(30), provider_cost_usd: "0.100000", latency_ms: 200)

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.breakdown_by_group_for_model(ctx.model.id, opts)
      raw = Rollup.breakdown_by_group_for_model(ctx.model.id, opts)

      assert_parity(hybrid, raw, & &1.group_id)

      assert Enum.sum(Enum.map(hybrid, & &1.request_count)) == 4
      assert_trusted(model_scope(ctx.model.id))
    end

    test "breakdown_by_service_for_model/2 matches the raw reader field by field", ctx do
      log(ctx, hour_ago(48, 15),
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: ctx.service.id,
        provider_cost_usd: "1.250000",
        cache_read_tokens: 40,
        latency_ms: 500
      )

      # A failure on the same service: `error_count` is a measure of this row.
      log(ctx, hour_ago(48, 45),
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: ctx.service.id,
        status_code: 503,
        provider_cost_usd: "0.250000",
        cache_read_tokens: 10,
        latency_ms: 250
      )

      # A log of a USER subject: the service reader joins `service_id`, so it
      # must stay out of both sides.
      log(ctx, hour_ago(30, 20), provider_cost_usd: "9.000000")

      log(ctx, minutes_ago(30),
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: ctx.service.id,
        provider_cost_usd: "0.100000",
        latency_ms: 200
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]
      hybrid = StatsQueries.breakdown_by_service_for_model(ctx.model.id, opts)
      raw = Rollup.breakdown_by_service_for_model(ctx.model.id, opts)

      assert_parity(hybrid, raw, & &1.service_id)

      assert [row] = hybrid
      assert row.request_count == 3
      assert row.error_count == 1
      assert row.cache_read_tokens == 50
      assert_trusted(model_scope(ctx.model.id))
    end

    test "a SERVICE row carrying a group_member_id stays out of member breakdowns", ctx do
      # Member rankings only count user-subject traffic, like the rollup half:
      # a service row attributed to a member still belongs to its profile's
      # group breakdown, but not to the member ranking.
      log(ctx, hour_ago(48, 15),
        subject_type: "service",
        group_member_id: ctx.member.id,
        user_id: ctx.user.id,
        service_id: ctx.service.id,
        provider_cost_usd: "0.800000",
        prompt_tokens: 60,
        completion_tokens: 30,
        latency_ms: 300
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]

      member_hybrid = StatsQueries.breakdown_by_member_for_model(ctx.model.id, opts)
      member_raw = Rollup.breakdown_by_member_for_model(ctx.model.id, opts)
      assert_parity(member_hybrid, member_raw, &{&1.group_member_id, &1.user_id, &1.group_id})
      assert member_hybrid == []
      assert member_raw == []

      group_hybrid = StatsQueries.breakdown_by_group_for_model(ctx.model.id, opts)
      group_raw = Rollup.breakdown_by_group_for_model(ctx.model.id, opts)
      assert_parity(group_hybrid, group_raw, & &1.group_id)
      assert [group_row] = group_hybrid
      assert group_row.group_id == ctx.group.id
      assert group_row.request_count == 1
    end

    test "the classifier's own billed call is served traffic only on both raw and hybrid", ctx do
      log(ctx, hour_ago(48, 15),
        provider_cost_usd: "2.000000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      # The router decision: a real billed call for FinOps, never served
      # traffic for the model detail breakdowns (raw or rollup).
      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.500000",
        prompt_tokens: 30,
        completion_tokens: 20,
        latency_ms: 100,
        request_type: "router_decision"
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: hours_ago(72)]

      [member_hybrid] = StatsQueries.breakdown_by_member_for_model(ctx.model.id, opts)
      [member_raw] = Rollup.breakdown_by_member_for_model(ctx.model.id, opts)

      assert member_hybrid.request_count == member_raw.request_count
      assert member_hybrid.request_count == 1
      assert member_hybrid.prompt_tokens == member_raw.prompt_tokens
      assert member_hybrid.prompt_tokens == 100
      assert member_hybrid.completion_tokens == member_raw.completion_tokens
      assert member_hybrid.completion_tokens == 50
      assert Decimal.compare(member_hybrid.cost_usd, Decimal.new("2.000000")) == :eq
      assert Decimal.compare(member_raw.cost_usd, Decimal.new("2.000000")) == :eq

      [group_hybrid] = StatsQueries.breakdown_by_group_for_model(ctx.model.id, opts)
      [group_raw] = Rollup.breakdown_by_group_for_model(ctx.model.id, opts)

      assert group_hybrid.request_count == group_raw.request_count
      assert group_hybrid.request_count == 1
      assert Decimal.compare(group_hybrid.cost_usd, Decimal.new("2.000000")) == :eq
      assert Decimal.compare(group_raw.cost_usd, Decimal.new("2.000000")) == :eq
    end

    test "provider-for-model, model ranking and breakdown_by_model exclude decisions", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "2.000000", latency_ms: 500)

      log(ctx, hour_ago(48, 45),
        provider_cost_usd: "0.500000",
        prompt_tokens: 30,
        completion_tokens: 20,
        latency_ms: 0,
        request_type: "router_decision",
        cost_source: "manual"
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))
      opts = [from: hours_ago(72)]

      [provider_row] = Rollup.breakdown_by_provider_for_model(ctx.model.id, opts)
      assert provider_row.request_count == 1
      assert provider_row.provider_id == ctx.provider_a.id
      assert Decimal.compare(provider_row.cost_usd, Decimal.new("2.000000")) == :eq

      [model_raw] = Rollup.breakdown_by_model(nil, Keyword.put(opts, :model_id, ctx.model.id))

      [model_hybrid] =
        StatsQueries.breakdown_by_model(nil, Keyword.put(opts, :model_id, ctx.model.id))

      assert model_raw.request_count == 1
      assert model_hybrid.request_count == 1
      assert Decimal.compare(model_raw.cost_usd, Decimal.new("2.000000")) == :eq
      assert Decimal.compare(model_hybrid.cost_usd, Decimal.new("2.000000")) == :eq

      ranking_row = Rollup.model_ranking_row(ctx.model.id, opts)
      assert ranking_row.request_count == 1
      refute Enum.any?(Rollup.model_ranking(nil, opts), &(&1.request_count > 1))
    end

    test "daily_series_by_provider_for_model/2 matches the raw series day by day", ctx do
      # Two closed days with two providers each, a day reached by the rollup
      # only, the same day for a bucket without a provider row ("—" on both
      # sides) and the fresh tail.
      log(ctx, days_ago(4, 10), provider_id: ctx.provider_a.id, provider_cost_usd: "1.250000")
      log(ctx, days_ago(4, 12), provider_id: ctx.provider_b.id, provider_cost_usd: "2.000000")
      log(ctx, days_ago(2, 9), provider_id: ctx.provider_a.id, provider_cost_usd: "0.500000")
      log(ctx, days_ago(2, 11), provider_id: nil, provider_cost_usd: "0.250000")
      log(ctx, minutes_ago(30), provider_id: ctx.provider_b.id, provider_cost_usd: "0.100000")

      {:ok, _} = HourlyAggregate.aggregate_hours(days_ago(6, 0), hours_ago(3))

      opts = [from: days_ago(6, 0)]
      hybrid = StatsQueries.daily_series_by_provider_for_model(ctx.model.id, opts)
      raw = Rollup.daily_series_by_provider_for_model(ctx.model.id, opts)

      assert_parity(hybrid, raw, &{&1.date, &1.label, &1.label_logo})

      # Both closed days answer from the rollup, the tail from the raw edge,
      # and the provider-less bucket keeps the raw reader's fallback label.
      assert length(hybrid) == 5
      assert Enum.sum(Enum.map(hybrid, & &1.request_count)) == 5
      assert Enum.any?(hybrid, &(&1.label == "—"))
      assert_trusted(model_scope(ctx.model.id))
    end
  end

  describe "without a trusted rollup" do
    test "the guard refuses and every model detail reader answers the raw window", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      log(ctx, hour_ago(54, 40), provider_cost_usd: "1.500000", latency_ms: 300)
      log(ctx, minutes_ago(30), provider_cost_usd: "0.250000", latency_ms: 400)

      # NO aggregate_hours: the closed span has no buckets at all.
      opts = [from: hours_ago(72)]

      member_hybrid = StatsQueries.breakdown_by_member_for_model(ctx.model.id, opts)
      member_raw = Rollup.breakdown_by_member_for_model(ctx.model.id, opts)
      assert_parity(member_hybrid, member_raw, &{&1.group_member_id, &1.user_id, &1.group_id})
      assert Enum.sum(Enum.map(member_hybrid, & &1.request_count)) == 3

      group_hybrid = StatsQueries.breakdown_by_group_for_model(ctx.model.id, opts)

      assert_parity(
        group_hybrid,
        Rollup.breakdown_by_group_for_model(ctx.model.id, opts),
        & &1.group_id
      )

      assert StatsQueries.breakdown_by_service_for_model(ctx.model.id, opts) ==
               Rollup.breakdown_by_service_for_model(ctx.model.id, opts)

      assert StatsQueries.daily_series_by_provider_for_model(ctx.model.id, opts) ==
               Rollup.daily_series_by_provider_for_model(ctx.model.id, opts)

      # The fallback covers the closed hours, and the reason is on the stamps.
      assert Decimal.compare(total_cost(member_hybrid), Decimal.new("4.750000")) == :eq
      assert mismatched_stamps(model_scope(ctx.model.id)) > 0
    end

    test "with the hybrid flag off the readers are the raw readers", ctx do
      log(ctx, hour_ago(48, 15), provider_cost_usd: "3.000000", latency_ms: 600)
      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      Application.put_env(:tokengate, :stats_rollup, hybrid: false)

      opts = [from: hours_ago(72)]

      assert StatsQueries.breakdown_by_member_for_model(ctx.model.id, opts) ==
               Rollup.breakdown_by_member_for_model(ctx.model.id, opts)

      assert StatsQueries.breakdown_by_group_for_model(ctx.model.id, opts) ==
               Rollup.breakdown_by_group_for_model(ctx.model.id, opts)

      assert StatsQueries.breakdown_by_service_for_model(ctx.model.id, opts) ==
               Rollup.breakdown_by_service_for_model(ctx.model.id, opts)

      assert StatsQueries.daily_series_by_provider_for_model(ctx.model.id, opts) ==
               Rollup.daily_series_by_provider_for_model(ctx.model.id, opts)
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp provider_fixture(tag) do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "md-provider-#{tag}-#{System.unique_integer([:positive])}",
        base_url: "http://localhost:1"
      })

    provider
  end

  defp user_fixture(tag) do
    {:ok, user} =
      Accounts.register_user(%{
        email: "md-#{tag}-#{System.unique_integer([:positive])}@example.com",
        name: "MD User #{tag}",
        password: "ValidPassword123"
      })

    user
  end

  defp member_fixture(tag) do
    {:ok, group} =
      Accounts.create_group(%{name: "MD Group #{tag} #{System.unique_integer([:positive])}"})

    user = user_fixture(tag)
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user, group}
  end

  # A USER-subject log of the fixture model unless the overrides say otherwise
  # (`subject_type: "service"` plus `service_id` for the service breakdown).
  defp log(ctx, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "user",
        group_member_id: ctx.member.id,
        user_id: ctx.user.id,
        model_id: ctx.model.id,
        provider_id: ctx.provider_a.id,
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

  defp days_ago(days, hour) do
    DateTime.utc_now()
    |> DateTime.add(-days * 86_400, :second)
    |> Map.put(:hour, hour)
    |> Map.put(:minute, 0)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 0})
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp minutes_ago(m),
    do: DateTime.add(DateTime.utc_now(), -m * 60, :second) |> DateTime.truncate(:second)

  defp model_scope(model_id), do: "members=-|users=-|model=#{model_id}|provider=-"

  # Field by field: same identities, same keys, and every value equal — the
  # cost as a Decimal STRUCT (the six-decimal shape must not move either).
  defp assert_parity(hybrid, raw, identity) do
    assert Enum.map(hybrid, identity) |> Enum.sort() == Enum.map(raw, identity) |> Enum.sort()

    hybrid
    |> Enum.sort_by(identity)
    |> Enum.zip(Enum.sort_by(raw, identity))
    |> Enum.each(fn {h, r} ->
      assert Map.keys(h) |> Enum.sort() == Map.keys(r) |> Enum.sort()

      Enum.each(r, fn {key, value} ->
        assert h[key] == value,
               "field #{inspect(key)} differs: hybrid=#{inspect(h[key])} raw=#{inspect(value)}"
      end)
    end)
  end

  defp total_cost(rows),
    do: Enum.reduce(rows, Decimal.new(0), &Decimal.add(&1.cost_usd, &2))

  # The evidence the hybrid path RAN and was TRUSTED for the closed span: the
  # guard reconciled every hour under the MODEL scope and agreed on all of
  # them, so the rollup half answered instead of the full-window fallback. A
  # disagreement would have stamped `raw_count <> rollup_count` instead —
  # `mismatched_stamps/1` pins that side.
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
