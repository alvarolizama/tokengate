defmodule Tokengate.Logs.PartitionWorkerRetryTest do
  @moduledoc """
  `perform/1` used to return `:ok` even when a maintenance step failed, so Oban
  recorded a successful run and never applied `max_attempts: 3`: a transient
  failure of `ensure_upcoming_partitions` left the day without its partition and
  every insert fell into `request_logs_default` until the next nightly backfill.

  These tests pin the job result contract: `:ok` only when every step succeeded,
  `{:error, {:steps_failed, names}}` otherwise, with the failed step names sorted
  and stable. The steps stay isolated (the rest still run), and every step is
  idempotent, so a retry re-runs only what had not been done.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Logs.PartitionWorker

  describe "steps_result/1" do
    test "is :ok when every step succeeded" do
      assert PartitionWorker.steps_result(%{
               ensure_upcoming_partitions: :ok,
               cleanup_old_partitions: :ok,
               prune_default_partition: :ok
             }) == :ok
    end

    test "is :ok for an empty plan" do
      assert PartitionWorker.steps_result(%{}) == :ok
    end

    test "reports the failed steps so Oban retries the job" do
      assert {:error, {:steps_failed, [:cleanup_old_partitions, :prune_default_partition]}} =
               PartitionWorker.steps_result(%{
                 ensure_upcoming_partitions: :ok,
                 cleanup_old_partitions: {:error, %RuntimeError{message: "boom"}},
                 prune_default_partition: {:error, {:exit, :boom}}
               })
    end

    test "the names come back sorted, so the error is stable" do
      assert {:error, {:steps_failed, [:a_step, :z_step]}} =
               PartitionWorker.steps_result(%{
                 z_step: {:error, :reason},
                 a_step: {:error, :reason},
                 m_step: :ok
               })
    end
  end

  describe "run_steps/1 piped into steps_result/1" do
    test "a raising step makes the job result an error" do
      agent = start_supervised!({Agent, fn -> [] end})

      results =
        PartitionWorker.run_steps([
          {:ensure_upcoming_partitions, fn -> Agent.update(agent, &[:ensure | &1]) end},
          {:prune_default_partition, fn -> raise "boom" end},
          {:prune_shadow_evaluations, fn -> Agent.update(agent, &[:shadow | &1]) end}
        ])

      assert results.ensure_upcoming_partitions == :ok
      assert {:error, %RuntimeError{message: "boom"}} = results.prune_default_partition

      # The other steps still ran: one broken step must not cancel the rest.
      assert agent |> Agent.get(&Enum.reverse/1) == [:ensure, :shadow]

      assert {:error, {:steps_failed, [:prune_default_partition]}} =
               PartitionWorker.steps_result(results)
    end

    test "a throwing step is reported too" do
      results =
        PartitionWorker.run_steps([
          {:backfill_default_partitions, fn -> throw(:boom) end}
        ])

      assert {:error, {:steps_failed, [:backfill_default_partitions]}} =
               PartitionWorker.steps_result(results)
    end

    test "a plan whose steps all succeed yields :ok" do
      results =
        PartitionWorker.run_steps([
          {:ensure_upcoming_partitions, fn -> :ok end},
          {:cleanup_old_partitions, fn -> :ok end}
        ])

      assert PartitionWorker.steps_result(results) == :ok
    end
  end

  describe "maintenance_steps/0" do
    test "the plan is unchanged: ensure first, DROP of expired partitions before the prune" do
      names = PartitionWorker.maintenance_steps() |> Enum.map(&elem(&1, 0))

      assert names == [
               :ensure_upcoming_partitions,
               :cleanup_old_partitions,
               :backfill_default_partitions,
               :prune_default_partition,
               :prune_shadow_evaluations
             ]
    end
  end
end
