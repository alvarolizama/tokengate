defmodule Tokengate.Metrics.ActivitySubjectTest do
  @moduledoc """
  The per-subject bundle: the same package as `Activity.period/1`, scoped to
  one user or one service, with its position among its peers pinned against
  the instance totals.
  """

  # async: false — shares the database with the rest of the metrics suite and
  # builds many subjects per example.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Consumer
  alias Tokengate.Metrics.Activity.Period
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Providers

  @hour 3_600

  describe "for_subject/2" do
    test "a user with traffic: totals, previous, deltas, series and models" do
      {member, user} = user_with_member()
      {other, _other_user} = user_with_member()
      m1 = model!("subject-m1")
      m2 = model!("subject-m2")
      {from, to} = window()

      # Current window: 3 + 1 on m1 and 2 on m2.
      log(member, at(from, 8), cost_usd: "3.000000", model_id: m1)
      log(member, at(from, 18), cost_usd: "1.000000", model_id: m1)
      log(member, at(from, 28), cost_usd: "2.000000", model_id: m2)

      # Another user in the same window: never in this subject's totals.
      log(other, at(from, 10), cost_usd: "9.000000", model_id: m1)

      # The window right before.
      log(member, at(from, -10), cost_usd: "1.000000", model_id: m1)

      bundle = Activity.for_subject({:user, user.id}, from: from, to: to)

      assert bundle.mode == :period
      assert bundle.subject == {:user, user.id}
      assert bundle.window == %{from: from, to: to, seconds: nil}
      assert bundle.source == :raw

      assert bundle.totals.requests == 3
      assert bundle.totals.errors == 0
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new("6.000000"))
      assert bundle.totals.prompt_tokens == 300
      assert bundle.totals.completion_tokens == 150

      assert bundle.previous.requests == 1
      assert Decimal.equal?(bundle.previous.cost_usd, Decimal.new("1.000000"))
      assert bundle.deltas.requests == 200.0
      assert bundle.deltas.cost_usd == 500.0

      # One bucket per hour over the whole window, zero-filled, and the
      # subject's traffic adds up to its totals.
      series = bundle.series
      assert Enum.all?(series, &(&1.interval == :hour))
      assert List.first(series).at == DateTime.to_naive(from)
      # One bucket per hour of the half-open window: [from, to) is 48 hours.
      assert length(series) == 48
      assert List.last(series).at == DateTime.to_naive(DateTime.add(to, -@hour, :second))

      assert series_requests(series) == 3
      assert Decimal.equal?(series_cost(series), Decimal.new("6.000000"))

      # The service track of a user subject is zero in every bucket.
      assert Enum.all?(series, &(&1.by_subject[:service] == zero_series()))

      # Models, most expensive first, with the catalog name.
      assert [
               %Consumer{dimension: :models, id: ^m1, label: label1, requests: 2},
               %Consumer{dimension: :models, id: ^m2, label: label2, requests: 1}
             ] = bundle.models

      assert String.starts_with?(label1, "subject-m1")
      assert String.starts_with?(label2, "subject-m2")
    end

    test "ranks among peers by cost, ties sharing the rank and skipping the next" do
      {a, a_user} = user_with_member()
      {b, b_user} = user_with_member()
      {c, c_user} = user_with_member()
      {from, to} = window()

      log(a, at(from, 5), cost_usd: "3.000000")
      log(b, at(from, 6), cost_usd: "2.000000")
      log(c, at(from, 7), cost_usd: "1.000000")

      # Every peer has one request, so requests tie at the first rank.
      assert Activity.for_subject({:user, b_user.id}, from: from, to: to).position.rank_requests ==
               {1, 3}

      assert Activity.for_subject({:user, b_user.id}, from: from, to: to).position.rank_cost ==
               {2, 3}

      assert Activity.for_subject({:user, a_user.id}, from: from, to: to).position.rank_cost ==
               {1, 3}

      assert Activity.for_subject({:user, c_user.id}, from: from, to: to).position.rank_cost ==
               {3, 3}

      # A tie on cost: 3, 3, 1 give 1, 1, 3.
      log(b, at(from, 9), cost_usd: "1.000000")

      # The org-wide cube is shared by every subject of the same span, so a
      # second read of this very window would answer with the rows the first
      # one left: drop it to measure the rows written just above.
      DashboardCache.invalidate_all()

      assert Activity.for_subject({:user, a_user.id}, from: from, to: to).position.rank_cost ==
               {1, 3}

      assert Activity.for_subject({:user, b_user.id}, from: from, to: to).position.rank_cost ==
               {1, 3}

      assert Activity.for_subject({:user, c_user.id}, from: from, to: to).position.rank_cost ==
               {3, 3}
    end

    test "a user without traffic in the window has no rank and no figures" do
      {peer, _peer_user} = user_with_member()
      {_member, quiet_user} = user_with_member()
      {from, to} = window()

      log(peer, at(from, 5), cost_usd: "3.000000")

      bundle = Activity.for_subject({:user, quiet_user.id}, from: from, to: to)

      assert bundle.totals.requests == 0
      assert bundle.totals.errors == 0
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new(0))

      assert bundle.position.rank_requests == nil
      assert bundle.position.rank_cost == nil
      assert bundle.position.share_requests == 0.0
      assert bundle.position.share_cost == 0.0
      assert bundle.position.instance.requests == 1

      # The peers are still listed, and the subject's own row is present and
      # flagged even though it has no traffic.
      assert length(bundle.top) == 2
      own = Enum.filter(bundle.top, & &1.subject?)
      assert [%Consumer{id: id, requests: 0, dimension: :users}] = own
      assert id == quiet_user.id

      # With an empty instance there is nothing to share against.
      empty_from = DateTime.add(to, 24 * @hour, :second)

      empty =
        Activity.for_subject({:user, quiet_user.id},
          from: empty_from,
          to: DateTime.add(to, 48 * @hour, :second)
        )

      assert empty.position.instance.requests == 0
      assert empty.position.share_requests == nil
      assert empty.position.share_cost == nil
      assert [%Consumer{subject?: true}] = empty.top
    end

    test "the instance includes service traffic and matches Period.totals/1" do
      {member, user} = user_with_member()
      {:ok, service} = Accounts.create_service(%{name: "subject-instance-svc"})
      {from, to} = window()

      log(member, at(from, 5), cost_usd: "1.000000")
      service_log(service, at(from, 6), cost_usd: "3.000000")

      bundle = Activity.for_subject({:user, user.id}, from: from, to: to)
      totals = Period.totals(from: from, to: to)

      assert bundle.position.instance.requests == 2
      assert bundle.position.instance.requests == totals.totals.requests
      assert Decimal.equal?(bundle.position.instance.cost_usd, totals.totals.cost_usd)

      assert bundle.totals.requests == 1
      assert bundle.position.share_requests == 0.5
      assert bundle.position.share_cost == 0.25

      # The service is not a peer of a user subject.
      assert [%Consumer{id: id, subject?: true}] = bundle.top
      assert id == user.id
    end

    test "a service subject ranks among services and counts its own service_id rows" do
      {:ok, service} = Accounts.create_service(%{name: "subject-svc-a"})
      {:ok, other} = Accounts.create_service(%{name: "subject-svc-b"})
      {:ok, third} = Accounts.create_service(%{name: "subject-svc-c"})
      {member, _user} = user_with_member()
      {from, to} = window()

      service_log(service, at(from, 5),
        cost_usd: "4.000000",
        prompt_tokens: 10,
        completion_tokens: 5
      )

      service_log(other, at(from, 6), cost_usd: "1.000000")
      service_log(third, at(from, 7), cost_usd: "2.000000")

      # User traffic carrying no service_id is never part of the service.
      log(member, at(from, 8), cost_usd: "10.000000", service_id: nil)

      bundle = Activity.for_subject({:service, service.id}, from: from, to: to)

      assert bundle.position.peers == :services
      assert bundle.totals.requests == 1
      assert Decimal.equal?(bundle.totals.cost_usd, Decimal.new("4.000000"))
      assert bundle.position.rank_requests == {1, 3}
      assert bundle.position.rank_cost == {1, 3}
      assert bundle.position.share_requests == 0.25

      assert Enum.any?(bundle.top, &(&1.id == service.id and &1.subject?))
      assert Enum.all?(bundle.top, &(&1.dimension == :services))
    end

    test "per-model ranks and shares agree with that model's own figures" do
      m1 = model!("subject-model-rank-a")
      m2 = model!("subject-model-rank-b")
      {a, a_user} = user_with_member()
      {b, _b_user} = user_with_member()
      {from, to} = window()

      log(a, at(from, 5), cost_usd: "3.000000", model_id: m1)
      log(b, at(from, 6), cost_usd: "1.000000", model_id: m1)
      log(b, at(from, 7), cost_usd: "5.000000", model_id: m2)

      bundle = Activity.for_subject({:user, a_user.id}, from: from, to: to)

      assert [%Consumer{id: ^m1} = row] = bundle.models

      assert [position] = bundle.position.models
      assert position.model_id == m1
      # Requests tie: one each, so both peers share the first rank.
      assert position.rank_requests == {1, 2}
      # Cost: 3 against 1.
      assert position.rank_cost == {1, 2}
      assert position.share_requests == 0.5
      assert position.share_cost == 0.75
      assert row.requests == 1
      assert Decimal.equal?(row.cost_usd, Decimal.new("3.000000"))
    end

    test "keys: one row per API key, including the logs with no key" do
      {:ok, group} = Accounts.create_group(%{name: "subject-keys-group"})

      {:ok, user} =
        Accounts.register_user(%{
          email: "subject-keys-#{System.unique_integer([:positive])}@example.com",
          name: "Subject Keys",
          password: "ValidPassword123"
        })

      {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})

      {:ok, key1} =
        Accounts.create_api_key(%{
          subject_type: "member",
          user_id: user.id,
          label: "first key",
          key_hash: "hash-#{System.unique_integer([:positive])}",
          key_prefix: "sk-first"
        })

      {:ok, key2} =
        Accounts.create_api_key(%{
          subject_type: "member",
          user_id: user.id,
          label: "second key",
          key_hash: "hash-#{System.unique_integer([:positive])}",
          key_prefix: "sk-second"
        })

      {from, to} = window()

      log(member, at(from, 5),
        cost_usd: "1.000000",
        api_key_id: key1.id,
        api_key_prefix: "sk-first"
      )

      log(member, at(from, 6),
        cost_usd: "2.000000",
        api_key_id: key2.id,
        api_key_prefix: "sk-second"
      )

      log(member, at(from, 7), cost_usd: "0.500000", api_key_prefix: "sk-anon")

      keys = Activity.for_subject({:user, user.id}, from: from, to: to).keys

      assert [
               %{id: id2, name: "second key", requests: 1},
               %{id: id1, name: "first key", requests: 1},
               %{id: nil, name: "sk-anon", requests: 1}
             ] = keys

      assert id2 == key2.id
      assert id1 == key1.id
      assert Enum.all?(keys, &(&1.total_tokens == 150))
      assert Enum.all?(keys, &(&1.errors == 0))
    end

    test "top is capped at ten peers and always carries the subject's row" do
      {from, to} = window()

      peers =
        for i <- 1..11 do
          {member, user} = user_with_member()
          log(member, at(from, 5), cost_usd: "#{i}.000000")
          user.id
        end

      # The subject is the cheapest peer: outside the top ten by cost.
      subject_id = List.first(peers)
      bundle = Activity.for_subject({:user, subject_id}, from: from, to: to)

      assert length(bundle.top) == 11
      assert length(Enum.filter(bundle.top, & &1.subject?)) == 1
      assert List.last(bundle.top).id == subject_id
      assert List.last(bundle.top).subject?
      assert Enum.all?(Enum.drop(bundle.top, -1), &(not &1.subject?))

      # With the subject inside the top ten the ranking is ten rows and the
      # flagged row keeps its place.
      richest = List.last(peers)
      inside = Activity.for_subject({:user, richest}, from: from, to: to)

      assert length(inside.top) == 10
      assert [%Consumer{subject?: true}] = Enum.filter(inside.top, & &1.subject?)
      assert List.first(inside.top).id == richest
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  defp window do
    base = floor_to_hour(DateTime.utc_now())
    {DateTime.add(base, -48 * @hour, :second), base}
  end

  defp at(from, hours), do: DateTime.add(from, hours * @hour + 60, :second)

  defp model!(name) do
    unique = "#{name}-#{System.unique_integer([:positive])}"
    {:ok, model} = Providers.create_model(%{name: unique, context_window: 128_000})
    model.id
  end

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

  defp service_log(service, inserted_at, overrides) do
    attrs =
      %{
        subject_type: "service",
        service_id: service.id,
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        cost_usd: Decimal.new("0.500000"),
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
      Accounts.create_group(%{name: "Subject Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "subject-#{System.unique_integer([:positive])}@example.com",
        name: "Subject User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user}
  end

  defp floor_to_hour(%DateTime{} = dt),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp zero_series, do: %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}

  defp series_requests(series) do
    Enum.reduce(series, 0, fn bucket, acc -> acc + bucket.by_subject[:user].requests end)
  end

  defp series_cost(series) do
    Enum.reduce(series, Decimal.new(0), fn bucket, acc ->
      Decimal.add(acc, bucket.by_subject[:user].cost_usd)
    end)
  end
end
