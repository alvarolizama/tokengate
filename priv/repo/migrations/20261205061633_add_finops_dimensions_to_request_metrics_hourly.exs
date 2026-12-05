defmodule Tokengate.Repo.Migrations.AddFinopsDimensionsToRequestMetricsHourly do
  @moduledoc """
  Adds the FinOps dimensions and measures to the hourly rollup so the
  `/stats` FinOps reads can be served from `request_metrics_hourly` instead
  of aggregating raw `request_logs` (1.5-3 s on a 30-day window of ~1M rows).

  ## Dimensions

  `subject_type`, `service_id`, `request_type` and `agent_type` are the
  `request_logs` columns the FinOps aggregates group/filter by and the
  rollup did not carry. All four are nullable: every row written before this
  migration has them NULL, and `HourlyAggregate.backfill_gap/1` re-aggregates
  those days so the table converges without manual steps (the full-window
  repair is `Tokengate.Metrics.Rollup.HourlyAggregate.backfill/3`).

  ## Measures

  The FinOps aggregates need counters the rollup did not keep: error cost,
  billable requests, fallback recoveries, thinking cost/volume, local cache
  hits, top-up spend, estimated prompt-token savings and the router-decision
  spend (the classifier's own billed call, kept in its own bucket with
  `request_count = 0` for served traffic). All are additive integers; costs
  are integer micro-USD, same convention as `cost_micro`.

  ## The unique key

  The bucket key grows to carry the four dimensions, still
  `NULLS NOT DISTINCT` (service traffic has NULL `group_member_id`,
  legacy traffic has NULL `service_id`, and two NULL buckets must be the
  same bucket). `aggregate_hours/2` deletes and re-inserts whole hours, so
  every existing hour converges onto the wider key on its next
  re-aggregation — the ADD CONSTRAINT runs after the columns exist and
  before any new write, and the old constraint is dropped first because
  both cannot coexist (same name, different column set).
  """

  use Ecto.Migration

  @constraint :request_metrics_hourly_bucket_key

  @columns [
    {:subject_type, "varchar(255)"},
    {:service_id, "uuid"},
    {:request_type, "varchar(255)"},
    {:agent_type, "varchar(255)"}
  ]

  @measures [
    {:error_cost_micro, "bigint NOT NULL DEFAULT 0"},
    {:billable_request_count, "bigint NOT NULL DEFAULT 0"},
    {:fallback_recovered_count, "bigint NOT NULL DEFAULT 0"},
    {:think_count, "bigint NOT NULL DEFAULT 0"},
    {:think_cost_micro, "bigint NOT NULL DEFAULT 0"},
    {:think_cost_ok_micro, "bigint NOT NULL DEFAULT 0"},
    {:think_completion_tokens, "bigint NOT NULL DEFAULT 0"},
    {:local_cache_hit_count, "bigint NOT NULL DEFAULT 0"},
    {:topup_count, "bigint NOT NULL DEFAULT 0"},
    {:topup_cost_micro, "bigint NOT NULL DEFAULT 0"},
    {:prompt_tokens_saved_est, "bigint NOT NULL DEFAULT 0"},
    {:decision_count, "bigint NOT NULL DEFAULT 0"},
    {:decision_cost_micro, "bigint NOT NULL DEFAULT 0"},
    {:router_decision_cost_micro, "bigint NOT NULL DEFAULT 0"}
  ]

  def up do
    for {name, type} <- @columns do
      execute "ALTER TABLE request_metrics_hourly ADD COLUMN IF NOT EXISTS #{name} #{type}"
    end

    for {name, type} <- @measures do
      execute "ALTER TABLE request_metrics_hourly ADD COLUMN IF NOT EXISTS #{name} #{type}"
    end

    # Drop-then-recreate under the same name: the upsert
    # (`ON CONFLICT (day, hour_utc, user_id, group_member_id, model_id,
    # provider_id, subject_type, service_id, request_type, agent_type)`)
    # infers the constraint by its column set, not by its name, so the
    # window in which the table has no unique key is a single transaction.
    execute """
    DO $$
    BEGIN
      SET LOCAL lock_timeout = '5s';
      ALTER TABLE request_metrics_hourly
        DROP CONSTRAINT IF EXISTS #{@constraint};
    END
    $$;
    """

    execute """
    DO $$
    BEGIN
      SET LOCAL lock_timeout = '5s';
      ALTER TABLE request_metrics_hourly
        ADD CONSTRAINT #{@constraint} UNIQUE NULLS NOT DISTINCT
          (day, hour_utc, user_id, group_member_id, model_id, provider_id,
           subject_type, service_id, request_type, agent_type);
    END
    $$;
    """

    # The FinOps reads are scoped by subject kind and by service in the
    # common drilldown; both filters also carry the hour window, so keep the
    # `day, hour_utc` prefix (every read is bounded by retention anyway).
    execute """
    CREATE INDEX IF NOT EXISTS request_metrics_hourly_subject_idx
      ON request_metrics_hourly (day, hour_utc, subject_type)
    """

    execute """
    CREATE INDEX IF NOT EXISTS request_metrics_hourly_service_idx
      ON request_metrics_hourly (day, hour_utc, service_id)
    """

    # Probe used by `HourlyAggregate.stale_dimension_days/1` (self-healing of
    # rows written before this migration). Partial, so it only holds the
    # not-yet-repaired rows and shrinks to nothing once the history converges.
    execute """
    CREATE INDEX IF NOT EXISTS request_metrics_hourly_stale_dimensions_idx
      ON request_metrics_hourly (day)
      WHERE subject_type IS NULL
    """
  end

  def down do
    execute "DROP INDEX IF EXISTS request_metrics_hourly_stale_dimensions_idx"
    execute "DROP INDEX IF EXISTS request_metrics_hourly_service_idx"
    execute "DROP INDEX IF EXISTS request_metrics_hourly_subject_idx"

    execute """
    DO $$
    BEGIN
      SET LOCAL lock_timeout = '5s';
      ALTER TABLE request_metrics_hourly
        DROP CONSTRAINT IF EXISTS #{@constraint};
    END
    $$;
    """

    # Collapse the buckets the wider key split apart (same hour, different
    # request_type/agent/subject) before reinstating the narrower key. The
    # survivor is arbitrary — the table is derived, and the next
    # `HourlyAggregate.backfill/3` rebuilds every hour from `request_logs`.
    # Without this the ADD CONSTRAINT below fails on the first duplicate.
    execute """
    DELETE FROM request_metrics_hourly a
     USING request_metrics_hourly b
     WHERE a.ctid > b.ctid
       AND a.day = b.day
       AND a.hour_utc = b.hour_utc
       AND a.user_id IS NOT DISTINCT FROM b.user_id
       AND a.group_member_id IS NOT DISTINCT FROM b.group_member_id
       AND a.model_id IS NOT DISTINCT FROM b.model_id
       AND a.provider_id IS NOT DISTINCT FROM b.provider_id
    """

    execute """
    DO $$
    BEGIN
      SET LOCAL lock_timeout = '5s';
      ALTER TABLE request_metrics_hourly
        ADD CONSTRAINT #{@constraint} UNIQUE NULLS NOT DISTINCT
          (day, hour_utc, user_id, group_member_id, model_id, provider_id);
    END
    $$;
    """

    for {name, _type} <- Enum.reverse(@measures) do
      execute "ALTER TABLE request_metrics_hourly DROP COLUMN IF EXISTS #{name}"
    end

    for {name, _type} <- Enum.reverse(@columns) do
      execute "ALTER TABLE request_metrics_hourly DROP COLUMN IF EXISTS #{name}"
    end
  end
end
