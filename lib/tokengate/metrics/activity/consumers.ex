defmodule Tokengate.Metrics.Activity.Consumers do
  @moduledoc """
  Who is consuming, one dimension at a time.

  Each dimension is answered by the ranking Stats already has for it
  (`StatsQueries.breakdown_by_user/1`, `Rollup.breakdown_by_service/1`,
  `StatsQueries.breakdown_by_model/2` and `Rollup.provider_ranking/2`), and
  every row is normalized into `Activity.Consumer`, so Live (a 15 minute
  window) and Overview (a whole period) render the same shape.
  """

  alias Tokengate.Metrics.Activity.Consumer
  alias Tokengate.Metrics.Activity.Delta
  alias Tokengate.Metrics.Activity.Period
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries

  @dimensions [:users, :services, :models, :providers]
  @default_limit 10
  # `:coverage` rides along: the bundle resolves the rollup-coverage verdict of
  # each span ONCE and every ranking below reads it instead of asking the guard
  # again.
  @scope_keys [:member_ids, :user_ids, :group_member_ids, :coverage]

  @doc """
  Top consumers of `[from, to)` for `dimension`, sorted by cost, each one with
  its figures for the window before it.

  Options:

      * `:from` (required) and `:to` — the window
      * `:limit` — rows kept (default 10)
      * `:previous_from` / `:previous_to` — the comparison window; by default
        the window of the same length right before
      * `:compare` — `false` skips the comparison window
  """
  @spec fetch(Consumer.dimension(), keyword()) :: [Consumer.t()]
  def fetch(dimension, opts) when dimension in @dimensions do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    limit = Keyword.get(opts, :limit, @default_limit)

    rows =
      dimension
      |> ranking(from, to, opts)
      |> normalize(dimension)
      |> sort_by_cost()
      |> Enum.take(limit)

    if Keyword.get(opts, :compare, true) do
      attach_previous(rows, dimension, Period.previous_window(opts, from, to), opts)
    else
      rows
    end
  end

  @doc """
  `fetch/2` plus the previous window's ranking rows the comparison already read.

  The Overview read a consumer breakdown TWICE: once inside the activity bundle
  (`fetch/2`, whose previous half is attached to the current rows and then
  dropped) and once more through `fetch_with_previous/2`, only to paint the
  "what changed" table. This returns both halves out of the SAME two reads:

      * `current_rows` — exactly `fetch/2`'s answer: every row carries its
        `previous`/`deltas` figures (unless `:compare` is `false`)
      * `previous_rows` — exactly `fetch_with_previous/2`'s second half: the
        previous ranking, sorted by cost and cut to `:limit`

  The previous ranking is read whole — attaching a row's previous figures is by
  id over the whole window — and the half handed back is the sorted, cut view
  the table renders.
  """
  @spec fetch_with_previous_rows(Consumer.dimension(), keyword()) ::
          {[Consumer.t()], [Consumer.t()]}
  def fetch_with_previous_rows(dimension, opts) when dimension in @dimensions do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    limit = Keyword.get(opts, :limit, @default_limit)
    previous = Period.previous_window(opts, from, to)

    rows =
      dimension
      |> ranking(from, to, opts)
      |> normalize(dimension)
      |> sort_by_cost()
      |> Enum.take(limit)

    if Keyword.get(opts, :compare, true) do
      previous_rows =
        dimension
        |> ranking(previous.from, previous.to, opts)
        |> normalize(dimension)

      {attach_previous_rows(rows, previous_rows),
       previous_rows |> sort_by_cost() |> Enum.take(limit)}
    else
      {rows, []}
    end
  end

  @doc """
  Returns `{current_rows, previous_rows}` for one dimension.

  Both halves are ranked and normalized exactly like `fetch/2`, but both
  rankings come out of this single call, and the current rows come back with
  the same `previous`/`deltas` that `fetch/2` attaches. This is the path
  `/stats` uses to paint the consumer tabs, their "what changed" table and the
  spend-by-provider card without re-scanning the same 30-day window four extra
  times.

  Options:

      * `:current_ranking_rows` — ranking rows of the current window already
        read by the caller (the Overview reads `Rollup.provider_ranking/2`
        once for the whole provider block). When present, the current ranking
        is not queried again; the rows must come from the same `[from, to)`
        and the same ranking function the dimension uses.
  """
  @spec fetch_with_previous(Consumer.dimension(), keyword()) ::
          {[Consumer.t()], [Consumer.t()]}
  def fetch_with_previous(dimension, opts) when dimension in @dimensions do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    limit = Keyword.get(opts, :limit, @default_limit)
    previous = Period.previous_window(opts, from, to)

    current =
      case Keyword.get(opts, :current_ranking_rows) do
        rows when is_list(rows) -> rows
        _ -> ranking(dimension, from, to, opts)
      end
      |> normalize(dimension)
      |> sort_by_cost()
      |> Enum.take(limit)

    previous_rows =
      dimension
      |> ranking(previous.from, previous.to, opts)
      |> normalize(dimension)
      |> sort_by_cost()
      |> Enum.take(limit)

    {attach_previous_rows(current, previous_rows), previous_rows}
  end

  defp ranking(:users, from, to, opts),
    do: StatsQueries.breakdown_by_user(window(opts, from, to))

  defp ranking(:services, from, to, opts),
    do: Rollup.breakdown_by_service(window(opts, from, to))

  defp ranking(:models, from, to, opts),
    do: StatsQueries.breakdown_by_model(nil, window(opts, from, to))

  # The provider ranking is the expensive one (percentile_cont over the raw
  # logs). It stays on the raw path on purpose: the hourly rollup has no p95
  # and no TTFT column, so a rollup-backed provider breakdown would have to
  # publish rows without those fields — and `Providers.period/1` plus this
  # ranking share the same row shape.
  defp ranking(:providers, from, to, opts),
    do: Rollup.provider_ranking(nil, window(opts, from, to))

  defp window(opts, from, to) do
    opts
    |> Keyword.take(@scope_keys)
    |> Keyword.merge(from: from, to: to)
  end

  defp normalize(rows, :users) do
    Enum.map(rows, fn row ->
      build(
        :users,
        row,
        row.user_id,
        row.user_name || row.user_email,
        if(row.user_name, do: row.user_email),
        :user
      )
    end)
  end

  defp normalize(rows, :services) do
    Enum.map(rows, fn row ->
      build(:services, row, row.service_id, row.service_name, nil, :service)
    end)
  end

  defp normalize(rows, :models) do
    Enum.map(rows, fn row ->
      build(:models, row, row.model_id, row.model_name, nil, nil)
    end)
  end

  defp normalize(rows, :providers) do
    Enum.map(rows, fn row ->
      build(:providers, row, row.provider_id, row.provider_name, row.provider_key, nil)
    end)
  end

  defp build(dimension, row, id, label, sublabel, subject_type) do
    requests = row.request_count
    errors = row.error_count

    %Consumer{
      dimension: dimension,
      id: id,
      label: label,
      sublabel: sublabel,
      subject_type: subject_type,
      requests: requests,
      errors: errors,
      error_rate: Totals.error_rate(errors, requests),
      prompt_tokens: row.prompt_tokens,
      completion_tokens: row.completion_tokens,
      cache_read_tokens: row.cache_read_tokens,
      cost_usd: row.cost_usd,
      avg_latency_ms: Map.get(row, :avg_latency_ms),
      previous: nil,
      deltas: nil
    }
  end

  defp sort_by_cost(rows) do
    Enum.sort(rows, fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.requests >= b.requests
        :gt -> true
        :lt -> false
      end
    end)
  end

  defp attach_previous(rows, dimension, previous, opts) do
    previous_rows =
      previous
      |> then(&ranking(dimension, &1.from, &1.to, opts))
      |> normalize(dimension)

    attach_previous_rows(rows, previous_rows)
  end

  # Pure half: given both rankings already read, hang each row's previous
  # figures and its change off it. Shared by `fetch/2` (which reads the
  # previous window) and `fetch_with_previous/2` (which already has both).
  defp attach_previous_rows(rows, previous_rows) do
    by_id = Map.new(previous_rows, fn row -> {row.id, row} end)

    Enum.map(rows, fn row ->
      case Map.get(by_id, row.id) do
        nil -> row
        before -> %{row | previous: previous_figures(before), deltas: deltas(row, before)}
      end
    end)
  end

  defp previous_figures(before), do: %{requests: before.requests, cost_usd: before.cost_usd}

  defp deltas(row, before) do
    %{
      requests: Delta.pct(row.requests, before.requests),
      cost_usd: Delta.pct(row.cost_usd, before.cost_usd)
    }
  end
end
