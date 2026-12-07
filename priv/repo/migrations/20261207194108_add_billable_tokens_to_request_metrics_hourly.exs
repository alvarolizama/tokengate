defmodule Tokengate.Repo.Migrations.AddBillableTokensToRequestMetricsHourly do
  @moduledoc """
  Adds nullable `billable_prompt_tokens` and `billable_completion_tokens`
  measures to `request_metrics_hourly`.

  Both columns are `bigint` with NO default so historical buckets written
  before this migration remain `NULL` until `HourlyAggregate` re-aggregates
  them; `Rollup` treats `NULL` buckets as stale and falls back to raw
  `request_logs` instead of silently reporting `0` paid tokens.
  """

  use Ecto.Migration

  @measures [
    {:billable_prompt_tokens, "bigint"},
    {:billable_completion_tokens, "bigint"}
  ]

  def up do
    for {name, type} <- @measures do
      execute "ALTER TABLE request_metrics_hourly ADD COLUMN IF NOT EXISTS #{name} #{type}"
    end
  end

  def down do
    for {name, _type} <- Enum.reverse(@measures) do
      execute "ALTER TABLE request_metrics_hourly DROP COLUMN IF EXISTS #{name}"
    end
  end
end
