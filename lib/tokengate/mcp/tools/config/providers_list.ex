defmodule Tokengate.MCP.Tools.Config.ProvidersList do
  @moduledoc """
  The provider catalog with the health of its credentials.

  Readers: `Tokengate.Providers.list_providers/0`, `count_error_api_keys/0` and
  `Tokengate.Providers.ProviderLimits.effective_limits/2` — the same three the
  providers table reads. `effective_limits` is per provider here (no
  `provider_model`): the coarse ceiling that applies to any of its models.

  No secret, and no secret's verifier: a credential is counted, never printed.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Providers.ProviderLimits

  schema do
    field(:capability, :string, description: "only providers whose capability list includes it")
  end

  @impl true
  def execute(params, frame) do
    capability = Common.param(params, :capability)

    providers =
      Providers.list_providers()
      |> Enum.filter(&has_capability?(&1, capability))
      |> Enum.map(&row/1)

    Common.reply(
      %{
        capability: capability,
        count: length(providers),
        providers_with_error_keys: Providers.count_error_api_keys(),
        providers: providers
      },
      frame
    )
  end

  defp row(provider) do
    %{
      id: provider.id,
      name: provider.name,
      key: provider.key,
      status: provider.status,
      logo_url: provider.logo_url,
      capabilities: Map.get(provider, :capabilities),
      effective_limits: ProviderLimits.effective_limits(provider)
    }
    |> Common.serialize()
  end

  # `nil` capability = no filter at all (the tool announces it, so it must not
  # quietly drop providers whose capability column is empty).
  defp has_capability?(_provider, nil), do: true

  defp has_capability?(provider, capability) do
    provider
    |> Map.get(:capabilities, [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.member?(capability)
  end
end
