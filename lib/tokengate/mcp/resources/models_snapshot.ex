defmodule Tokengate.MCP.Resources.ModelsSnapshot do
  @moduledoc """
  A readable snapshot of the model catalog: every model, and whether the market
  price index is loaded.

  Readers: `Tokengate.Providers.list_models/0` and
  `Tokengate.Providers.MarketPrices.get_index/0` — the same pair `tokengate_models__list`
  answers with, delivered as one resource so an agent can orient itself without
  spending a tool call.
  """

  use Anubis.Server.Component,
    type: :resource,
    uri: "tg://catalog/models",
    name: "Model catalog snapshot",
    mime_type: "application/json"

  alias Anubis.Server.Response
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Providers.MarketPrices

  @impl true
  def read(_params, frame) do
    payload = %{
      market_prices_loaded?: MarketPrices.get_index() != nil,
      model_count: length(Providers.list_models()),
      models:
        Providers.list_models()
        |> Enum.sort_by(& &1.name)
        |> Enum.map(&Common.serialize/1)
    }

    {:reply, Response.json(Response.resource(), Common.serialize(payload)), frame}
  end
end
