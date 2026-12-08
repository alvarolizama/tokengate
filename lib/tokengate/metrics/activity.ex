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
          source: :raw | :rollup | nil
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
      |> run_parallel()

    %{
      mode: :now,
      window: %{from: from, to: now, seconds: window_seconds},
      generated_at: now,
      totals: parts.totals.totals,
      previous: parts.totals.previous,
      deltas: Delta.between(parts.totals.totals, parts.totals.previous),
      consumers: %{users: parts.users, services: parts.services},
      providers: parts.providers,
      attention: Attention.build(parts.providers, users: parts.users, services: parts.services),
      series: parts.series,
      source: :raw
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
      [
        {:totals, fn -> Period.totals(opts) end},
        {:users, fn -> Consumers.fetch(:users, consumers_opts) end},
        {:services, fn -> Consumers.fetch(:services, consumers_opts) end},
        {:providers, fn -> Providers.period(from: from, to: to) end},
        {:series, fn -> Series.fetch_period(from: from, to: to || now) end}
      ]
      |> run_parallel()

    %{
      mode: :period,
      window: %{from: from, to: to || now, seconds: nil},
      generated_at: now,
      totals: parts.totals.totals,
      previous: parts.totals.previous,
      deltas: Delta.between(parts.totals.totals, parts.totals.previous),
      consumers: %{users: parts.users, services: parts.services},
      providers: parts.providers,
      attention: Attention.build(parts.providers, users: parts.users, services: parts.services),
      series: parts.series,
      source: parts.totals.source
    }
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

    parts =
      [
        {:totals, fn -> Period.totals(opts) end},
        {:users, fn -> Consumers.fetch(:users, consumers_opts) end},
        {:services, fn -> Consumers.fetch(:services, consumers_opts) end},
        {:providers, fn -> Providers.period(from: from, to: to) end},
        {:series, fn -> Series.fetch_period(from: from, to: to || now) end},
        {:previous_series, fn -> Series.fetch_period(from: previous.from, to: previous.to) end}
      ]
      |> run_parallel()

    bundle = %{
      mode: :period,
      window: %{from: from, to: to || now, seconds: nil},
      generated_at: now,
      totals: parts.totals.totals,
      previous: parts.totals.previous,
      deltas: Delta.between(parts.totals.totals, parts.totals.previous),
      consumers: %{users: parts.users, services: parts.services},
      providers: parts.providers,
      attention: Attention.build(parts.providers, users: parts.users, services: parts.services),
      series: parts.series,
      source: parts.totals.source
    }

    {bundle, parts.previous_series}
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

  defp run_parallel(jobs) do
    jobs
    |> Task.async_stream(fn {key, job} -> {key, job.()} end,
      max_concurrency: @max_concurrency,
      timeout: :infinity,
      on_timeout: :kill_task
    )
    |> Map.new(fn {:ok, {key, value}} -> {key, value} end)
  end

  defp default_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
