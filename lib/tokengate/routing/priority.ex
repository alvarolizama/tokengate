defmodule Tokengate.Routing.Priority do
  @moduledoc """
  Default routing strategy: health- and priority-based, cache-aware, and sticky.

  ## Selection algorithm

  A candidate is a `%Tokengate.Providers.ModelRoute{}` with its `provider_model`
  preloaded; the offer carries the keys that may serve it (the provider's
  default key or its own ordered pool). Selection has two levels in ONE pass:

    1. Keys — every candidate is reduced to its ELIGIBLE keys
       (`Tokengate.Routing.Candidates.eligible_keys/2`: `status == "active"`,
       not excluded by the cascade, not rejected by the injected `available?`
       predicate). A candidate with no eligible key is dropped: it cannot serve
       this request, whatever its priority.

    2. Routes — the surviving candidates are sorted by
       `{health, route.priority, route.id}`: a healthy route always beats a
       degraded one, then `priority` ASC decides, then the route id closes the
       order so two equally ranked routes never flip between cache refreshes.
       A route is `:degraded` only when ALL its eligible keys are softly
       degraded (`Tokengate.Routing.CredentialHealth`); one healthy key keeps
       the route healthy.

  The winner's key is the FIRST eligible one in `effective_api_keys/1` order —
  the provider's default key, or `provider_model_api_keys.position` ASC for a
  mounted pool. So a failed key is retried with the NEXT key of the same offer
  (the cascade excludes it via `:exclude_api_key_ids`) before the request ever
  moves to another offer.

  ## Stickiness

  With `opts[:api_key_hash]` present, `StickyTracker` pins
  `{api_key_hash, model_id} -> model_route.id`. A live stick wins over priority
  as long as the stuck route is still a candidate, still has an eligible key and
  is not degraded; a stick that no longer satisfies those conditions is cleared
  so traffic flows back to a healthy route (and the next request re-sticks,
  restoring prompt-cache affinity).

  `StickyTracker` may not be running (e.g. tests in isolation). Tracker calls
  are wrapped so that any `:exit` / `:undefined` / `ArgumentError` is treated as
  a miss and selection continues without stickiness.
  """

  @behaviour Tokengate.Routing.Strategy

  alias Tokengate.Providers.ModelRoute
  alias Tokengate.Routing.Candidates
  alias Tokengate.Routing.StickyTracker

  @impl true
  def select(candidates, opts) when is_list(candidates) and is_map(opts) do
    api_key_hash = Map.get(opts, :api_key_hash)
    model_id = Map.get(opts, :model_id)

    candidates
    |> eligible_candidates(opts)
    |> case do
      [] ->
        {:error, :no_available_provider}

      pairs ->
        pairs
        |> sort()
        |> select_from_sorted(api_key_hash, model_id)
    end
  end

  ## Internal ---------------------------------------------------------------

  # `{route, keys}` for every candidate that can actually serve this request.
  defp eligible_candidates(candidates, opts) do
    Enum.flat_map(candidates, fn %ModelRoute{} = route ->
      case Candidates.eligible_keys(route, opts) do
        [] -> []
        keys -> [{route, keys}]
      end
    end)
  end

  # Stable ranking: {health, priority, route id}. `Enum.sort_by/2` with a
  # totally ordered tuple key is deterministic — no comparator needed.
  defp sort(pairs) do
    Enum.sort_by(pairs, fn {route, keys} -> Candidates.sort_key(route, keys) end)
  end

  defp select_from_sorted(sorted, api_key_hash, model_id) do
    case sticky_candidate(sorted, api_key_hash, model_id) do
      {:ok, {route, keys}} ->
        {:ok, route, hd(keys)}

      :miss ->
        [{route, keys} | _rest] = sorted
        sticky_put(api_key_hash, model_id, route.id, sticky_ttl_for(route))
        {:ok, route, hd(keys)}
    end
  end

  defp sticky_candidate(_sorted, nil, _model_id), do: :miss

  defp sticky_candidate(sorted, api_key_hash, model_id) do
    case sticky_get(api_key_hash, model_id) do
      nil ->
        :miss

      stuck_id ->
        stuck = Enum.find(sorted, fn {route, _keys} -> route.id == stuck_id end)

        case stuck do
          {route, keys} ->
            if Candidates.health(keys) == :healthy do
              {:ok, {route, keys}}
            else
              # A degraded stick releases the stick so traffic flows back to a
              # healthy route; the next request re-sticks (prompt-cache
              # affinity is restored on recovery).
              sticky_clear(api_key_hash, model_id)
              :miss
            end

          nil ->
            :miss
        end
    end
  end

  ## Safe StickyTracker wrappers -------------------------------------------
  #
  # StickyTracker may not be running in isolated tests. Any exit or
  # undefined-table error is treated as a miss.

  defp sticky_get(api_key_hash, model_id) do
    StickyTracker.get(api_key_hash, model_id)
  rescue
    ArgumentError -> nil
  catch
    :exit, _ -> nil
  end

  # Returns the sticky TTL for a route:
  #
  #   1. If the route has an explicit `sticky_ttl_ms`, use it.
  #   2. Otherwise fall back to the single config default
  #      (`proxy.sticky_default_ttl_ms`, 3 min). Every route keeps prompt-cache
  #      affinity for the same window.
  #
  defp sticky_ttl_for(%ModelRoute{sticky_ttl_ms: ms}) when not is_nil(ms), do: ms

  defp sticky_ttl_for(%ModelRoute{}) do
    Application.get_env(:tokengate, :proxy, [])
    |> Keyword.get(:sticky_default_ttl_ms, 3 * 60 * 1000)
  end

  defp sticky_put(nil, _model_id, _route_id, _ttl), do: :ok

  defp sticky_put(api_key_hash, model_id, route_id, sticky_ttl_ms) do
    try do
      StickyTracker.put(api_key_hash, model_id, route_id, sticky_ttl_ms)
    catch
      :exit, _ -> :ok
    end
  end

  defp sticky_clear(api_key_hash, model_id) do
    try do
      StickyTracker.clear(api_key_hash, model_id)
    catch
      :exit, _ -> :ok
    end
  end
end
