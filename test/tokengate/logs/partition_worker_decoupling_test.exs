defmodule Tokengate.Logs.PartitionWorkerDecouplingTest do
  @moduledoc """
  The nightly maintenance must finish the step that bounds the partition count.

  `perform/1` used to run the DROP of the expired partitions LAST, behind a prune
  of the default partition with no bound of its own. One slow or failing prune
  therefore skipped the DROP for as long as the problem lasted, and an instance
  sitting at 90 days of retention was carrying 144 partitions.

  Two things fix it: every step is isolated (a failure is logged and the rest
  still run) and the DROP comes before the prune.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Logs.PartitionWorker
  alias Tokengate.Repo

  test "a failing step does not cancel the ones after it" do
    agent = start_supervised!({Agent, fn -> [] end})

    results =
      PartitionWorker.run_steps([
        {:cleanup_old_partitions, fn -> Agent.update(agent, &[:cleanup | &1]) end},
        {:prune_default_partition, fn -> raise "boom" end},
        {:prune_shadow_evaluations, fn -> Agent.update(agent, &[:shadow | &1]) end}
      ])

    assert results.cleanup_old_partitions == :ok
    assert {:error, %RuntimeError{message: "boom"}} = results.prune_default_partition
    assert results.prune_shadow_evaluations == :ok

    assert agent |> Agent.get(&Enum.reverse/1) == [:cleanup, :shadow]
  end

  test "the plan drops the expired partitions BEFORE pruning the default one" do
    names = PartitionWorker.maintenance_steps() |> Enum.map(&elem(&1, 0))

    drop = Enum.find_index(names, &(&1 == :cleanup_old_partitions))
    prune = Enum.find_index(names, &(&1 == :prune_default_partition))

    assert drop < prune
  end

  test "the default prune is bounded per run and resumes on the next one" do
    today = Date.utc_today()
    first_day = Date.add(today, -120)
    second_day = Date.add(today, -119)

    raw_log_insert(first_day)
    raw_log_insert(second_day)

    assert rows_in_default_between(first_day, Date.add(first_day, 1)) == 1
    assert rows_in_default_between(second_day, Date.add(second_day, 1)) == 1

    # One expired day per run: the backlog drains over several nights instead of
    # holding the job (and the DROP behind it) for as long as it takes.
    assert {:ok, %{days: 1}} =
             PartitionWorker.prune_default_partition(retention_days: 90, max_days: 1)

    assert {:ok, %{days: 1}} =
             PartitionWorker.prune_default_partition(retention_days: 90, max_days: 1)

    assert rows_in_default_between(first_day, Date.add(first_day, 1)) == 0
    assert rows_in_default_between(second_day, Date.add(second_day, 1)) == 0
  end

  # A row with an old `inserted_at` and no partition covering it lands in
  # `request_logs_default`, which is exactly the stray this prune removes.
  defp raw_log_insert(%Date{} = day) do
    Repo.query!(
      """
      INSERT INTO request_logs (id, model_requested, inserted_at)
      VALUES ($1, 'stray-model', $2)
      """,
      [Ecto.UUID.dump!(Ecto.UUID.generate()), DateTime.new!(day, ~T[12:00:00])]
    )
  end

  defp rows_in_default_between(%Date{} = from_day, %Date{} = to_day) do
    Repo.query!(
      """
      SELECT count(*) FROM request_logs_default
      WHERE inserted_at >= $1::timestamp AND inserted_at < $2::timestamp
      """,
      [DateTime.new!(from_day, ~T[00:00:00]), DateTime.new!(to_day, ~T[00:00:00])]
    ).rows
    |> List.flatten()
    |> hd()
  end
end
