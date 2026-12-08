defmodule Tokengate.MCP.Tools.Config.ProvidersToggleKey do
  @moduledoc """
  **Write.** Enables or disables one provider credential.

  Same door the provider detail page uses: `Tokengate.Providers.update_api_key/2`
  with the `status` the operator asked for, so the changeset's inclusion check
  (`active` / `disabled` / `error`) is the one that decides, not this module.

  Disabling a credential is how an operator takes a sick key out of the
  fallback chain without deleting it; `reason` rides along in the response so
  the caller can quote it, and the audit trail is the one `Providers` already
  writes on every update.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Providers

  schema do
    field(:credential_id, :string, required: true, description: "provider_api_keys id")
    field(:enabled, :boolean, required: true)
    field(:reason, :string, description: "why it is being toggled (echoed back)")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, credential_id} <- credential_id(params),
         {:ok, enabled} <- enabled(params) do
      case Providers.get_api_key(credential_id) do
        nil ->
          Common.error_reply(
            "unknown credential_id `#{credential_id}`: no provider credential with that id",
            frame
          )

        key ->
          toggle(key, enabled, Common.param(params, :reason), frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp toggle(key, enabled, reason, frame) do
    status = if enabled, do: "active", else: "disabled"

    case Providers.update_api_key(key, %{status: status}) do
      {:ok, updated} ->
        Common.reply(
          %{
            ok: true,
            credential: %{
              id: updated.id,
              name: updated.name,
              status: updated.status,
              provider_id: updated.provider_id
            },
            reason: reason
          },
          frame
        )

      {:error, %Ecto.Changeset{} = changeset} ->
        Common.error_reply("refused: #{inspect(changeset.errors)}", frame)
    end
  end

  defp credential_id(params) do
    case Common.param(params, :credential_id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`credential_id` is required: the provider credential to toggle"}
    end
  end

  # `false` es una respuesta válida y no puede confundirse con "no vino": un
  # `enabled` ausente apagaría credenciales por accidente.
  defp enabled(params) do
    case Common.param(params, :enabled) do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, "`enabled` is required and must be a boolean"}
    end
  end
end
