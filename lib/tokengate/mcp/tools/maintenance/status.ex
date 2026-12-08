defmodule Tokengate.MCP.Tools.Maintenance.Status do
  @moduledoc """
  Is the data trustworthy right now? Rollup cost coverage, retention cutoff and
  the age of the raw history.

  Readers: `Tokengate.Metrics.Rollup.cost_coverage/1` and
  `Tokengate.Logs.retention_cutoff/0`. The coverage is what tells an agent
  whether a hybrid read answered from the hourly rollup or fell back to the raw
  logs — the same verdict the stats pages carry.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup

  schema do
    field(:period, {:enum, Common.period_labels()}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          cost_coverage: Common.serialize(Rollup.cost_coverage(from: window.from, to: window.to)),
          retention_cutoff: Common.serialize(Logs.retention_cutoff())
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
