defmodule Tokengate.MCP.Tools.Config.ProvidersGet do
  @moduledoc """
  ONE provider: its models, its routes and the state of every credential.

  Readers: `Tokengate.Providers.get_provider/1`,
  `list_api_keys_for_provider/1`, `Tokengate.Routing.CircuitBreakerManager.details/1`
  and `Tokengate.Routing.CredentialHealth.degraded?/1` — the same sources the
  provider detail page paints.

  A credential answers with `id`, `name`, `status`, `position`, the last error
  and whether the breaker is open or health marked it degraded. **Never** the
  secret: `ProviderApiKey.api_key_encrypted` is not read by this module.

  Note there is no prefix to show here: unlike the proxy's `api_keys`, the
  provider credential table stores no `key_prefix` column, so a credential is
  identified by its `name` (the operator's label) — announcing a prefix would
  be announcing a field that does not exist.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Routing.CircuitBreakerManager
  alias Tokengate.Routing.CredentialHealth

  schema do
    field(:id, :string, required: true, description: "provider_id")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, id} <- provider_id(params) do
      case Providers.get_provider(id) do
        nil ->
          Common.error_reply("unknown provider `#{id}`: no provider with that id", frame)

        provider ->
          Common.reply(
            %{
              provider: Common.serialize(provider),
              credentials: credentials(provider.id)
            },
            frame
          )
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp credentials(provider_id) do
    provider_id
    |> Providers.list_api_keys_for_provider()
    |> Enum.map(fn key ->
      %{
        id: key.id,
        name: key.name,
        status: key.status,
        position: Map.get(key, :position),
        error_reason: Map.get(key, :error_reason),
        error_at: Common.serialize(Map.get(key, :error_at)),
        breaker: CircuitBreakerManager.details(key.id),
        degraded: CredentialHealth.degraded?(key.id)
      }
      |> Common.serialize()
    end)
  end

  defp provider_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the provider_id to describe"}
    end
  end
end
