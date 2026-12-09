defmodule Tokengate.Repo.Migrations.CompleteServiceKeyIndexInclude do
  use Ecto.Migration

  @moduledoc """
  Completes the INCLUDE of `request_logs_service_key_inserted_idx`.

  The index was created with `(id, model_requested, provider_cost_usd)` — exactly
  what the per-key model series reads. But it also wins the plan for the
  top-models-by-service read (`Logs.top_models_for_service/2`), which groups by
  `model_requested` and sums `prompt_tokens`/`completion_tokens` as well: with
  those two columns missing, Postgres switched that read from the
  `Index Only Scan` it had on `request_logs_service_spend_covering_idx` to a
  plain `Index Scan` with a heap fetch per row. The F36 access-path test caught
  it (`request_logs_index_plan_test.exs`: "top-models by service is index-only").

  Two extra integer columns (~8 bytes a row) keep BOTH reads index-only: the
  index that wins the plan has to be able to answer the whole query.
  """

  @include ~w(id model_requested provider_cost_usd prompt_tokens completion_tokens)a
  @narrow ~w(id model_requested provider_cost_usd)a

  def up do
    drop index(:request_logs, [:service_id, :api_key_id, :inserted_at],
           name: :request_logs_service_key_inserted_idx
         )

    create index(:request_logs, [:service_id, :api_key_id, :inserted_at],
             name: :request_logs_service_key_inserted_idx,
             include: @include
           )
  end

  def down do
    drop index(:request_logs, [:service_id, :api_key_id, :inserted_at],
           name: :request_logs_service_key_inserted_idx
         )

    create index(:request_logs, [:service_id, :api_key_id, :inserted_at],
             name: :request_logs_service_key_inserted_idx,
             include: @narrow
           )
  end
end
