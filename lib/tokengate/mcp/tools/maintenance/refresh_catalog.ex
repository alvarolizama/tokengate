defmodule Tokengate.MCP.Tools.Maintenance.RefreshCatalog do
  @moduledoc """
  **Write.** Enqueues the provider/model catalog refresh.

  Reader: `Tokengate.Providers.request_catalog_refresh/0` — the same call the
  Maintenance screen's button makes. It ENQUEUES; it does not download. The
  answer says so instead of implying the catalog is already fresh (that is
  `tokengate_catalog__state`).
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers

  schema do
    # Sin entradas: hay un solo refresco.
  end

  @impl true
  def execute(_params, frame) do
    Common.reply(
      %{
        ok: true,
        enqueued: true,
        result: Common.serialize(Providers.request_catalog_refresh()),
        note: "enqueued, not downloaded: check tokengate_catalog__state for the new snapshot"
      },
      frame
    )
  end
end
