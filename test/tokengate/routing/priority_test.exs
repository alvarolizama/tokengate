defmodule Tokengate.Routing.PriorityTest do
  use ExUnit.Case, async: false

  alias Tokengate.Providers.{Provider, ProviderApiKey, ProviderModel}
  alias Tokengate.Routing.{CredentialHealth, Priority, StickyTracker}

  # Priority uses the singleton StickyTracker (named GenServer + named ETS
  # table) and the soft-health table. async: false avoids collisions.

  setup do
    pid = Process.whereis(StickyTracker) || start_supervised!(StickyTracker)
    _ = :sys.get_state(pid)

    if :ets.whereis(:tokengate_sticky_routes) != :undefined do
      :ets.delete_all_objects(:tokengate_sticky_routes)
    end

    if :ets.whereis(:tokengate_credential_health) != :undefined do
      :ets.delete_all_objects(:tokengate_credential_health)
    end

    {:ok, %{}}
  end

  ## Builders ---------------------------------------------------------------

  defp key(id, opts \\ []) do
    %ProviderApiKey{
      id: id,
      provider_id: Keyword.get(opts, :provider_id, "prov-1"),
      name: "key-#{id}",
      api_key_encrypted: "sk-#{id}",
      status: Keyword.get(opts, :status, "active")
    }
  end

  # A candidate route: one ROUTE that mounts one OFFER, and the offer carries
  # the keys that may serve it.
  defp route(id, opts) do
    keys = Keyword.get_lazy(opts, :keys, fn -> [key("key-#{id}")] end)

    %Tokengate.Providers.ModelRoute{
      id: id,
      priority: Keyword.get(opts, :priority),
      enabled: Keyword.get(opts, :enabled, true),
      sticky_ttl_ms: Keyword.get(opts, :sticky_ttl_ms),
      provider_model: %ProviderModel{
        id: "pm-#{id}",
        upstream_model: Keyword.get(opts, :provider_model, "model-#{id}"),
        enabled: true,
        use_default_api_key: false,
        provider: %Provider{id: "prov-#{id}", name: "Provider #{id}", status: "active"},
        api_key_links: Enum.map(keys, &%{api_key: &1, position: 0})
      }
    }
  end

  defp degrade(key) do
    :ok = CredentialHealth.mark_slow(key.id)
    _ = :sys.get_state(GenServer.whereis(CredentialHealth))
    :ok
  end

  describe "route ordering" do
    test "sorts by priority ASC and treats a nil priority as 0" do
      candidates = [
        route("p-nil-2", priority: nil),
        route("p-2", priority: 2),
        route("p-1", priority: 1),
        route("p-nil-1", priority: nil)
      ]

      assert {:ok, selected, _key} = Priority.select(candidates, %{})
      # Both nils compare equal to 0, so the id closes the order.
      assert selected.id == "p-nil-1"
    end

    test "the route id breaks a priority tie deterministically" do
      candidates = [route("b", priority: 1), route("a", priority: 1)]

      assert {:ok, selected, _key} = Priority.select(candidates, %{})
      assert selected.id == "a"
    end

    test "input order does not change the winner" do
      candidates = [route("c", priority: 3), route("a", priority: 1), route("b", priority: 2)]

      assert {:ok, selected, _key} = Priority.select(candidates, %{})
      assert selected.id == "a"
    end
  end

  describe "keys of the winning route" do
    test "the first eligible key of the offer serves the request" do
      first = key("k1")
      second = key("k2")
      candidates = [route("r1", keys: [first, second])]

      assert {:ok, _route, selected_key} = Priority.select(candidates, %{})
      assert selected_key.id == "k1"
    end

    test "an excluded key is skipped for the next one of the SAME offer" do
      first = key("k1")
      second = key("k2")

      candidates = [route("r1", keys: [first, second])]

      assert {:ok, route, selected_key} =
               Priority.select(candidates, %{exclude_api_key_ids: ["k1"]})

      assert route.id == "r1"
      assert selected_key.id == "k2"
    end

    test "an unusable key (circuit open, still active) lets the sibling serve" do
      first = key("k1")
      second = key("k2")
      candidates = [route("r1", keys: [first, second])]

      opts = %{available?: fn id -> id != "k1" end}

      assert {:ok, _route, selected_key} = Priority.select(candidates, opts)
      assert selected_key.id == "k2"
    end

    test "a route whose keys are all ineligible is not a candidate at all" do
      candidates = [
        route("dead", priority: 1, keys: [key("k1"), key("k2")]),
        route("alive", priority: 5, keys: [key("k3")])
      ]

      opts = %{exclude_api_key_ids: ["k1", "k2"]}

      assert {:ok, selected, selected_key} = Priority.select(candidates, opts)
      assert selected.id == "alive"
      assert selected_key.id == "k3"
    end

    test "only ACTIVE keys can serve" do
      candidates = [
        route("r1", priority: 1, keys: [key("k1", status: "disabled"), key("k2")])
      ]

      assert {:ok, _route, selected_key} = Priority.select(candidates, %{})
      assert selected_key.id == "k2"
    end
  end

  describe "health" do
    test "a degraded key sinks below a healthy route" do
      slow = route("slow", priority: 1, keys: [key("k-slow")])
      fast = route("fast", priority: 5, keys: [key("k-fast")])

      degrade(key("k-slow"))

      assert {:ok, selected, _key} = Priority.select([slow, fast], %{})
      assert selected.id == "fast"
    end

    test "a route with ONE healthy key stays healthy even if a sibling is degraded" do
      mixed = route("mixed", priority: 1, keys: [key("k-1"), key("k-2")])
      other = route("other", priority: 5, keys: [key("k-3")])

      degrade(key("k-1"))

      assert {:ok, selected, _key} = Priority.select([mixed, other], %{})
      assert selected.id == "mixed"
    end

    test "a route is degraded only when ALL of its keys are degraded" do
      both = route("both", priority: 1, keys: [key("k-a"), key("k-b")])
      other = route("other", priority: 5, keys: [key("k-c")])

      degrade(key("k-a"))
      degrade(key("k-b"))

      assert {:ok, selected, _key} = Priority.select([both, other], %{})
      assert selected.id == "other"
    end
  end

  describe "stickiness" do
    test "a sticky hit wins over priority" do
      candidates = [route("high", priority: 1), route("low", priority: 5)]
      opts = %{api_key_hash: "key-1", model_id: "model-1"}

      assert {:ok, first, _key} = Priority.select(candidates, opts)
      assert first.id == "high"

      _ = :sys.get_state(StickyTracker)
      assert StickyTracker.get("key-1", "model-1") == "high"

      # Reordered input: the live stick still wins.
      reordered = [route("low", priority: 5), route("high", priority: 1)]

      assert {:ok, second, _key} = Priority.select(reordered, opts)
      assert second.id == "high"
    end

    test "a stick to an unreachable route moves on and re-sticks" do
      candidates = [route("high", priority: 1), route("low", priority: 5)]
      opts = %{api_key_hash: "key-2", model_id: "model-1"}

      assert {:ok, first, _key} = Priority.select(candidates, opts)
      assert first.id == "high"
      _ = :sys.get_state(StickyTracker)

      # Both keys of the stuck route are excluded by the cascade.
      opts = Map.put(opts, :exclude_api_key_ids, ["key-high"])

      assert {:ok, second, _key} = Priority.select(candidates, opts)
      assert second.id == "low"

      _ = :sys.get_state(StickyTracker)
      assert StickyTracker.get("key-2", "model-1") == "low"
    end

    test "a degraded stick is released and the request flows to a healthy route" do
      slow = route("slow", priority: 1, keys: [key("k-slow")])
      fast = route("fast", priority: 5, keys: [key("k-fast")])
      opts = %{api_key_hash: "key-tier", model_id: "model-1"}

      assert {:ok, first, _key} = Priority.select([slow, fast], opts)
      assert first.id == "slow"
      _ = :sys.get_state(StickyTracker)

      degrade(key("k-slow"))

      assert {:ok, second, _key} = Priority.select([slow, fast], opts)
      assert second.id == "fast"

      _ = :sys.get_state(StickyTracker)
      assert StickyTracker.get("key-tier", "model-1") == "fast"
    end

    test "different api keys get independent stickies" do
      candidates = [route("high", priority: 1), route("low", priority: 5)]

      assert {:ok, a, _} = Priority.select(candidates, %{api_key_hash: "key-a", model_id: "m"})
      assert {:ok, b, _} = Priority.select(candidates, %{api_key_hash: "key-b", model_id: "m"})
      assert a.id == "high"
      assert b.id == "high"

      _ = :sys.get_state(StickyTracker)
      assert StickyTracker.get("key-a", "m") == "high"
      assert StickyTracker.get("key-b", "m") == "high"
    end

    test "the route's sticky_ttl_ms is what reaches StickyTracker" do
      candidates = [route("custom", priority: 1, sticky_ttl_ms: 60_000)]
      opts = %{api_key_hash: "key-ttl", model_id: "model-1"}
      ets_key = {"key-ttl", "model-1"}

      assert {:ok, selected, _key} = Priority.select(candidates, opts)
      assert selected.id == "custom"

      _ = :sys.get_state(StickyTracker)

      assert [{^ets_key, {_id, _inserted_at, ttl_ms}}] =
               :ets.lookup(:tokengate_sticky_routes, ets_key)

      assert ttl_ms == 60_000
    end

    test "a nil sticky_ttl_ms falls back to the single config default (3 min)" do
      candidates = [route("plain", priority: 1)]
      opts = %{api_key_hash: "key-nil-ttl", model_id: "model-1"}
      ets_key = {"key-nil-ttl", "model-1"}

      assert {:ok, _route, _key} = Priority.select(candidates, opts)
      _ = :sys.get_state(StickyTracker)

      assert [{^ets_key, {_id, _inserted_at, ttl_ms}}] =
               :ets.lookup(:tokengate_sticky_routes, ets_key)

      assert ttl_ms == 3 * 60 * 1000
    end

    test "no api_key_hash means no stickiness at all" do
      candidates = [route("low", priority: 5), route("high", priority: 1)]

      assert {:ok, selected, _key} = Priority.select(candidates, %{})
      assert selected.id == "high"
      assert StickyTracker.get("any-key", "model-1") == nil
    end
  end

  describe "available? predicate" do
    test "an unusable key is skipped" do
      candidates = [
        route("a", priority: 1, keys: [key("k-a")]),
        route("b", priority: 2, keys: [key("k-b")])
      ]

      opts = %{available?: fn id -> id != "k-a" end}

      assert {:ok, selected, selected_key} = Priority.select(candidates, opts)
      assert selected.id == "b"
      assert selected_key.id == "k-b"
    end

    test "every key unusable returns no_available_provider" do
      candidates = [
        route("a", priority: 1, keys: [key("k-a")]),
        route("b", priority: 2, keys: [key("k-b")])
      ]

      assert {:error, :no_available_provider} =
               Priority.select(candidates, %{available?: fn _ -> false end})
    end
  end

  describe "error cases" do
    test "an empty candidate list returns no_available_provider" do
      assert {:error, :no_available_provider} = Priority.select([], %{})
    end

    test "a route with no keys at all is not a candidate" do
      assert {:error, :no_available_provider} = Priority.select([route("bare", keys: [])], %{})
    end
  end

  describe "tracker not running" do
    test "selection continues without stickiness when StickyTracker is down" do
      stop_supervised(StickyTracker)

      candidates = [route("high", priority: 1), route("low", priority: 5)]
      opts = %{api_key_hash: "key-down", model_id: "model-1"}

      assert {:ok, selected, _key} = Priority.select(candidates, opts)
      assert selected.id == "high"
    end
  end
end
