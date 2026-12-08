defmodule Tokengate.MCP.Tools.Config.RouterAnalytics do
  @moduledoc """
  What the SmartRouter saved and what it only pretended to save.

  Readers: `Tokengate.SmartRouter.Analytics.summary/1`, `who_spent_on_what/1`
  and `false_savings_signals/1` — the same three the `/router` screen computes
  its honest-savings banner from. The signals matter as much as the savings:
  a fallback that "saved" money by not serving is a false saving, and the tool
  surfaces it instead of ranking it.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.SmartRouter.Analytics

  schema do
    field(:period, {:enum, Common.period_labels()}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      filters = [from: window.from, to: window.to]

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          summary: Common.serialize(Analytics.summary(filters)),
          who_spent_on_what: Common.serialize(Analytics.who_spent_on_what(filters)),
          false_savings_signals: Common.serialize(Analytics.false_savings_signals(filters))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
