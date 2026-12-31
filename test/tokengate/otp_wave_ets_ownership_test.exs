defmodule Tokengate.OtpWaveEtsOwnershipTest do
  @moduledoc """
  OTP-wave ETS ownership and fail-open guarantees.

  `async: false` on purpose: these tests delete VM-global named ETS tables to
  simulate the owner-restart window. Every test restores the owner (kill the
  supervised GenServer so its supervisor recreates it and its table) and an
  `on_exit` hook guarantees the app is left healthy for the next file.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Budgets
  alias Tokengate.Logs.Inflight
  alias Tokengate.Metrics.{Collector, DashboardCache}
  alias Tokengate.Routing

  @collector_table :tokengate_metrics
  @budgets_table :tokengate_budgets
  @credits_table :tokengate_credits
  @routing_table :tokengate_routing_cache
  @dashboard_table :tokengate_dashboard_cache
  @inflight_table :tokengate_inflight_requests

  setup do
    on_exit(fn ->
      ensure_owner!(Collector, @collector_table)
      ensure_owner!(Budgets.Manager, @budgets_table)
      ensure_owner!(Budgets.Manager, @credits_table)
      ensure_owner!(Routing.Cache, @routing_table)
      ensure_owner!(DashboardCache, @dashboard_table)

      if :ets.whereis(@inflight_table) != :undefined do
        :ets.delete_all_objects(@inflight_table)
      end
    end)

    :ok
  end

  describe "Inflight ETS ownership (P-OTP 1)" do
    test "concurrent short callers do not become the owner and the table survives them" do
      keeper = Process.whereis(Inflight)
      assert is_pid(keeper)

      :ets.delete(@inflight_table)
      assert :ets.whereis(@inflight_table) == :undefined

      parent = self()
      n = 8

      callers =
        for i <- 1..n do
          spawn(fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> :ok
            end

            entry = Inflight.start_request(%{model_requested: "own-#{i}"})
            send(parent, {:result, entry})

            receive do
              :stop -> :ok
            end
          end)
        end

      for _ <- 1..n, do: assert_receive({:ready, _pid}, 5_000)
      Enum.each(callers, &send(&1, :go))

      entries =
        for _ <- 1..n do
          assert_receive {:result, entry}, 5_000
          entry
        end

      assert length(entries) == n
      assert :ets.whereis(@inflight_table) != :undefined
      assert :ets.info(@inflight_table, :owner) == keeper

      refs = Enum.map(callers, &Process.monitor/1)
      Enum.each(callers, &send(&1, :stop))
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)

      assert :ets.whereis(@inflight_table) != :undefined
      assert :ets.info(@inflight_table, :owner) == keeper
      assert Inflight.count() == n

      Enum.each(entries, &Inflight.finish_request(&1.id))
      assert Inflight.count() == 0
    end

    test "sweep recreates a missing table and keeps the keeper alive" do
      keeper = Process.whereis(Inflight)
      :ets.delete(@inflight_table)
      assert :ets.whereis(@inflight_table) == :undefined

      send(keeper, :sweep)
      _ = :sys.get_state(keeper)

      assert Process.alive?(keeper)
      assert :ets.whereis(@inflight_table) != :undefined
      assert :ets.info(@inflight_table, :owner) == keeper

      entry = Inflight.start_request(%{model_requested: "after-sweep"})
      assert Inflight.count() == 1
      Inflight.finish_request(entry.id)
      assert Inflight.count() == 0
    end
  end

  describe "Collector fail-open (P-OTP 2)" do
    test "record_request, snapshot, snapshot_lite and reset do not raise with the table missing" do
      :ets.delete(@collector_table)
      assert :ets.whereis(@collector_table) == :undefined

      assert :ok =
               Collector.record_request(%{
                 status: 200,
                 latency_ms: 10,
                 cost_usd: Decimal.new(0)
               })

      assert %{requests_total: 0, errors_total: 0, error_rate: rate, by_agent: %{}} =
               Collector.snapshot()

      assert rate == 0.0

      assert %{requests_total: 0, errors_total: 0} = Collector.snapshot_lite()
      assert :ok = Collector.reset()

      restart_owner!(Collector, @collector_table)
      Collector.reset()

      assert :ok =
               Collector.record_request(%{
                 status: 200,
                 latency_ms: 10,
                 cost_usd: Decimal.new(0)
               })

      assert Collector.snapshot().requests_total == 1
    end
  end

  describe "Budgets.Manager fail-open (P-OTP 2)" do
    test "reserve, settle, spend, credits and reads fail open with missing tables" do
      subject = {:user, Ecto.UUID.generate()}
      plan = %{subject: subject, limit_usd: Decimal.new("10"), unlimited?: false, topups: []}
      period = {Date.utc_today().year, Date.utc_today().month}

      delete_budget_tables()

      assert {:ok, %{monthly_micro: 0, period: _}} =
               Budgets.Manager.reserve(subject, Decimal.new("10"), Decimal.new("1"))

      delete_budget_tables()

      assert :ok =
               Budgets.Manager.settle(
                 subject,
                 %{monthly_micro: 0, period: period},
                 Decimal.new("1")
               )

      delete_budget_tables()

      assert :ok =
               Budgets.Manager.release(subject, %{monthly_micro: 1, period: period})

      delete_budget_tables()
      assert {:ok, hold} = Budgets.Manager.reserve_plan(plan, Decimal.new("1"))
      assert hold.kind == :no_credit

      limit_hold = %{
        kind: :limit,
        grant_key: {:limit, subject},
        subject_micro: 100,
        period: period,
        subject: subject
      }

      delete_budget_tables()
      assert :ok = Budgets.Manager.settle_credits(limit_hold, Decimal.new("0.0001"))

      delete_budget_tables()
      assert :ok = Budgets.Manager.release_credits(limit_hold)

      delete_budget_tables()
      assert %{daily_usd: daily, monthly_usd: monthly} = Budgets.Manager.spend("missing")
      assert Decimal.equal?(daily, 0)
      assert Decimal.equal?(monthly, 0)

      delete_budget_tables()
      assert Budgets.Manager.limit_spend(subject) == nil
      assert Budgets.Manager.topup_spend(Ecto.UUID.generate()) == nil

      delete_budget_tables()
      assert Budgets.Manager.reset_monthly_counters() == 0
      assert Budgets.Manager.clear_topup_counters() == 0

      # A fail-open path that repairs the tables leaves both owned by the
      # owner GenServer.
      delete_budget_tables()

      assert {:ok, %{monthly_micro: 0, period: _}} =
               Budgets.Manager.reserve(subject, Decimal.new("10"), Decimal.new("1"))

      assert :ets.whereis(@budgets_table) != :undefined
      assert :ets.whereis(@credits_table) != :undefined
      assert :ets.info(@budgets_table, :owner) == Process.whereis(Budgets.Manager)
      assert :ets.info(@credits_table, :owner) == Process.whereis(Budgets.Manager)

      # After a clean restart the cache works again: seeded entry + hold/release.
      restart_owner!(Budgets.Manager, @budgets_table)
      :ets.insert(@budgets_table, {{subject, :monthly}, 0, true, period})

      assert {:ok, hold2} =
               Budgets.Manager.reserve(subject, Decimal.new("10"), Decimal.new("1"))

      assert hold2.monthly_micro == 1_000_000
      assert :ok = Budgets.Manager.release(subject, hold2)
      assert Budgets.Manager.limit_spend(subject) == nil
    end
  end

  describe "Routing.Cache fail-open (P-OTP 2)" do
    test "a missing cache table behaves as a miss and computes from the caller" do
      :ets.delete(@routing_table)
      assert :ets.whereis(@routing_table) == :undefined

      assert Routing.Cache.fetch_routes("model-missing", :global, fn -> [:from_db] end) ==
               [:from_db]

      assert Routing.Cache.fetch_accessible_models("group-missing", "member-missing", fn ->
               [:from_db]
             end) == [:from_db]

      restart_owner!(Routing.Cache, @routing_table)
      calls = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(calls, 1, 1)
        [:cached]
      end

      assert Routing.Cache.fetch_routes("model-restored", :global, compute) == [:cached]
      assert Routing.Cache.fetch_routes("model-restored", :global, compute) == [:cached]
      assert :counters.get(calls, 1) == 1
    end
  end

  describe "DashboardCache fail-open (P-OTP 2)" do
    test "missing table computes uncached, writes are no-ops and compute errors propagate" do
      key = {:otp_wave_dashboard, System.unique_integer([:positive])}

      :ets.delete(@dashboard_table)
      assert :ets.whereis(@dashboard_table) == :undefined

      assert {:computed, pid} =
               DashboardCache.fetch_or_compute(key, fn -> {:computed, self()} end)

      assert pid == self()
      assert :ets.whereis(@dashboard_table) == :undefined

      assert :ok = DashboardCache.put(key, %{v: 1}, 5_000)
      assert :ok = DashboardCache.invalidate(key)
      assert :ok = DashboardCache.invalidate_all()
      assert DashboardCache.invalidate_matching(fn _ -> true end) == 0
      assert DashboardCache.fetch(key) == :miss
      assert DashboardCache.sweep_expired() == 0

      assert_raise ArgumentError, "boom", fn ->
        DashboardCache.fetch_or_compute(key, fn -> raise ArgumentError, "boom" end)
      end

      restart_owner!(DashboardCache, @dashboard_table)
      calls = :counters.new(1, [:atomics])

      compute = fn ->
        :counters.add(calls, 1, 1)
        %{v: :cached}
      end

      assert DashboardCache.fetch_or_compute(key, compute) == %{v: :cached}
      assert DashboardCache.fetch_or_compute(key, compute) == %{v: :cached}
      assert :counters.get(calls, 1) == 1
    end
  end

  defp delete_budget_tables do
    if :ets.whereis(@budgets_table) != :undefined, do: :ets.delete(@budgets_table)
    if :ets.whereis(@credits_table) != :undefined, do: :ets.delete(@credits_table)
    :ok
  end

  defp restart_owner!(mod, table) do
    old = Process.whereis(mod)
    assert is_pid(old)

    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, _reason}, 5_000

    wait_for_table!(mod, table, old, 200)
  end

  defp wait_for_table!(_mod, _table, _old, 0) do
    flunk("supervised owner did not recreate its ETS table in time")
  end

  defp wait_for_table!(mod, table, old, attempts) do
    new = Process.whereis(mod)

    if is_pid(new) and new != old and :ets.whereis(table) != :undefined do
      :ok
    else
      receive do
      after
        5 -> :ok
      end

      wait_for_table!(mod, table, old, attempts - 1)
    end
  end

  defp ensure_owner!(mod, table) do
    if :ets.whereis(table) == :undefined do
      if is_pid(Process.whereis(mod)), do: restart_owner!(mod, table)
    end

    :ok
  end
end
