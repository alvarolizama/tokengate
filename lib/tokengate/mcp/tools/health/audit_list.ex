defmodule Tokengate.MCP.Tools.Health.AuditList do
  @moduledoc """
  Who changed what — including the writes this very server made, which land with
  `origin: "mcp"` and the key's name as the actor.

  Reader: `Tokengate.Auditing.list_audit_logs/1`, the same listing the audit
  screen renders, newest first.

  Only the filters the reader implements are announced; `actor_email` is left
  out on purpose: it is a value you can filter by, but the catalog's rule is
  that user emails never travel in a response, and offering the filter invites
  answers that quote it back.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Auditing
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.MCP.Tools.UUIDParam

  @max_rows 200

  schema do
    field(:entity_type, :string)
    field(:entity_id, :string)
    field(:action, :string)
    field(:user_id, :string)
    field(:from, :string, description: "ISO-8601 lower bound (inclusive)")
    field(:to, :string, description: "ISO-8601 upper bound (exclusive)")
    field(:limit, :integer, default: 50, description: "rows returned, max #{@max_rows}")
    field(:offset, :integer, default: 0)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, bounds} <- bounds(params),
         {:ok, user_id} <- UUIDParam.optional(params, :user_id) do
      limit = params |> Common.integer_param(:limit, 50) |> max(1) |> min(@max_rows)
      offset = params |> Common.integer_param(:offset, 0) |> max(0)

      filters =
        %{limit: limit, offset: offset}
        |> put_present(params, [:entity_type, :entity_id, :action])
        |> put_if_present(:user_id, user_id)
        |> Map.merge(bounds)

      Common.reply(
        %{
          limit: limit,
          offset: offset,
          entries: Common.serialize(Auditing.list_audit_logs(filters))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # El lector compara con DateTime: una fecha ilegible se rechaza acá en vez de
  # llegar como string y morir en un CastError.
  defp bounds(params) do
    with {:ok, from} <- bound(params, :from),
         {:ok, to} <- bound(params, :to) do
      {:ok,
       [from: from, to: to]
       |> Enum.reject(fn {_key, value} -> is_nil(value) end)
       |> Map.new()}
    end
  end

  defp bound(params, key) do
    case Common.param(params, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, dt, _offset} -> {:ok, dt}
          _ -> {:error, "invalid `#{key}` `#{value}`: ISO-8601 expected"}
        end
    end
  end

  defp put_present(filters, params, keys) do
    Enum.reduce(keys, filters, fn key, acc ->
      case Common.param(params, key) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp put_if_present(filters, _key, nil), do: filters
  defp put_if_present(filters, key, value), do: Map.put(filters, key, value)
end
