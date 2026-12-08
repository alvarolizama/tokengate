defmodule Tokengate.MCP.Tools.Maintenance.FlushCache do
  @moduledoc """
  **Write.** Invalidates one entry of an internal cache, cluster-wide.

  Reader: `Tokengate.CacheInvalidation.dispatch/2`, which broadcasts the
  invalidation to every node and applies it locally — the same path a key
  rotation or a settings change uses.

  The operation is shaped per target because each cache understands a different
  tuple: `api_key_cache` takes `{:hash | :member | :group | :user, id}`,
  `cache` and `routing_cache` take `{:invalidate, key}`. There is no
  «clear everything» op in any of them, so this tool does not offer one — it
  would be a lie with a friendly name.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.CacheInvalidation
  alias Tokengate.MCP.Tools.Analytics.Common

  @targets ~w(api_key_cache cache routing_cache)
  @key_kinds ~w(hash member group user)

  # Mapas explícitos, no `String.to_existing_atom/1`: el input es del cliente y
  # un valor inesperado debe ser un error, no un `ArgumentError` del runtime.
  @target_atoms %{
    "api_key_cache" => :api_key_cache,
    "cache" => :cache,
    "routing_cache" => :routing_cache
  }
  @kind_atoms %{"hash" => :hash, "member" => :member, "group" => :group, "user" => :user}

  schema do
    field(:target, {:enum, @targets}, required: true)

    field(:key, :string,
      required: true,
      description: "cache key, or the id the key_kind refers to"
    )

    field(:key_kind, {:enum, @key_kinds},
      default: "hash",
      description: "only used by api_key_cache"
    )
  end

  @impl true
  def execute(params, frame) do
    with {:ok, target} <- Common.dimension_param(params, :target, @targets),
         {:ok, key} <- key(params) do
      op = op(target, Common.param(params, :key_kind) || "hash", key)

      Common.reply(
        %{
          ok: true,
          target: target,
          op: Common.serialize(op),
          result: CacheInvalidation.dispatch(@target_atoms[target], op)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp op("api_key_cache", kind, key), do: {@kind_atoms[kind], key}
  defp op(_target, _kind, key), do: {:invalidate, key}

  defp key(params) do
    case Common.param(params, :key) do
      key when is_binary(key) and key != "" -> {:ok, key}
      _ -> {:error, "`key` is required: the cache entry to invalidate"}
    end
  end
end
