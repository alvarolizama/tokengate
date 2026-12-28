defmodule Tokengate.MCP.Tools.Health.ProvidersTool do
  @moduledoc """
  Provider health: which credentials are degraded and which breakers are open.

  Readers: `Tokengate.Routing.CredentialHealth.degraded?/1` (an ETS read) and
  `Tokengate.Routing.CircuitBreakerManager.details/1`, evaluated per credential
  of every provider — the same pair `tokengate_health__status` and the providers
  table consult. Nothing here is cached or approximated: the breaker state
  lives in memory and this tool reads it there.

  The catalog is swept in ONE query (`provider_api_keys`, the same shape
  `ProvidersLive` uses) and the breaker states in ONE
  `CircuitBreakerManager.status_all/0`. The per-provider list plus the
  `details/1` call per credential is what this tool used to pay: one query per
  provider and one `GenServer.call` per credential on a read-only summary. The
  full `details/1` payload is still what the answer carries, but only the
  credentials that can appear in it (degraded, or a breaker that is not
  `:closed`) pay the call.
  """

  use Anubis.Server.Component, type: :tool

  import Ecto.Query, only: [from: 2]

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Providers.ProviderApiKey
  alias Tokengate.Repo
  alias Tokengate.Routing.CircuitBreakerManager
  alias Tokengate.Routing.CredentialHealth

  schema do
    # Sin entradas: la salud se mide sobre el catálogo entero.
  end

  @impl true
  def execute(_params, frame) do
    keys_by_provider = keys_by_provider()
    breaker_states = CircuitBreakerManager.status_all()

    degraded =
      Providers.list_providers()
      |> Enum.flat_map(&credentials(&1.id, keys_by_provider, breaker_states))
      |> Enum.filter(fn row -> row.degraded or row.breaker_open end)

    Common.reply(
      %{
        degraded_credentials: degraded,
        degraded_count: length(degraded),
        error_keys: Providers.count_error_api_keys()
      },
      frame
    )
  end

  # One sweep over EVERY credential of the catalog, in the fallback order
  # `Providers.list_api_keys_for_provider/1` reads per provider, so the rows
  # come out in the same order with one query instead of one per provider.
  defp keys_by_provider do
    from(k in ProviderApiKey,
      order_by: [asc: k.position, asc: k.inserted_at, asc: k.id],
      select: {k.provider_id, k.id, k.name, k.status}
    )
    |> Repo.all()
    |> Enum.group_by(
      fn {provider_id, _id, _name, _status} -> provider_id end,
      fn {_provider_id, id, name, status} -> {id, name, status} end
    )
  end

  defp credentials(provider_id, keys_by_provider, breaker_states) do
    keys_by_provider
    |> Map.get(provider_id, [])
    |> Enum.map(fn {key_id, name, status} ->
      degraded = CredentialHealth.degraded?(key_id)
      state = Map.get(breaker_states, key_id, :closed)

      # `details/1` is a `GenServer.call` into the breaker process: only pay it
      # for the credentials that can reach the answer. A `:closed` breaker that
      # is not degraded is filtered out below, never serialized.
      if degraded or state != :closed do
        details = CircuitBreakerManager.details(key_id)

        %{
          id: key_id,
          name: name,
          provider_id: provider_id,
          status: status,
          degraded: degraded,
          breaker: Common.serialize(details),
          breaker_open: breaker_open?(details)
        }
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  # El detalle del breaker puede ser un atomo (`:closed`) o un mapa con
  # `state`: se toleran las dos formas en vez de asumir una y romper.
  defp breaker_open?(%{state: state}), do: state in [:open, "open"]
  defp breaker_open?(:open), do: true
  defp breaker_open?(_), do: false
end
