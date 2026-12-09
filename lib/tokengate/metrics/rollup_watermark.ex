defmodule Tokengate.Metrics.RollupWatermark do
  @moduledoc """
  One reconciled hour of the rollup, for one filter scope.

  A row exists only when `StatsQueries.rollup_trusted?/4` verified that the raw
  logs and the hourly rollup carry the same number of requests for that hour
  and scope. The guard reads these rows instead of recounting `request_logs`,
  which is what made the check cost 500MB of buffers on a 30-day window.

  Rows are written by the guard itself (`ON CONFLICT DO NOTHING`, so the first
  verification wins and stays): a closed hour of an append-only table cannot
  change its count afterwards, and if it somehow did, the request would have
  landed after the hour closed, which the rollup worker would have folded in on
  its own re-aggregation window.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Tokengate.Repo

  @primary_key false
  schema "rollup_watermarks" do
    field :scope, :string, primary_key: true
    field :hour_utc, :utc_datetime_usec, primary_key: true
    field :raw_count, :integer, default: 0
    field :rollup_count, :integer, default: 0
    field :verified_at, :utc_datetime_usec
  end

  @doc """
  Drops every stamp covering `[from, to)`, for ALL scopes.

  A stamp is a fact about the rollup rows of that hour, so whoever rewrites
  those rows owns the invalidation. `HourlyAggregate` calls this after every
  delete-and-insert (the periodic window and the historical backfill): the next
  reader re-verifies the hours it touches and re-stamps them, which costs one
  grouped pass and is the only way a stale stamp could ever answer for a rollup
  that changed.
  """
  @spec forget(DateTime.t() | NaiveDateTime.t(), DateTime.t() | NaiveDateTime.t()) ::
          non_neg_integer()
  def forget(from, to) do
    {count, _} =
      Repo.delete_all(
        from(w in __MODULE__,
          where: w.hour_utc >= ^naive(from) and w.hour_utc < ^naive(to)
        )
      )

    count
  end

  defp naive(%DateTime{} = datetime), do: DateTime.to_naive(datetime)
  defp naive(%NaiveDateTime{} = datetime), do: datetime
end
