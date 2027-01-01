defmodule Tokengate.Metrics.Activity.Period do
  @moduledoc """
  Totals of a whole period and of the window right before it.

  Each window is read the way every hybrid read in Stats is: the closed,
  hour-aligned span comes from the hourly rollup, the edges from the raw
  logs, and a rollup span that fails the coverage guard sends the whole
  window to the raw logs.
  """

  import Ecto.Query

  alias Tokengate.Metrics.Activity.Now
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Repo
  alias Tokengate.Routing.BreakerEvent

  @doc """
  Served totals of `[from, to)` and of the window right before it.

  Returns `%{totals: t(), previous: t(), source: :rollup | :raw}`, where
  `source` tells whether the current window's rollup span was trusted.
  """
  @spec totals(keyword()) :: %{
          totals: Totals.t(),
          previous: Totals.t(),
          source: :rollup | :raw
        }
  def totals(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    previous = previous_window(opts, from, to)

    {totals, source} = window_totals(opts, from, to)
    {previous_totals, _} = window_totals(opts, previous.from, previous.to)

    %{totals: totals, previous: previous_totals, source: source}
  end

  @doc """
  Breaker outages per provider over `[from, to)`: how many times its breakers
  opened and how many minutes they stayed open.

  The read is one grouped statement for every credential in `providers` (see
  `Tokengate.Routing.BreakerEvent.outages_by_credential/3`), merged per
  provider, so the period costs the same statement no matter how many
  providers it has.
  """
  @spec provider_outages([map()], DateTime.t(), DateTime.t()) :: %{
          String.t() => %{opens: non_neg_integer(), minutes_open: float()}
        }
  def provider_outages(providers, from, to) do
    pairs =
      Enum.flat_map(providers, fn provider ->
        Enum.map(Map.get(provider, :credentials, []), &{&1.id, provider.id})
      end)

    provider_by_credential = Map.new(pairs)

    provider_by_credential
    |> Map.keys()
    |> BreakerEvent.outages_by_credential(from, to)
    |> Enum.reduce(%{}, fn {credential_id, outage}, outages ->
      provider_id = Map.fetch!(provider_by_credential, credential_id)
      Map.update(outages, provider_id, outage, &merge_outages(&1, outage))
    end)
  end

  defp merge_outages(left, right) do
    %{
      opens: left.opens + right.opens,
      minutes_open: Float.round(left.minutes_open + right.minutes_open, 1)
    }
  end

  @doc """
  The window of the same length right before `[from, to)`, unless the caller
  names one with `:previous_from` and `:previous_to`.
  """
  @spec previous_window(keyword(), DateTime.t(), DateTime.t() | nil) :: %{
          from: DateTime.t(),
          to: DateTime.t()
        }
  def previous_window(opts, from, to) do
    case {Keyword.get(opts, :previous_from), Keyword.get(opts, :previous_to)} do
      {%DateTime{} = previous_from, %DateTime{} = previous_to} ->
        %{from: previous_from, to: previous_to}

      _ ->
        length_seconds = DateTime.diff(to || default_now(), from)
        %{from: DateTime.add(from, -length_seconds, :second), to: from}
    end
  end

  defp default_now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp window_totals(opts, from, to) do
    case window_source(opts, from, to) do
      {:rollup, rollup_from, bound, rollup_rows} ->
        {Totals.from_rows(rollup_rows ++ raw_edge_rows(from, rollup_from, bound, to)), :rollup}

      :raw ->
        {raw_totals(from, to), :raw}
    end
  end

  @doc """
  Which half of the window answers, and where the rollup span ends.

  Returns `{:rollup, rollup_from, bound, rows}` when the closed, hour-aligned
  span `[rollup_from, bound)` is covered by the hourly rollup (the same
  coverage guard `totals/1` asks), or `:raw` when the whole window has to be
  read from the request logs. Public so the period series splits the window
  exactly like the totals do instead of trusting the rollup on its own.
  """
  @spec window_source(keyword(), DateTime.t(), DateTime.t() | nil) ::
          {:rollup, DateTime.t(), DateTime.t(), [map()]} | :raw
  def window_source(opts, from, to) do
    case trusted_span(opts, from, to) do
      :raw ->
        :raw

      {:rollup, rollup_from, bound} ->
        {:rollup, rollup_from, bound, rollup_rows(opts, rollup_from, bound)}
    end
  end

  @doc """
  Where the closed, hour-aligned rollup span of `[from, to)` starts and ends,
  or `:raw` when the whole window must come from the raw logs.

  This is the decision half of `window_source/3` WITHOUT reading any rows: it
  asks the exact same coverage guard (`StatsQueries.rollup_trusted?/3`), which
  is single-flighted per scope/span in `DashboardCache`.

  Series, subject peeks and the caller of `window_totals/3` share this one
  verdict, so opening `/stats/users/:id` with a 30-day window no longer pays
  the 8-column `SUM(request_metrics_hourly …)` reconciliation three times just
  to learn `true` three times.
  """
  @spec trusted_span(keyword(), DateTime.t(), DateTime.t() | nil) ::
          {:rollup, DateTime.t(), DateTime.t()} | :raw
  def trusted_span(opts, from, to) do
    if StatsQueries.hybrid?(Keyword.put(opts, :from, from)) do
      rollup_from = StatsQueries.ceil_hour(from)
      bound = StatsQueries.rollup_bound(to)

      if StatsQueries.rollup_trusted?(opts, rollup_from, bound) do
        {:rollup, rollup_from, bound}
      else
        :raw
      end
    else
      :raw
    end
  end

  defp raw_totals(from, to) do
    from |> Now.window_totals(to) |> Totals.from_rows()
  end

  # The raw edges of the window: the partial first hour and everything from
  # the rollup's cutoff on, split like `StatsQueries.summary/1` does.
  defp raw_edge_rows(from, rollup_from, bound, to) do
    start_edge =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        Now.window_totals(from, edge_to)
      else
        []
      end

    tail_start = max_dt(bound, rollup_from)
    start_edge ++ Now.window_totals(tail_start, to)
  end

  defp min_dt(%DateTime{} = edge, nil), do: edge

  defp min_dt(%DateTime{} = edge, %DateTime{} = to) do
    if DateTime.compare(to, edge) == :lt, do: to, else: edge
  end

  defp max_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :gt, do: a, else: b
  end

  defp rollup_rows(opts, rollup_from, bound) do
    if DateTime.compare(bound, rollup_from) != :gt do
      []
    else
      member_ids = Keyword.get(opts, :member_ids) || Keyword.get(opts, :group_member_ids)

      RequestMetricsHourly
      |> where([m], m.hour_utc >= ^rollup_from and m.hour_utc < ^bound)
      |> where([m], m.day >= ^DateTime.to_date(rollup_from))
      |> where([m], m.day <= ^DateTime.to_date(bound))
      |> scope_members(member_ids)
      |> scope_users(Keyword.get(opts, :user_ids))
      |> group_by([m], m.subject_type)
      |> select([m], %{
        subject_type: m.subject_type,
        requests: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        errors: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        cost_usd:
          fragment(
            "COALESCE(SUM(?), 0)::numeric / 1000000",
            m.cost_micro
          ),
        latency_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
        latency_samples: fragment("COALESCE(SUM(?), 0)::bigint", m.latency_count)
      })
      |> Repo.all(timeout: stats_timeout())
    end
  end

  defp scope_members(query, nil), do: query

  defp scope_members(query, ids) when is_list(ids) do
    where(query, [m], m.group_member_id in ^ids)
  end

  defp scope_users(query, nil), do: query

  defp scope_users(query, ids) when is_list(ids) do
    where(query, [m], m.user_id in ^ids)
  end

  defp stats_timeout, do: Application.get_env(:tokengate, :stats_query_timeout_ms, 120_000)
end
