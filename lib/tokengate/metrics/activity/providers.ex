defmodule Tokengate.Metrics.Activity.Providers do
  @moduledoc """
  Provider rows of the activity bundle.

  The breaker state and the in-flight requests only exist in memory, so they
  are always the current ones. The traffic comes from the raw logs of the
  window, read in one aggregate per provider.
  """

  import Ecto.Query

  alias Tokengate.Logs.Inflight
  alias Tokengate.Metrics.Activity.Now
  alias Tokengate.Metrics.Activity.Period

  alias Tokengate.Metrics.Activity.Provider,
    as: ActivityProvider

  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Providers.Provider
  alias Tokengate.Providers.ProviderApiKey
  alias Tokengate.Repo
  alias Tokengate.Routing.CircuitBreakerManager

  # A provider with traffic in the period but no breaker transition has zero
  # outages, not unknown ones. `nil` is reserved for the now mode.
  @no_outages %{opens: 0, minutes_open: 0.0}

  @doc """
  Every active provider with at least one enabled API key, with the state of
  its credentials and its served traffic of the last `window_seconds`
  (default 5 minutes). Providers without an enabled key cannot serve traffic
  and are left out, the same way Overview leaves out what never ranked.
  """
  @spec now(keyword()) :: [ActivityProvider.t()]
  def now(opts \\ []) do
    now = Keyword.get(opts, :now) || default_now()
    window_seconds = Keyword.get(opts, :window_seconds, 300)
    from = DateTime.add(now, -window_seconds, :second)

    traffic = Now.provider_totals(from, now) |> Map.new(&{&1.provider_id, &1})
    {breakers, inflight} = live_state()

    catalog()
    |> Enum.filter(&(&1.credentials != []))
    |> Enum.map(fn provider ->
      build(provider, Map.get(traffic, provider.id, %{}), breakers, inflight)
    end)
  end

  @doc """
  Providers with served traffic in `[from, to)`: the figures of the provider
  ranking plus the recovered fallbacks of the window.

  The traffic figures come from the provider ranking over `request_logs`,
  which is the only source that carries p95 and TTFT. The fallbacks are a
  second, much cheaper read: it only counts the rows the SmartRouter touched
  (`request_logs_routed_via_router_inserted_at_idx`) instead of re-aggregating
  every provider column of the window.

  Options:

      * `:ranked` — ranking rows of the same window already read by the
        caller. The Overview reads `Rollup.provider_ranking/2` once for the
        whole provider block (the table and the consumers tab share it), so
        when the rows are handed in the ranking is not queried again.
  """
  @spec period(keyword()) :: [ActivityProvider.t()]
  def period(opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)

    ranked =
      case Keyword.get(opts, :ranked) do
        rows when is_list(rows) ->
          rows

        _ ->
          [from: from, to: to]
          |> then(&Rollup.provider_ranking(nil, &1))
      end
      |> Map.new(&{&1.provider_id, &1})

    fallbacks = Now.provider_fallbacks(from, to)
    by_id = Map.new(catalog(), &{&1.id, &1})
    outages = Period.provider_outages(Map.values(by_id), from, to || default_now())
    {breakers, inflight} = live_state()

    for {provider_id, row} <- ranked do
      traffic = %{
        request_count: row.request_count,
        error_count: row.error_count,
        cost_usd: row.cost_usd,
        avg_latency_ms: row.avg_latency_ms,
        fallback_count: Map.get(fallbacks, provider_id, 0)
      }

      provider =
        Map.get_lazy(by_id, provider_id, fn ->
          %{
            id: provider_id,
            name: row.provider_name,
            key: row.provider_key,
            logo_url: row.provider_logo_url,
            credentials: []
          }
        end)

      build(provider, traffic, breakers, inflight, Map.get(outages, provider_id, @no_outages))
    end
  end

  defp catalog do
    providers =
      Repo.all(
        from p in Provider,
          where: p.status == "active",
          order_by: p.name,
          select: %{
            id: p.id,
            name: p.name,
            key: p.key,
            logo_url: p.logo_url,
            credentials: []
          }
      )

    ids = Enum.map(providers, & &1.id)

    keys =
      Repo.all(
        from k in ProviderApiKey,
          where: k.provider_id in ^ids and k.status != "disabled",
          order_by: k.name,
          select: %{
            id: k.id,
            name: k.name,
            provider_id: k.provider_id,
            status: k.status
          }
      )

    keys_by_provider = Enum.group_by(keys, & &1.provider_id)

    Enum.map(providers, fn provider ->
      Map.put(provider, :credentials, Map.get(keys_by_provider, provider.id, []))
    end)
  end

  defp live_state do
    breakers = CircuitBreakerManager.status_all()
    inflight = Map.new(Inflight.count_by_credential(nil), &{&1.credential_id, &1.count})
    {breakers, inflight}
  end

  defp build(provider, traffic, breakers, inflight, outages \\ nil) do
    credentials =
      Enum.map(provider.credentials, fn key ->
        %{
          id: key.id,
          name: key.name,
          status: key.status,
          breaker: Map.get(breakers, key.id, :closed),
          inflight: Map.get(inflight, key.id, 0)
        }
      end)

    requests = Map.get(traffic, :request_count, 0)
    errors = Map.get(traffic, :error_count, 0)

    %ActivityProvider{
      id: provider.id,
      name: provider.name,
      key: provider.key,
      logo_url: provider.logo_url,
      state: state(credentials),
      credentials: credentials,
      requests: requests,
      errors: errors,
      error_rate: Totals.error_rate(errors, requests),
      cost_usd: Map.get(traffic, :cost_usd, Decimal.new(0)),
      avg_latency_ms: Map.get(traffic, :avg_latency_ms),
      fallbacks: Map.get(traffic, :fallback_count, 0),
      outages: outages
    }
  end

  # No active credential left means the provider cannot serve traffic; one
  # credential open or in error means it still can, but not with everything.
  defp state([]), do: :down

  defp state(credentials) do
    active = Enum.filter(credentials, &(&1.status == "active"))

    cond do
      active == [] ->
        :down

      Enum.all?(active, &(&1.breaker == :open)) ->
        :down

      Enum.any?(credentials, &(&1.breaker in [:open, :half_open] or &1.status == "error")) ->
        :degraded

      true ->
        :up
    end
  end

  defp default_now, do: DateTime.utc_now() |> DateTime.truncate(:second)
end
