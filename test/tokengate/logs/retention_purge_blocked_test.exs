defmodule Tokengate.Logs.RetentionPurgeBlockedTest do
  @moduledoc """
  A purge that cannot drop one partition must still drop the rest, and must say so.

  In production an operator clicked "Purge history" with five months of daily
  partitions and nothing moved. `cleanup_old_partitions/1` ran the DROPs in a
  plain `Enum.map` with `Repo.query!/2`: `DROP TABLE` needs an ACCESS EXCLUSIVE
  lock, so a long read holding one partition made that statement wait, the wait
  ran into the DBConnection timeout, and the raise took the WHOLE purge with it —
  including the partitions before it in the list and the default/rollup steps
  after it. The page then reported a purge with the history intact.

  Now each DROP is its own transaction with a `lock_timeout`, a failure is named
  in the log, and the count of what is still expired goes back to the operator.

  A dependent view is the deterministic stand-in for a held partition: Postgres
  refuses the DROP, the same code path that a lock gives up on runs.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Logs.PartitionWorker
  alias Tokengate.Logs.Retention
  alias Tokengate.Repo

  @blocked ~D[2020-07-01]
  @free ~D[2020-07-02]

  defp partition_exists?(name) do
    Repo.query!("SELECT to_regclass($1)", ["public." <> name]).rows != [[nil]]
  end

  defp block_partition(name) do
    Repo.query!("CREATE VIEW retention_blocker AS SELECT id FROM #{name}")
    on_exit(fn -> Repo.query!("DROP VIEW IF EXISTS retention_blocker") end)
  end

  setup do
    {:ok, :created} = PartitionWorker.ensure_partition(@blocked)
    {:ok, :created} = PartitionWorker.ensure_partition(@free)
    :ok
  end

  test "a partition that cannot be dropped does not stop the others" do
    blocked = PartitionWorker.partition_name(@blocked)
    free = PartitionWorker.partition_name(@free)

    block_partition(blocked)

    assert {:ok, dropped} = PartitionWorker.cleanup_old_partitions(0)

    assert free in dropped
    refute blocked in dropped

    assert partition_exists?(free) == false
    assert partition_exists?(blocked)
  end

  test "the purge reports what is still expired after it runs" do
    blocked = PartitionWorker.partition_name(@blocked)
    block_partition(blocked)

    assert {:ok, result} = Retention.purge()

    assert blocked not in result.partitions_dropped
    assert PartitionWorker.partition_name(@free) in result.partitions_dropped
    assert result.partitions_failed >= 1
    assert partition_exists?(blocked)
  end

  test "a manual purge takes the whole default-partition backlog, not one day" do
    # The nightly job is bounded to one expired day per run so it cannot spend an
    # hour on a backlog; the operator's click is an explicit order, so it takes
    # the backlog. Three stranded days below the cutoff.
    today = Date.utc_today()

    for offset <- [120, 121, 122] do
      day = Date.add(today, -offset)

      Repo.query!(
        """
        INSERT INTO request_logs (id, model_requested, inserted_at)
        VALUES ($1, 'retention-test', $2)
        """,
        [Ecto.UUID.dump!(Ecto.UUID.generate()), DateTime.new!(day, ~T[12:00:00])]
      )
    end

    before =
      Repo.query!("SELECT count(*) FROM request_logs_default").rows |> List.flatten() |> hd()

    assert before >= 3

    assert {:ok, result} = Retention.purge()

    assert result.default.deleted >= 3

    after_count =
      Repo.query!("SELECT count(*) FROM request_logs_default").rows |> List.flatten() |> hd()

    assert after_count == before - result.default.deleted
  end
end
