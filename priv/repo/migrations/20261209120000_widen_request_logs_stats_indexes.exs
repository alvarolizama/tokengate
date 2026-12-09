defmodule Tokengate.Repo.Migrations.WidenRequestLogsStatsIndexes do
  use Ecto.Migration

  @moduledoc """
  Coverage for the two Stats reads that were still paying a heap fetch per row
  (measured on a 30-day window over 1.2M rows, PostgreSQL 18):

    * the per-user API-key breakdown (`Activity.Subject.keys/3`): 49ms and
      15_787 buffers before, 8.6ms and 427 buffers after;
    * the per-key model series of a service: 54ms and 30_643 buffers before,
      10.6ms and 262 after.

  ## Why this replaces instead of adding (first index)

  `request_logs_user_spend_covering_idx` already carries twelve INCLUDE
  columns; the breakdown grouped by `api_key_id`, which was the one column
  missing, so PostgreSQL had to visit the heap for every row of the window just
  to read the group key. Adding the three columns the breakdown also filters on
  (`api_key_id`, `subject_type`, `request_type`) turns it into an index-only
  scan without a second index on the same leading columns. Cost: ~132 bytes of
  index per row, measured.

  ## Why this one is new (second index)

  The series filters `service_id AND api_key_id AND inserted_at`, and no index
  leads with that pair: `request_logs_service_spend_covering_idx` has
  `api_key_id` only in its INCLUDE (so a per-key series reads every row of the
  service in the window) and `request_logs_api_key_inserted_idx` isolates the
  key but has no INCLUDE (so it visits the heap for `model_requested` and
  `provider_cost_usd`). The composite below is the one that was measured;
  `request_logs_api_key_inserted_idx` stays untouched because other per-key
  reads use it.

  ## Rolling this out

  `request_logs` is partitioned, and PostgreSQL does not support
  `CREATE INDEX CONCURRENTLY` on a partitioned parent: the `CREATE` below builds
  one index per partition under a SHARE lock, so it needs a maintenance window
  (it is a few seconds per partition at ~72k rows a day, but it does block
  writes to the table while each partition builds). On a plain PostgreSQL build
  it as `CREATE INDEX CONCURRENTLY` per partition and `ATTACH` them; on AlloyDB
  the columnar engine may make the series read cheap anyway, so measure there
  first — the win is the one measured on a plain instance.
  """

  @user_spend_include ~w(
    id provider_cost_usd prompt_tokens completion_tokens cache_read_tokens
    cache_creation_tokens latency_ms credit_topup_id ttft_ms status_code
    model_requested api_key_prefix api_key_id subject_type request_type
  )a

  def up do
    drop index(:request_logs, [:user_id, :inserted_at],
           name: :request_logs_user_spend_covering_idx
         )

    create index(:request_logs, [:user_id, :inserted_at],
             name: :request_logs_user_spend_covering_idx,
             include: @user_spend_include
           )

    create index(:request_logs, [:service_id, :api_key_id, :inserted_at],
             name: :request_logs_service_key_inserted_idx,
             include: ~w(id model_requested provider_cost_usd)a
           )
  end

  def down do
    drop index(:request_logs, [:service_id, :api_key_id, :inserted_at],
           name: :request_logs_service_key_inserted_idx
         )

    drop index(:request_logs, [:user_id, :inserted_at],
           name: :request_logs_user_spend_covering_idx
         )

    # Back to the pre-migration shape, byte for byte.
    create index(:request_logs, [:user_id, :inserted_at],
             name: :request_logs_user_spend_covering_idx,
             include: ~w(
               id provider_cost_usd prompt_tokens completion_tokens cache_read_tokens
               cache_creation_tokens latency_ms credit_topup_id ttft_ms status_code
               model_requested api_key_prefix
             )a
           )
  end
end
