defmodule Tokengate.Repo.Migrations.CreateBreakerEvents do
  @moduledoc """
  Durable history of circuit breaker state transitions.

  The breaker state only lives in ETS, so once a breaker closes there is no
  record that it ever opened. One row per transition (previous state, new
  state, sanitized reason and time) lets Stats answer, per provider, how many
  times its breakers opened and how many minutes they stayed open during a
  period.

  `credential_id` is a plain reference, not a foreign key: the breaker
  identifies a credential by its id, and the history must outlive a deleted
  key (no pruning is defined for this table). The index on
  `(credential_id, inserted_at)` is the period read: one grouped scan per
  credential window.
  """

  use Ecto.Migration

  def up do
    create table(:breaker_events, primary_key: false) do
      add :id, :binary_id, primary_key: true, autogenerate: true
      add :credential_id, :string, null: false
      add :previous_state, :string, null: false
      add :new_state, :string, null: false
      add :reason, :text

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:breaker_events, [:credential_id, :inserted_at])
  end

  def down do
    drop table(:breaker_events)
  end
end
