defmodule Tokengate.MCP.Tools.Subjects.ApiKeysList do
  @moduledoc """
  The proxy keys of one subject: prefix, label and status.

  Readers: `Tokengate.Accounts.list_api_keys_for_user_all/1` and
  `list_api_keys_for_service_all/1` — ALL visible keys (active and revoked)
  because revoking does not delete the row: the history stays attributable, and
  the operator needs to see the key that was rotated, not just the survivor.

  The projection is explicit and never the struct: `api_keys` carries
  `key_hash`, which is the verifier of the secret. Nothing that could be replayed
  or brute-forced offline leaves through the MCP — a tool answers with the
  prefix, the status and when it was created.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Accounts
  alias Tokengate.MCP.Tools.Analytics.Common

  @kinds ~w(service user)

  schema do
    field(:kind, {:enum, @kinds}, default: "service")
    field(:id, :string, required: true, description: "service_id or user_id")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, kind} <- Common.dimension_param(params, :kind, @kinds),
         {:ok, id} <- subject_id(params) do
      kind = kind || "service"

      Common.reply(
        %{
          kind: kind,
          id: id,
          api_keys: keys(kind, id)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp keys("service", id), do: Accounts.list_api_keys_for_service_all(id) |> project()
  defp keys("user", id), do: Accounts.list_api_keys_for_user_all(id) |> project()

  # Nunca `key_hash`: es el verificador del secreto, no un dato de pantalla.
  defp project(keys) do
    Enum.map(keys, fn key ->
      %{
        id: key.id,
        label: key.label,
        key_prefix: key.key_prefix,
        status: key.status,
        subject_type: key.subject_type,
        inserted_at: Common.serialize(key.inserted_at),
        updated_at: Common.serialize(key.updated_at)
      }
    end)
  end

  defp subject_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the service_id or user_id whose keys to list"}
    end
  end
end
