defmodule Tokengate.Repo.Migrations.AddFlexTierControls do
  @moduledoc """
  Adds the per-offer controls a best-effort tier (flex/spot) needs to go first
  without poisoning a shared credential:

    * `providers.first_token_timeout_ms` / `provider_models.first_token_timeout_ms`
      — override of how long the streaming path waits for the first chunk
      (`nil` inherits the provider, then the global `FIRST_TOKEN_TIMEOUT_MS`).
    * `provider_models.best_effort_tier` — operator-declared flag: failures from
      this offer are attributed to the OFFER (excluded with a cooldown), not to
      the credential's breaker.
  """

  use Ecto.Migration

  def up do
    execute "ALTER TABLE providers ADD COLUMN IF NOT EXISTS first_token_timeout_ms integer"

    execute """
    ALTER TABLE providers
      ADD CONSTRAINT providers_first_token_timeout_ms_check
      CHECK (first_token_timeout_ms IS NULL OR first_token_timeout_ms > 0)
    """

    execute "ALTER TABLE provider_models ADD COLUMN IF NOT EXISTS first_token_timeout_ms integer"

    execute """
    ALTER TABLE provider_models
      ADD CONSTRAINT provider_models_first_token_timeout_ms_check
      CHECK (first_token_timeout_ms IS NULL OR first_token_timeout_ms > 0)
    """

    execute """
    ALTER TABLE provider_models
      ADD COLUMN IF NOT EXISTS best_effort_tier boolean NOT NULL DEFAULT false
    """
  end

  def down do
    execute "ALTER TABLE provider_models DROP COLUMN IF EXISTS best_effort_tier"

    execute """
    ALTER TABLE provider_models DROP CONSTRAINT IF EXISTS provider_models_first_token_timeout_ms_check
    """

    execute "ALTER TABLE provider_models DROP COLUMN IF EXISTS first_token_timeout_ms"

    execute """
    ALTER TABLE providers DROP CONSTRAINT IF EXISTS providers_first_token_timeout_ms_check
    """

    execute "ALTER TABLE providers DROP COLUMN IF EXISTS first_token_timeout_ms"
  end
end
