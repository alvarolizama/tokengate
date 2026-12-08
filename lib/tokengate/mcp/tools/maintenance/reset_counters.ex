defmodule Tokengate.MCP.Tools.Maintenance.ResetCounters do
  @moduledoc """
  **Destructive.** Resets the monthly budget counters.

  Reader: `Tokengate.Budgets.Manager.reset_monthly_counters/0` — the same call
  the Maintenance screen exposes as «reinicia contadores». It zeroes the
  counters the caps are measured against, so it is a destructive tool with the
  `RESET` phrase enforced by the plug.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Budgets.Manager
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:confirm, :string, description: "the operator's confirmation phrase")
  end

  @impl true
  def execute(_params, frame) do
    Common.reply(
      %{ok: true, result: Common.serialize(Manager.reset_monthly_counters())},
      frame
    )
  end
end
