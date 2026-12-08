defmodule Tokengate.MCP.Tools.Config.ModelsList do
  @moduledoc """
  The model catalog: what exists, what it costs and whether market prices are
  loaded.

  Readers: `Tokengate.Providers.list_models/0` and
  `Tokengate.Providers.MarketPrices.get_index/0`. The market index is a
  `:persistent_term` snapshot filled by the catalog sync, so this tool reports
  whether it is loaded (`market_prices_loaded?`) instead of pretending a nil
  index means "no price": a missing index is missing DATA, not a zero price.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers
  alias Tokengate.Providers.MarketPrices

  @max_rows 200

  schema do
    field(:search, :string, description: "free text over the model name")
    field(:limit, :integer, default: 50, description: "rows returned, max #{@max_rows}")
  end

  @impl true
  def execute(params, frame) do
    limit = params |> Common.integer_param(:limit, 50) |> max(1) |> min(@max_rows)
    search = Common.param(params, :search)

    models =
      Providers.list_models()
      |> filter_search(search)
      |> Enum.sort_by(& &1.name)
      |> Enum.take(limit)
      |> Enum.map(&Common.serialize/1)

    Common.reply(
      %{
        limit: limit,
        returned: length(models),
        market_prices_loaded?: MarketPrices.get_index() != nil,
        models: models
      },
      frame
    )
  end

  defp filter_search(models, nil), do: models
  defp filter_search(models, ""), do: models

  defp filter_search(models, search) do
    needle = String.downcase(search)
    Enum.filter(models, &String.contains?(String.downcase(&1.name), needle))
  end
end
