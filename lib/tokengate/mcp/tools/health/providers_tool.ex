defmodule Tokengate.MCP.Tools.Health.ProvidersTool do
  @moduledoc """
  Provider health: which credentials are degraded and which breakers are open.

  Readers: `Tokengate.Routing.CredentialHealth.degraded?/1` and
  `Tokengate.Routing.CircuitBreakerManager.details/1`, both evaluated per
  credential of every provider — the same pair `tokengate_health__status` and the
  providers table consult. Nothing here is cached or approximated: the breaker
  state lives in memory and this tool reads it there.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Routing.CircuitBreakerManager
  alias Tokengate.Routing.CredentialHealth

  schema do
    # Sin entradas: la salud se mide sobre el catálogo entero.
  end

  @impl true
  def execute(_params, frame) do
    degraded =
      Providers.list_providers()
      |> Enum.flat_map(&credentials(&1.id))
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

  defp credentials(provider_id) do
    provider_id
    |> Providers.list_api_keys_for_provider()
    |> Enum.map(fn key ->
      details = CircuitBreakerManager.details(key.id)

      %{
        id: key.id,
        name: key.name,
        provider_id: provider_id,
        status: key.status,
        degraded: CredentialHealth.degraded?(key.id),
        breaker: Common.serialize(details),
        breaker_open: breaker_open?(details)
      }
    end)
  end

  # El detalle del breaker puede ser un atomo (`:closed`) o un mapa con
  # `state`: se toleran las dos formas en vez de asumir una y romper.
  defp breaker_open?(%{state: state}), do: state in [:open, "open"]
  defp breaker_open?(:open), do: true
  defp breaker_open?(_), do: false
end
