defmodule Tokengate.Metrics.Rollup.HourlyAggregate do
  @moduledoc """
  Writes the hourly metrics rollup (`request_metrics_hourly`) from
  `request_logs`.

  The single entry point is `aggregate_hours/1`: for a UTC hour range, it
  groups `request_logs` by `(hour, group_member_id, model_id,
  provider_id)` and upserts the sums into the rollup table. Because each
  hour is **fully re-aggregated** (not incremented), the operation is
  idempotent: late-arriving logs, corrected rows, or a crashed run simply
  converge on the next execution.

  Read paths live in `Tokengate.Metrics.Rollup` (`hourly_series_from_rollup/2`,
  `summary_from_rollup/2`, `top_errors_from_rollup/2`).

  ## What is aggregated

  Every `request_logs` row: served traffic per `(hour, user, membership,
  model, provider, subject_type, service, request_type, agent_type)` bucket,
  plus the classifier's own billed call (`request_type =
  'router_decision'`) in its own bucket. Decisions never touch
  `request_count` / `cost_micro` (their measures are filtered on
  `is_decision`), but their spend is kept in `decision_count` /
  `decision_cost_micro` so the FinOps reads can report it without going back
  to the raw table — exactly like `SmartRouter.Analytics` separates it.

  ## Cost precision

  `provider_cost_usd` (Decimal) is stored as integer micro-USD
  (`ROUND(usd * 1_000_000)`). Summing integers is exact; converting back
  is a single `Decimal` division per display value. The rounding error is
  bounded by 1 micro-dollar per hour-bucket-dimension, far below any
  display precision the dashboards use (6+ decimals).
  """

  import Ecto.Query, warn: false
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.RollupWatermark
  alias Tokengate.Repo

  require Logger

  # Same policy as the `request_logs` partition DROP
  # (`Tokengate.Logs.PartitionWorker.retention_days/0`): the rollup and the raw
  # table age out together, or the hybrid reads would serve a rollup window the
  # raw side no longer has.
  @retention_days 60

  # The readers serve the rollup only for hours that closed at least
  # `@reader_tail_hours` ago (see `Tokengate.Metrics.StatsQueries`); raw rows
  # newer than that come from `request_logs`. A rollup lag smaller than this
  # is normal and is repaired by the worker's tail refresh — only a BIGGER lag
  # means the readers are already falling back to raw.
  @reader_tail_hours 3

  # Days re-aggregated per `backfill_gap/1` tick to repair buckets written
  # before the FinOps dimensions existed (see `repair_dimensions/1`).
  @dimension_repair_days 3

  @doc """
  Re-aggregates the UTC hours covered by `[from, to)` into
  `request_metrics_hourly`.

  `from` and `to` must be UTC `DateTime`s; the range is clamped to whole
  hours (`date_trunc('hour', ...)`). Each execution **deletes the hour range
  and re-inserts it** from `request_logs`, so the rollup content for the
  range is a pure function of the raw table — regardless of run order,
  repetition, or **key changes** (the bucket key now carries `user_id`, and
  membership rotation rewrites `group_member_id` to NULL; an upsert-only
  writer would leave stale rows under the old key and double-count).

  The delete+insert pair runs in ONE transaction: a reader never sees the
  window half-written.

  Returns `{:ok, rows_written}` with the Postgres command tag row count
  (rows inserted). The count comes from the `INSERT` itself — the extra
  `COUNT` over the rewritten range it replaces was a third statement per run
  (once per tick for the tail refresh, once per day for the backfill).

  ## Options

    * `:forget_watermarks` — drop the coverage stamps of the range
      (default `true`). The periodic tail refresh passes `false`: it only
      rewrites hours at or after the readers' cutoff, which no reader can
      have stamped, so the delete and the verdict-cache sweep would find
      nothing. The backfill and the dimension repair keep the default — they
      DO rewrite hours the readers already serve.
  """
  @spec aggregate_hours(DateTime.t(), DateTime.t(), keyword()) :: {:ok, non_neg_integer()}
  def aggregate_hours(from, to, opts \\ [])
      when is_struct(from, DateTime) and is_struct(to, DateTime) do
    # `from` is ALWAYS the start of an hour. The DELETE filters on
    # `hour_utc >= from` and the INSERT re-aggregates on `inserted_at >=
    # from`: with a `from` in the middle of an hour, the bucket CONTAINING
    # `from` fell outside the DELETE but inside the INSERT, so the ON CONFLICT
    # overwrote it with the partial aggregate `[from, end of bucket]`. Once
    # the sliding window moved past that bucket, the partial stayed frozen:
    # every rollup hour ended up with ~1 minute of traffic and every hybrid
    # read (Resumen, dashboard, breakdowns) fell back to raw (En vivo,
    # global daily cap).
    from = from |> DateTime.truncate(:second) |> floor_hour()
    to = DateTime.truncate(to, :second)

    delete_sql = """
    DELETE FROM request_metrics_hourly
     WHERE hour_utc >= $1 AND hour_utc < $2
    """

    insert_sql = """
    WITH bucketed AS (
      SELECT
        date_trunc('hour', rl.inserted_at) AS hour_utc,
        rl.user_id,
        rl.group_member_id,
        rl.model_id,
        rl.provider_id,
        rl.subject_type,
        rl.service_id,
        COALESCE(rl.request_type, 'chat') AS request_type,
        rl.agent_type,
        rl.status_code,
        rl.provider_status_code,
        rl.prompt_tokens,
        rl.completion_tokens,
        rl.cache_read_tokens,
        rl.cache_creation_tokens,
        rl.provider_cost_usd,
        rl.router_decision_cost_usd,
        rl.prompt_tokens_saved_est,
        rl.latency_ms,
        rl.ttft_ms,
        rl.think,
        rl.effort_applied,
        rl.cache_hit,
        rl.credit_topup_id,
        rl.cost_source,
        -- The classifier's own billed call. It is NOT served traffic
        -- (`request_count` filters it out) but its spend is real, so it is
        -- kept in its own measure and, with `request_type` in the bucket
        -- key, in its own bucket (`request_type = 'router_decision'`).
        COALESCE(rl.request_type, 'chat') = 'router_decision' AS is_decision
      FROM request_logs rl
      WHERE rl.inserted_at >= $1 AND rl.inserted_at < $2
    )
    INSERT INTO request_metrics_hourly
      (id, day, hour_utc, user_id, group_member_id, model_id, provider_id,
       subject_type, service_id, request_type, agent_type,
       request_count, error_count, prompt_tokens, completion_tokens,
       cache_read_tokens, cache_creation_tokens, cost_micro,
       total_latency_ms, latency_count, ttft_count, ttft_ms_total,
       error_cost_micro,
       billable_request_count, billable_prompt_tokens,
       billable_completion_tokens, fallback_recovered_count, think_count,
       think_cost_micro, think_cost_ok_micro, think_completion_tokens,
       local_cache_hit_count, topup_count, topup_cost_micro,
       prompt_tokens_saved_est, decision_count, decision_cost_micro,
       router_decision_cost_micro,
       zero_cost_request_count, zero_cost_prompt_tokens,
       zero_cost_completion_tokens, unpriced_request_count,
       unpriced_prompt_tokens, unpriced_completion_tokens,
       inserted_at, updated_at)
    SELECT
      gen_random_uuid(),
      b.hour_utc::date,
      b.hour_utc,
      b.user_id,
      b.group_member_id,
      b.model_id,
      b.provider_id,
      b.subject_type,
      b.service_id,
      b.request_type,
      b.agent_type,
      COUNT(*) FILTER (WHERE NOT b.is_decision),
      COUNT(*) FILTER (WHERE NOT b.is_decision AND b.status_code >= 400),
      COALESCE(SUM(b.prompt_tokens) FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COALESCE(SUM(b.completion_tokens) FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COALESCE(SUM(b.cache_read_tokens) FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COALESCE(SUM(b.cache_creation_tokens) FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COALESCE(SUM(b.latency_ms) FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COUNT(b.latency_ms) FILTER (WHERE NOT b.is_decision),
      -- TTFT is the ONE measure that counts every row of the bucket, the
      -- classifier's own call included: `avg_ttft_ms` publishes the mean over
      -- every sample the window measured, so a served-only measure would move
      -- the number. Both are additive, like every other measure here.
      COUNT(b.ttft_ms),
      COALESCE(SUM(b.ttft_ms), 0)::bigint,
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (WHERE NOT b.is_decision AND b.status_code >= 400), 0)::bigint,
      COUNT(*) FILTER (WHERE NOT b.is_decision AND COALESCE(b.provider_cost_usd, 0) > 0),
      COALESCE(SUM(b.prompt_tokens)
        FILTER (WHERE NOT b.is_decision AND COALESCE(b.provider_cost_usd, 0) > 0), 0)::bigint,
      COALESCE(SUM(b.completion_tokens)
        FILTER (WHERE NOT b.is_decision AND COALESCE(b.provider_cost_usd, 0) > 0), 0)::bigint,
      COUNT(*) FILTER (
        WHERE NOT b.is_decision AND b.status_code = 200
          AND b.provider_status_code IS NOT NULL AND b.provider_status_code <> 200
      ),
      COUNT(*) FILTER (
        WHERE NOT b.is_decision AND (b.think = true OR b.effort_applied IS NOT NULL)
      ),
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (WHERE NOT b.is_decision AND (b.think = true OR b.effort_applied IS NOT NULL)),
        0)::bigint,
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (
          WHERE NOT b.is_decision AND (b.think = true OR b.effort_applied IS NOT NULL)
            AND (b.status_code < 400 OR b.status_code IS NULL)
        ), 0)::bigint,
      COALESCE(SUM(b.completion_tokens)
        FILTER (WHERE NOT b.is_decision AND (b.think = true OR b.effort_applied IS NOT NULL)),
        0)::bigint,
      COUNT(*) FILTER (WHERE NOT b.is_decision AND b.cache_hit = true),
      COUNT(*) FILTER (WHERE NOT b.is_decision AND b.credit_topup_id IS NOT NULL),
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (WHERE NOT b.is_decision AND b.credit_topup_id IS NOT NULL), 0)::bigint,
      COALESCE(SUM(COALESCE(b.prompt_tokens_saved_est, 0))
        FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COUNT(*) FILTER (WHERE b.is_decision),
      COALESCE(SUM(ROUND(COALESCE(b.provider_cost_usd, 0) * 1000000))
        FILTER (WHERE b.is_decision), 0)::bigint,
      COALESCE(SUM(ROUND(COALESCE(b.router_decision_cost_usd, 0) * 1000000))
        FILTER (WHERE NOT b.is_decision), 0)::bigint,
      COUNT(*) FILTER (
        WHERE NOT b.is_decision AND b.cost_source IN ('upstream', 'manual')
          AND COALESCE(b.provider_cost_usd, 0) = 0
      ),
      COALESCE(SUM(b.prompt_tokens)
        FILTER (
          WHERE NOT b.is_decision AND b.cost_source IN ('upstream', 'manual')
            AND COALESCE(b.provider_cost_usd, 0) = 0
        ), 0)::bigint,
      COALESCE(SUM(b.completion_tokens)
        FILTER (
          WHERE NOT b.is_decision AND b.cost_source IN ('upstream', 'manual')
            AND COALESCE(b.provider_cost_usd, 0) = 0
        ), 0)::bigint,
      COUNT(*) FILTER (
        WHERE NOT b.is_decision AND b.cost_source = 'unpriced'
          AND COALESCE(b.provider_cost_usd, 0) = 0
      ),
      COALESCE(SUM(b.prompt_tokens)
        FILTER (
          WHERE NOT b.is_decision AND b.cost_source = 'unpriced'
            AND COALESCE(b.provider_cost_usd, 0) = 0
        ), 0)::bigint,
      COALESCE(SUM(b.completion_tokens)
        FILTER (
          WHERE NOT b.is_decision AND b.cost_source = 'unpriced'
            AND COALESCE(b.provider_cost_usd, 0) = 0
        ), 0)::bigint,
      now(),
      now()
    FROM bucketed b
    GROUP BY b.hour_utc, b.user_id, b.group_member_id, b.model_id, b.provider_id,
             b.subject_type, b.service_id, b.request_type, b.agent_type
    ON CONFLICT (day, hour_utc, user_id, group_member_id, model_id, provider_id,
                 subject_type, service_id, request_type, agent_type)
    DO UPDATE SET
      request_count = EXCLUDED.request_count,
      error_count = EXCLUDED.error_count,
      prompt_tokens = EXCLUDED.prompt_tokens,
      completion_tokens = EXCLUDED.completion_tokens,
      cache_read_tokens = EXCLUDED.cache_read_tokens,
      cache_creation_tokens = EXCLUDED.cache_creation_tokens,
      cost_micro = EXCLUDED.cost_micro,
      total_latency_ms = EXCLUDED.total_latency_ms,
      latency_count = EXCLUDED.latency_count,
      ttft_count = EXCLUDED.ttft_count,
      ttft_ms_total = EXCLUDED.ttft_ms_total,
      error_cost_micro = EXCLUDED.error_cost_micro,
      billable_request_count = EXCLUDED.billable_request_count,
      billable_prompt_tokens = EXCLUDED.billable_prompt_tokens,
      billable_completion_tokens = EXCLUDED.billable_completion_tokens,
      fallback_recovered_count = EXCLUDED.fallback_recovered_count,
      think_count = EXCLUDED.think_count,
      think_cost_micro = EXCLUDED.think_cost_micro,
      think_cost_ok_micro = EXCLUDED.think_cost_ok_micro,
      think_completion_tokens = EXCLUDED.think_completion_tokens,
      local_cache_hit_count = EXCLUDED.local_cache_hit_count,
      topup_count = EXCLUDED.topup_count,
      topup_cost_micro = EXCLUDED.topup_cost_micro,
      prompt_tokens_saved_est = EXCLUDED.prompt_tokens_saved_est,
      decision_count = EXCLUDED.decision_count,
      decision_cost_micro = EXCLUDED.decision_cost_micro,
      router_decision_cost_micro = EXCLUDED.router_decision_cost_micro,
      zero_cost_request_count = EXCLUDED.zero_cost_request_count,
      zero_cost_prompt_tokens = EXCLUDED.zero_cost_prompt_tokens,
      zero_cost_completion_tokens = EXCLUDED.zero_cost_completion_tokens,
      unpriced_request_count = EXCLUDED.unpriced_request_count,
      unpriced_prompt_tokens = EXCLUDED.unpriced_prompt_tokens,
      unpriced_completion_tokens = EXCLUDED.unpriced_completion_tokens,
      updated_at = now()
    """

    # The transaction's value is the INSERT's own result, so `rows_written` is
    # the Postgres command tag — `ON CONFLICT DO UPDATE` counts inserted and
    # updated rows alike, which is exactly the set the range holds once the
    # DELETE above emptied it.
    {:ok, %{num_rows: rows_written}} =
      Repo.transaction(fn ->
        Repo.query!(delete_sql, [from, to], log: false)
        Repo.query!(insert_sql, [from, to], log: false)
      end)

    # The rows of this window just changed: every coverage stamp covering them
    # is now a claim about data that no longer exists. Dropping them makes the
    # next reader re-verify (and re-stamp) instead of trusting a stale verdict —
    # see `Tokengate.Metrics.RollupWatermark.forget/2`. The tail refresh skips
    # it: its hours are at or after the readers' cutoff, so no stamp can cover
    # them (see the `:forget_watermarks` option).
    if Keyword.get(opts, :forget_watermarks, true) do
      Tokengate.Metrics.RollupWatermark.forget(from, to)
    end

    {:ok, rows_written}
  end

  @doc """
  Backfills the rollup for every UTC hour between `from` and `to` (or up
  to `Date.utc_today()` when omitted), one day at a time to keep each
  transaction bounded.

  Returns `{:ok, %{days: n, rows: total_rows, from: first_day, to: last_day,
  remaining_days: n}}`. `remaining_days` is always 0 when the call returns
  normally — it is non-zero only in the tuple the progress callback sees, so
  a caller tailing the log knows how much is left.

  Safe to re-run: every hour is re-aggregated with upserts. For a first
  production backfill over millions of `request_logs` rows, run inside
  `iex` and watch the day counters (each day is its own statement — a
  failed day does not lose the progress of previous days).

  ## Options

    * `:on_progress` — 1-arity fun called with
      `%{day: Date, rows: n, done: n, total: n, remaining_days: n}` after each
      day commits. Defaults to logging the day counter (the only progress
      signal an operator watching `iex` gets, and where a cut run resumes).
  """
  @spec backfill(DateTime.t(), DateTime.t() | nil, keyword()) ::
          {:ok,
           %{
             days: non_neg_integer(),
             rows: non_neg_integer(),
             from: Date.t(),
             to: Date.t(),
             remaining_days: 0
           }}
  def backfill(from, to \\ nil, opts \\ []) when is_struct(from, DateTime) do
    to = to || DateTime.new!(Date.utc_today() |> Date.add(1), ~T[00:00:00], "Etc/UTC")

    from_day = DateTime.to_date(from)
    to_day = DateTime.to_date(to)
    days = Date.range(from_day, to_day) |> Enum.to_list()
    total = length(days)
    on_progress = Keyword.get(opts, :on_progress, &log_progress/1)

    {rows, done} =
      Enum.reduce(days, {0, 0}, fn day, {rows, done} ->
        day_from = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")

        day_to =
          DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC")
          |> min_dt(to)

        {:ok, day_rows} = aggregate_hours(day_from, day_to)
        done = done + 1

        on_progress.(%{
          day: day,
          rows: day_rows,
          done: done,
          total: total,
          remaining_days: total - done
        })

        {rows + day_rows, done}
      end)

    {:ok, %{days: done, rows: rows, from: from_day, to: to_day, remaining_days: 0}}
  end

  defp log_progress(%{day: day, rows: rows, done: done, total: total}) do
    # Un día por transacción: en un backfill de la ventana completa esto es la única
    # señal de avance que ve quien lo corre (y de dónde reanudar si corta).
    Logger.info(
      "[rollup backfill] #{day} → #{rows} buckets (#{done}/#{total}, faltan #{total - done})"
    )
  end

  # -----------------------------------------------------------------------
  # Coverage / self-healing
  # -----------------------------------------------------------------------

  @doc """
  Start of the newest hour that has rows in `request_logs` (`nil` when the
  table is empty). Index-only over the `inserted_at` index: the cheapest
  possible "is there raw data the rollup has not seen" probe.
  """
  @spec newest_raw_hour() :: DateTime.t() | nil
  def newest_raw_hour do
    newest =
      RequestLog
      |> select([rl], max(rl.inserted_at))
      |> Repo.one(timeout: stats_timeout())

    case as_utc(newest) do
      nil -> nil
      dt -> floor_hour(dt)
    end
  end

  @doc """
  Hours between the newest raw log hour and the newest rollup bucket —
  `:empty` when either side has no data.

  A value above `#{@reader_tail_hours}` means the readers are serving raw
  rows for hours the rollup should already own (the guard fails and every
  hybrid read falls back to a full raw window).
  """
  @spec gap_hours() :: float() | :empty
  def gap_hours do
    with %DateTime{} = raw <- newest_raw_hour(),
         %DateTime{} = covered <- Tokengate.Metrics.Rollup.newest_hour() do
      max(DateTime.diff(raw, covered, :second) / 3600, 0.0)
    else
      _ -> :empty
    end
  end

  @doc """
  Closes the gap between the newest rollup bucket and the newest raw hour —
  the self-healing half of `Tokengate.Metrics.RollupWorker` (F29).

  Runs only when the lag exceeds `:threshold_hours` (default
  `#{@reader_tail_hours}`, the readers' raw tail): below that the worker's
  tail refresh is the cheaper fix and re-aggregating history every tick is
  exactly the write amplification this replaces.

  A rollup with no data at all (fresh deploy) is backfilled from
  `retention_days` before the newest raw hour, one day per transaction.

  Independently of the gap, it also repairs up to `:limit` (default
  `#{@dimension_repair_days}`) of the oldest days whose buckets were written
  before `request_metrics_hourly` carried the FinOps dimensions
  (`subject_type IS NULL`) — see `repair_dimensions/1`. A "covered" rollup
  can still hold those buckets, so this runs on every branch.

  It also heals up to `:mismatch_limit` (default 12) distinct closed hours
  whose `rollup_watermarks` row records `raw_count != rollup_count`: one
  stamped mismatch makes the readers distrust the whole closed span and fall
  back to raw scans. Re-aggregating those hours rewrites the buckets and calls
  `RollupWatermark.forget/2`, so the next read re-verifies them cleanly.

  Returns `{:ok, %{status: :covered | :backfilled | :no_data, gap_hours: f,
  days: n, rows: n, dimension_days: n, dimension_rows: n, mismatch_hours: n,
  mismatch_rows: n}}`.
  """
  @spec backfill_gap(keyword()) ::
          {:ok,
           %{
             status: :covered | :backfilled | :no_data,
             gap_hours: float() | :empty,
             days: non_neg_integer(),
             rows: non_neg_integer(),
             dimension_days: non_neg_integer(),
             dimension_rows: non_neg_integer(),
             mismatch_hours: non_neg_integer(),
             mismatch_rows: non_neg_integer()
           }}
  def backfill_gap(opts \\ []) do
    threshold_hours = Keyword.get(opts, :threshold_hours, @reader_tail_hours)
    retention_days = Keyword.get(opts, :retention_days, retention_days())
    gap = gap_hours()

    result =
      case {gap, newest_raw_hour()} do
        {:empty, nil} ->
          {:ok, %{status: :no_data, gap_hours: :empty, days: 0, rows: 0}}

        {gap, %DateTime{} = raw_to} ->
          if is_float(gap) and gap <= threshold_hours do
            {:ok, %{status: :covered, gap_hours: gap, days: 0, rows: 0}}
          else
            to = DateTime.add(raw_to, 3600, :second)

            from =
              case Tokengate.Metrics.Rollup.newest_hour() do
                nil -> DateTime.add(to, -retention_days * 86_400, :second)
                covered -> covered
              end

            {:ok, %{days: days, rows: rows}} =
              backfill(floor_hour(from), to, Keyword.take(opts, [:on_progress]))

            {:ok, %{status: :backfilled, gap_hours: gap, days: days, rows: rows}}
          end
      end

    # Self-healing for the FinOps dimensions (a migration added them): days
    # aggregated by an older version carry NULL `subject_type` and the
    # FinOps reads refuse the rollup while they exist. This runs on both
    # branches — a rollup that is "covered" by hours can still hold
    # pre-dimension buckets — and is bounded to a few days per tick so a
    # 90-day table converges over a handful of worker runs instead of
    # blocking one tick on the whole history.
    {:ok, repair} = repair_dimensions(opts)
    {:ok, mismatch_repair} = repair_mismatched_watermarks(opts)
    {:ok, base} = result

    {:ok,
     Map.merge(base, %{
       dimension_days: repair.days,
       dimension_rows: repair.rows,
       mismatch_hours: mismatch_repair.hours,
       mismatch_rows: mismatch_repair.rows
     })}
  end

  @doc """
  Re-aggregates up to `:mismatch_limit` (default 12) distinct closed hours whose
  `rollup_watermarks` stamp disagrees (`raw_count != rollup_count`), inside the
  retention window. The rewrite calls `RollupWatermark.forget/2`, so every
  scope's stamp for those hours is dropped and the readers re-verify them.
  """
  @spec repair_mismatched_watermarks(keyword()) ::
          {:ok, %{hours: non_neg_integer(), rows: non_neg_integer()}}
  def repair_mismatched_watermarks(opts \\ []) do
    limit = Keyword.get(opts, :mismatch_limit, 12)
    retention_days = Keyword.get(opts, :retention_days, retention_days())
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    cutoff_from =
      now
      |> DateTime.add(-retention_days * 86_400, :second)
      |> floor_hour()

    closed_before =
      now
      |> Tokengate.Metrics.Rollup.reader_tail_floor()
      |> floor_hour()

    hours =
      RollupWatermark
      |> where([w], w.raw_count != w.rollup_count)
      |> where([w], w.hour_utc >= ^cutoff_from and w.hour_utc < ^closed_before)
      |> group_by([w], w.hour_utc)
      |> order_by([w], asc: w.hour_utc)
      |> limit(^limit)
      |> select([w], w.hour_utc)
      |> Repo.all(timeout: stats_timeout())
      |> Enum.map(&hour_to_datetime/1)

    rows =
      hours
      |> contiguous_hour_runs()
      |> Enum.reduce(0, fn {first, last}, acc ->
        to_dt = DateTime.add(last, 3600, :second)
        {:ok, written} = aggregate_hours(first, to_dt)
        acc + written
      end)

    if hours != [] do
      Logger.info(
        "[rollup backfill] healed #{length(hours)} mismatched watermark hour(s) across #{rows} buckets"
      )
    end

    {:ok, %{hours: length(hours), rows: rows}}
  end

  defp contiguous_hour_runs([]), do: []

  defp contiguous_hour_runs(hours) do
    hours
    |> Enum.sort(DateTime)
    |> Enum.reduce([], fn hour, acc ->
      case acc do
        [{first, last} | rest] ->
          if DateTime.compare(hour, DateTime.add(last, 3600, :second)) == :eq do
            [{first, hour} | rest]
          else
            [{hour, hour} | acc]
          end

        [] ->
          [{hour, hour}]
      end
    end)
    |> Enum.reverse()
  end

  defp hour_to_datetime(%DateTime{} = dt), do: DateTime.truncate(dt, :second)

  defp hour_to_datetime(%NaiveDateTime{} = ndt),
    do: DateTime.from_naive!(ndt, "Etc/UTC") |> DateTime.truncate(:second)

  @doc """
  Re-aggregates up to `:limit` (default `#{@dimension_repair_days}`) of the
  oldest UTC days still holding buckets aggregated before the FinOps
  dimensions existed (`subject_type IS NULL`), inside the retention window.

  Returns `{:ok, %{days: n, rows: n}}`. A no-op once every day has been
  re-aggregated.
  """
  @spec repair_dimensions(keyword()) :: {:ok, %{days: non_neg_integer(), rows: non_neg_integer()}}
  def repair_dimensions(opts \\ []) do
    days = stale_dimension_days(opts)

    rows =
      Enum.reduce(days, 0, fn day, acc ->
        day_from = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
        day_to = DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC")
        {:ok, day_rows} = aggregate_hours(day_from, day_to)
        acc + day_rows
      end)

    {:ok, %{days: length(days), rows: rows}}
  end

  @doc """
  The oldest UTC days (up to `:limit`) whose buckets were written before
  `request_metrics_hourly` carried the FinOps dimensions. Backed by the
  partial index `request_metrics_hourly_stale_dimensions_idx`, so the probe
  only reads the not-yet-repaired rows.
  """
  @spec stale_dimension_days(keyword()) :: [Date.t()]
  def stale_dimension_days(opts \\ []) do
    limit = Keyword.get(opts, :limit, @dimension_repair_days)
    cutoff = Date.add(Date.utc_today(), -Keyword.get(opts, :retention_days, retention_days()))

    RequestMetricsHourly
    |> where(
      [m],
      (is_nil(m.subject_type) or is_nil(m.billable_prompt_tokens)) and m.day >= ^cutoff
    )
    |> distinct(true)
    |> select([m], m.day)
    |> order_by([m], m.day)
    |> limit(^limit)
    |> Repo.all(timeout: stats_timeout())
  end

  @doc """
  True when every bucket in `[from, to)` carries the FinOps dimensions.

  The per-user and per-member rollup reads keep only `subject_type = 'user'`
  buckets, and a bucket aggregated before the column existed has it NULL:
  filtering it out would silently drop its traffic. Callers must answer from
  the raw logs for as long as a stale bucket sits inside their window; it goes
  away when `repair_dimensions/1` re-aggregates its day.

  Backed by the partial index `request_metrics_hourly_stale_dimensions_idx`,
  so the probe only reads the not-yet-repaired rows.
  """
  @spec dimensions_populated?(DateTime.t(), DateTime.t()) :: boolean()
  def dimensions_populated?(from, to) do
    RequestMetricsHourly
    |> where([m], m.day >= ^DateTime.to_date(from) and m.day <= ^DateTime.to_date(to))
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], is_nil(m.subject_type))
    |> Repo.exists?(timeout: stats_timeout())
    |> Kernel.not()
  end

  @doc """
  True when every bucket in `[from, to)` carries the billable token breakdown.
  """
  @spec billable_tokens_populated?(DateTime.t(), DateTime.t()) :: boolean()
  def billable_tokens_populated?(from, to) do
    RequestMetricsHourly
    |> where([m], m.day >= ^DateTime.to_date(from) and m.day <= ^DateTime.to_date(to))
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], is_nil(m.billable_prompt_tokens))
    |> Repo.exists?(timeout: stats_timeout())
    |> Kernel.not()
  end

  @doc """
  True when every bucket in `[from, to)` carries the TTFT measures.

  A bucket aggregated before `ttft_count` / `ttft_ms_total` existed has them
  NULL, and it cannot answer `avg_ttft_ms`: the provider detail keeps its
  whole-window raw TTFT read for as long as one sits inside the closed span,
  instead of publishing a mean over the samples it happens to have. Backed by
  the partial index `request_metrics_hourly_stale_ttft_idx`, so the probe only
  reads the not-yet-repaired rows.
  """
  @spec ttft_populated?(DateTime.t(), DateTime.t()) :: boolean()
  def ttft_populated?(from, to) do
    RequestMetricsHourly
    |> where([m], m.day >= ^DateTime.to_date(from) and m.day <= ^DateTime.to_date(to))
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], is_nil(m.ttft_count))
    |> Repo.exists?(timeout: stats_timeout())
    |> Kernel.not()
  end

  # -----------------------------------------------------------------------
  # Retention
  # -----------------------------------------------------------------------

  @doc """
  Retention window in days — the SAME one the `request_logs` partition DROP
  uses (`Tokengate.Logs.PartitionWorker.retention_days/0`). Overridable per
  environment through `config :tokengate, :logs_retention_days`; tests pass
  `:retention_days` explicitly.
  """
  @spec retention_days() :: non_neg_integer()
  def retention_days do
    Application.get_env(:tokengate, :logs_retention_days, @retention_days)
  end

  @doc """
  Drops rollup rows past retention, aligned with the raw partition DROP by
  CALENDAR DAY: the partition worker keeps every day `>= today -
  retention_days` and drops the rest, so the rollup deletes `day <
  today - retention_days`. The previous sliding cutoff
  (`hour_utc < now - 90d`) could delete a day the raw side still had (or keep
  a day it had already dropped), leaving the hybrid reads with a rollup half
  that no longer reconciles with the raw half.

  Deletes on the `day` prefix of every rollup index.
  """
  @spec prune(keyword()) :: {:ok, %{deleted: non_neg_integer(), cutoff_day: Date.t()}}
  def prune(opts \\ []) do
    cutoff_day = Date.add(Date.utc_today(), -Keyword.get(opts, :retention_days, retention_days()))

    {deleted, _} =
      Repo.delete_all(from m in RequestMetricsHourly, where: m.day < ^cutoff_day)

    {:ok, %{deleted: deleted, cutoff_day: cutoff_day}}
  end

  defp as_utc(nil), do: nil
  defp as_utc(%DateTime{} = dt), do: dt
  defp as_utc(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp stats_timeout, do: Application.get_env(:tokengate, :stats_query_timeout_ms, 120_000)

  defp min_dt(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  defp floor_hour(%DateTime{} = dt), do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}
end
