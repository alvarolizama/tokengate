defmodule Tokengate.Routing.Candidates do
  @moduledoc """
  Candidate math for the routing pipeline.

  A routing candidate is a `%Tokengate.Providers.ModelRoute{}` with its
  `provider_model` preloaded (and, inside it, the provider plus the offer's
  effective API keys):

      %ModelRoute{provider_model: %ProviderModel{provider: %Provider{}, api_key_links: [...]}}

  The route owns the ROUTING decision (priority, enabled, scope, sticky TTL);
  the offer owns the upstream definition (model id, pricing, limits, payload
  overrides) and the KEYS that may serve it — either the provider's default key
  or its own ordered pool (`ProviderModel.effective_api_keys/1`).

  ## Health

  A route is `:degraded` only when EVERY key that could serve it is softly
  degraded (`Tokengate.Routing.CredentialHealth`). One healthy key is enough to
  keep the route healthy: the next request simply lands on that key, because
  selection walks the keys in order and skips a degraded one while a healthy
  one remains.
  """

  alias Tokengate.Providers.{ModelRoute, ProviderApiKey, ProviderModel}
  alias Tokengate.Routing.CredentialHealth

  @type opts :: %{
          optional(:available?) => (String.t() -> boolean()),
          optional(:exclude_api_key_ids) => [String.t()]
        }

  @doc """
  Effective keys of a candidate route, in serving order (`position ASC` for a
  mounted pool, the provider's default key for a plain offer).
  """
  @spec api_keys(ModelRoute.t()) :: [ProviderApiKey.t()]
  def api_keys(%ModelRoute{provider_model: %ProviderModel{} = provider_model}),
    do: ProviderModel.effective_api_keys(provider_model)

  def api_keys(_route), do: []

  @doc """
  Keys that may serve this route RIGHT NOW: `status == "active"`, not excluded
  by the cascade and not rejected by the injected `:available?` predicate (the
  circuit breaker).

  The order of `ProviderModel.effective_api_keys/1` is preserved, so the first
  element is the key a request should use.
  """
  @spec eligible_keys(ModelRoute.t(), opts()) :: [ProviderApiKey.t()]
  def eligible_keys(%ModelRoute{} = route, opts \\ %{}) do
    available? = Map.get(opts, :available?, fn _ -> true end)
    excluded = MapSet.new(Map.get(opts, :exclude_api_key_ids, []))

    route
    |> api_keys()
    |> Enum.filter(fn key ->
      key.status == "active" and not MapSet.member?(excluded, key.id) and available?.(key.id)
    end)
  end

  @doc """
  Whether the offer behind `route` may serve traffic at all: the route is
  enabled, its `provider_model` is enabled and the provider is `active`.

  Scope (member/group/service exclusivity) is NOT decided here — the router
  applies it, because it is a property of the subject, not of the row.
  """
  @spec servable?(ModelRoute.t()) :: boolean()
  def servable?(%ModelRoute{enabled: enabled, provider_model: %ProviderModel{} = provider_model}) do
    enabled != false and provider_model.enabled == true and
      match?(%{status: "active"}, provider_model.provider)
  end

  def servable?(_route), do: false

  @doc """
  `:degraded` when EVERY eligible key is softly degraded, `:healthy` otherwise
  (including the empty list, which never reaches selection).
  """
  @spec health([ProviderApiKey.t()]) :: :healthy | :degraded
  def health(keys) when is_list(keys) do
    if keys != [] and Enum.all?(keys, &degraded_key?/1), do: :degraded, else: :healthy
  end

  @doc """
  Ranking key of a candidate: the SmartRouter's own route first, then a
  consumer's exclusive one, then global; healthy before degraded, then
  `priority` ASC, then the route id so two equally ranked routes never flip
  between refreshes (prompt-cache affinity survives a cache reset).

  The scope tier is a rank of its own instead of a rewritten `priority`: a
  target can mount several offers (its fallback chain), and those must still be
  tried in `priority` order before falling back to the next tier.
  """
  @spec sort_key(ModelRoute.t(), [ProviderApiKey.t()]) ::
          {0 | 1 | 2, 0 | 1, non_neg_integer(), String.t()}
  def sort_key(%ModelRoute{} = route, keys) do
    {scope_tier(route), health_level(health(keys)), priority(route), route.id}
  end

  # 0 = ruta del SmartRouter, 1 = exclusiva del consumidor, 2 = global.
  defp scope_tier(%ModelRoute{} = route) do
    case ModelRoute.scope(route) do
      :router -> 0
      :global -> 2
      _ -> 1
    end
  end

  defp health_level(:healthy), do: 0
  defp health_level(:degraded), do: 1

  defp priority(%ModelRoute{priority: nil}), do: 0
  defp priority(%ModelRoute{priority: priority}) when is_integer(priority), do: priority

  defp degraded_key?(%ProviderApiKey{id: id}), do: CredentialHealth.degraded?(id)
end
