defmodule Tokengate.Repo.Migrations.AddStaleBillableTokensIndexToRequestMetricsHourly do
  @moduledoc """
  Adds a partial index on `request_metrics_hourly (day)` for rows where
  `billable_prompt_tokens IS NULL`, mirroring
  `request_metrics_hourly_stale_dimensions_idx`.

  `HourlyAggregate.billable_tokens_populated?/2` runs before every hybrid
  `breakdown_by_model/2` read. Without this partial index, a fully-repaired
  30-day window has to scan every rollup row with heap fetches just to prove
  none is NULL. With it, the `EXISTS` probe finishes in O(1) once history has
  converged.
  """

  use Ecto.Migration

  def up do
    execute """
    CREATE INDEX IF NOT EXISTS request_metrics_hourly_stale_billable_tokens_idx
      ON request_metrics_hourly (day)
      WHERE billable_prompt_tokens IS NULL
    """
  end

  def down do
    execute "DROP INDEX IF EXISTS request_metrics_hourly_stale_billable_tokens_idx"
  end
end
