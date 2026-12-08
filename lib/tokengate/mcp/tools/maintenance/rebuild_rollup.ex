defmodule Tokengate.MCP.Tools.Maintenance.RebuildRollup do
  @moduledoc """
  **Destructive.** Re-aggregates a window of the hourly rollup by hand.

  Reader: `Tokengate.Metrics.Rollup.HourlyAggregate.backfill/3` — the same
  repair path an operator runs from `iex` after an incident. It DELETES the
  hour range and re-inserts it from the raw logs, so the rollup for that span
  is a pure function of `request_logs` again.

  The confirmation phrase lives in the registry (`confirm: "REBUILD"`), and
  `TokengateWeb.Plugs.MCPAuth` refuses the call without it BEFORE this module
  runs: a destructive tool does not re-implement the gate, it inherits it.

  `from`/`to` are required and explicit on purpose — a default window would
  make «reconstruye lo que haga falta» look like a safe, argument-less call.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup.HourlyAggregate

  schema do
    field(:from, :string, required: true, description: "ISO-8601 window start (hour-aligned)")
    field(:to, :string, description: "ISO-8601 window end (defaults to now)")
    field(:confirm, :string, description: "the operator's confirmation phrase")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, from} <- bound(params, :from),
         {:ok, to} <- bound(params, :to) do
      Common.reply(
        %{
          ok: true,
          result: Common.serialize(HourlyAggregate.backfill(from, to)),
          note: "the span was re-aggregated from request_logs"
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp bound(params, key) do
    case Common.param(params, key) do
      nil when key == :to ->
        {:ok, nil}

      nil ->
        {:error, "`from` is required: the window start to re-aggregate"}

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> {:ok, dt}
          _ -> {:error, "invalid `#{key}` `#{value}`: ISO-8601 expected"}
        end
    end
  end
end
