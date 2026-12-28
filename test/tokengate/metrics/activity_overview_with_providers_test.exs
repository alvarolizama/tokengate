defmodule Tokengate.Metrics.ActivityOverviewWithProvidersTest do
  @moduledoc """
  The Overview provider block must come out of ONE ranking read.

  `Activity.overview_with_providers/1` reads `Rollup.provider_ranking/2` over
  the canonical window once and feeds both halves — the bundle's provider
  table (`Providers.period/1`) and the consumers tab
  (`Consumers.fetch_with_previous/2`). Both must return EXACTLY what their
  independent reads returned before: the tables render next to each other and
  cannot disagree.
  """

  # async: false — the period reads resolve the rollup coverage guard, whose
  # verdicts are cached process-globally.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Providers
  alias Tokengate.Routing.CircuitBreakerManager

  setup do
    _ =
      Process.whereis(Tokengate.Routing.CircuitBreakerRegistry) ||
        start_supervised!(
          {Registry, keys: :unique, name: Tokengate.Routing.CircuitBreakerRegistry}
        )

    _ = Process.whereis(CircuitBreakerManager) || start_supervised!(CircuitBreakerManager)
    :ok
  end

  describe "overview_with_providers/1" do
    test "returns the same bundle, previous series and provider consumers as the two reads" do
      {member, _group} = group_member_fixture()

      provider_a = provider_fixture("Shared Ranking A")
      provider_b = provider_fixture("Shared Ranking B")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      # Two providers with traffic in the current period, one of them also in
      # the previous one, so both rankings have rows to rank.
      log(member, minutes_ago(now, 30), provider_id: provider_a.id, cost_usd: "3.000000")
      log(member, minutes_ago(now, 20), provider_id: provider_a.id, cost_usd: "1.000000")
      log(member, minutes_ago(now, 10), provider_id: provider_b.id, cost_usd: "2.000000")

      log(member, minutes_ago(now, 3 * 24 * 60), provider_id: provider_a.id, cost_usd: "9.000000")

      opts = [from: DateTime.add(now, -24 * 3600, :second), to: now]

      shared = Activity.overview_with_providers(opts)
      {bundle, previous_series, consumers, {previous_users, previous_services}} = shared

      {old_bundle, old_previous_series} = Activity.period_with_previous_series(opts)
      old_consumers = Activity.Consumers.fetch_with_previous(:providers, opts)

      assert bundle.totals == old_bundle.totals
      assert bundle.previous == old_bundle.previous
      assert bundle.series == old_bundle.series
      assert bundle.source == old_bundle.source
      assert bundle.attention == old_bundle.attention
      assert bundle.failed == old_bundle.failed

      # The provider rows of the table: figures and breaker state of the same
      # ranking, whatever task read it.
      assert strip_ranked(bundle.providers) == strip_ranked(old_bundle.providers)

      assert previous_series == old_previous_series
      assert consumers == old_consumers

      # The users and services breakdowns the package already read hand their
      # PREVIOUS halves back: exactly what the Overview used to launch two
      # more breakdowns for, so those two reads can leave `index_tasks`.
      {_users_current, users_previous} = Activity.Consumers.fetch_with_previous(:users, opts)

      {_services_current, services_previous} =
        Activity.Consumers.fetch_with_previous(:services, opts)

      assert previous_users == users_previous
      assert previous_services == services_previous

      # The current halves are still `Consumers.fetch/2`'s rows: the previous
      # figures hang off every id of the whole previous ranking, not off its
      # top ten, so this half is the one the bundle used to build.
      assert bundle.consumers.users == Activity.Consumers.fetch(:users, opts)
      assert bundle.consumers.services == Activity.Consumers.fetch(:services, opts)
    end

    test "the consumers tab's previous rows match what the tab rendered before" do
      {member, _group} = group_member_fixture()

      provider = provider_fixture("Shared Ranking C")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      log(member, minutes_ago(now, 10), provider_id: provider.id, cost_usd: "4.000000")
      log(member, minutes_ago(now, 2 * 24 * 60), provider_id: provider.id, cost_usd: "7.000000")

      opts = [from: DateTime.add(now, -24 * 3600, :second), to: now]

      {_bundle, _series, {current, previous}, _previous_halves} =
        Activity.overview_with_providers(opts)

      assert [%{requests: 1}] = current
      assert [%{requests: 1}] = previous
      assert hd(current).previous.requests == 1
      assert Decimal.equal?(hd(current).previous.cost_usd, Decimal.new("7.000000"))
    end
  end

  describe "Providers.period/1 with :ranked" do
    test "builds the same rows from the precomputed ranking as from its own read" do
      {member, _group} = group_member_fixture()

      provider = provider_fixture("Shared Ranking D")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      log(member, minutes_ago(now, 10), provider_id: provider.id, cost_usd: "5.000000")

      opts = [from: DateTime.add(now, -24 * 3600, :second), to: now]
      ranked = Rollup.provider_ranking(nil, Keyword.take(opts, [:from, :to]))

      assert Activity.Providers.period(Keyword.put(opts, :ranked, ranked)) ==
               Activity.Providers.period(opts)
    end
  end

  describe "Consumers.fetch_with_previous/2 with :current_ranking_rows" do
    test "returns the same halves as its own ranking read" do
      {member, _group} = group_member_fixture()

      provider = provider_fixture("Shared Ranking E")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      log(member, minutes_ago(now, 15), provider_id: provider.id, cost_usd: "6.000000")
      log(member, minutes_ago(now, 25 * 60 * 60), provider_id: provider.id, cost_usd: "8.000000")

      opts = [from: DateTime.add(now, -24 * 3600, :second), to: now]
      ranked = Rollup.provider_ranking(nil, Keyword.take(opts, [:from, :to]))

      assert Activity.Consumers.fetch_with_previous(
               :providers,
               Keyword.put(opts, :current_ranking_rows, ranked)
             ) ==
               Activity.Consumers.fetch_with_previous(:providers, opts)
    end
  end

  # The fallback rows the ranking does not carry are filled by memory state
  # that both reads observe identically; only the p95/avg fields come from the
  # ranking itself, so the comparison strips nothing from those.
  defp strip_ranked(rows), do: rows

  defp minutes_ago(now, minutes), do: DateTime.add(now, -minutes * 60, :second)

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
      |> Map.merge(Map.new(overrides, fn {k, v} -> {k, cast(k, v)} end))
      |> Map.put(:inserted_at, inserted_at)

    {:ok, _log} = Logs.log_request(attrs)
  end

  defp cast(:cost_usd, value) when is_binary(value), do: Decimal.new(value)
  defp cast(_key, value), do: value

  defp group_member_fixture do
    {:ok, group} =
      Accounts.create_group(%{name: "Shared Ranking Group #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "shared-ranking-#{System.unique_integer([:positive])}@example.com",
        name: "Shared Ranking User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, group}
  end

  defp provider_fixture(name) do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "#{name} #{System.unique_integer([:positive])}",
        base_url: "https://shared-ranking.example.com/v1"
      })

    provider
  end
end
