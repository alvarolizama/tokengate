defmodule Tokengate.Auditing.AuditWavePartitionAndExportTest do
  @moduledoc """
  Performance wave (WS5) — audit export and `Auditing.PartitionWorker`:

  * P-DB 4: the audit CSV is walked in keyset batches outside any transaction
    (cursor `{inserted_at, id}` matching `ORDER BY inserted_at DESC, id DESC`),
    so rows sharing a second are neither skipped nor repeated and no
    `idle in transaction` snapshot is held while the client downloads.
  * S7 backfill: `attach_with_backfill` disables the append-only trigger on
    `audit_logs_default` inside the same transaction as the DELETE/INSERT/ATTACH
    and re-enables it before commit; a rollback leaves it enabled and the rows
    untouched.
  * OTP-5: the DDL (DROP / ATTACH) runs under `SET LOCAL lock_timeout` and the
    fast path creates the partition standalone and attaches it (no
    `CREATE TABLE ... PARTITION OF` taking ACCESS EXCLUSIVE on the parent);
    the new monthly partition carries its indexes and the cloned append-only
    trigger.
  """

  use TokengateWeb.ConnCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Auditing
  alias Tokengate.Auditing.PartitionWorker
  alias Tokengate.Repo
  alias TokengateWeb.AuditExportController

  # ---------------------------------------------------------------------
  # P-DB 4 — keyset batches
  # ---------------------------------------------------------------------

  describe "audit CSV export: keyset batches outside a transaction" do
    setup do
      %{admin: admin, password: password} = admin_fixture()

      original = Application.get_env(:tokengate, :audit_export)
      Application.put_env(:tokengate, :audit_export, batch_size: 25)
      on_exit(fn -> Application.put_env(:tokengate, :audit_export, original) end)

      %{admin: admin, password: password}
    end

    test "80 rows with repeated timestamps come out complete, unique and ordered", %{
      conn: conn,
      admin: admin,
      password: password
    } do
      action = "wave.export.#{System.unique_integer([:positive])}"
      base = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(-3600, :second)

      # 80 rows over 20 distinct seconds: every second holds 4 rows, so a
      # timestamp-only cursor would skip or repeat rows inside a second.
      rows =
        for i <- 1..80 do
          ts = DateTime.add(base, div(i - 1, 4), :second)

          %{
            id: Ecto.UUID.dump!(Ecto.UUID.generate()),
            inserted_at: ts,
            user_id: Ecto.UUID.dump!(admin.id),
            actor_email: admin.email,
            actor_role: admin.global_role,
            action: action,
            entity_type: "wave",
            entity_id: "wave-#{i}",
            origin: "web",
            changes: %{}
          }
        end

      Repo.insert_all("audit_logs", rows)

      filters = %{action: action}

      # The batch walk yields exactly the full ordered listing, in batches of
      # 25 (4 batches for 80 rows: 25 + 25 + 25 + 5).
      full = Repo.all(Auditing.audit_logs_query(filters))

      batches = AuditExportController.batches(filters, batch_rows: 25) |> Enum.to_list()

      assert Enum.map(batches, &length/1) == [25, 25, 25, 5]

      assert List.flatten(Enum.map(batches, fn batch -> Enum.map(batch, & &1.id) end)) ==
               Enum.map(full, & &1.id)

      assert length(full) == 80
      assert length(Enum.uniq(Enum.map(full, & &1.id))) == 80

      # The GET goes through the same walk: 80 data lines + header, no repeated
      # entity_id, timestamps non-increasing.
      csv =
        conn
        |> login(admin, password)
        |> get(~p"/operations/audit/export?action=#{action}")
        |> Map.fetch!(:resp_body)

      lines = csv |> String.trim_trailing("\n") |> String.split("\n")
      assert length(lines) == 81
      [header | data] = lines
      assert header =~ "inserted_at"

      entity_ids = Enum.map(data, fn line -> line |> String.split(",") |> Enum.at(6) end)
      assert length(Enum.uniq(entity_ids)) == 80
      assert Enum.sort(entity_ids) == Enum.map(1..80, &"wave-#{&1}") |> Enum.sort()

      timestamps =
        Enum.map(data, fn line ->
          line |> String.split(",") |> hd() |> String.slice(0, 19)
        end)

      assert timestamps == Enum.sort(timestamps, :desc)
    end

    test "the export runs its batch queries outside any transaction", %{
      conn: conn,
      admin: admin,
      password: password
    } do
      action = "wave.export.tx.#{System.unique_integer([:positive])}"
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      rows =
        for i <- 1..30 do
          %{
            id: Ecto.UUID.dump!(Ecto.UUID.generate()),
            inserted_at: now,
            user_id: Ecto.UUID.dump!(admin.id),
            actor_email: admin.email,
            actor_role: admin.global_role,
            action: action,
            entity_type: "wave",
            entity_id: "tx-#{i}",
            origin: "web",
            changes: %{}
          }
        end

      Repo.insert_all("audit_logs", rows)

      logged_in = login(conn, admin, password)
      sqls = capture_sql(fn -> get(logged_in, ~p"/operations/audit/export?action=#{action}") end)

      audit_selects =
        Enum.filter(sqls, &(&1 =~ "FROM \"audit_logs\"" and &1 =~ "LIMIT"))

      # 30 rows at batch_size 25 = two batch queries (25 + 5).
      assert length(audit_selects) == 2

      # No transaction opened for the export: no BEGIN / COMMIT / SAVEPOINT and
      # no single unbounded SELECT over the whole window.
      refute Enum.any?(sqls, &(String.upcase(&1) in ["BEGIN", "COMMIT"]))
      refute Enum.any?(sqls, &(&1 =~ "SAVEPOINT"))
      refute Enum.any?(sqls, &(&1 =~ "FROM \"audit_logs\"" and not (&1 =~ "LIMIT")))
    end

    test "the cursor predicate carries the id tiebreak and the partition bound", %{
      admin: admin
    } do
      action = "wave.export.cursor.#{System.unique_integer([:positive])}"

      for i <- 1..30 do
        {:ok, _} =
          Auditing.log(admin, action, "wave", "cursor-#{i}", %{}, %{origin: "web"})
      end

      sqls =
        capture_sql(fn ->
          AuditExportController.batches(%{action: action}, batch_rows: 25) |> Enum.to_list()
        end)

      batch_sqls = Enum.filter(sqls, &(&1 =~ "FROM \"audit_logs\"" and &1 =~ "LIMIT"))
      assert length(batch_sqls) == 2

      # The second batch (after the cursor) filters on the pair, not on the
      # timestamp alone.
      [first_batch, second_batch] = batch_sqls
      refute first_batch =~ "inserted_at\" <"
      assert second_batch =~ ~s("inserted_at" <=)
      assert second_batch =~ ~s("inserted_at" <)
      assert second_batch =~ ~s("id" <)
    end
  end

  # ---------------------------------------------------------------------
  # S7 backfill — append-only trigger disabled only inside the transaction
  # ---------------------------------------------------------------------

  describe "PartitionWorker.attach_with_backfill/2 and the append-only trigger" do
    test "moves the month out of default and leaves the trigger enabled" do
      month = ~D[2099-05-01]
      name = PartitionWorker.partition_name(month)
      at = DateTime.new!(month, ~T[12:00:00], "Etc/UTC")

      insert_default_row("wave-backfill-a", at)
      insert_default_row("wave-backfill-b", DateTime.add(at, 60, :second))

      assert rows_in_default_for(month) == 2

      assert {:ok, :backfilled} = PartitionWorker.ensure_partition(month)

      # The rows live in the monthly partition now, not in the default one.
      assert rows_in(name) == 2
      assert rows_in_default_for(month) == 0
      assert table_of("wave-backfill-a") == name
      assert table_of("wave-backfill-b") == name

      # The trigger is enabled on the parent, on default and on the new
      # partition (cloned by the ATTACH).
      assert trigger_enabled?("audit_logs")
      assert trigger_enabled?("audit_logs_default")
      assert trigger_enabled?(name)

      # The new partition carries the indexes copied from default.
      assert index_names(name) != []

      # And DELETE is still rejected by the append-only trigger.
      assert {:error, message} = delete_attempt("wave-backfill-a")
      assert message =~ "append-only"
    end

    test "a failed ATTACH rolls the DISABLE back and keeps the rows in default" do
      month = ~D[2099-06-01]
      name = PartitionWorker.partition_name(month)
      at = DateTime.new!(month, ~T[12:00:00], "Etc/UTC")

      insert_default_row("wave-rollback-a", at)

      # A pre-existing standalone table for the month with a row OUTSIDE the
      # month's range: the validated CHECK fails inside the transaction, after
      # the DISABLE TRIGGER and the DELETE.
      Repo.query!("CREATE TABLE #{name} (LIKE audit_logs_default INCLUDING ALL)")

      Repo.query!(
        """
        INSERT INTO #{name} (id, action, entity_type, entity_id, inserted_at)
        VALUES ($1, 'wave.rollback.stray', 'wave', 'stray', $2)
        """,
        [Ecto.UUID.dump!(Ecto.UUID.generate()), DateTime.new!(~D[2099-07-01], ~T[00:00:00])]
      )

      assert {:error, :default_conflict} = PartitionWorker.ensure_partition(month)

      # Rollback reverted the DELETE and the DISABLE TRIGGER.
      assert rows_in_default_for(month) == 1
      assert table_of("wave-rollback-a") == "audit_logs_default"
      assert trigger_enabled?("audit_logs_default")
      assert trigger_enabled?("audit_logs")

      # Append-only still enforced after the rollback.
      assert {:error, message} = delete_attempt("wave-rollback-a")
      assert message =~ "append-only"
    end
  end

  # ---------------------------------------------------------------------
  # OTP-5 — lock_timeout and standalone attach
  # ---------------------------------------------------------------------

  describe "PartitionWorker DDL: lock_timeout and standalone attach" do
    test "the fast path attaches under SET LOCAL lock_timeout, not PARTITION OF" do
      month = ~D[2099-08-01]
      name = PartitionWorker.partition_name(month)

      {{:ok, :created}, sqls} = capture_queries(fn -> PartitionWorker.ensure_partition(month) end)

      assert name in PartitionWorker.list_partition_names()
      assert trigger_enabled?(name)
      assert index_names(name) != []

      # No statement asks ACCESS EXCLUSIVE on the parent by declaring the table
      # a partition at creation time.
      refute Enum.any?(sqls, &String.contains?(&1, "PARTITION OF audit_logs"))

      assert Enum.any?(sqls, &String.starts_with?(&1, "SET LOCAL lock_timeout"))
      assert Enum.any?(sqls, &String.contains?(&1, "ATTACH PARTITION #{name}"))
      # `SET LOCAL` only: a session-level SET would leak to the pooled
      # connection.
      refute Enum.any?(sqls, &(&1 =~ ~r/^SET lock_timeout/))

      # A second ensure is a no-op.
      assert {:ok, :exists} = PartitionWorker.ensure_partition(month)
    end

    test "cleanup_old_partitions drops under SET LOCAL lock_timeout" do
      month = ~D[2020-01-01]
      name = PartitionWorker.partition_name(month)

      assert {:ok, :created} = PartitionWorker.ensure_partition(month)
      assert name in PartitionWorker.list_partition_names()

      {result, sqls} = capture_queries(fn -> PartitionWorker.cleanup_old_partitions(90) end)

      assert {:ok, dropped} = result
      assert name in dropped
      refute name in PartitionWorker.list_partition_names()

      assert Enum.any?(sqls, &String.starts_with?(&1, "SET LOCAL lock_timeout"))
      assert Enum.any?(sqls, &String.contains?(&1, "DROP TABLE IF EXISTS #{name}"))
    end
  end

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp admin_fixture do
    u = System.unique_integer([:positive])
    password = "audit-wave-secret-#{u}1"

    {:ok, admin} =
      Accounts.admin_create_user(%{
        email: "audit-wave-#{u}@example.com",
        name: "Audit Wave #{u}",
        password: password,
        global_role: "admin",
        status: "active"
      })

    %{admin: admin, password: password}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp insert_default_row(entity_id, inserted_at) do
    Repo.query!(
      """
      INSERT INTO audit_logs_default (id, action, entity_type, entity_id, origin, inserted_at)
      VALUES ($1, 'wave.backfill', 'wave', $2, 'web', $3)
      """,
      [Ecto.UUID.dump!(Ecto.UUID.generate()), entity_id, inserted_at]
    )
  end

  defp rows_in(table) do
    Repo.query!("SELECT count(*) FROM #{table}").rows |> List.flatten() |> hd()
  end

  defp rows_in_default_for(%Date{} = month) do
    next = Date.add(month, 31)
    to = DateTime.new!(Date.new!(next.year, next.month, 1), ~T[00:00:00])

    Repo.query!(
      """
      SELECT count(*) FROM audit_logs_default
      WHERE inserted_at >= $1::timestamp AND inserted_at < $2::timestamp
      """,
      [DateTime.new!(month, ~T[00:00:00]), to]
    ).rows
    |> List.flatten()
    |> hd()
  end

  defp table_of(entity_id) do
    Repo.query!(
      "SELECT tableoid::regclass::text FROM audit_logs WHERE entity_id = $1 LIMIT 1",
      [entity_id]
    ).rows
    |> List.flatten()
    |> hd()
  end

  defp trigger_enabled?(table) do
    Repo.query!(
      """
      SELECT tgenabled FROM pg_trigger
      WHERE tgrelid = to_regclass($1) AND tgname = 'audit_logs_append_only_trigger'
      """,
      [table]
    ).rows == [["O"]]
  end

  defp index_names(table) do
    Repo.query!("SELECT indexname FROM pg_indexes WHERE tablename = $1", [table]).rows
    |> List.flatten()
  end

  # Attempts a DELETE on the parent and reports the append-only rejection
  # without aborting the surrounding sandbox transaction.
  defp delete_attempt(entity_id) do
    # A nested `Repo.transaction` (a savepoint inside the sandbox transaction)
    # keeps the aborted statement from poisoning the rest of the test.
    Repo.transaction(fn ->
      Repo.query!("DELETE FROM audit_logs WHERE entity_id = $1", [entity_id])
      Repo.rollback(:deleted)
    end)
  rescue
    e in Postgrex.Error -> {:error, e.postgres.message}
  end

  # Captures every SQL statement Ecto sends while `fun` runs.
  defp capture_sql(fun) do
    {result, statements} = capture_queries(fun)
    _ = result
    statements
  end

  defp capture_queries(fun) do
    test_pid = self()
    handler_id = "audit-wave-#{System.unique_integer([:positive])}"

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
