defmodule Tokengate.Repo.Migrations.AddTtftMeasuresToRequestMetricsHourly do
  @moduledoc """
  Adds the two additive TTFT measures to `request_metrics_hourly`:
  `ttft_count` (samples that measured a time to first token) and
  `ttft_ms_total` (their summed milliseconds), plus the partial index that
  makes the readiness probe O(1).

  ## What they mean

  `ttft_count` is `COUNT(ttft_ms)` and `ttft_ms_total` the `SUM(ttft_ms)` of
  every row in the bucket — **including the classifier's own call**
  (`request_type = 'router_decision'`). That is the one exception to the
  rollup's served-only rule, and it is deliberate: `avg_ttft_ms` publishes the
  mean over EVERY sample the window measured, decisions included (the same
  population `Logs.cost_summary/1` answers today), so a served-only measure
  would lower a published number the moment a window carried router
  decisions.

  ## Why nullable, with no default

  Both columns are `bigint` with NO default, so buckets written before this
  migration stay `NULL` until `HourlyAggregate` re-aggregates their hour.
  `Rollup` treats a `NULL` bucket as stale — `HourlyAggregate.ttft_populated?/2`
  answers `false` for that span and the provider detail keeps its whole-window
  raw TTFT read — instead of publishing `0` for hours that did measure TTFT.

  ## Maintenance window and write cost

  `ADD COLUMN` of a nullable column with no default is a catalog-only change
  in PostgreSQL: it takes a brief `ACCESS EXCLUSIVE` lock on
  `request_metrics_hourly` and rewrites no rows, so the migration itself needs
  no maintenance window. `request_metrics_hourly` is not partitioned, so the
  whole table is the lock target — a seconds-long window over hourly buckets.
  The index build is a plain `CREATE INDEX` that scans only the rows the
  partial predicate matches: while history converges it holds one entry per
  stale bucket (buckets of a day, not raw rows), and once every hour has been
  re-aggregated it is empty and costs nothing to maintain. The writer pays two
  integer aggregates per bucket per re-aggregation (`COUNT`/`SUM` over rows it
  already scans) and two more `bigint` columns of storage per bucket.
  """

  use Ecto.Migration

  @measures [
    {:ttft_count, "bigint"},
    {:ttft_ms_total, "bigint"}
  ]

  def up do
    for {name, type} <- @measures do
      execute "ALTER TABLE request_metrics_hourly ADD COLUMN IF NOT EXISTS #{name} #{type}"
    end

    execute """
    CREATE INDEX IF NOT EXISTS request_metrics_hourly_stale_ttft_idx
      ON request_metrics_hourly (day)
      WHERE ttft_count IS NULL
    """
  end

  def down do
    execute "DROP INDEX IF EXISTS request_metrics_hourly_stale_ttft_idx"

    for {name, _type} <- Enum.reverse(@measures) do
      execute "ALTER TABLE request_metrics_hourly DROP COLUMN IF EXISTS #{name}"
    end
  end
end
