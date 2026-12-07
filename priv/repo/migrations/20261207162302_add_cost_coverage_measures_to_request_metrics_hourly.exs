defmodule Tokengate.Repo.Migrations.AddCostCoverageMeasuresToRequestMetricsHourly do
  @moduledoc """
  Adds the six cost-coverage measures to the hourly rollup so it can
  answer, per bucket, how much traffic was billed, how much was free at a
  known price, and how much had no known price — without re-scanning
  `request_logs`.

  ## Measures

  All six are additive `bigint NOT NULL DEFAULT 0` counters derived from
  `request_logs.cost_source` in `HourlyAggregate.aggregate_hours/2`:

    * `zero_cost_request_count` / `zero_cost_prompt_tokens` /
      `zero_cost_completion_tokens` — served rows priced upstream or
      manually whose cost is known to be zero
      (`cost_source IN ('upstream', 'manual') AND
      COALESCE(provider_cost_usd, 0) = 0`).
    * `unpriced_request_count` / `unpriced_prompt_tokens` /
      `unpriced_completion_tokens` — served rows whose price is unknown
      (`cost_source = 'unpriced' AND COALESCE(provider_cost_usd, 0) = 0`).

  Spent rows are NOT re-counted here: `billable_request_count` already
  covers `COALESCE(provider_cost_usd, 0) > 0`, and `cost_micro` remains
  the single sum of money. Rows with `cost_source = 'none'` (cache hits,
  errors, rejects) and legacy rows with `cost_source IS NULL` sit in
  neither bucket — there was no call to bill at all.

  ## The bucket key

  Untouched: `(day, hour_utc, user_id, group_member_id, model_id,
  provider_id, subject_type, service_id, request_type, agent_type)`.
  Coverage is folded into additive measures (`FILTER` on `cost_source`)
  instead of a new dimension because widening the ten-column key would
  force dropping and recreating the `NULLS NOT DISTINCT` unique
  constraint on a large table, while six measures answer the question
  exactly.
  """

  use Ecto.Migration

  @measures [
    {:zero_cost_request_count, "bigint NOT NULL DEFAULT 0"},
    {:zero_cost_prompt_tokens, "bigint NOT NULL DEFAULT 0"},
    {:zero_cost_completion_tokens, "bigint NOT NULL DEFAULT 0"},
    {:unpriced_request_count, "bigint NOT NULL DEFAULT 0"},
    {:unpriced_prompt_tokens, "bigint NOT NULL DEFAULT 0"},
    {:unpriced_completion_tokens, "bigint NOT NULL DEFAULT 0"}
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
