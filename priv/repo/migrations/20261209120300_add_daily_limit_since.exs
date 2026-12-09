defmodule Tokengate.Repo.Migrations.AddDailyLimitSince do
  use Ecto.Migration

  @moduledoc """
  When the offer's daily cap started counting.

  The cap is a UTC-day budget, so a row that already burned 4M tokens today and
  is capped at 280k would be born exhausted: the operator capped the offer
  meaning "from here on, 280k", not "you are 14x over until midnight".

  `daily_limit_since` is stamped every time the cap (unit or amount) changes,
  and the counter seeds from `max(00:00 UTC, daily_limit_since)`. The reset is
  still the UTC day — the cap reopens at 00:00 UTC, not 24h later — so the
  promise the screen makes does not change, only where the counting starts.

  Nullable: a pre-existing cap (or no cap at all) has no start, and a NULL
  means "since the beginning of the day", which is exactly the old behaviour.
  """

  def change do
    alter table(:provider_models) do
      add :daily_limit_since, :utc_datetime
    end
  end
end
