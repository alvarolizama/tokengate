defmodule Tokengate.Metrics.DashboardCacheTest do
  @moduledoc """
  Focused ad-hoc verification for the new DashboardCache ETS module.

  `async: false` because the ETS table `:tokengate_dashboard_cache` is a
  named (singleton) table. `invalidate_all/0` in setup gives each test a
  clean slate.
  """

  use ExUnit.Case, async: false
  alias Tokengate.Metrics.DashboardCache

  setup do
    # Reuse the app-tree cache when present; otherwise start one.
    pid = Process.whereis(DashboardCache) || start_supervised!(DashboardCache)
    _ = :sys.get_state(pid)
    DashboardCache.invalidate_all()
    :ok
  end

  describe "fetch_or_compute/2" do
    test "computes and stores on first call (cache miss)" do
      key = DashboardCache.build_key("user-1", "today", "Etc/UTC")
      call_count = :counters.new(1, [:atomics])

      result =
        DashboardCache.fetch_or_compute(key, fn ->
          :counters.add(call_count, 1, 1)
          %{metrics: %{requests: 42}, cost_series: [1, 2, 3]}
        end)

      assert result == %{metrics: %{requests: 42}, cost_series: [1, 2, 3]}
      assert :counters.get(call_count, 1) == 1
    end

    test "returns cached data on second call (cache hit, no recompute)" do
      key = DashboardCache.build_key("user-1", "today", "Etc/UTC")
      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        %{metrics: %{requests: 99}}
      end

      first = DashboardCache.fetch_or_compute(key, compute)
      second = DashboardCache.fetch_or_compute(key, compute)

      assert first == %{metrics: %{requests: 99}}
      assert second == %{metrics: %{requests: 99}}
      # Compute fn called exactly once — second was a cache hit
      assert :counters.get(call_count, 1) == 1
    end

    test "different keys produce independent cache entries" do
      key_a = DashboardCache.build_key("user-1", "today", "Etc/UTC")
      key_b = DashboardCache.build_key("user-2", "today", "Etc/UTC")

      result_a = DashboardCache.fetch_or_compute(key_a, fn -> %{user: "a"} end)
      result_b = DashboardCache.fetch_or_compute(key_b, fn -> %{user: "b"} end)

      assert result_a == %{user: "a"}
      assert result_b == %{user: "b"}
    end

    test "same user, different period → different entries" do
      key_today = DashboardCache.build_key("user-1", "today", "Etc/UTC")
      key_7d = DashboardCache.build_key("user-1", "7d", "Etc/UTC")

      r1 = DashboardCache.fetch_or_compute(key_today, fn -> %{period: "today"} end)
      r2 = DashboardCache.fetch_or_compute(key_7d, fn -> %{period: "7d"} end)

      assert r1.period == "today"
      assert r2.period == "7d"
    end
  end

  describe "invalidate/1" do
    test "removes a single entry, next call recomputes" do
      key = DashboardCache.build_key("user-1", "today", "Etc/UTC")
      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        %{data: :ok}
      end

      _ = DashboardCache.fetch_or_compute(key, compute)
      :ok = DashboardCache.invalidate(key)
      _ = DashboardCache.fetch_or_compute(key, compute)

      assert :counters.get(call_count, 1) == 2
    end
  end

  describe "invalidate_all/0" do
    test "clears all entries" do
      k1 = DashboardCache.build_key("u1", "today", "Etc/UTC")
      k2 = DashboardCache.build_key("u2", "today", "Etc/UTC")

      _ = DashboardCache.fetch_or_compute(k1, fn -> %{a: 1} end)
      _ = DashboardCache.fetch_or_compute(k2, fn -> %{b: 2} end)

      :ok = DashboardCache.invalidate_all()

      assert DashboardCache.fetch(k1) == :miss
      assert DashboardCache.fetch(k2) == :miss
    end
  end

  describe "sweep_expired/0" do
    test "removes entries past TTL and keeps fresh ones" do
      fresh_key = {:sweep_test, "fresh"}
      stale_key = {:sweep_test, "stale"}

      _ = DashboardCache.fetch_or_compute(fresh_key, fn -> %{fresh: true} end)

      # Age one entry past its deadline. Entries store an absolute
      # `expires_at` (monotonic ms) baked in at write time, so an already
      # expired deadline is just `now - 1`.
      expired_deadline = System.monotonic_time(:millisecond) - 1
      :ets.insert(:tokengate_dashboard_cache, {stale_key, %{stale: true}, expired_deadline})

      # Note: the owning GenServer also sweeps on its own timer, so we can't
      # assert on the returned count (it may have reaped the stale entry
      # first). The invariant is: after sweep_expired/0, stale is gone and
      # fresh survives.
      _removed = DashboardCache.sweep_expired()

      assert DashboardCache.fetch(fresh_key) == {:ok, %{fresh: true}}
      assert DashboardCache.fetch(stale_key) == :miss
    end

    test "is safe to call on an empty table" do
      DashboardCache.invalidate_all()
      assert DashboardCache.sweep_expired() == 0
    end
  end

  describe "TTL expiry" do
    @tag :ttl
    test "entry expires after TTL and recomputes" do
      # We can't easily override the config, so we test the read logic
      # directly: insert with an artificially old timestamp.
      key = DashboardCache.build_key("user-ttl", "today", "Etc/UTC")
      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        %{v: :fresh}
      end

      # First call: miss → compute → store
      _ = DashboardCache.fetch_or_compute(key, compute)
      assert :counters.get(call_count, 1) == 1

      # Manually age the entry past its deadline. Entries store an absolute
      # `expires_at` (monotonic ms) baked in at write time; an already
      # expired deadline is just `now - 1`, relative to the current
      # monotonic time so it works regardless of what epoch the BEAM uses.
      expired_deadline = System.monotonic_time(:millisecond) - 1
      :ets.insert(:tokengate_dashboard_cache, {key, %{v: :stale}, expired_deadline})

      # Second call: should be a miss (expired) → recompute
      result = DashboardCache.fetch_or_compute(key, compute)
      assert result == %{v: :fresh}
      assert :counters.get(call_count, 1) == 2
    end
  end

  describe "single-flight" do
    test "concurrent misses on the same key compute once and share the result" do
      key = {:single_flight, System.unique_integer([:positive])}
      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        # Wide enough that every waiter is still blocked when the holder
        # publishes the value.
        Process.sleep(150)
        %{v: :shared}
      end

      results =
        1..10
        |> Enum.map(fn _ ->
          Task.async(fn -> DashboardCache.fetch_or_compute(key, compute) end)
        end)
        |> Task.await_many(5_000)

      assert Enum.uniq(results) == [%{v: :shared}]
      assert :counters.get(call_count, 1) == 1
      assert DashboardCache.fetch(key) == {:ok, %{v: :shared}}
    end

    test "a crashing compute releases the placeholder (no wedged key)" do
      key = {:single_flight_crash, System.unique_integer([:positive])}

      assert_raise RuntimeError, "boom", fn ->
        DashboardCache.fetch_or_compute(key, fn -> raise "boom" end, ttl: 60_000)
      end

      # The next caller must recompute immediately, not wait out the TTL.
      assert DashboardCache.fetch_or_compute(key, fn -> %{recovered: true} end, ttl: 60_000) ==
               %{recovered: true}
    end

    test "a holder killed by an external exit signal releases the lock via monitor" do
      # The LiveView async-cancel path is Process.exit(pid, reason): the
      # holder's `after` clause never runs, so without the DOWN monitor the
      # placeholder would wedge the key for the whole TTL.
      key = {:single_flight_exit, System.unique_integer([:positive])}

      holder =
        spawn(fn ->
          DashboardCache.fetch_or_compute(key, fn -> Process.sleep(10_000) end, ttl: 60_000)
        end)

      # Wait until the lock is actually taken before killing the holder.
      wait_until(fn ->
        match?([_], :ets.lookup(:tokengate_dashboard_cache, {:__computing__, key}))
      end)

      Process.exit(holder, {:shutdown, :cancel})

      {elapsed, result} =
        :timer.tc(fn ->
          DashboardCache.fetch_or_compute(key, fn -> %{recovered: true} end, ttl: 60_000)
        end)

      assert result == %{recovered: true}
      # :timer.tc measures microseconds. Generous bound: must not wait out the
      # TTL (60s) — the monitor releases the lock in a few ms.
      assert elapsed < 15_000_000
      refute match?([_], :ets.lookup(:tokengate_dashboard_cache, {:__computing__, key}))
    end

    test "waiters do not drop out of a slow computation (no stampede past 1.5s)" do
      # A cold structural bundle takes tens of seconds. Waiters used to give up
      # after 1.5s and each run the same ~12 queries: five viewers, five
      # bundles. The lock must hold them for as long as the holder lives.
      key = {:single_flight_slow, System.unique_integer([:positive])}
      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        Process.sleep(2_000)
        %{v: :slow}
      end

      results =
        1..5
        |> Enum.map(fn _ ->
          Task.async(fn -> DashboardCache.fetch_or_compute(key, compute) end)
        end)
        |> Task.await_many(15_000)

      assert results == List.duplicate(%{v: :slow}, 5)
      assert :counters.get(call_count, 1) == 1
    end

    test "the periodic sweep never frees a live holder, whatever the entry TTL" do
      key = {:single_flight_sweep, System.unique_integer([:positive])}
      parent = self()

      # Entry TTL of 0 ms: the value is expired the instant it is written, so a
      # TTL-based lock deadline (the old behavior) would be reaped by the very
      # next sweep while the holder is still computing.
      holder =
        spawn(fn ->
          DashboardCache.fetch_or_compute(
            key,
            fn ->
              send(parent, {:computing, self()})

              receive do
                :release -> :ok
              after
                5_000 -> :ok
              end

              %{v: :published}
            end,
            ttl: 0
          )
        end)

      assert_receive {:computing, ^holder}, 1_000
      lock = {:__computing__, key}
      assert match?([_], :ets.lookup(:tokengate_dashboard_cache, lock))

      DashboardCache.sweep_expired()
      assert match?([_], :ets.lookup(:tokengate_dashboard_cache, lock))

      ref = Process.monitor(holder)
      send(holder, :release)
      assert_receive {:DOWN, ^ref, :process, ^holder, :normal}, 5_000

      # Released, and the key answers again instead of staying wedged.
      refute match?([_], :ets.lookup(:tokengate_dashboard_cache, lock))

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: :next} end, ttl: 60_000) ==
               %{v: :next}
    end
  end

  describe "stale-while-revalidate" do
    test "returns the stale value within the grace window and refreshes in the background" do
      key = {:stale_within_grace, System.unique_integer([:positive])}
      parent = self()
      call_count = :counters.new(1, [:atomics])

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: :old} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: :old}

      # The primary expiry passes; the side record is still inside its grace.
      age_primary(key)

      compute = fn ->
        :counters.add(call_count, 1, 1)
        send(parent, {:refresh_started, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        %{v: :new}
      end

      {elapsed, result} =
        :timer.tc(fn ->
          DashboardCache.fetch_or_compute(key, compute, ttl: 60_000, stale_ttl: 30_000)
        end)

      # Immediate answer: the refresh is blocked on :release, so a blocking
      # path could never have returned at all.
      assert result == %{v: :old}
      assert elapsed < 1_000_000
      assert_receive {:refresh_started, pid}, 1_000
      assert :counters.get(call_count, 1) == 1

      send(pid, :release)

      wait_until(fn -> DashboardCache.fetch(key) == {:ok, %{v: :new}} end)
      assert :counters.get(call_count, 1) == 1

      assert [{^key, %{v: :new}, expires_at}] = :ets.lookup(:tokengate_dashboard_cache, key)
      assert expires_at > System.monotonic_time(:millisecond)

      assert [{_stale, %{v: :new}, side_deadline}] =
               :ets.lookup(:tokengate_dashboard_cache, stale_key(key))

      assert side_deadline == expires_at + 30_000
    end

    test "concurrent stale readers trigger exactly ONE background refresh" do
      key = {:stale_concurrent, System.unique_integer([:positive])}
      parent = self()
      call_count = :counters.new(1, [:atomics])

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: :old} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: :old}

      age_primary(key)

      compute = fn ->
        :counters.add(call_count, 1, 1)
        send(parent, {:refresh_started, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        %{v: :new}
      end

      results =
        1..8
        |> Enum.map(fn _ ->
          Task.async(fn ->
            DashboardCache.fetch_or_compute(key, compute, ttl: 60_000, stale_ttl: 30_000)
          end)
        end)
        |> Task.await_many(5_000)

      assert Enum.uniq(results) == [%{v: :old}]
      assert_receive {:refresh_started, pid}, 1_000
      refute_receive {:refresh_started, _other}, 200
      assert :counters.get(call_count, 1) == 1

      send(pid, :release)
      wait_until(fn -> DashboardCache.fetch(key) == {:ok, %{v: :new}} end)
      assert :counters.get(call_count, 1) == 1
    end

    test "past the stale grace the miss computes synchronously and returns the new value" do
      key = {:stale_expired, System.unique_integer([:positive])}
      call_count = :counters.new(1, [:atomics])

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: :old} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: :old}

      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(:tokengate_dashboard_cache, {key, %{v: :old}, expired})
      :ets.insert(:tokengate_dashboard_cache, {stale_key(key), %{v: :old}, expired})

      compute = fn ->
        :counters.add(call_count, 1, 1)
        Process.sleep(100)
        %{v: :new}
      end

      {elapsed, result} =
        :timer.tc(fn ->
          DashboardCache.fetch_or_compute(key, compute, ttl: 60_000, stale_ttl: 30_000)
        end)

      assert result == %{v: :new}
      # :timer.tc measures microseconds. The caller waited out the compute
      # instead of receiving the expired stale value back immediately.
      assert elapsed >= 80_000
      assert :counters.get(call_count, 1) == 1
      assert DashboardCache.fetch(key) == {:ok, %{v: :new}}

      assert [{^key, %{v: :new}, expires_at}] = :ets.lookup(:tokengate_dashboard_cache, key)

      assert [{_stale, %{v: :new}, side_deadline}] =
               :ets.lookup(:tokengate_dashboard_cache, stale_key(key))

      assert side_deadline == expires_at + 30_000
    end

    test "invalidate/1 clears the stale side record along with the primary" do
      key = {:stale_invalidate, System.unique_integer([:positive])}

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: 1} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: 1}

      assert match?([_], :ets.lookup(:tokengate_dashboard_cache, stale_key(key)))

      assert :ok = DashboardCache.invalidate(key)

      assert :ets.lookup(:tokengate_dashboard_cache, key) == []
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(key)) == []
      assert DashboardCache.fetch(key) == :miss
    end

    test "put/3 clears the stale side record" do
      key = {:stale_put, System.unique_integer([:positive])}

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: 1} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: 1}

      assert match?([_], :ets.lookup(:tokengate_dashboard_cache, stale_key(key)))

      assert :ok = DashboardCache.put(key, %{v: 2}, 60_000)

      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(key)) == []
      assert DashboardCache.fetch(key) == {:ok, %{v: 2}}
    end

    test "sweep_expired/0 reaps a side record at its own deadline" do
      key = {:stale_sweep, System.unique_integer([:positive])}

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: 1} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: 1}

      # Only the side record is aged past its deadline; the primary stays fresh.
      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(:tokengate_dashboard_cache, {stale_key(key), %{v: 1}, expired})

      _ = DashboardCache.sweep_expired()

      assert DashboardCache.fetch(key) == {:ok, %{v: 1}}
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(key)) == []
    end

    test "invalidating while a background refresh is in flight never resurrects the entry" do
      key = {:stale_invalidate_inflight, System.unique_integer([:positive])}
      parent = self()

      assert DashboardCache.fetch_or_compute(key, fn -> %{v: :old} end,
               ttl: 60_000,
               stale_ttl: 30_000
             ) == %{v: :old}

      age_primary(key)

      compute = fn ->
        send(parent, {:refresh_started, self()})

        receive do
          :release -> :ok
        after
          5_000 -> :ok
        end

        %{v: :new}
      end

      assert DashboardCache.fetch_or_compute(key, compute, ttl: 60_000, stale_ttl: 30_000) ==
               %{v: :old}

      assert_receive {:refresh_started, pid}, 1_000
      ref = Process.monitor(pid)

      # The key (and the side record the refresh was bound to) is dropped while
      # the refresh still holds the compute.
      assert :ok = DashboardCache.invalidate(key)
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(key)) == []

      send(pid, :release)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000

      assert DashboardCache.fetch(key) == :miss
      assert :ets.lookup(:tokengate_dashboard_cache, key) == []
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(key)) == []
      assert :ets.lookup(:tokengate_dashboard_cache, {:__computing__, key}) == []
    end

    test "invalidate_matching/1 forgets the primary key and its stale side record" do
      u = System.unique_integer([:positive])
      k1 = {:stale_match, :a, u}
      k2 = {:stale_match, :b, u}
      other = {:stale_other, u}

      for key <- [k1, k2, other] do
        assert DashboardCache.fetch_or_compute(key, fn -> %{key: key} end,
                 ttl: 60_000,
                 stale_ttl: 30_000
               ) == %{key: key}
      end

      assert DashboardCache.invalidate_matching(&match?({:stale_match, _, _}, &1)) == 2

      assert :ets.lookup(:tokengate_dashboard_cache, k1) == []
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(k1)) == []
      assert :ets.lookup(:tokengate_dashboard_cache, k2) == []
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(k2)) == []
      assert DashboardCache.fetch(other) == {:ok, %{key: other}}
      assert match?([_], :ets.lookup(:tokengate_dashboard_cache, stale_key(other)))
    end

    test "stale_ttl absent or zero writes no stale side record" do
      absent_key = {:no_stale_absent, System.unique_integer([:positive])}
      zero_key = {:no_stale_zero, System.unique_integer([:positive])}

      assert DashboardCache.fetch_or_compute(absent_key, fn -> %{v: 1} end, ttl: 60_000) ==
               %{v: 1}

      assert DashboardCache.fetch_or_compute(zero_key, fn -> %{v: 2} end,
               ttl: 60_000,
               stale_ttl: 0
             ) == %{v: 2}

      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(absent_key)) == []
      assert :ets.lookup(:tokengate_dashboard_cache, stale_key(zero_key)) == []

      # Exactly the two primary rows: no extra ETS entries.
      keys =
        :tokengate_dashboard_cache
        |> :ets.tab2list()
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      assert keys == Enum.sort([absent_key, zero_key])
    end
  end

  describe "build_key/3" do
    test "returns a 3-tuple" do
      key = DashboardCache.build_key("user-1", "7d", "America/Merida")
      assert key == {"user-1", "7d", "America/Merida"}
    end
  end

  # The services listing caches its two per-row badges (active key count and
  # supervisor rows) as ONE entry per service id, so a warm reload reads ETS
  # instead of re-running the `GROUP BY service_id` count and the
  # `service_supervisors` preload for the whole page.
  describe "per-service badge entries (services listing)" do
    test "one service's invalidate leaves the other services' entries intact" do
      s1 = {:service_active_keys, "s1"}
      s2 = {:service_active_keys, "s2"}

      :ok = DashboardCache.put(s1, 3, 5_000)
      :ok = DashboardCache.put(s2, 0, 5_000)

      # A key action on s1 must not cost the rest of the page a re-query.
      :ok = DashboardCache.invalidate(s1)

      assert DashboardCache.fetch(s1) == :miss
      assert DashboardCache.fetch(s2) == {:ok, 0}
    end

    test "a cached zero is a hit, so services without keys never re-query" do
      key = {:service_active_keys, "no-keys-service"}
      :ok = DashboardCache.put(key, 0, 5_000)

      call_count = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(call_count, 1, 1)
        0
      end

      assert DashboardCache.fetch_or_compute(key, compute) == 0
      assert :counters.get(call_count, 1) == 0
    end

    test "an aged badge entry misses, so the next load recounts instead of sticking" do
      key = {:service_active_keys, "stale"}
      :ok = DashboardCache.put(key, 7, 5_000)

      expired_deadline = System.monotonic_time(:millisecond) - 1
      :ets.insert(:tokengate_dashboard_cache, {key, 7, expired_deadline})

      assert DashboardCache.fetch(key) == :miss

      # The post-action recount writes the fresh value back.
      :ok = DashboardCache.put(key, 8, 5_000)
      assert DashboardCache.fetch(key) == {:ok, 8}
    end

    test "supervisor rows are cached per service id as a plain list" do
      key = {:service_supervisors, "s1"}
      rows = [%{user_id: "u1", user: %{name: "Ada"}}]

      :ok = DashboardCache.put(key, rows, 5_000)

      assert DashboardCache.fetch(key) == {:ok, rows}
    end
  end

  # Keys and age helpers for the stale-while-revalidate tests: the side record
  # lives under the cache's `{:__stale__, key}` namespace, and aging the primary
  # means rewriting its deadline to `now - 1` while leaving the side record
  # inside its grace window.
  defp stale_key(key), do: {:__stale__, key}

  defp age_primary(key) do
    [{^key, data, _expires_at}] = :ets.lookup(:tokengate_dashboard_cache, key)
    expired = System.monotonic_time(:millisecond) - 1
    :ets.insert(:tokengate_dashboard_cache, {key, data, expired})
  end

  defp wait_until(fun, tries \\ 100)

  defp wait_until(_fun, 0), do: flunk("condition never became true")

  defp wait_until(fun, tries) do
    if fun.(), do: :ok, else: Process.sleep(10) && wait_until(fun, tries - 1)
  end
end
