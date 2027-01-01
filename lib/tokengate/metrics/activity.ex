defmodule Tokengate.Metrics.Activity do
  @moduledoc """
  One activity bundle for the two Stats time scales.

  Live ("what is happening now") and Overview ("what happened in this period
  against the previous one") read the same shape from here, so the two screens
  cannot drift apart:

      * `now/1` — short raw windows (minutes): the served totals of the last
        5 minutes split between users and services, the previous window, the
        change and the last hour bucketed by minute for the chart.
      * `period/1` — a whole period and its previous one, read from the hourly
        rollup when it can be trusted and from the raw logs otherwise.

  Both carry the same parts: `totals` with their split and change, the top
  `consumers` of each subject, the provider rows with their breakers, and the
  list of what deserves `attention`. In period mode each provider row also
  carries its breaker `outages` (opens and minutes open); in now mode that
  field is `nil` — a window of minutes has no durable breaker history to
  read.

  Every read counts served traffic only: a `router_decision` row is the
  classifier's own call and is never a user's or a service's request. Every
  window is half-open, `[from, to)`: a request logged exactly at `to` belongs
  to the next window, so two adjacent periods never share a request. (The
  Stats summary closes its raw windows at `to`, inclusive, so it can differ
  from the bundle by the requests logged exactly on that second.)
  """

  alias Tokengate.Metrics.Activity.Attention
  alias Tokengate.Metrics.Activity.Consumers
  alias Tokengate.Metrics.Activity.Delta
  alias Tokengate.Metrics.Activity.Now
  alias Tokengate.Metrics.Activity.Period
  alias Tokengate.Metrics.Activity.Providers
  alias Tokengate.Metrics.Activity.Series
  alias Tokengate.Metrics.Activity.Subject
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries

  @now_window_seconds 300
  @consumers_limit 10

  # The chart reads the same hour the Live tab shows: 60 one-minute buckets.
  @series_minutes 60

  # The pool has 10 connections: three queries at a time leaves room for the
  # rest of the app while the bundle is being built.
  @max_concurrency 3

  @type deltas :: %{
          requests: float() | nil,
          tokens: float() | nil,
          errors: float() | nil,
          cost_usd: float() | nil
        }

  @type window :: %{from: DateTime.t(), to: DateTime.t(), seconds: pos_integer() | nil}

  @typedoc """
  Breaker outages of a provider over a period: how many times its breakers
  opened and how many minutes they stayed open, clipped to the period (an
  open that is still open at its end counts until the end). `nil` in `now/1`.
  """
  @type outages :: %{opens: non_neg_integer(), minutes_open: float()}

  @type t :: %{
          mode: :now | :period,
          window: window(),
          generated_at: DateTime.t(),
          totals: Activity.Totals.t(),
          previous: Activity.Totals.t(),
          deltas: deltas(),
          consumers: %{users: [Activity.Consumer.t()], services: [Activity.Consumer.t()]},
          providers: [Activity.Provider.t()],
          attention: [Activity.Alert.t()],
          series: [Activity.Series.bucket() | Activity.Series.period_bucket()],
          source: :raw | :rollup | nil,
          failed: [{atom(), term()}]
        }

  @doc """
  What is happening right now: the served totals of the last 5 minutes,
  split between users and services, with the previous 5 minutes and the
  change; who is consuming in the last 15 minutes against the 15 before;
  the providers with their breakers; what deserves attention; and the last
  60 minutes as one bucket per minute for the chart.

  Options:

      * `:window_seconds` — window length of the totals (default 300)
      * `:now` — right edge of the window (default the current UTC time)

  `source` is always `:raw`: a window of minutes never reaches the hourly
  rollup.
  """
  @spec now(keyword()) :: t()
  def now(opts \\ []) do
    now = Keyword.get(opts, :now, default_now())
    window_seconds = Keyword.get(opts, :window_seconds, @now_window_seconds)
    from = DateTime.add(now, -window_seconds, :second)
    consumers_opts = consumer_window(opts, from, now)

    parts =
      [
        {:totals, fn -> Now.totals(window_seconds: window_seconds, now: now) end},
        {:users, fn -> Consumers.fetch(:users, consumers_opts) end},
        {:services, fn -> Consumers.fetch(:services, consumers_opts) end},
        {:providers, fn -> Providers.now(window_seconds: window_seconds, now: now) end},
        {:series, fn -> Series.fetch(now: now, minutes: @series_minutes) end}
      ]
      |> run_parts()

    totals = Map.get(parts, :totals, %{totals: Totals.empty(), previous: Totals.empty()})
    users = Map.get(parts, :users, [])
    services = Map.get(parts, :services, [])
    providers = Map.get(parts, :providers, [])

    %{
      mode: :now,
      window: %{from: from, to: now, seconds: window_seconds},
      generated_at: now,
      totals: totals.totals,
      previous: totals.previous,
      deltas: Delta.between(totals.totals, totals.previous),
      consumers: %{users: users, services: services},
      providers: providers,
      attention: Attention.build(providers, users: users, services: services),
      series: Map.get(parts, :series, []),
      source: :raw,
      failed: Map.get(parts, :failed, [])
    }
  end

  @doc """
  What happened in a period and in the one right before it: the same parts
  as `now/1`, over the whole period.

  Options:

      * `:from` (required) and `:to` — the period (`to` may be `nil` for an
        open-ended one)
      * `:previous_from` / `:previous_to` — the comparison window; by default
        the window of the same length right before
      * `:member_ids`, `:user_ids` — scope

  `series` is the period as one bucket per hour, or per day when the period
  is longer than a week (see `Activity.Series.fetch_period/1`): the chart of
  a closed window cannot be a chart of minutes.

  `source` is `:rollup` when the period's hourly rollup span was trusted and
  `:raw` when the whole period was read from the raw logs.
  """
  @spec period(keyword()) :: t()
  def period(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    now = default_now()
    consumers_opts = consumer_window(opts, from, to)

    parts =
      period_parts(opts, from, to, now, consumers_opts)
      |> run_parts()

    build_period_bundle(parts, from, to || now, now)
  end

  @doc """
  Same as `period/1` plus the **series** of the period right before it, without
  re-computing the previous period's totals, providers or breakers.

  `/stats/overview` lays the previous period's series over the current one on
  the chart; it never renders the previous period's totals, attention, or
  provider table. Before this existed, opening the hub with `?period=30d`
  launched a complete second bundle (`Activity.period(previous_…)`) over
  `-60d..-30d` — 5 parallel tasks, including a full provider ranking and a
  breaker-outage query — just to throw all of it away except `series`.
  """
  @spec period_with_previous_series(keyword()) :: {t(), [Series.period_bucket()]}
  def period_with_previous_series(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    now = default_now()
    consumers_opts = consumer_window(opts, from, to)
    previous = Period.previous_window(opts, from, to)

    opts = with_coverage(opts, [{from, to}, {previous.from, previous.to}])
    coverage = coverage_of(opts)

    parts =
      (period_parts(opts, from, to, now, consumers_opts) ++
         [
           {:previous_series,
            fn ->
              Series.fetch_period(
                from: previous.from,
                to: previous.to,
                coverage: coverage
              )
            end}
         ])
      |> run_parts()

    {build_period_bundle(parts, from, to || now, now), Map.get(parts, :previous_series, [])}
  end

  @doc """
  The Overview provider block in ONE ranking read of the current window:
  `period_with_previous_series/1`'s bundle plus the previous period's series
  plus the provider consumers, all fed by a single `Rollup.provider_ranking/2`
  over `[from, to)`.

  The provider table of the bundle and the "consumers by provider" tab used to
  launch their own scan of the same window from two parallel tasks — the most
  expensive raw read Stats has (percentile_cont over the whole period), read
  twice per load. The ranking is read once here and handed to both halves;
  the PREVIOUS window's ranking (the "what changed" table) still runs as its
  own part.

  Returns
  `{bundle, previous_series, {current_consumers, previous_consumers}, {previous_users, previous_services}}`
  — the first two elements are exactly `period_with_previous_series/1`'s
  return, the third the two halves `Consumers.fetch_with_previous(:providers)`
  would have returned, and the fourth the PREVIOUS halves of the users and
  services breakdowns this very call already read (until now they were read
  inside the bundle, attached to the current rows and dropped — and the
  Overview then launched the same two breakdowns again only to keep those
  halves).
  """
  @spec overview_with_providers(keyword()) ::
          {t(), [Series.period_bucket()], {[Activity.Consumer.t()], [Activity.Consumer.t()]},
           {[Activity.Consumer.t()], [Activity.Consumer.t()]}}
  def overview_with_providers(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    now = default_now()
    consumers_opts = consumer_window(opts, from, to)
    previous = Period.previous_window(opts, from, to)

    opts = with_coverage(opts, [{from, to}, {previous.from, previous.to}])
    coverage = coverage_of(opts)

    # First wave: everything that does NOT depend on the provider ranking, plus
    # the ranking itself. It used to be read before the fan-out, so its cost
    # (~450ms over a 30d window) was added to the load instead of overlapping
    # with the totals, the breakdowns and the series.
    first =
      (period_parts(opts, from, to, now, consumers_opts, :deferred, true) ++
         [
           {:previous_series,
            fn ->
              Series.fetch_period(
                from: previous.from,
                to: previous.to,
                coverage: coverage
              )
            end},
           {:ranked, fn -> Rollup.provider_ranking(nil, from: from, to: to) end}
         ])
      |> run_parts()

    # The ranking being a part does not make it optional: before, a ranking
    # that raised took the whole call down, and the Overview's loader reported
    # a failed part. Every other part is all-or-nothing too: a half-empty
    # Overview must never be cached or painted as healthy.
    ranked = require_part!(first, :ranked)
    _ = raise_on_failed_parts!(first)

    # Second wave: the two halves that read the SAME ranking rows.
    second =
      run_parts([
        {:providers, fn -> Providers.period(from: from, to: to, ranked: ranked) end},
        {:providers_consumers,
         fn ->
           Consumers.fetch_with_previous(
             :providers,
             Keyword.put(opts, :current_ranking_rows, ranked)
           )
         end}
      ])

    _ = raise_on_failed_parts!(second)
    parts = merge_parts(first, second)
    {users, previous_users} = halves(parts, :users)
    {services, previous_services} = halves(parts, :services)

    bundle =
      parts
      |> Map.put(:users, users)
      |> Map.put(:services, services)
      |> build_period_bundle(from, to || now, now)

    {bundle, Map.get(parts, :previous_series, []), Map.get(parts, :providers_consumers, {[], []}),
     {previous_users, previous_services}}
  end

  @doc """
  The same activity package as `period/1`, for ONE subject: a user
  (`{:user, user_id}`) or a service (`{:service, service_id}`).

  Options:

      * `:from` (required) and `:to` — the window (`to` defaults to now)
      * `:previous_from` / `:previous_to` — the comparison window; by default
        the window of the same length right before

  Returns a map with the period bundle's `totals`, `previous`, `deltas`,
  `series` and `source`, the subject's `models` (one row per model, most
  expensive first), its `keys` (from the raw logs — the rollup has no API key
  column), its `position` among the peers of the same kind and the peers'
  `top` ranking with the subject's own row flagged. See
  `Tokengate.Metrics.Activity.Subject.for_subject/2`.
  """
  @spec for_subject({:user | :service, String.t()}, keyword()) :: map()
  def for_subject(subject, opts \\ []), do: Subject.for_subject(subject, opts)

  @doc """
  Top consumers of a window for one dimension (`:users`, `:services`,
  `:models` or `:providers`), sorted by cost, each row with its figures for
  the window before it. The same call serves Live (a 15 minute window) and
  Overview (a whole period). See `Activity.Consumers.fetch/2`.
  """
  @spec consumers(Activity.Consumer.dimension(), keyword()) :: [Activity.Consumer.t()]
  def consumers(dimension, opts \\ []), do: Consumers.fetch(dimension, opts)

  @doc """
  The window of the same length right before `[from, to)`, unless
  `:previous_from` and `:previous_to` are given.
  """
  @spec previous_window(keyword(), DateTime.t(), DateTime.t() | nil) :: %{
          from: DateTime.t(),
          to: DateTime.t()
        }
  defdelegate previous_window(opts, from, to), to: Period

  @doc """
  Percent change of `current` against `previous`, or `nil` when there is
  nothing to compare against.
  """
  @spec delta_pct(number() | Decimal.t(), number() | Decimal.t() | nil) :: float() | nil
  defdelegate delta_pct(current, previous), to: Delta, as: :pct

  # The consumers of the live scale are a 15 minute window: long enough to
  # rank, short enough to still be "now".
  @consumers_window_seconds 900

  defp consumer_window(opts, from, to) do
    if DateTime.diff(to || default_now(), from) > @consumers_window_seconds do
      Keyword.merge(opts, from: from, to: to, limit: @consumers_limit)
    else
      live_from = DateTime.add(to, -@consumers_window_seconds, :second)

      Keyword.merge(opts,
        from: max_dt(live_from, from),
        to: to,
        limit: @consumers_limit
      )
    end
  end

  defp max_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :gt, do: a, else: b
  end

  # The period bundle's jobs, in the order they used to be written inline.
  #
  # The rollup-coverage verdict of every span of the bundle is resolved HERE,
  # once, and handed down as `:coverage`: totals, series and each consumer
  # breakdown read the same answer instead of asking the guard again (each ask
  # that missed could reconcile the whole window against the raw logs).
  defp period_parts(opts, from, to, now, consumers_opts, ranked \\ nil, with_halves? \\ false)

  defp period_parts(opts, from, to, now, consumers_opts, ranked, with_halves?) do
    previous = Period.previous_window(opts, from, to)
    opts = with_coverage(opts, [{from, to}, {previous.from, previous.to}])
    coverage = coverage_of(opts)
    consumers_opts = Keyword.put(consumers_opts, :coverage, coverage)

    # `with_halves?` makes the two breakdowns answer BOTH halves of their own
    # two reads (`Consumers.fetch_with_previous_rows/2`); the current rows are
    # exactly the ones `Consumers.fetch/2` returns, so the bundle is unchanged.
    consumers = fn dimension ->
      if with_halves? do
        Consumers.fetch_with_previous_rows(dimension, consumers_opts)
      else
        Consumers.fetch(dimension, consumers_opts)
      end
    end

    [
      {:totals, fn -> Period.totals(opts) end},
      {:users, fn -> consumers.(:users) end},
      {:services, fn -> consumers.(:services) end}
    ] ++
      providers_part(from, to, ranked) ++
      [{:series, fn -> Series.fetch_period(from: from, to: to || now, coverage: coverage) end}]
  end

  # `:deferred` leaves the provider table out of the wave: the caller reads the
  # ranking as one of its own parts and answers this part in a second wave, so
  # the ranking no longer costs its whole duration in front of the fan-out.
  defp providers_part(_from, _to, :deferred), do: []

  defp providers_part(from, to, ranked),
    do: [{:providers, fn -> Providers.period(from: from, to: to, ranked: ranked) end}]

  # Two waves of `run_parts/1` over disjoint keys: the failures of both travel
  # in the bundle, in the order they were launched.
  defp merge_parts(first, second) do
    failed = Map.get(first, :failed, []) ++ Map.get(second, :failed, [])

    first |> Map.merge(second) |> Map.put(:failed, failed)
  end

  # A part that answered with {current, previous}; one that died stays out of
  # the map and degrades to empty lists, exactly like `build_period_bundle/4`.
  defp halves(parts, key) do
    case Map.fetch(parts, key) do
      {:ok, {current, previous}} -> {current, previous}
      {:ok, rows} when is_list(rows) -> {rows, []}
      :error -> {[], []}
    end
  end

  # Any failed part of a bundle is fatal for callers that cannot render a
  # half-empty period (the Overview loader): re-raise the original failure so
  # the caller keeps the previous period and shows the error banner.
  @doc false
  def raise_on_failed_parts!(parts) do
    case Map.get(parts, :failed, []) do
      [] ->
        parts

      [{key, reason} | _rest] ->
        raise_failed_part!(key, reason)
    end
  end

  defp raise_failed_part!(_key, exception) when is_exception(exception), do: raise(exception)

  defp raise_failed_part!(_key, {kind, reason}) when kind in [:throw, :exit],
    do: :erlang.raise(kind, reason, [])

  defp raise_failed_part!(key, reason),
    do: raise("part #{inspect(key)} failed: #{inspect(reason)}")

  # A part the rest of the call cannot work without: it has to fail the way it
  # failed when it ran inline (the loader then reports the failed part and
  # keeps the previous period on screen), never degrade into empty rows.
  defp require_part!(parts, key) do
    case Map.fetch(parts, key) do
      {:ok, value} ->
        value

      :error ->
        case List.keyfind(Map.get(parts, :failed, []), key, 0) do
          {^key, exception} when is_exception(exception) -> raise exception
          {^key, {kind, reason}} when kind in [:throw, :exit] -> :erlang.raise(kind, reason, [])
          {^key, reason} -> raise "part #{inspect(key)} failed: #{inspect(reason)}"
          nil -> raise "part #{inspect(key)} did not answer"
        end
    end
  end

  # Idempotent: a bundle that already resolved its coverage keeps that map, so
  # wrapping it twice does not ask the guard twice.
  defp with_coverage(opts, windows) do
    if Keyword.has_key?(opts, :coverage) do
      opts
    else
      Keyword.put(opts, :coverage, StatsQueries.resolve_coverage(opts, windows))
    end
  end

  defp coverage_of(opts), do: Keyword.get(opts, :coverage, %{})

  @doc """
  Runs the bundle's jobs with bounded concurrency and keeps the key of a part
  that dies.

  A job that raises, throws or exits is caught INSIDE the task, because
  `Task.async_stream/3` reports a dead task as a bare `{:exit, reason}` — the
  key is gone by then, and the previous version of this function turned that
  into a `FunctionClauseError` in the caller. The failed part is left out of the
  map and named in `:failed`, so the screen renders the parts that answered
  instead of dying whole.
  """
  @spec run_parts([{atom(), (-> term())}]) :: map()
  def run_parts(parts) do
    parts
    |> Task.async_stream(fn {key, job} -> {key, run_job(job)} end,
      max_concurrency: @max_concurrency,
      timeout: :infinity,
      on_timeout: :kill_task
    )
    |> Enum.reduce(%{failed: []}, fn
      {:ok, {key, {:ok, value}}}, acc -> Map.put(acc, key, value)
      {:ok, {key, {:error, reason}}}, acc -> add_failure(acc, key, reason)
      # Only reachable on an external kill (the stream has no timeout of its
      # own), where even the key is lost.
      {:exit, reason}, acc -> add_failure(acc, :unknown, reason)
    end)
    |> Map.update!(:failed, &Enum.reverse/1)
  end

  defp add_failure(acc, key, reason), do: Map.update!(acc, :failed, &[{key, reason} | &1])

  defp run_job(job), do: Tokengate.Metrics.TransientRetry.run(job)

  @doc """
  Assembles the period bundle out of the parts that answered.

  A part missing from `parts` (see `run_parts/1`) is replaced by an empty
  value — zeroed totals, empty lists, an empty series — and `:source` becomes
  `nil` when the totals are the ones missing, because then nobody can say
  whether the window was served from the rollup or from the raw logs. The
  failed parts travel in the bundle as `:failed`.
  """
  @spec build_period_bundle(map(), DateTime.t(), DateTime.t(), DateTime.t()) :: t()
  def build_period_bundle(parts, from, to, now) do
    totals = Map.get(parts, :totals)
    users = Map.get(parts, :users, [])
    services = Map.get(parts, :services, [])
    providers = Map.get(parts, :providers, [])
    current = if totals, do: totals.totals, else: Totals.empty()
    previous = if totals, do: totals.previous, else: Totals.empty()

    %{
      mode: :period,
      window: %{from: from, to: to, seconds: nil},
      generated_at: now,
      totals: current,
      previous: previous,
      deltas: Delta.between(current, previous),
      consumers: %{users: users, services: services},
      providers: providers,
      attention: Attention.build(providers, users: users, services: services),
      series: Map.get(parts, :series, []),
      source: if(totals, do: totals.source, else: nil),
      failed: Map.get(parts, :failed, [])
    }
  end

  defp default_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
