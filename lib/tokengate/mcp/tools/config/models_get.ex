defmodule Tokengate.MCP.Tools.Config.ModelsGet do
  @moduledoc """
  ONE model plus, optionally, how it is being served in a window.

  Readers: `Tokengate.Providers.get_model/1` and
  `Tokengate.Metrics.Rollup.breakdown_by_provider_for_model/2` — the same pair
  the model detail page draws, so «quién sirve este modelo y a qué costo»
  agrees with `/stats/models/:id`.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Providers

  schema do
    field(:id, :string, required: true, description: "model_id")
    field(:period, {:enum, Common.period_labels()}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, id} <- model_id(params),
         {:ok, window} <- Common.resolve_window(params) do
      case Providers.get_model(id) do
        nil ->
          Common.error_reply("unknown model `#{id}`: no model with that id", frame)

        model ->
          Common.reply(
            %{
              model: Common.serialize(model),
              period_resolved: Common.period_resolved(window),
              by_provider:
                Rollup.breakdown_by_provider_for_model(id, from: window.from, to: window.to)
                |> Common.serialize(),
              cost_coverage:
                Common.serialize(Rollup.cost_coverage(from: window.from, to: window.to))
            },
            frame
          )
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp model_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the model_id to describe"}
    end
  end
end
