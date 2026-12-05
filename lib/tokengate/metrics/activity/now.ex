defmodule Tokengate.Metrics.Activity.Now do
  @moduledoc """
  Short raw windows over `request_logs` for the live scale.

  These windows span minutes, so they read the raw logs instead of the hourly
  rollup and stay cheap: one grouped range scan over `inserted_at` per window.
  """

  import Ecto.Query

  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Repo

  @doc """
  Served totals of the last `window_seconds` and of the window right before
  it.

  `now` is the right edge of the current window. Returns
  `%{totals: t(), previous: t()}`.
  """
  @spec totals(keyword()) :: %{totals: Totals.t(), previous: Totals.t()}
  def totals(opts \\ []) do
    window_seconds = Keyword.fetch!(opts, :window_seconds)
    now = Keyword.fetch!(opts, :now)
    from = DateTime.add(now, -window_seconds, :second)
    previous_from = DateTime.add(from, -window_seconds, :second)

    %{
      totals: from |> window_totals(now) |> Totals.from_rows(),
      previous: previous_from |> window_totals(from) |> Totals.from_rows()
    }
  end

  @doc """
  Served totals grouped by subject for the raw window `[window_from, window_to)`.

  `window_to` may be `nil` for an open-ended window. Returns the rows
  `Totals.from_rows/1` consumes.
  """
  @spec window_totals(DateTime.t(), DateTime.t() | nil) :: [map()]
  def window_totals(window_from, window_to) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^window_from)
    |> maybe_window_to(window_to)
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> group_by([rl], rl.subject_type)
    |> select([rl], %{
      subject_type: rl.subject_type,
      requests: fragment("COUNT(*)::bigint"),
      errors: fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400)::bigint", rl.status_code),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      latency_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", rl.latency_ms),
      latency_samples: fragment("COUNT(?)::bigint", rl.latency_ms)
    })
    |> Repo.all()
  end

  @fallback_sources ["fallback_timeout", "fallback_error"]

  @doc """
  Served traffic per provider for the raw window `[window_from, window_to)`:
  requests, errors, cost, average latency and the requests a fallback rescued.
  """
  @spec provider_totals(DateTime.t(), DateTime.t() | nil) :: [map()]
  def provider_totals(window_from, window_to) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^window_from)
    |> maybe_window_to(window_to)
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> where([rl], not is_nil(rl.provider_id))
    |> group_by([rl], rl.provider_id)
    |> select([rl], %{
      provider_id: rl.provider_id,
      request_count: fragment("COUNT(*)::bigint"),
      error_count:
        fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400)::bigint", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      avg_latency_ms: fragment("COALESCE(AVG(?), 0)::float8", rl.latency_ms),
      fallback_count:
        fragment(
          "COUNT(*) FILTER (WHERE ? = ANY(?))::bigint",
          rl.router_decision_source,
          ^@fallback_sources
        )
    })
    |> Repo.all()
  end

  defp maybe_window_to(query, nil), do: query

  defp maybe_window_to(query, %DateTime{} = window_to),
    do: where(query, [rl], rl.inserted_at < ^window_to)
end
