defmodule Tokengate.Metrics.RealtimeSummary do
  @moduledoc """
  One shared 5-second cache for `Tokengate.Logs.realtime_summary/2` — the
  rolling-window summary (last 5 minutes by default) that every live strip
  paints: the `/stats` "En vivo" pulse, the `/operations/monitoring` KPI cards
  and the 5-minute KPI of the service detail body.

  Before this module each screen carried its own private cache entry and TTL,
  so the same query ran once per screen namespace. Here every caller lands on
  ONE entry per scope, keyed by the normalized filters:

      {:realtime_summary, window_seconds, normalized_key(filters)}

  ## Key normalization

  Only the KEY is normalized; the original filters map is what reaches
  `Logs.realtime_summary/2`. Normalization:

    * drops `nil` / `""` values (an empty form field is not a filter) and the
      listing-only `limit` / `cursor` keys (they can never change an
      aggregate);
    * sorts the pairs and any list value deterministically, so two viewers
      describing the same scope with maps built in a different order share the
      entry;
    * keeps the key TYPE: `:service_id` and `"service_id"` stay distinct.

  ## Freshness

  The entry lives 5 s with a 5 s stale-while-revalidate grace: an expired entry
  is still served while exactly one unlinked background refresh recomputes it
  (`DashboardCache.fetch_or_compute/3`). No side record beyond the stale entry
  `fetch_or_compute` writes.
  """

  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache

  @default_window_seconds 300
  @default_ttl_ms 5_000
  @default_stale_ttl_ms 5_000

  # Keys that only shape a paginated listing: never part of an aggregate.
  @ui_only_keys [:limit, :cursor, "limit", "cursor"]

  @doc """
  Rolling-window summary for `filters` over the last `window_seconds` (300 by
  default), served from the shared cache.

  `opts` accepts `:ttl` and `:stale_ttl` (milliseconds) to override the shared
  defaults. Without the ETS cache (release tasks, scripts) the query runs
  directly instead of crashing on a missing table.
  """
  @spec fetch(map() | keyword(), pos_integer(), keyword()) :: map()
  def fetch(filters \\ %{}, window_seconds \\ @default_window_seconds, opts \\ []) do
    key = cache_key(filters, window_seconds)

    if DashboardCache.available?() do
      fetch_opts = Keyword.merge([ttl: @default_ttl_ms, stale_ttl: @default_stale_ttl_ms], opts)

      DashboardCache.fetch_or_compute(
        key,
        fn -> Logs.realtime_summary(filters, window_seconds) end,
        fetch_opts
      )
    else
      Logs.realtime_summary(filters, window_seconds)
    end
  end

  @doc "Cache key of the shared entry for `filters` over `window_seconds`."
  @spec cache_key(map() | keyword(), pos_integer()) ::
          {:realtime_summary, pos_integer(), [{term(), term()}]}
  def cache_key(filters \\ %{}, window_seconds \\ @default_window_seconds) do
    {:realtime_summary, window_seconds, normalized_key(filters)}
  end

  # Normalized filter pairs for the KEY ONLY: deterministic, nil/"" and
  # listing-only keys dropped, key types preserved.
  defp normalized_key(filters) when is_list(filters) do
    filters |> Map.new() |> normalized_key()
  end

  defp normalized_key(filters) when is_map(filters) do
    filters
    |> Enum.reject(fn {key, value} -> ui_only?(key) or empty?(value) end)
    |> Enum.map(fn {key, value} -> {key, normalize_value(value)} end)
    |> Enum.sort()
  end

  defp normalized_key(_other), do: []

  defp ui_only?(key), do: key in @ui_only_keys

  defp empty?(nil), do: true
  defp empty?(""), do: true
  defp empty?(_value), do: false

  defp normalize_value(value) when is_list(value), do: Enum.sort(value)
  defp normalize_value(value), do: value
end
