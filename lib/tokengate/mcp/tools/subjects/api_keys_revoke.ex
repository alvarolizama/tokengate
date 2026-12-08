defmodule Tokengate.MCP.Tools.Subjects.ApiKeysRevoke do
  @moduledoc """
  **Write.** Rotates a proxy key: revokes it and issues its replacement, through
  `Tokengate.Accounts.revoke_and_replace_api_key/1` — the same transaction the
  UI uses, so the revoke and the replacement never half-apply.

  The new token does NOT travel in this answer. `Tokengate.MCP` keys are the
  gate for this very endpoint, and a service key that can both rotate a
  credential AND read the fresh secret turns one leaked token into a permanent
  foothold: it would mint itself a new one on demand. The answer carries the
  replacement's `id`/`key_prefix`/`status`, and the secret is collected once
  from `/operations/mcp`, by a human, in an audited screen. That is the same
  rule the rest of the catalog follows — no tool returns a secret, only prefix
  and state.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Accounts
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:api_key_id, :string,
      required: true,
      description: "id of the ACTIVE proxy key to rotate"
    )
  end

  @impl true
  def execute(params, frame) do
    with {:ok, api_key_id} <- api_key_id(params) do
      case Accounts.get_service_api_key(api_key_id) do
        nil ->
          Common.error_reply(
            "unknown api_key_id `#{api_key_id}`: no proxy key with that id",
            frame
          )

        key ->
          rotate(key, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp rotate(key, frame) do
    case Accounts.revoke_and_replace_api_key(key) do
      {:ok, replacement, _token} ->
        Common.reply(
          %{
            ok: true,
            rotated_key_id: replacement.id,
            replacement: %{
              id: replacement.id,
              label: replacement.label,
              key_prefix: replacement.key_prefix,
              status: replacement.status,
              subject_type: replacement.subject_type,
              inserted_at: Common.serialize(replacement.inserted_at)
            },
            token_delivery:
              "not returned by MCP: the new secret is read once from /operations/mcp by a human"
          },
          frame
        )

      {:error, :not_found} ->
        Common.error_reply("unknown or hidden api_key_id `#{key.id}`", frame)

      {:error, :not_active} ->
        Common.error_reply(
          "api_key_id `#{key.id}` is not active (already revoked): rotate an active key instead",
          frame
        )

      {:error, %Ecto.Changeset{} = changeset} ->
        Common.error_reply("refused: #{inspect(changeset.errors)}", frame)
    end
  end

  defp api_key_id(params) do
    case Common.param(params, :api_key_id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`api_key_id` is required: the active proxy key to rotate"}
    end
  end
end
