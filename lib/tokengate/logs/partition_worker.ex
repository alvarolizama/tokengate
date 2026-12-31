defmodule Tokengate.Logs.PartitionWorker do
  @moduledoc """
  Oban worker that maintains daily partitions of `request_logs`.

  `request_logs` is a native Postgres RANGE-partitioned table on
  `inserted_at`, but without daily partitions actually existing, every row
  lands in `request_logs_default` and partition pruning is dead weight:
  every aggregate scans the whole default partition instead of touching
  only the days in range. This worker keeps partitions operational.

  ## What it does (each run)

    1. `ensure_upcoming_partitions/1` — creates partitions for today plus
       the next `@lookahead_days` days so inserts never hit the default
       partition.
    2. `backfill_default_partitions/1` — finds distinct days that still
       live in `request_logs_default` and moves them into proper
       partitions (see the backfill recipe below). Days older than the
       retention cutoff are deliberately left in the default partition —
       `cleanup_old_partitions/1` would drop them immediately otherwise,
       destroying data.
    3. `prune_default_partition/1` — deletes the stranded rows those old
       days left in `request_logs_default` (F42). They are past retention, so
       nothing will ever move them into a named partition; without the prune
       they stay forever: the default partition is never dropped, so it
       becomes the one partition that grows without bound and every
       `request_logs` scan has to walk it.
    4. `cleanup_old_partitions/1` — drops named partitions older than
       `retention_days/0` (log retention policy).
    5. `prune_shadow_evaluations/1` — deletes `router_shadow_evaluations` rows
       past the same cutoff, in bounded batches. The table is a non-partitioned
       child of `request_logs`, so nothing else would ever remove them: a
       shadow row must never outlive the log it describes, and left alone it
       would grow forever.

  `prune_default_partition/1`, `prune_shadow_evaluations/1` and
  `cleanup_old_partitions/1` use the SAME cutoff (`retention_days/0`, calendar
  days, `date < today - retention`), so the raw retention policy has exactly
  one definition; the rollup prune reads it through
  `HourlyAggregate.retention_days/0`.

  ### Why DELETE per day instead of DETACH + recreate the default

  DETACH + recreate looks cheaper (one catalog operation, no dead tuples in
  the default) but it is not safe here:

    * it takes ACCESS EXCLUSIVE on the parent for the whole window, and a
      default partition must exist at every instant — between DETACH and
      `CREATE TABLE ... DEFAULT`, any insert whose range has no partition
      fails (`no partition of relation "request_logs" found for row`);
    * recreating the default means re-inserting every row it keeps (all of
      today's strays included), so the work is proportional to the LIVE rows,
      not to the expired ones;
    * the expired rows are exactly the ones a partitioned table cannot delete
      cheaply any other way — a bounded DELETE is the smallest, most
      interruptible operation.

  The measured decision (see `test/tokengate/logs/partition_worker_test.exs`)
  is therefore a per-day, per-batch DELETE: each statement is bounded by
  `@prune_batch_rows` through a `ctid IN (SELECT ... LIMIT n)` sweep, so a
  day with millions of strays is deleted in resumable chunks instead of one
  table-wide lock.

  ## Scheduling

  Wired into `config/config.exs` Oban `:crontab` (daily, 00:05 UTC), plus
  an at-boot `ensure_on_boot/0` call from the supervision tree so today's
  partition exists before the first cron run.

  ## Backfill recipe (why not just CREATE ... PARTITION OF)

  `CREATE TABLE x PARTITION OF request_logs FOR VALUES ...` fails with
  `check_violation` while the default partition still holds rows for that
  range. The recovery:

    1. `CREATE TABLE x (LIKE request_logs_default INCLUDING ALL)` — a
       standalone table with the same PK and all indexes (including the
       member covering index).
    2. `WITH moved AS (DELETE FROM request_logs_default WHERE inserted_at
       IN range RETURNING *) INSERT INTO x SELECT * FROM moved` — atomic
       move (single statement, runs inside one transaction with step 3).
    3. Prove the bounds with a validated CHECK on `x`
       (`x_range_check`): with it in place `ATTACH PARTITION` does NOT scan
       `x` while it holds ACCESS EXCLUSIVE on the parent. The scan is the
       whole cost of an ATTACH on a busy table, and it is pure waste on a
       table whose bounds we just wrote ourselves. The default partition is
       still checked (Postgres cannot prove a DEFAULT constraint), but it was
       emptied for that range by step 2 in the same transaction and the check
       runs as a range probe over `inserted_at`.
    4. `ALTER TABLE request_logs ATTACH PARTITION x FOR VALUES ...` —
       succeeds because the range is now empty in the default partition.

  Concurrent writers racing between the move and the ATTACH simply land
  back in the default partition and the ATTACH fails again — the next
  scheduled run retries. The window is tiny and the worker is idempotent.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    # Continuation jobs carry a `continuation_seq` in args (original keys
    # untouched), so their args differ from the still-executing job and a
    # duplicate continuation for the same seq is deduplicated within 300 s.
    unique: [period: 300]

  require Logger
  alias Tokengate.Repo

  @default_max_run_ms 20 * 60 * 1000

  @lookahead_days 3
  @retention_days 60
  # Safety cap: never process more than this many days of default-partition
  # backfill in a single run (a pathological backlog shouldn't wedge cron).
  @backfill_day_cap 2_000
  # Rows per DELETE statement when pruning the default partition. A stray day
  # can hold millions of rows; one statement per day would hold a table lock
  # for as long as it takes to write all those dead tuples.
  @prune_batch_rows 50_000

  # Expired days the default-partition prune handles per run. Bounded on
  # purpose: the prune is resumable, so a backlog is drained over several nights
  # instead of holding one job (and the DROP queued behind it) for as long as the
  # backlog takes.
  @prune_days_per_run 1

  # How long one DROP waits for the partition's lock before giving up and
  # reporting it (see `drop_partition/1`).
  @drop_lock_timeout_ms 5_000

  # How long the fast path waits for the locks it needs to attach a brand new
  # (empty) partition before giving up and reporting it (see
  # `try_fast_attach/2`). Same reasoning as the DROP: a long reader (an export,
  # a dashboard scan, the rollup's aggregate) can hold `request_logs`, and a
  # DDL that waits forever in the lock queue parks every proxy INSERT behind it.
  @fast_attach_lock_timeout_ms 5_000

  @partition_prefix "request_logs_"

  @doc """
  Retention window in days for `request_logs` — the single definition the raw
  partitions (`cleanup_old_partitions/1`, `prune_default_partition/1`) and the
  rollup prune (`HourlyAggregate.retention_days/0`) share.
  """
  @spec retention_days() :: non_neg_integer()
  def retention_days do
    Application.get_env(:tokengate, :logs_retention_days, @retention_days)
  end

  # ---------------------------------------------------------------------------
  # Oban entry point
  # ---------------------------------------------------------------------------

  @impl true
  def perform(%Oban.Job{args: args}) do
    # Each step is isolated, and the DROP of the expired partitions runs SECOND —
    # right behind the cheap ensure — instead of LAST. It is the step that keeps
    # the partition count bounded, and it used to sit behind a prune of the
    # default partition with no bound of its own: a slow or failing prune skipped
    # the DROP for as long as the problem lasted, and an instance at 90 days of
    # retention ended up carrying 144 partitions.
    #
    # The whole run shares a monotonic deadline below Oban's Lifeline
    # `rescue_after` (30 min): long batch loops stop between batches, the job
    # finishes clean and a continuation is scheduled, so a still-running job is
    # never rescued and re-run concurrently against the same partitions.
    deadline = System.monotonic_time(:millisecond) + max_run_ms()

    results =
      deadline
      |> maintenance_steps()
      |> run_steps()
      |> steps_result()

    maybe_schedule_continuation(results, args, deadline)
  end

  @doc """
  The nightly plan, in execution order. Exposed so the order itself is testable:
  `cleanup_old_partitions/1` must come before the prune of the default
  partition, never after it.
  """
  @spec maintenance_steps() :: [{atom(), (-> term())}]
  def maintenance_steps do
    maintenance_steps(System.monotonic_time(:millisecond) + max_run_ms())
  end

  defp maintenance_steps(deadline) do
    [
      {:ensure_upcoming_partitions, fn -> ensure_upcoming_partitions(@lookahead_days) end},
      {:cleanup_old_partitions,
       fn -> cleanup_old_partitions(retention_days(), deadline: deadline) end},
      {:backfill_default_partitions,
       fn -> backfill_default_partitions(retention_days: retention_days(), deadline: deadline) end},
      {:prune_default_partition,
       fn -> prune_default_partition(retention_days: retention_days(), deadline: deadline) end},
      {:prune_shadow_evaluations,
       fn -> prune_shadow_evaluations(retention_days(), deadline: deadline) end}
    ]
  end

  defp max_run_ms do
    case Application.get_env(:tokengate, :log_partition_worker) do
      config when is_list(config) -> Keyword.get(config, :max_run_ms, @default_max_run_ms)
      _other -> @default_max_run_ms
    end
  end

  defp deadline_reached?(nil), do: false
  defp deadline_reached?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  # Only schedule a continuation when the run finished clean but the budget was
  # reached (some batch loop stopped early). A failed run is retried by Oban
  # itself, so it must not also enqueue a continuation.
  defp maybe_schedule_continuation(:ok, args, deadline) do
    if deadline_reached?(deadline) do
      Logger.info(
        "PartitionWorker: maintenance time budget reached; scheduling a continuation run in 60s"
      )

      schedule_continuation(args)
    end

    :ok
  end

  defp maybe_schedule_continuation(results, _args, _deadline), do: results

  defp schedule_continuation(args) do
    next_args =
      (args || %{})
      |> Map.put("continuation_seq", continuation_seq(args) + 1)

    next_args
    |> __MODULE__.new(schedule_in: 60)
    |> Oban.insert()
    |> case do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("PartitionWorker: could not schedule continuation job: #{inspect(reason)}")

        :ok
    end
  rescue
    error ->
      Logger.warning("PartitionWorker: could not schedule continuation job: #{inspect(error)}")

      :ok
  end

  defp continuation_seq(args) when is_map(args) do
    case Map.get(args, "continuation_seq") do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp continuation_seq(_args), do: 0

  @doc """
  Runs maintenance steps in order, each one isolated from the others.

  Returns `%{step => :ok | {:error, reason}}`. A step that raises or throws is
  logged and the following ones still run: one broken step must not cancel the
  rest of the nightly maintenance, which is what used to leave the expired
  partitions in place.
  """
  @spec run_steps([{atom(), (-> term())}]) :: %{optional(atom()) => :ok | {:error, term()}}
  def run_steps(steps) do
    Map.new(steps, fn {name, fun} -> {name, run_step(name, fun)} end)
  end

  defp run_step(name, fun) do
    _ = fun.()
    :ok
  rescue
    exception ->
      Logger.error("PartitionWorker: #{name} failed: #{inspect(exception)}")
      {:error, exception}
  catch
    kind, reason ->
      Logger.error("PartitionWorker: #{name} failed: #{inspect({kind, reason})}")
      {:error, {kind, reason}}
  end

  @doc """
  Turns the result map of `run_steps/1` into the job's result.

  `:ok` only when EVERY step succeeded. Any step that failed makes this return
  `{:error, {:steps_failed, names}}`, which is what lets Oban retry the job
  (`max_attempts: 3`): `perform/1` used to discard the map and return `:ok`, so a
  transient failure of `ensure_upcoming_partitions` (a lock wait, a DB hiccup at
  00:05) was recorded as a successful run — the day's partition was never
  created, every insert of the day fell into `request_logs_default`, and nobody
  retried until the next nightly backfill had to move a whole day of rows.

  Retrying is safe: every step is idempotent (`IF EXISTS`, `IF NOT EXISTS`,
  `attached?` guards, bounded resumable DELETEs), so a retry only re-runs the
  work that had not been done yet. The names are sorted so the error is stable.
  """
  @spec steps_result(%{optional(atom()) => :ok | {:error, term()}}) ::
          :ok | {:error, {:steps_failed, [atom()]}}
  def steps_result(results) do
    case for {name, {:error, _reason}} <- results, do: name do
      [] ->
        :ok

      failed ->
        failed = Enum.sort(failed)
        Logger.error("PartitionWorker: steps failed, job will be retried: #{inspect(failed)}")
        {:error, {:steps_failed, failed}}
    end
  end

  # ---------------------------------------------------------------------------
  # Boot hook
  # ---------------------------------------------------------------------------

  @doc """
  Ensures upcoming partitions exist at application boot, so today's inserts
  hit a real partition before the first cron run. No-op when the
  `:partition_boot_ensure` app env is false (test env). Never raises — a DB
  hiccup at boot must not kill the app; the nightly cron catches up.
  """
  @spec ensure_on_boot() :: :ok
  def ensure_on_boot do
    if Application.get_env(:tokengate, :partition_boot_ensure, true) do
      {:ok, results} = ensure_upcoming_partitions(@lookahead_days)

      created =
        Enum.count(results, fn
          {_date, status} when status in [:created, :backfilled] -> true
          _ -> false
        end)

      if created > 0 do
        Logger.info("PartitionWorker: ensured #{created} new request_logs partition(s)")
      end
    end

    :ok
  rescue
    e ->
      Logger.error("PartitionWorker: boot ensure crashed: #{inspect(e)}")
      :ok
  end

  # ---------------------------------------------------------------------------
  # Ensure (create missing partitions)
  # ---------------------------------------------------------------------------

  @doc """
  Ensures partitions exist for `base_date` plus the next `lookahead_days`
  days. Returns `{:ok, [{date, status}]}` where status is `:created`,
  `:backfilled`, `:exists`, or `{:error, :default_conflict}`.
  """
  @spec ensure_upcoming_partitions(non_neg_integer(), Date.t()) ::
          {:ok,
           [
             {Date.t(), :created | :backfilled | :exists | {:error, :default_conflict}}
           ]}
  def ensure_upcoming_partitions(lookahead_days \\ @lookahead_days, base_date \\ Date.utc_today()) do
    results =
      for offset <- 0..lookahead_days do
        date = Date.add(base_date, offset)

        status =
          case ensure_partition(date) do
            {:ok, s} -> s
            {:error, reason} -> {:error, reason}
          end

        {date, status}
      end

    {:ok, results}
  end

  @doc """
  Ensures the partition for a single day exists, moving any default-
  partition rows for that day into it. Returns `{:ok, status}` where status
  is `:created` (fast path), `:backfilled` (rows had to be moved from the
  default partition), `:exists`, or `{:error, :default_conflict}` when new
  rows raced into the default partition during the ATTACH (safe to retry).
  """
  @spec ensure_partition(Date.t()) ::
          {:ok, :created | :backfilled | :exists} | {:error, :default_conflict}
  def ensure_partition(date) do
    name = partition_name(date)

    cond do
      attached?(name) ->
        {:ok, :exists}

      table_exists?(name) ->
        # Standalone leftover table (previous run created it but ATTACH
        # failed) — finish the job.
        attach_with_backfill(name, date)

      true ->
        try_fast_attach(name, date)
    end
  end

  # ---------------------------------------------------------------------------
  # Backfill from the default partition
  # ---------------------------------------------------------------------------

  @doc """
  Moves every distinct day currently sitting in `request_logs_default` into
  its own partition. Days older than the retention cutoff are skipped (they
  stay in the default partition; creating named partitions for them would
  just hand them to `cleanup_old_partitions/1`).

  Bounded by `@backfill_day_cap` days per run.
  """
  @spec backfill_default_partitions(keyword()) :: {:ok, [{Date.t(), atom()}]}
  def backfill_default_partitions(opts \\ []) do
    retention_days = Keyword.get_lazy(opts, :retention_days, &retention_days/0)
    deadline = Keyword.get(opts, :deadline)

    case Repo.query!(
           "SELECT min(inserted_at)::date, max(inserted_at)::date FROM request_logs_default"
         ).rows do
      [[nil, nil]] ->
        {:ok, []}

      [[%Date{} = min_d, %Date{} = max_d]] ->
        earliest_allowed = Date.add(Date.utc_today(), -retention_days)
        first = max_date(min_d, earliest_allowed)

        days =
          if Date.compare(first, max_d) == :gt do
            []
          else
            Date.range(first, max_d) |> Enum.take(@backfill_day_cap)
          end

        results =
          days
          |> Enum.reduce_while([], fn date, acc ->
            if deadline_reached?(deadline) do
              {:halt, Enum.reverse(acc)}
            else
              result =
                case ensure_partition(date) do
                  {:ok, s} -> {date, s}
                  {:error, reason} -> {date, {:error, reason}}
                end

              {:cont, [result | acc]}
            end
          end)
          |> Enum.reverse()

        {:ok, results}
    end
  end

  # ---------------------------------------------------------------------------
  # Cleanup
  # ---------------------------------------------------------------------------

  @doc """
  Drops named daily partitions strictly older than `retention_days`
  (`retention_days/0` when omitted). The default partition is never touched
  here — its expired rows are deleted by `prune_default_partition/1`.
  Returns `{:ok, [dropped_names]}`.
  """
  @spec cleanup_old_partitions(non_neg_integer() | nil, keyword()) :: {:ok, [String.t()]}
  def cleanup_old_partitions(days \\ nil, opts \\ []) do
    deadline = Keyword.get(opts, :deadline)

    dropped =
      expired_partitions(days)
      |> Enum.reduce_while([], fn %{name: name}, acc ->
        if deadline_reached?(deadline) do
          {:halt, Enum.reverse(acc)}
        else
          case drop_partition(name) do
            :ok ->
              {:cont, [name | acc]}

            {:error, reason} ->
              Logger.error("PartitionWorker: could not drop #{name}: #{inspect(reason)}")
              {:cont, acc}
          end
        end
      end)
      |> Enum.reverse()

    {:ok, dropped}
  end

  # One DROP, on its own, with a bounded wait for the lock.
  #
  # `DROP TABLE` needs an ACCESS EXCLUSIVE lock: if a long read (an export, a
  # dashboard scan) has the partition open, the statement queues behind it. With
  # no ceiling that wait runs into the DBConnection timeout and RAISES — and the
  # raise used to take the whole purge with it, so not even the partitions before
  # it in the list got dropped: the operator clicked purge, everything looked
  # fine, and the count never moved. A `lock_timeout` turns that into a named
  # failure for one partition while the rest still go.
  #
  # `IF EXISTS` stays: the nightly cron and a manual purge can overlap, and the
  # loser of that race must be a no-op instead of `undefined_table`.
  defp drop_partition(name) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '#{@drop_lock_timeout_ms}ms'")
      Repo.query!("DROP TABLE IF EXISTS #{name}")
    end)

    :ok
  rescue
    error -> {:error, error}
  end

  @doc """
  The named daily partitions that fall before the retention cutoff
  (`today - days`, `retention_days/0` when omitted), as `%{name:, day:}`.

  The default partition is never included (`partition_date/1` refuses any name
  that is not `request_logs_YYYY_MM_DD`), and the cutoff arithmetic lives here
  only — the nightly cleanup and the manual purge in Maintenance must never
  disagree about which day is the boundary.
  """
  @spec expired_partitions(non_neg_integer() | nil) :: [%{name: String.t(), day: Date.t()}]
  def expired_partitions(days \\ nil) do
    cutoff = cutoff_day(days)

    list_partition_names()
    |> Enum.flat_map(fn name ->
      case partition_date(name) do
        nil -> []
        date -> if Date.compare(date, cutoff) == :lt, do: [%{name: name, day: date}], else: []
      end
    end)
  end

  # `:max_days` bounds how many expired days one run deletes: the nightly job
  # cannot spend an hour on a backlog, but an operator who clicked purge asked
  # for the backlog and wants it gone, so `Retention.purge/1` passes `:all`.
  defp prune_budget(days, opts) do
    case Keyword.get(opts, :max_days, @prune_days_per_run) do
      :all -> days
      max when is_integer(max) and max > 0 -> Enum.take(days, max)
    end
  end

  # The retention cutoff day: `today - days` (`retention_days/0` when nil).
  @spec cutoff_day(non_neg_integer() | nil) :: Date.t()
  def cutoff_day(days \\ nil), do: Date.add(Date.utc_today(), -(days || retention_days()))

  # ---------------------------------------------------------------------------
  # Prune of the default partition (F42)
  # ---------------------------------------------------------------------------

  @doc """
  Deletes the rows sitting in `request_logs_default` that are already past
  retention, ONE CALENDAR DAY at a time and in `#{@prune_batch_rows}`-row
  batches.

  `backfill_default_partitions/1` deliberately leaves days older than the
  cutoff in the default partition (moving them into a named partition would
  hand them to `cleanup_old_partitions/1`, destroying data mid-run). Nothing
  else ever removes them: the default partition cannot be dropped, so without
  this prune it is the one partition that grows forever and every
  `request_logs` scan pays for it.

  Bounded by `:max_days` (default `#{@prune_days_per_run}` expired day per run,
  `:all` for an explicit operator purge):
  it is resumable, so a backlog drains over several runs instead of blocking the
  nightly job — and the DROP queued behind it — for as long as it takes.

  Returns `{:ok, %{days: n, deleted: n}}`.
  """
  @spec prune_default_partition(keyword()) ::
          {:ok, %{days: non_neg_integer(), deleted: non_neg_integer()}}
  def prune_default_partition(opts \\ []) do
    cutoff =
      Date.add(Date.utc_today(), -Keyword.get_lazy(opts, :retention_days, &retention_days/0))

    deadline = Keyword.get(opts, :deadline)

    case Repo.query!("SELECT min(inserted_at)::date FROM request_logs_default").rows do
      [[nil]] ->
        {:ok, %{days: 0, deleted: 0}}

      [[%Date{} = min_day]] ->
        last_day = Date.add(cutoff, -1)

        if Date.compare(min_day, last_day) == :gt do
          {:ok, %{days: 0, deleted: 0}}
        else
          {days, deleted} =
            min_day
            |> Date.range(last_day)
            |> prune_budget(opts)
            |> Enum.reduce_while({0, 0}, fn day, {days, deleted} ->
              if deadline_reached?(deadline) do
                {:halt, {days, deleted}}
              else
                case delete_default_day(day, deadline) do
                  0 -> {:cont, {days, deleted}}
                  n -> {:cont, {days + 1, deleted + n}}
                end
              end
            end)

          if deleted > 0 do
            Logger.info(
              "PartitionWorker: pruned #{deleted} expired rows from " <>
                "request_logs_default (#{days} day(s) before #{cutoff})"
            )
          end

          {:ok, %{days: days, deleted: deleted}}
        end
    end
  end

  # One day, in batches: `ctid IN (SELECT ... LIMIT n)` bounds every statement
  # (and therefore the lock and the dead-tuple burst) without needing a
  # primary key on the default partition. Loops until the day is empty or the
  # run deadline is reached (checked before each new statement, never inside
  # an open transaction).
  defp delete_default_day(day, deadline) do
    from_iso = Date.to_iso8601(day)
    to_iso = Date.to_iso8601(Date.add(day, 1))

    delete_default_batches(from_iso, to_iso, deadline, 0)
  end

  defp delete_default_batches(from_iso, to_iso, deadline, acc) do
    if deadline_reached?(deadline) do
      acc
    else
      %{num_rows: n} =
        Repo.query!("""
        DELETE FROM request_logs_default
        WHERE ctid IN (
          SELECT ctid FROM request_logs_default
          WHERE inserted_at >= '#{from_iso}'::timestamp
            AND inserted_at < '#{to_iso}'::timestamp
          LIMIT #{@prune_batch_rows}
        )
        """)

      if n == 0, do: acc, else: delete_default_batches(from_iso, to_iso, deadline, acc + n)
    end
  end

  # ---------------------------------------------------------------------------
  # Prune of shadow evaluations
  # ---------------------------------------------------------------------------

  @doc """
  Deletes `router_shadow_evaluations` rows older than `retention_days`
  (`retention_days/0` when omitted), in `#{@prune_batch_rows}`-row batches.

  `router_shadow_evaluations` is NOT partitioned: it is the comparison child of
  the partitioned `request_logs` (see
  `20261126132447_add_smart_router_versions_and_shadow`), written by the Shadow
  evaluator and read by the version screens. Its retention must follow the logs
  it describes — an evaluation whose request is gone can never be shown again —
  so it uses the same `cutoff_day/1` the partition cleanup uses, and the same
  `ctid IN (SELECT ... LIMIT n)` batching so one statement (and one lock) never
  spans millions of expired rows.

  The cutoff compares `inserted_at` (the row's own timestamp, indexed) and not
  `request_inserted_at`: the evaluator writes the row moments after the request
  completed, so deleting by `inserted_at` is at most minutes more conservative
  than deleting by the request timestamp, and it keeps every batch an index
  range scan.

  Returns `{:ok, %{deleted: n}}`.
  """
  @spec prune_shadow_evaluations(non_neg_integer() | nil, keyword()) ::
          {:ok, %{deleted: non_neg_integer()}}
  def prune_shadow_evaluations(days \\ nil, opts \\ []) do
    cutoff = cutoff_day(days) |> Date.to_iso8601()
    deadline = Keyword.get(opts, :deadline)

    deleted = delete_shadow_batches(cutoff, deadline, 0)

    if deleted > 0 do
      Logger.info(
        "PartitionWorker: pruned #{deleted} expired row(s) from " <>
          "router_shadow_evaluations (before #{cutoff})"
      )
    end

    {:ok, %{deleted: deleted}}
  end

  defp delete_shadow_batches(cutoff, deadline, acc) do
    if deadline_reached?(deadline) do
      acc
    else
      %{num_rows: n} =
        Repo.query!("""
        DELETE FROM router_shadow_evaluations
        WHERE ctid IN (
          SELECT ctid FROM router_shadow_evaluations
          WHERE inserted_at < '#{cutoff}'::timestamp
          LIMIT #{@prune_batch_rows}
        )
        """)

      if n == 0, do: acc, else: delete_shadow_batches(cutoff, deadline, acc + n)
    end
  end

  # ---------------------------------------------------------------------------
  # Introspection helpers
  # ---------------------------------------------------------------------------

  @doc "Names of all partitions attached to `request_logs` (default included)."
  @spec list_partition_names() :: [String.t()]
  def list_partition_names do
    Repo.query!("""
    SELECT c.relname
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    JOIN pg_class p ON p.oid = i.inhparent
    WHERE p.relname = 'request_logs'
    ORDER BY c.relname
    """).rows
    |> List.flatten()
  end

  @doc "The daily partition name for a date: `request_logs_YYYY_MM_DD`."
  @spec partition_name(Date.t()) :: String.t()
  def partition_name(date) do
    (@partition_prefix <> Date.to_string(date)) |> String.replace("-", "_")
  end

  # Parses `request_logs_YYYY_MM_DD` back into a Date; nil for anything else
  # (this is what keeps the default partition out of cleanup).
  defp partition_date(name) do
    with @partition_prefix <> ymd <- name,
         [y, m, d] <- String.split(ymd, "_"),
         {:ok, date} <- Date.new(String.to_integer(y), String.to_integer(m), String.to_integer(d)) do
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
  # bounded wait for its locks.
  #
  # `CREATE TABLE #{name} PARTITION OF request_logs` takes ACCESS EXCLUSIVE on
  # the parent, and Postgres grants it in queue order: if any transaction holds
  # ACCESS SHARE on `request_logs` (an export, a dashboard scan, the rollup's
  # aggregate) the DDL sits in the lock queue and EVERY new proxy INSERT queues
  # behind it — the hot path stalls until the pool runs out of connections. The
  # standalone + `ATTACH PARTITION` recipe (the one `attach_with_backfill/2`
  # already uses) only asks SHARE UPDATE EXCLUSIVE on the parent, so inserts
  # keep flowing, and `SET LOCAL lock_timeout` turns a blocked attach into a
  # fast failure that the next Oban attempt retries instead of an unbounded
  # wait. The result is the same partition, over the same range.
  defp try_fast_attach(name, date) do
    {from_iso, to_iso} = partition_bounds(date)

    result =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL lock_timeout = '#{@fast_attach_lock_timeout_ms}ms'")

        Repo.query!(
          "CREATE TABLE IF NOT EXISTS #{name} (LIKE request_logs_default INCLUDING ALL)"
        )

        Repo.query!(
          "ALTER TABLE request_logs ATTACH PARTITION #{name} FOR VALUES FROM ('#{from_iso}') TO ('#{to_iso}')"
        )
      end)

    case result do
      {:ok, _} ->
        {:ok, :created}

      {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} ->
        # Rows for this range still live in the default partition, so the ATTACH
        # cannot adopt the range: move them first (the standalone table is
        # rolled back with the transaction).
        attach_with_backfill(name, date)

      {:error, reason} ->
        # Anything else (a lock timeout, a connection drop) is reported, not
        # swallowed: `run_steps/1` marks the step failed and Oban retries the
        # job instead of parking every proxy INSERT behind a queued DDL.
        raise "unexpected fast ATTACH failure for #{name}: #{inspect(reason)}"
    end
  rescue
    e in Postgrex.Error ->
      if e.postgres.code == :check_violation do
        attach_with_backfill(name, date)
      else
        reraise e, __STACKTRACE__
      end
  end

  defp attach_with_backfill(name, date) do
    {from_iso, to_iso} = partition_bounds(date)
    constraint = "#{name}_range_check"

    result =
      Repo.transaction(fn ->
        Repo.query!(
          "CREATE TABLE IF NOT EXISTS #{name} (LIKE request_logs_default INCLUDING ALL)"
        )

        Repo.query!("""
        WITH moved AS (
          DELETE FROM request_logs_default
          WHERE inserted_at >= '#{from_iso}'::timestamp
            AND inserted_at < '#{to_iso}'::timestamp
          RETURNING *
        )
        INSERT INTO #{name}
        SELECT * FROM moved
        """)

        # Validate the bounds on the standalone table BEFORE taking the
        # ACCESS EXCLUSIVE lock of the ATTACH: `ATTACH PARTITION` skips the
        # validation scan of the attached table when a validated CHECK already
        # proves its rows fall inside the partition bounds. Without it, the
        # parent stays locked while Postgres re-reads every row it is about to
        # adopt — the only avoidable full scan of the operation.
        Repo.query!("ALTER TABLE #{name} DROP CONSTRAINT IF EXISTS #{constraint}")

        Repo.query!("""
        ALTER TABLE #{name}
        ADD CONSTRAINT #{constraint}
        CHECK (inserted_at >= '#{from_iso}'::timestamp AND inserted_at < '#{to_iso}'::timestamp)
        """)

        Repo.query!("ALTER TABLE #{name} VALIDATE CONSTRAINT #{constraint}")

        Repo.query!(
          "ALTER TABLE request_logs ATTACH PARTITION #{name} FOR VALUES FROM ('#{from_iso}') TO ('#{to_iso}')"
        )
      end)

    case result do
      {:ok, _} ->
        # Statistics for the planner right away (outside the txn is fine).
        Repo.query!("ANALYZE #{name}")
        {:ok, :backfilled}

      {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} ->
        # Rows raced into the default partition between DELETE and ATTACH.
        # Nothing lost — the next run retries.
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
      WHERE p.relname = 'request_logs' AND c.relname = $1
      """,
      [name]
    ).rows != []
  end

  defp table_exists?(name) do
    Repo.query!("SELECT to_regclass($1)", ["public." <> name]).rows != [[nil]]
  end

  # Partition bounds for a date: [date 00:00, date+1 00:00)
  defp partition_bounds(date) do
    {Date.to_iso8601(date), Date.to_iso8601(Date.add(date, 1))}
  end

  defp max_date(a, b), do: if(Date.compare(a, b) == :lt, do: b, else: a)
end
