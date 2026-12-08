defmodule Tokengate.MCP.Tools.Maintenance.ResetSticky do
  @moduledoc """
  **Destructive.** Clears the SmartRouter's sticky sessions for one API key.

  Reader: `Tokengate.Routing.StickyTracker.clear_all_for_api_key_hash/1`.

  `api_key_hash` is required, and deliberately so: the tracker keys its entries
  by the key's hash and exposes no «clear everything» entry point, so this tool
  cannot offer one. Saying so is better than a `reset_all` that quietly cleared
  one key and reported success.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Routing.StickyTracker

  schema do
    field(:api_key_hash, :string,
      required: true,
      description: "hash of the key whose sticky sessions to drop"
    )

    field(:confirm, :string, description: "the operator's confirmation phrase")
  end

  @impl true
  def execute(params, frame) do
    case Common.param(params, :api_key_hash) do
      hash when is_binary(hash) and hash != "" ->
        Common.reply(
          %{ok: true, result: Common.serialize(StickyTracker.clear_all_for_api_key_hash(hash))},
          frame
        )

      _ ->
        Common.error_reply(
          "`api_key_hash` is required: the tracker has no global clear — " <>
            "pass the hash of the key whose sticky sessions should be dropped",
          frame
        )
    end
  end
end
