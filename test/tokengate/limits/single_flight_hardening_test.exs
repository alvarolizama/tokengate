defmodule Tokengate.SingleFlightHardeningTest do
  @moduledoc """
  Regression tests for single-flight cold-start seeding in `TokenBudget` and
  `Budgets.Manager` (adversarial review of PM-2):

    * followers must never proceed against an unseeded ETS counter while the
      leader has not confirmed the seed (even after >500 ms, the old budget);
    * followers recover via process monitoring when a leader dies with `:kill`
      (no orphaned loading markers left behind);
    * the single-flight still runs ONE aggregate per key in the callers.

  Synchronization uses `:sys.suspend` / `:sys.resume` on the coordinator
  GenServer plus `Process.info/2` mailbox inspections and `:sys.get_state`
  barriers — never `Process.sleep/1` or DB table locks.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.{Accounts, Logs, Repo}
  alias Tokengate.Budgets
  alias Tokengate.Limits.TokenBudget

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})
    on_exit(fn -> safely_resume(TokenBudget) && safely_resume(Budgets.Manager) end)
    :ok
  end

  defp safely_resume(server) do
    try do
      :sys.resume(server)
    catch
      _, _ -> :ok
    end
  end

  defp wait_queue_len(server, min_msgs, tries \\ 5_000)

  defp wait_queue_len(_server, _min, 0),
    do: flunk("expected messages never queued in GenServer mailbox")

  defp wait_queue_len(server, min_msgs, tries) do
    {:message_queue_len, len} = Process.info(Process.whereis(server), :message_queue_len)
    if len >= min_msgs, do: :ok, else: wait_queue_len(server, min_msgs, tries - 1)
  end

  defp wait_loading_entry(server, key, tries \\ 2_000)
  defp wait_loading_entry(_server, _key, 0), do: raise("loading entry never registered")

  defp wait_loading_entry(server, key, tries) do
    loading = Map.get(:sys.get_state(server), :loading, %{})
    if Map.has_key?(loading, key), do: :ok, else: wait_loading_entry(server, key, tries - 1)
  end

  defp user_and_member_fixture do
    u = System.unique_integer([:positive])

    {:ok, group} =
      Accounts.create_group(%{
        "name" => "SF Group #{u}",
        "monthly_budget_per_user_usd" => "1000.00"
      })

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "sf-#{u}@example.com",
        "name" => "SF #{u}",
        "password" => "ValidPassword123"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

    {user, member}
  end

  describe "TokenBudget single-flight safety" do
    test "followers never proceed against unseeded ETS while leader seed is unconfirmed (>650ms)" do
      provider_model_id = Ecto.UUID.generate()
      table_key = {provider_model_id, :tokens}
      :ets.delete(:tokengate_token_budgets, table_key)
      on_exit(fn -> :ets.delete(:tokengate_token_budgets, table_key) end)

      {_user, member} = user_and_member_fixture()

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: member.user_id,
          subject_type: "user",
          model_requested: "sf-token",
          provider_model_id: provider_model_id,
          prompt_tokens: 800,
          completion_tokens: 0,
          status_code: 200,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      limit = %{unit: :tokens, amount: 100_000, since: nil}
      parent = self()

      handler_id = "sf-agg-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:tokengate, :repo, :query],
        fn _e, _m, meta, _c -> send(parent, {:q, self(), meta[:query] || ""}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # Suspend coordinator BEFORE leader starts: every join_seed queues in its mailbox.
      :sys.suspend(TokenBudget)

      leader =
        Task.async(fn ->
          send(parent, {:done, self(), TokenBudget.reserve(provider_model_id, limit, 50)})
        end)

      followers =
        for _ <- 1..5 do
          Task.async(fn ->
            send(parent, {:done, self(), TokenBudget.reserve(provider_model_id, limit, 50)})
          end)
        end

      all_pids = [leader.pid | Enum.map(followers, & &1.pid)]

      try do
        assert :ok = wait_queue_len(TokenBudget, 6)
        assert :ets.lookup(:tokengate_token_budgets, table_key) == []

        # >650ms total (old follower wait budget was 500ms): with no confirmed
        # leader/seed written, not a single follower may finish.
        for _ <- 1..5 do
          refute_receive {:done, _pid, _res}, 130
        end

        assert :ets.lookup(:tokengate_token_budgets, table_key) == []
      after
        safely_resume(TokenBudget)
      end

      results =
        for pid <- all_pids do
          assert_receive {:done, ^pid, res}, 10_000
          res
        end

      _ = Task.await(leader)
      Enum.each(followers, &Task.await/1)

      assert Enum.all?(results, &match?({:ok, _}, &1))
      # 800 DB tokens + 6 * 50 bumps = 1,100 (DB history preserved, bumps not lost).
      assert TokenBudget.used_today(provider_model_id, :tokens, nil) == 1_100

      # Single-flight still holds: one aggregate SQL from the caller tasks.
      queries = flush_caller_queries(all_pids, [])

      aggregate_qs =
        Enum.filter(
          queries,
          &(String.contains?(&1, "SUM") and String.contains?(&1, "provider_model_id"))
        )

      assert length(aggregate_qs) == 1
    end

    test "killing the leader with :kill wakes followers via monitor retry and still seeds from DB" do
      provider_model_id = Ecto.UUID.generate()
      table_key = {provider_model_id, :tokens}
      :ets.delete(:tokengate_token_budgets, table_key)
      on_exit(fn -> :ets.delete(:tokengate_token_budgets, table_key) end)

      {_user, member} = user_and_member_fixture()

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: member.user_id,
          subject_type: "user",
          model_requested: "sf-token-kill",
          provider_model_id: provider_model_id,
          prompt_tokens: 400,
          completion_tokens: 0,
          status_code: 200,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      limit = %{unit: :tokens, amount: 100_000, since: nil}
      parent = self()

      # Coordinator stays live while leader runs its SQL; then we suspend it so
      # the leader blocks on GenServer.call({:seed, ...}) with no DB query open.
      leader_pid =
        spawn(fn ->
          send(parent, {:leader_out, self(), TokenBudget.reserve(provider_model_id, limit, 50)})
        end)

      :ok = wait_loading_entry(TokenBudget, table_key)
      :sys.suspend(TokenBudget)

      # Wait until leader's {:seed, ...} call is already in the coordinator mailbox.
      assert :ok = wait_seed_message_queued(leader_pid)

      followers =
        for _ <- 1..3 do
          spawn(fn ->
            receive do
              :go ->
                send(
                  parent,
                  {:follower_done, self(), TokenBudget.reserve(provider_model_id, limit, 50)}
                )
            end
          end)
        end

      try do
        # Brutal kill with no open DB query: leader dies without running `after`.
        Process.exit(leader_pid, :kill)
        refute Process.alive?(leader_pid)

        Enum.each(followers, &send(&1, :go))

        for _ <- 1..5 do
          refute_receive {:follower_done, _pid, _res}, 130
        end
      after
        safely_resume(TokenBudget)
      end

      for pid <- followers do
        assert_receive {:follower_done, ^pid, {:ok, _}}, 10_000
      end

      # 400 DB tokens + 3 surviving followers * 50 = 550 (dead leader bumped nothing).
      assert TokenBudget.used_today(provider_model_id, :tokens, nil) == 550
      refute Map.has_key?(Map.get(:sys.get_state(TokenBudget), :loading, %{}), table_key)
      assert :ets.match(:tokengate_token_budgets, {{:loading, :_}, :_, :_, :_}) == []
    end
  end

  describe "Budgets.Manager single-flight safety" do
    test "followers do not admit spend against exhausted DB limit while seed is unconfirmed" do
      {user, member} = user_and_member_fixture()

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: user.id,
          subject_type: "user",
          model_requested: "sf-budget",
          status_code: 200,
          provider_cost_usd: Decimal.new("150.00"),
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      subject = {:user, user.id}
      key = {:limit, subject}
      :ets.delete(:tokengate_credits, key)
      on_exit(fn -> :ets.delete(:tokengate_credits, key) end)

      plan = %{
        subject: subject,
        limit_usd: Decimal.new("100.00"),
        unlimited?: false,
        topups: []
      }

      parent = self()
      :sys.suspend(Budgets.Manager)

      leader =
        Task.async(fn ->
          send(parent, {:done, self(), Budgets.Manager.reserve_plan(plan, Decimal.new("1.00"))})
        end)

      followers =
        for _ <- 1..4 do
          Task.async(fn ->
            send(
              parent,
              {:done, self(), Budgets.Manager.reserve_plan(plan, Decimal.new("1.00"))}
            )
          end)
        end

      try do
        assert :ok = wait_queue_len(Budgets.Manager, 5)
        assert :ets.lookup(:tokengate_credits, key) == []

        for _ <- 1..4 do
          refute_receive {:done, _pid, _res}, 130
        end
      after
        safely_resume(Budgets.Manager)
      end

      results =
        for pid <- [leader.pid | Enum.map(followers, & &1.pid)] do
          assert_receive {:done, ^pid, res}, 10_000
          res
        end

      _ = Task.await(leader)
      Enum.each(followers, &Task.await/1)

      # All 5 requests see the DB spend of 150 > cap 100 and are rejected.
      assert Enum.all?(results, &match?({:error, {:budget_exceeded, _}}, &1))
      assert Budgets.Manager.limit_spend(subject).consumed_micro >= 150_000_000
    end
  end

  # Non-destructive inspection of the suspended GenServer mailbox (pure VM read).
  defp wait_seed_message_queued(leader_pid, tries \\ 5_000)

  defp wait_seed_message_queued(_leader_pid, 0),
    do: raise("leader {:seed} call never reached coordinator mailbox")

  defp wait_seed_message_queued(leader_pid, tries) do
    {:messages, msgs} = Process.info(Process.whereis(TokenBudget), :messages)

    queued? =
      Enum.any?(msgs, fn
        {:"$gen_call", {pid, _tag}, {:seed, _key, _micro, _stamp, _since, _force}} ->
          pid == leader_pid

        _ ->
          false
      end)

    if queued?, do: :ok, else: wait_seed_message_queued(leader_pid, tries - 1)
  end

  defp flush_caller_queries(pids, acc) do
    receive do
      {:q, pid, q} -> flush_caller_queries(pids, if(pid in pids, do: [q | acc], else: acc))
    after
      50 -> Enum.reverse(acc)
    end
  end
end
