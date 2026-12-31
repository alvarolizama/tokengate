defmodule Tokengate.Repo.Migrations.WidenRequestLogsCoveringForSpendAndServiceType do
  @moduledoc """
  Widens three existing `request_logs` indexes in place (same index names, so no
  duplicate leading-key indexes are left taxing every INSERT):

    * `request_logs_api_key_inserted_idx`: adds `INCLUDE (id, provider_cost_usd)`
      so `Accounts.spend_by_api_key/2` (`count(rl.id)` +
      `SUM(provider_cost_usd)`) can run as an Index Only Scan instead of paying
      a heap fetch per row of the key's retention window.
    * `request_logs_service_spend_covering_idx` (`(service_id, inserted_at)`):
      adds `request_type` and `subject_type` to `INCLUDE` (its user twin already
      carries them since 20261209120000) so time-windowed service reads that
      exclude `router_decision` (series, `cost_summary`) stay Index Only Scans.
    * `request_logs_service_key_inserted_idx`
      (`(service_id, api_key_id, inserted_at)`): adds `request_type`,
      `status_code` and `api_key_prefix` to `INCLUDE`. With synthetic volume the
      planner prefers this index (ordered by `api_key_id`, avoiding a sort) for
      `Activity.Subject.keys(:service)` (`GROUP BY api_key_id`), and those three
      were the exact columns forcing a heap fetch per row.

  `request_logs` is partitioned, so `CONCURRENTLY` is not supported. Statements
  run inside Ecto's DDL transaction on the parent indexes (propagated to every
  existing and future partition), making the drop+create atomic. On large
  volumes this runs at container boot before serving traffic (prefer a
  maintenance window).
  """

  use Ecto.Migration

  @service_spend_include_new """
  id, provider_cost_usd, prompt_tokens, completion_tokens,
  cache_read_tokens, cache_creation_tokens, latency_ms, api_key_id,
  credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix,
  subject_type, request_type
  """

  @service_spend_include_old """
  id, provider_cost_usd, prompt_tokens, completion_tokens,
  cache_read_tokens, cache_creation_tokens, latency_ms, api_key_id,
  credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix
  """

  @service_key_include_new "id, model_requested, provider_cost_usd, prompt_tokens, completion_tokens, request_type, status_code, api_key_prefix"
  @service_key_include_old "id, model_requested, provider_cost_usd, prompt_tokens, completion_tokens"

  def up do
    execute "DROP INDEX IF EXISTS request_logs_api_key_inserted_idx"

    execute """
    CREATE INDEX IF NOT EXISTS request_logs_api_key_inserted_idx
      ON request_logs (api_key_id, inserted_at) INCLUDE (id, provider_cost_usd)
    """

    execute "DROP INDEX IF EXISTS request_logs_service_spend_covering_idx"

    execute "CREATE INDEX IF NOT EXISTS request_logs_service_spend_covering_idx ON request_logs (service_id, inserted_at) INCLUDE (#{@service_spend_include_new})"

    execute "DROP INDEX IF EXISTS request_logs_service_key_inserted_idx"

    execute "CREATE INDEX IF NOT EXISTS request_logs_service_key_inserted_idx ON request_logs (service_id, api_key_id, inserted_at) INCLUDE (#{@service_key_include_new})"
  end

  def down do
    execute "DROP INDEX IF EXISTS request_logs_api_key_inserted_idx"

    execute """
    CREATE INDEX IF NOT EXISTS request_logs_api_key_inserted_idx
      ON request_logs (api_key_id, inserted_at)
    """

    execute "DROP INDEX IF EXISTS request_logs_service_spend_covering_idx"

    execute "CREATE INDEX IF NOT EXISTS request_logs_service_spend_covering_idx ON request_logs (service_id, inserted_at) INCLUDE (#{@service_spend_include_old})"

    execute "DROP INDEX IF EXISTS request_logs_service_key_inserted_idx"

    execute "CREATE INDEX IF NOT EXISTS request_logs_service_key_inserted_idx ON request_logs (service_id, api_key_id, inserted_at) INCLUDE (#{@service_key_include_old})"
  end
end
