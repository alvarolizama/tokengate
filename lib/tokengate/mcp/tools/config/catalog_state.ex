defmodule Tokengate.MCP.Tools.Config.CatalogState do
  @moduledoc """
  The state of the provider/model catalog sync: when it ran, and how many
  providers are active versus stale.

  Readers: `Tokengate.Providers.catalog_sync_state/0` and
  `count_catalog_providers/1` — the record the sync worker keeps, so this
  answers «¿el catálogo está al día?» without pretending to know when the last
  successful refresh was.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers

  schema do
    # Sin entradas: hay un solo catálogo.
  end

  @impl true
  def execute(_params, frame) do
    Common.reply(
      %{
        state: Common.serialize(Providers.catalog_sync_state()),
        providers_active: Providers.count_catalog_providers("active"),
        providers_stale: Providers.count_catalog_providers("stale")
      },
      frame
    )
  end
end
