defmodule Tokengate.Repo.Migrations.AddPositionToProviderApiKeys do
  @moduledoc """
  Adds the fallback order of a provider's keys.

  `position` is the order the router walks a provider's keys in before jumping
  to the next offer; `providers.default_api_key_id` mirrors position 1. The
  backfill keeps each provider's current default key first and numbers the rest
  2..N by insertion order, so no existing chain changes meaning.
  """

  use Ecto.Migration

  def up do
    alter table(:provider_api_keys) do
      add :position, :integer, null: false, default: 0
    end

    # Default key first (1), the rest 2..N by `inserted_at, id`. A provider
    # without a default pointer has no boolean key to sort on: every row ties
    # and `inserted_at, id` alone decides.
    execute("""
    WITH ranked AS (
      SELECT
        k.id,
        ROW_NUMBER() OVER (
          PARTITION BY k.provider_id
          ORDER BY (k.id = p.default_api_key_id) DESC, k.inserted_at ASC, k.id ASC
        ) AS position
      FROM provider_api_keys AS k
      INNER JOIN providers AS p ON p.id = k.provider_id
    )
    UPDATE provider_api_keys AS k
    SET position = ranked.position
    FROM ranked
    WHERE k.id = ranked.id
    """)

    create index(:provider_api_keys, [:provider_id, :position])
  end

  def down do
    drop index(:provider_api_keys, [:provider_id, :position])

    alter table(:provider_api_keys) do
      remove :position
    end
  end
end
