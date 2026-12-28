defmodule Tokengate.Logs.PartitionWorkerLockTest do
  @moduledoc """
  The fast path of the daily partition creation must not queue an unbounded
  lock wait on `request_logs`.

  `CREATE TABLE x PARTITION OF request_logs` asks ACCESS EXCLUSIVE on the
  parent and Postgres grants locks in queue order, so any transaction holding
  ACCESS SHARE parks the DDL — and every proxy INSERT behind it — until the
  contention clears. The fast path therefore creates the standalone table and
  attaches it under `SET LOCAL lock_timeout`, exactly like the DROP of the
  expired partitions.

  These tests assert the SHAPE of the statements (no `PARTITION OF`, a bounded
  `lock_timeout`, an `ATTACH PARTITION`) and that the resulting partition is the
  same one over the same range: the fix is about locking, not about which
  partitions are created.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Logs.PartitionWorker
  alias Tokengate.Repo

  @future ~D[2099-05-01]

  test "the fast path attaches under a bounded lock_timeout instead of CREATE TABLE ... PARTITION OF" do
    {{:ok, :created}, queries} =
      capture_queries(fn -> PartitionWorker.ensure_partition(@future) end)

    name = PartitionWorker.partition_name(@future)

    # The partition exists and is attached to request_logs.
    assert name in PartitionWorker.list_partition_names()

    # No statement asks ACCESS EXCLUSIVE on the parent by declaring the table
    # a partition at creation time.
    refute Enum.any?(queries, &String.contains?(&1, "PARTITION OF request_logs"))

    # The wait is bounded, and the table is attached instead.
    assert Enum.any?(queries, &String.starts_with?(&1, "SET LOCAL lock_timeout"))
    assert Enum.any?(queries, &String.contains?(&1, "ATTACH PARTITION #{name}"))
  end

  test "the created partition covers the same range and receives the day's rows" do
    assert {:ok, :created} = PartitionWorker.ensure_partition(@future)

    name = PartitionWorker.partition_name(@future)

    # A row for that day lands in the new partition, not in the default one.
    raw_log_insert(@future)

    assert rows_in(name) == 1
    assert rows_in_default_between(@future, Date.add(@future, 1)) == 0
  end

  test "a second ensure is a no-op (:exists), the range is not re-attached" do
    assert {:ok, :created} = PartitionWorker.ensure_partition(@future)
    assert {:ok, :exists} = PartitionWorker.ensure_partition(@future)
  end

  defp raw_log_insert(%Date{} = day) do
    Repo.query!(
      """
      INSERT INTO request_logs (id, model_requested, inserted_at)
      VALUES ($1, 'lock-test-model', $2)
      """,
      [Ecto.UUID.dump!(Ecto.UUID.generate()), DateTime.new!(day, ~T[12:00:00])]
    )
  end

  defp rows_in(table) do
    Repo.query!("SELECT count(*) FROM #{table}").rows |> List.flatten() |> hd()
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

  # Runs `fun` while recording every SQL statement Ecto sends.
  defp capture_queries(fun) do
    test_pid = self()
    handler_id = "partition-worker-lock-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, pid ->
        case Map.get(metadata, :query) do
          query when is_binary(query) -> send(pid, {:statement, query})
          _ -> :ok
        end
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {fun.(), drain_statements([])}
  end

  defp drain_statements(acc) do
    receive do
      {:statement, query} -> drain_statements([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
