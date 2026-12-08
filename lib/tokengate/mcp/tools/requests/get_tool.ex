defmodule Tokengate.MCP.Tools.Requests.GetTool do
  @moduledoc """
  One request by id — the row an operator would open from the log feed.

  Thin adapter over `Tokengate.Logs.get_log/2`. `inserted_at` is optional but
  sharpens the read: `request_logs` is partitioned by day, so the timestamp
  prunes the scan to a single partition instead of walking the retention
  window.

  There is no `email`/`user_email` in the answer: `Common.serialize/1` drops
  those keys on the way out (docs/mcp.md §1 — PII never leaves through the
  MCP).
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:id, :string, required: true, description: "request_logs id")

    field(:inserted_at, :string,
      description: "ISO-8601 partition day of the row (sharpens the read)"
    )
  end

  @impl true
  def execute(params, frame) do
    with {:ok, id} <- request_id(params),
         {:ok, inserted_at} <- inserted_at(params) do
      case Logs.get_log(id, inserted_at) do
        nil ->
          Common.error_reply(
            "unknown request id `#{id}`: no log row with that id" <> window_note(),
            frame
          )

        log ->
          Common.reply(%{request: Common.serialize(log)}, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp request_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the request_logs id of the row"}
    end
  end

  # Una fecha ilegible NO degrada a "busca en toda la retención" en silencio:
  # el caller pidió una partición y merece saber que no la obtuvo.
  defp inserted_at(params) do
    case Common.param(params, :inserted_at) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> {:ok, dt}
          _ -> {:error, "invalid `inserted_at` `#{value}`: ISO-8601 expected"}
        end
    end
  end

  defp window_note, do: " (if the row is older, pass its `inserted_at` from the listing)"
end
