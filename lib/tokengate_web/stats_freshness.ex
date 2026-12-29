defmodule TokengateWeb.StatsFreshness do
  @moduledoc """
  Freshness policy for the `/stats` period caches.

  Pure functions (no process, no cache) so the TTLs and the stale grace can be
  tested directly with an injected `now`/timezone:

    * structural bundles — per-period TTL. "today", "week" and "30d" are open
      windows that keep moving; "yesterday" is a closed UTC day that becomes
      immutable once it falls behind the rollup raw tail, so it can be kept
      longer.
    * resumen counters — short TTLs (they move with live traffic) and no stale
      grace: a stale counter reads as a broken KPI.
    * canonical-period prewarm — flag and the list of sibling periods to warm
      after a cold structural load.
  """

  alias Tokengate.Metrics.Rollup
  alias Tokengate.Periods

  @structural_ttl_default 60_000
  @structural_ttl_closed_yesterday 600_000
  @structural_ttl_week 180_000
  @structural_ttl_30d 300_000
  @structural_stale_ttl 600_000

  @counters_ttl_today 3_500
  @counters_ttl_other 30_000
  @counters_stale_ttl_today 7_000
  @counters_stale_ttl_other 60_000

  @doc """
  TTL in milliseconds for the structural bundle of `period`.

  "yesterday" keeps the short TTL while its window still overlaps the rollup
  raw tail (`to > Rollup.reader_tail_floor(now)`): once the closed day falls
  past the tail, the bundle describes immutable data and can live 10 minutes.
  """
  @spec structural_ttl(String.t(), DateTime.t(), String.t()) :: pos_integer()
  def structural_ttl(period, now \\ DateTime.utc_now(), tz \\ "Etc/UTC")

  def structural_ttl("today", _now, _tz), do: @structural_ttl_default

  def structural_ttl("yesterday", now, tz) do
    %{to: to} = Periods.period_bounds("yesterday", tz, now: now)

    if DateTime.compare(to, Rollup.reader_tail_floor(now)) != :gt do
      @structural_ttl_closed_yesterday
    else
      @structural_ttl_default
    end
  end

  def structural_ttl("week", _now, _tz), do: @structural_ttl_week
  def structural_ttl("30d", _now, _tz), do: @structural_ttl_30d
  def structural_ttl(_period, _now, _tz), do: @structural_ttl_default

  @doc "Stale-while-revalidate grace (ms) for structural bundles of any period."
  @spec structural_stale_ttl(String.t()) :: pos_integer()
  def structural_stale_ttl(_period), do: @structural_stale_ttl

  @doc """
  TTL in milliseconds for the Resumen counters of `period`: short for the open
  "today" window, longer for the other canonical periods, short for unknown
  values.
  """
  @spec counters_ttl(String.t()) :: pos_integer()
  def counters_ttl("today"), do: @counters_ttl_today

  def counters_ttl(period) do
    if Periods.canonical_period?(period), do: @counters_ttl_other, else: @counters_ttl_today
  end

  @doc """
  Stale-while-revalidate grace (ms) for counters. The Resumen does not use it
  today (counters stay fresh-or-miss); kept alongside `counters_ttl/1` for
  callers that want the bounded stale window.
  """
  @spec counters_stale_ttl(String.t()) :: pos_integer()
  def counters_stale_ttl("today"), do: @counters_stale_ttl_today

  def counters_stale_ttl(period) do
    if Periods.canonical_period?(period),
      do: @counters_stale_ttl_other,
      else: @counters_stale_ttl_today
  end

  @doc "Every canonical period except `period`, in display order."
  @spec other_canonical_periods(String.t()) :: [String.t()]
  def other_canonical_periods(period), do: Periods.canonical_periods() -- [period]

  @doc """
  True when the canonical-period prewarm is enabled (`config :tokengate,
  :stats_period_prewarm, enabled: true` by default; disabled in tests).
  """
  @spec prewarm_enabled?() :: boolean()
  def prewarm_enabled? do
    case Application.get_env(:tokengate, :stats_period_prewarm, enabled: true) do
      value when is_list(value) or is_map(value) -> value[:enabled] != false
      _other -> true
    end
  end
end
