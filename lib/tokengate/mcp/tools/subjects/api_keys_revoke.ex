defmodule Tokengate.MCP.Tools.Subjects.ApiKeysRevoke do
  @moduledoc """
  **Write.** Revokes an ACTIVE proxy API key (`status` becomes `"revoked"`) via
  `Tokengate.Accounts.revoke_api_key/1`. Does NOT issue a replacement key and
  NEVER returns any secret.

  Why revoke-only: proxy key secrets are generated in memory, returned once to
  the caller that creates them and never stored. Issuing a replacement from MCP
  while withholding its secret would create an active key whose secret nobody
  knows; returning the secret over MCP would let one leaked MCP key mint itself
  permanent proxy credentials. Revoking via MCP immediately cuts off a
  compromised key; to give the subject a new working key, a human rotates or
  creates one from the web dashboard (`/dashboard`, `/services` or `/users`),
  where the new token is shown once.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Accounts
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.MCP.Tools.UUIDParam

  schema do
    field(:api_key_id, :string,
      required: true,
      description: "id of the ACTIVE proxy API key to revoke (revoked, not rotated)"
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
          revoke(key, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp revoke(key, frame) do
    if key.status != "active" do
      Common.error_reply(
        "api_key_id `#{key.id}` is not active (status: #{key.status}): only active keys can be revoked",
        frame
      )
    else
      case Accounts.revoke_api_key(key) do
        {:ok, revoked} ->
          Common.reply(
            %{
              ok: true,
              revoked_key_id: revoked.id,
              revoked_key: %{
                id: revoked.id,
                label: revoked.label,
                key_prefix: revoked.key_prefix,
                status: revoked.status,
                subject_type: revoked.subject_type
              },
              token_delivery:
                "no new token issued: MCP revokes keys only; create or rotate a new key in the web dashboard to see its secret once",
              next_step:
                "This key can no longer authenticate. If the subject needs a new working key, a human must rotate or create one in the web dashboard (/dashboard, /services or /users), where its token is shown once."
            },
            frame
          )

        {:error, %Ecto.Changeset{} = changeset} ->
          Common.error_reply("refused: #{inspect(changeset.errors)}", frame)
      end
    end
  end

  defp api_key_id(params) do
    UUIDParam.required(params, :api_key_id, "the active proxy key to revoke")
  end
end
