defmodule Tokengate.Metrics.RollupWatermark do
  @moduledoc """
  One reconciled hour of the rollup, for one filter scope.

  A row exists only when `StatsQueries.rollup_trusted?/3` verified that the raw
  logs and the hourly rollup carry the same number of requests for that hour
  and scope. The guard reads these rows instead of recounting `request_logs`,
  which is what made the check cost 500MB of buffers on a 30-day window.

  Rows are written by the guard itself (`ON CONFLICT DO NOTHING`, so the first
  verification wins and stays). Normally the table is append-only, but a late
  insert into an already stamped hour makes `raw_count != rollup_count`: the
  reader then distrusts the whole closed span, and
  `HourlyAggregate.repair_mismatched_watermarks/1` (called from the rollup
  worker's `backfill_gap/1`) re-aggregates those hours in bounded batches and
  forgets their stamps so the next read re-verifies them.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Tokengate.Metrics.DashboardCache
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

    invalidate_verdicts(naive(from), naive(to))

    count
  end

  # A cached coverage verdict about a span that OVERLAPS the rewritten range is
  # a claim about rows that no longer exist, so it goes too — for BOTH guards:
  # the Stats guard's `{:stats_rollup_guard, ...}` verdicts and the FinOps
  # guard's `{:finops_rollup_guard, ...}` ones. The verdicts of spans that END
  # before the range survive — those are the closed windows a period bundle
  # reads, and the writer never touches their hours, which is what makes the
  # guard caches' long TTLs safe.
  defp invalidate_verdicts(from, to) do
    if DashboardCache.available?() do
      DashboardCache.invalidate_matching(fn
        {:stats_rollup_guard, _scope, span_from, span_to} ->
          overlaps?(naive(span_from), naive(span_to), from, to)

        {:finops_rollup_guard, _scope, span_from, span_to} ->
          overlaps?(naive(span_from), naive(span_to), from, to)

        _ ->
          false
      end)
    end
  end

  # Half-open ranges: touching at the boundary is not overlapping.
  defp overlaps?(a_from, a_to, b_from, b_to),
    do: NaiveDateTime.compare(a_from, b_to) == :lt and NaiveDateTime.compare(b_from, a_to) == :lt

  defp naive(%DateTime{} = datetime), do: DateTime.to_naive(datetime)
  defp naive(%NaiveDateTime{} = datetime), do: datetime
end
