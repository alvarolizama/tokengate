defmodule Tokengate.OtpWaveCacheAndBudgetsTest do
  @moduledoc """
  OTP-wave tests for cold-start single-flight seeding (PM-2), ETS purges
  (OTP-8) and chunked routing-cache stagger (OTP-11).

  `async: false`: the ETS tables and the global limits/notifications/routing
  caches are VM singletons; the single-flight probes also share the sandbox
  connection across the Task processes.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.{Accounts, Credits, Logs}
  alias Tokengate.Budgets
  alias Tokengate.Limits.TokenBudget

  describe "PM-2 Budgets.Manager limit seed single-flight" do
    test "20 concurrent cold-start reserve_plan calls run the seed aggregate once" do
      {user, member} = member_fixture()
      subject = {:user, user.id}

      log_request!(user, member, "5.00")

      key = {:limit, subject}
      :ets.delete(:tokengate_credits, key)

      on_exit(fn -> :ets.delete(:tokengate_credits, key) end)

      plan = %{
        subject: subject,
        limit_usd: Decimal.new("100.00"),
        unlimited?: false,
        topups: []
      }

      {queries, _results} =
        count_seed_queries(20, &limit_seed_query?/1, fn ->
          Budgets.Manager.reserve_plan(plan, Decimal.new("1.00"))
        end)

      assert length(queries) == 1

      assert %{consumed_micro: consumed} = Budgets.Manager.limit_spend(subject)
      assert consumed == 5_000_000 + 20 * 1_000_000
    end
  end

  describe "PM-2 Budgets.Manager top-up seed single-flight" do
    test "20 concurrent cold-start reserve_plan calls run the top-up seed query once" do
      {user, member} = member_fixture()
      subject = {:user, user.id}

      {:ok, topup} = Credits.Topups.create(%{"user_id" => user.id, "amount_usd" => "10.00"})

      # Leaves 0.50 remaining in the pocket (9.50 consumed out of 10.00).
      log_request!(user, member, "9.50", credit_topup_id: topup.id)

      key = {:topup, topup.id}
      :ets.delete(:tokengate_credits, key)

      on_exit(fn ->
        :ets.delete(:tokengate_credits, key)
        :ets.delete(:tokengate_credits, {:limit, subject})
        :ets.delete(:tokengate_budgets, {:sync_pending, subject})
      end)

      plan = %{
        subject: subject,
        limit_usd: nil,
        unlimited?: false,
        topups: [topup]
      }

      {queries, results} =
        count_seed_queries(20, &topup_seed_query?/1, fn ->
          Budgets.Manager.reserve_plan(plan, Decimal.new("0.60"))
        end)

      assert length(queries) == 1

      # The seeded 9.50 is the number used: the first 0.60 hold passes
      # (9.50 < 10.00), the next sees 10.10 already at/over the cap and is
      # rejected.
      granted = Enum.count(results, &match?({:ok, %{kind: :topup}}, &1))
      rejected = Enum.count(results, &match?({:error, {:budget_exceeded, _}}, &1))
      assert granted == 1
      assert rejected == 19
    end

    test "20 concurrent cold-start TokenBudget.reserve calls run the seed aggregate once" do
      {user, member} = member_fixture()
      provider_model_id = Ecto.UUID.generate()
      table_key = {provider_model_id, :tokens}
      :ets.delete(:tokengate_token_budgets, table_key)
      on_exit(fn -> :ets.delete(:tokengate_token_budgets, table_key) end)

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: user.id,
          subject_type: "user",
          model_requested: "otp-wave-token",
          provider_model_id: provider_model_id,
          prompt_tokens: 100,
          completion_tokens: 50,
          status_code: 200,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      limit = %{unit: :tokens, amount: 1_000}

      {queries, _results} =
        count_seed_queries(20, &token_budget_seed_query?/1, fn ->
          TokenBudget.reserve(provider_model_id, limit, 10)
        end)

      assert length(queries) == 1
      assert TokenBudget.used_today(provider_model_id, :tokens) == 150 + 20 * 10
    end
  end

  describe "OTP-8 ETS purge" do
    test "Limits.Manager sweep deletes idle zero concurrency rows and keeps active ones" do
      unique = System.unique_integer([:positive])
      zero_key = "otp8-zero-#{unique}"
      active_key = "otp8-active-#{unique}"

      :ets.insert(:tokengate_inflight, {zero_key, 0})
      :ets.insert(:tokengate_inflight, {active_key, 2})

      on_exit(fn ->
        :ets.delete(:tokengate_inflight, zero_key)
        :ets.delete(:tokengate_inflight, active_key)
      end)

      manager = Process.whereis(Tokengate.Limits.Manager)
      send(manager, :sweep)
      _ = :sys.get_state(manager)

      assert :ets.lookup(:tokengate_inflight, zero_key) == []
      assert :ets.lookup(:tokengate_inflight, active_key) == [{active_key, 2}]
    end

    test "Notifications sweep deletes expired throttles, keeps live ones and settings" do
      unique = System.unique_integer([:positive])
      old_key = {:throttle, {:api_key_disabled, "old-#{unique}"}}
      live_key = {:throttle, {:api_key_disabled, "live-#{unique}"}}
      now = System.monotonic_time(:millisecond)

      :ets.insert(:tokengate_notifications, {old_key, now - 48 * 60 * 60 * 1000})
      :ets.insert(:tokengate_notifications, {live_key, now})

      on_exit(fn ->
        :ets.delete(:tokengate_notifications, old_key)
        :ets.delete(:tokengate_notifications, live_key)
      end)

      pid = Process.whereis(Tokengate.Notifications)
      send(pid, :sweep)
      _ = :sys.get_state(pid)

      assert :ets.lookup(:tokengate_notifications, old_key) == []
      assert :ets.lookup(:tokengate_notifications, live_key) == [{live_key, now}]
      assert :ets.lookup(:tokengate_notifications, {:settings}) != []
    end
  end

  describe "OTP-11 Routing.Cache stagger" do
    test "invalidate_all staggers more than one chunk of entries without dropping any" do
      table = Tokengate.Routing.Cache.table()
      :ets.delete_all_objects(table)
      now = System.monotonic_time(:millisecond)

      entries =
        for i <- 1..700 do
          {{:accessible_models, "group-otp11", "m#{i}"}, [:model], now + 60_000}
        end

      :ets.insert(table, entries)

      on_exit(fn -> :ets.delete_all_objects(table) end)

      :ok = Tokengate.Routing.Cache.invalidate_all()

      after_entries = :ets.tab2list(table)
      assert length(after_entries) == 700
      now_after = System.monotonic_time(:millisecond)

      assert Enum.all?(after_entries, fn {_key, _value, deadline} ->
               is_integer(deadline) and deadline <= now_after + 1_000
             end)
    end
  end

  # Runs `fun` from `n` synchronized Task processes while counting the repo
  # queries (emitted by those task pids) that the matcher accepts. Returns
  # `{matched_queries, task_results}`.
  defp count_seed_queries(n, matcher, fun) do
    handler_id = "otp-wave-seed-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:repo_query, self(), metadata[:query] || ""})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {results, task_pids} = concurrent_calls(n, fun)
    queries = collect_seed_queries(task_pids, matcher, [])
    {queries, results}
  end

  defp limit_seed_query?(query) do
    String.contains?(query, "SUM") and String.contains?(query, "provider_cost_usd")
  end

  defp topup_seed_query?(query) do
    String.contains?(query, "topup_consumption_counters") or
      Regex.match?(~r/credit_topup_id"\s*=\s*\$/, query)
  end

  defp token_budget_seed_query?(query) do
    String.contains?(query, "request_logs") and String.contains?(query, "provider_model_id")
  end

  defp concurrent_calls(n, fun) do
    parent = self()

    tasks =
      for _ <- 1..n do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> :ok
          end

          fun.()
        end)
      end

    for _ <- 1..n, do: assert_receive({:ready, _pid}, 5_000)
    pids = Enum.map(tasks, & &1.pid)
    Enum.each(pids, &send(&1, :go))
    {Task.await_many(tasks, 15_000), pids}
  end

  defp collect_seed_queries(pids, matcher, acc) do
    receive do
      {:repo_query, pid, query} ->
        acc =
          if pid in pids and is_binary(query) and matcher.(query) do
            [query | acc]
          else
            acc
          end

        collect_seed_queries(pids, matcher, acc)
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp member_fixture do
    suffix = System.unique_integer([:positive])

    {:ok, group} =
      Accounts.create_group(%{
        "name" => "OTP Wave #{suffix}",
        "monthly_budget_per_user_usd" => "100.00"
      })

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "otpwave#{suffix}@example.com",
        "name" => "OTP Wave User",
        "password" => "ValidPassword123"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

    {user, member}
  end

  defp log_request!(user, member, cost, opts \\ []) do
    {:ok, _} =
      Logs.log_request(
        %{
          group_member_id: member.id,
          user_id: user.id,
          subject_type: "user",
          model_requested: "otp-wave",
          status_code: 200,
          provider_cost_usd: Decimal.new(cost),
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        }
        |> Map.merge(Map.new(opts))
      )

    :ok
  end
end
