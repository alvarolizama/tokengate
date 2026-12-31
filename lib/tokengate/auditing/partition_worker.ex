defmodule Tokengate.Auditing.PartitionWorker do
  @moduledoc """
  Oban worker that maintains **monthly** partitions of `audit_logs`.

  `audit_logs` is a native Postgres RANGE-partitioned table on `inserted_at`
  (see migration `audit_logs_partitioned_and_context`). Without named monthly
  partitions, every row lands in `audit_logs_default` and partition pruning is
  dead weight. This worker keeps them operational and enforces retention.

  ## What it does (each run)

    1. `ensure_upcoming_partitions/1` — creates the partition for the current
       month plus the next `@months_ahead` months, so inserts hit a real
       partition.
    2. `backfill_default_partitions/0` — moves months still sitting in
       `audit_logs_default` into their own partition (same recipe as
       `Tokengate.Logs.PartitionWorker`: create standalone `LIKE ... INCLUDING
       ALL`, move the rows atomically, then `ATTACH PARTITION`).
    3. `cleanup_old_partitions/1` — drops monthly partitions whose entire range
       is older than `@retention_days`. Monthly granularity means the effective
       retention is 90–120 days ("at least 90 days").

  ## Scheduling

  Wired into `config/config.exs` Oban `:crontab` (daily, 00:10 UTC), plus an
  at-boot `ensure_on_boot/0` from the supervision tree.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3

  require Logger
  alias Tokengate.Repo

  @retention_days 90
  @months_ahead 2
  @table "audit_logs"
  @default_partition "audit_logs_default"
  @partition_prefix "audit_logs_"

  # How long a DDL statement (DROP, ATTACH) waits for its lock before giving up.
  # `DROP TABLE` and `ALTER TABLE ... ATTACH PARTITION` need locks on
  # `audit_logs`; with no ceiling a long reader (an export, a dashboard scan)
  # parks the DDL — and every audit INSERT behind it — until the connection
  # timeout raises. `SET LOCAL lock_timeout` inside the transaction turns that
  # into a named failure that the next Oban attempt retries.
  @ddl_lock_timeout_ms 5_000

  # The append-only trigger cloned onto `audit_logs_default` from `audit_logs`
  # (confirmed in `pg_trigger`: same name on both relations). The copy on the
  # default partition is the one that fires on a direct
  # `DELETE FROM audit_logs_default`, which is what the backfill needs.
  @append_only_trigger "audit_logs_append_only_trigger"

  # ---------------------------------------------------------------------------
  # Oban entry point
  # ---------------------------------------------------------------------------

  @impl true
  def perform(_job) do
    ensure_upcoming_partitions(@months_ahead)
    backfill_default_partitions()
    cleanup_old_partitions(@retention_days)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Boot hook
  # ---------------------------------------------------------------------------

  @doc """
  Ensures upcoming partitions exist at application boot, so the first inserts
  hit a real partition before the first cron run. No-op when the
  `:audit_partition_boot_ensure` app env is false (test env). Never raises.
  """
  @spec ensure_on_boot() :: :ok
  def ensure_on_boot do
    if Application.get_env(:tokengate, :audit_partition_boot_ensure, true) do
      {:ok, results} = ensure_upcoming_partitions(@months_ahead)

      created =
        Enum.count(results, fn
          {_month, status} when status in [:created, :backfilled] -> true
          _ -> false
        end)

      if created > 0 do
        Logger.info("Audit PartitionWorker: ensured #{created} new audit_logs partition(s)")
      end
    end

    :ok
  rescue
    e ->
      Logger.error("Audit PartitionWorker: boot ensure crashed: #{inspect(e)}")
      :ok
  end

  # ---------------------------------------------------------------------------
  # Ensure (create missing partitions)
  # ---------------------------------------------------------------------------

  @doc """
  Ensures partitions exist for the current month plus the next
  `months_ahead` months. Returns `{:ok, [{month_start_date, status}]}`.
  """
  @spec ensure_upcoming_partitions(non_neg_integer(), Date.t()) ::
          {:ok, [{Date.t(), atom()}]}
  def ensure_upcoming_partitions(months_ahead \\ @months_ahead, base_date \\ Date.utc_today()) do
    first = Date.new!(base_date.year, base_date.month, 1)

    results =
      Enum.map(0..months_ahead, fn offset ->
        month = add_months(first, offset)

        status =
          case ensure_partition(month) do
            {:ok, s} -> s
            {:error, reason} -> {:error, reason}
          end

        {month, status}
      end)

    {:ok, results}
  end

  @doc """
  Ensures the partition for a single month exists, moving any default-partition
  rows for that month into it. Returns `{:ok, :created | :backfilled | :exists}`
  or `{:error, :default_conflict}` (safe to retry).
  """
  @spec ensure_partition(Date.t()) ::
          {:ok, :created | :backfilled | :exists} | {:error, :default_conflict}
  def ensure_partition(month) do
    name = partition_name(month)

    cond do
      attached?(name) -> {:ok, :exists}
      table_exists?(name) -> attach_with_backfill(name, month)
      true -> try_fast_attach(name, month)
    end
  end

  # ---------------------------------------------------------------------------
  # Backfill from the default partition
  # ---------------------------------------------------------------------------

  @doc """
  Moves every month currently sitting in `audit_logs_default` into its own
  partition. Months older than the retention cutoff are skipped (creating a
  named partition for them would hand them straight to cleanup).
  """
  @spec backfill_default_partitions() :: {:ok, [{Date.t(), atom()}]}
  def backfill_default_partitions do
    case Repo.query!(
           "SELECT date_trunc('month', min(inserted_at))::date, date_trunc('month', max(inserted_at))::date FROM #{@default_partition}"
         ).rows do
      [[nil, nil]] ->
        {:ok, []}

      [[%Date{} = min_m, %Date{} = max_m]] ->
        cutoff = retention_cutoff(@retention_days)
        first = if Date.compare(min_m, cutoff) == :lt, do: cutoff, else: min_m

        months =
          if Date.compare(first, max_m) == :gt do
            []
          else
            months_between(first, max_m)
          end

        results =
          Enum.map(months, fn month ->
            case ensure_partition(month) do
              {:ok, s} -> {month, s}
              {:error, reason} -> {month, {:error, reason}}
            end
          end)

        {:ok, results}
    end
  end

  # ---------------------------------------------------------------------------
  # Cleanup
  # ---------------------------------------------------------------------------

  @doc """
  Drops named monthly partitions whose entire range ends at or before the
  retention cutoff (`today - retention_days`). The default partition is never
  touched. Returns `{:ok, [dropped_names]}`.
  """
  @spec cleanup_old_partitions(non_neg_integer()) :: {:ok, [String.t()]}
  def cleanup_old_partitions(retention_days \\ @retention_days) do
    cutoff = retention_cutoff(retention_days)

    dropped =
      list_partition_names()
      |> Enum.filter(fn name ->
        case partition_month(name) do
          nil -> false
          month -> Date.compare(next_month(month), cutoff) != :gt
        end
      end)
      |> Enum.flat_map(fn name ->
        # IF EXISTS: the cron and a manual purge can overlap; the loser must
        # be a no-op instead of an `undefined_table` that kills the job. The
        # DROP waits for its lock at most `@ddl_lock_timeout_ms` and a blocked
        # partition is skipped (reported) while the rest still go.
        case drop_partition(name) do
          :ok ->
            [name]

          {:error, reason} ->
            Logger.error("Audit PartitionWorker: could not drop #{name}: #{inspect(reason)}")
            []
        end
      end)

    {:ok, dropped}
  end

  # One DROP, on its own, with a bounded wait for the lock.
  defp drop_partition(name) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '#{@ddl_lock_timeout_ms}ms'")
      Repo.query!("DROP TABLE IF EXISTS #{name}")
    end)

    :ok
  rescue
    error -> {:error, error}
  end

  # ---------------------------------------------------------------------------
  # Introspection helpers
  # ---------------------------------------------------------------------------

  @doc "Retention window in days for `audit_logs`."
  @spec retention_days() :: non_neg_integer()
  def retention_days, do: @retention_days

  @doc """
  Read-only partition status for the Maintenance page: named monthly partitions,
  oldest surviving month and rows currently stranded in `audit_logs_default`.
  """
  @spec partition_status() :: map()
  def partition_status do
    names =
      list_partition_names()
      |> Enum.reject(&(&1 == @default_partition))

    months =
      names
      |> Enum.map(&partition_month/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort(Date)

    %{rows: [[default_rows]]} =
      Repo.query!("SELECT count(*)::bigint FROM #{@default_partition}")

    %{
      retention_days: @retention_days,
      partition_count: length(names),
      partitions: names,
      oldest_month: List.first(months),
      default_rows: default_rows
    }
  end

  @doc "Names of all partitions attached to `audit_logs` (default included)."
  @spec list_partition_names() :: [String.t()]
  def list_partition_names do
    Repo.query!("""
    SELECT c.relname
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    JOIN pg_class p ON p.oid = i.inhparent
    WHERE p.relname = '#{@table}'
    ORDER BY c.relname
    """).rows
    |> List.flatten()
  end

  @doc "The monthly partition name for a date: `audit_logs_YYYY_MM`."
  @spec partition_name(Date.t()) :: String.t()
  def partition_name(date) do
    @partition_prefix <> pad4(date.year) <> "_" <> pad2(date.month)
  end

  # Parses `audit_logs_YYYY_MM` back into the month's first date; nil for
  # anything else (this is what keeps the default partition out of cleanup).
  defp partition_month(name) do
    with @partition_prefix <> ym <- name,
         [y, m] <- String.split(ym, "_"),
         {year, ""} <- Integer.parse(y),
         {month, ""} <- Integer.parse(m),
         {:ok, date} <- Date.new(year, month, 1) do
      date
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  # Fast path: the new partition is created standalone and attached, under a
  # bounded wait for its locks (same recipe as `Logs.PartitionWorker`).
  #
  # `CREATE TABLE ... PARTITION OF audit_logs` takes ACCESS EXCLUSIVE on the
  # parent and Postgres grants locks in queue order: a long reader holding
  # ACCESS SHARE parks the DDL and every audit INSERT behind it. Creating the
  # table standalone (`LIKE audit_logs_default INCLUDING ALL` copies the
  # indexes and defaults; `ATTACH` clones the parent's row triggers, so the
  # append-only trigger lands on the new partition too) only asks SHARE UPDATE
  # EXCLUSIVE on the parent, and `SET LOCAL lock_timeout` bounds the wait.
  defp try_fast_attach(name, month) do
    {from_iso, to_iso} = partition_bounds(month)

    result =
      Repo.transaction(fn ->
        try do
          Repo.query!("SET LOCAL lock_timeout = '#{@ddl_lock_timeout_ms}ms'")

          Repo.query!(
            "CREATE TABLE IF NOT EXISTS #{name} (LIKE #{@default_partition} INCLUDING ALL)"
          )

          Repo.query!(
            "ALTER TABLE #{@table} ATTACH PARTITION #{name} FOR VALUES FROM ('#{from_iso}') TO ('#{to_iso}')"
          )
        rescue
          # `Repo.query!` raises; turning it into a rollback value is what makes
          # the `check_violation` branch below reachable instead of a crash.
          e in Postgrex.Error -> Repo.rollback(e)
        end
      end)

    case result do
      {:ok, _} ->
        {:ok, :created}

      {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} ->
        # Rows for this range still live in the default partition, so the ATTACH
        # cannot adopt the range: move them first (the standalone table is
        # rolled back with the transaction).
        attach_with_backfill(name, month)

      {:error, reason} ->
        # Anything else (a lock timeout, a connection drop) is reported, not
        # swallowed: the next Oban attempt retries instead of leaving the
        # month's rows in the default partition.
        raise "unexpected fast ATTACH failure for #{name}: #{inspect(reason)}"
    end
  end

  defp attach_with_backfill(name, month) do
    {from_iso, to_iso} = partition_bounds(month)
    constraint = "#{name}_range_check"

    result =
      Repo.transaction(fn ->
        try do
          Repo.query!("SET LOCAL lock_timeout = '#{@ddl_lock_timeout_ms}ms'")

          Repo.query!(
            "CREATE TABLE IF NOT EXISTS #{name} (LIKE #{@default_partition} INCLUDING ALL)"
          )

          # The append-only trigger would reject the DELETE that moves the month
          # out of `audit_logs_default`. Disabling the default partition's copy is
          # transactional DDL: a rollback (including an ATTACH conflict) reverts
          # it automatically, and the explicit ENABLE below leaves it enabled on
          # the successful commit. Needs the table owner — the role that runs the
          # migrations, the same `DATABASE_URL` the runtime uses.
          Repo.query!("ALTER TABLE #{@default_partition} DISABLE TRIGGER #{@append_only_trigger}")

          Repo.query!("""
          WITH moved AS (
            DELETE FROM #{@default_partition}
            WHERE inserted_at >= '#{from_iso}'::timestamp
              AND inserted_at < '#{to_iso}'::timestamp
            RETURNING *
          )
          INSERT INTO #{name}
          SELECT * FROM moved
          """)

          Repo.query!("ALTER TABLE #{@default_partition} ENABLE TRIGGER #{@append_only_trigger}")

          # Validate the bounds on the standalone table BEFORE the ATTACH: a
          # validated CHECK proves every row falls inside the range, so ATTACH
          # does not re-read the table while holding the parent's lock.
          Repo.query!("ALTER TABLE #{name} DROP CONSTRAINT IF EXISTS #{constraint}")

          Repo.query!("""
          ALTER TABLE #{name}
          ADD CONSTRAINT #{constraint}
          CHECK (inserted_at >= '#{from_iso}'::timestamp AND inserted_at < '#{to_iso}'::timestamp)
          """)

          Repo.query!("ALTER TABLE #{name} VALIDATE CONSTRAINT #{constraint}")

          Repo.query!(
            "ALTER TABLE #{@table} ATTACH PARTITION #{name} FOR VALUES FROM ('#{from_iso}') TO ('#{to_iso}')"
          )
        rescue
          e in Postgrex.Error -> Repo.rollback(e)
        end
      end)

    case result do
      {:ok, _} ->
        Repo.query!("ANALYZE #{name}")
        {:ok, :backfilled}

      {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} ->
        {:error, :default_conflict}

      {:error, reason} ->
        raise "unexpected ATTACH failure for #{name}: #{inspect(reason)}"
    end
  end

  defp attached?(name) do
    Repo.query!(
      """
      SELECT 1
      FROM pg_inherits i
      JOIN pg_class c ON c.oid = i.inhrelid
      JOIN pg_class p ON p.oid = i.inhparent
      WHERE p.relname = $1 AND c.relname = $2
      """,
      [@table, name]
    ).rows != []
  end

  defp table_exists?(name) do
    Repo.query!("SELECT to_regclass($1)", ["public." <> name]).rows != [[nil]]
  end

  # Partition bounds for a month: [first-of-month 00:00, first-of-next 00:00)
  defp partition_bounds(month) do
    {Date.to_iso8601(month), Date.to_iso8601(next_month(month))}
  end

  defp next_month(month), do: add_months(month, 1)

  defp add_months(%Date{year: y, month: m}, n) do
    total = y * 12 + (m - 1) + n
    Date.new!(div(total, 12), rem(total, 12) + 1, 1)
  end

  defp months_between(from, to) do
    Stream.iterate(from, &add_months(&1, 1))
    |> Enum.take_while(&(Date.compare(&1, to) != :gt))
  end

  defp retention_cutoff(days), do: Date.utc_today() |> Date.add(-days) |> first_of_month()

  defp first_of_month(date), do: Date.new!(date.year, date.month, 1)

  defp pad2(n), do: String.pad_leading(Integer.to_string(n), 2, "0")
  defp pad4(n), do: String.pad_leading(Integer.to_string(n), 4, "0")
end
