defmodule Tokengate.MCP.Tools.Maintenance.PurgeLogs do
  @moduledoc """
  **Destructive.** Purges the expired retention (drops whole partitions).

  Reader: `Tokengate.Logs.Retention.purge/1` — the same function the retention
  worker calls on its schedule. It deletes what is ALREADY past the cutoff;
  it is not a way to delete traffic that is still inside the retention window,
  and the answer reports the cutoff so the caller can see what was eligible.

  Confirmation phrase `PURGE`, enforced by the plug from the registry.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.Logs.Retention
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:confirm, :string, description: "the operator's confirmation phrase")
  end

  @impl true
  def execute(_params, frame) do
    Common.reply(
      %{
        ok: true,
        retention_cutoff: Common.serialize(Logs.retention_cutoff()),
        result: Common.serialize(Retention.purge()),
        note: "only data already past the retention cutoff is eligible"
      },
      frame
    )
  end
end
