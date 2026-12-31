defmodule Tokengate.MCP.Tools.Requests.ListTool do
  @moduledoc """
  The evidence: the request rows of a window, filtered the same way the `/logs`
  screen filters them.

  Thin adapter over `Tokengate.Logs.list_logs_compact/1` — the SAME loader the
  per-subject stats tables render, so the row shape and the filter semantics
  are the dashboard's, not a second interpretation. The MCP is not an exporter
  (`docs/mcp.md` §4.2): 200 rows is a hard cap and there is no export tool.

  Every input announced here is one `apply_log_filters/2` actually applies. A
  filter the reader silently ignores would answer numbers that look filtered
  and are not, so `status_class` is a closed enum (the only four values the
  reader understands) and paging is the reader's own keyset (`cursor_*`), not
  an offset this tool would have to fake.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.MCP.Tools.UUIDParam

  # docs/mcp.md §4.2: the MCP is not an exporter.
  @max_rows 200
  @status_classes ~w(2xx 4xx 5xx errors)

  schema do
    field(:period, {:enum, Common.period_labels()}, default: "today")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:model_id, :string)
    field(:provider_id, :string)
    field(:service_id, :string)
    field(:group_id, :string)
    field(:user_ids, {:list, :string})
    field(:agent_type, :string)
    field(:status_code, :integer, description: "exact status code")
    field(:status_class, {:enum, @status_classes}, description: "2xx | 4xx | 5xx | errors")
    field(:search, :string, description: "free text over the requested model")

    field(:cursor_inserted_at, :string,
      description: "keyset cursor: ISO-8601 `inserted_at` of the last row seen"
    )

    field(:cursor_id, :string, description: "keyset cursor: `id` of the last row seen")

    field(:limit, :integer,
      default: 50,
      description: "rows returned; above #{@max_rows} is refused"
    )
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params, "today"),
         {:ok, limit} <- row_limit(params),
         {:ok, cursor} <- cursor(params),
         {:ok, uuid_filters} <- uuid_filters(params) do
      filters =
        %{from: window.from, to: window.to, limit: limit}
        |> put_present(params, [:agent_type, :status_code, :status_class])
        |> Map.merge(uuid_filters)
        |> put_search(Common.param(params, :search))
        |> put_cursor(cursor)

      rows = Logs.list_logs_compact(filters)

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          limit: limit,
          returned: length(rows),
          # A page that came back full is the only hint the caller has that
          # another one exists: the loader answers no total.
          may_have_more?: length(rows) == limit,
          next_cursor: next_cursor(rows),
          rows: Common.serialize(rows)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # El tope es una regla del contrato (`docs/mcp.md` §4.2: el MCP no es un
  # exportador), así que pedir más de 200 es un error explícito y no un recorte
  # silencioso: el caller que pidió 5 000 merece saber que hay un techo, no
  # recibir 200 creyendo que son 5 000.
  defp row_limit(params) do
    case Common.param(params, :limit) do
      nil ->
        {:ok, 50}

      value when is_integer(value) and value > @max_rows ->
        {:error,
         "`limit` #{value} exceeds the #{@max_rows}-row cap: the MCP is not an exporter — " <>
           "lower `limit` and page with `cursor_inserted_at`/`cursor_id`"}

      value when is_integer(value) ->
        {:ok, max(value, 1)}

      _ ->
        {:ok, 50}
    end
  end

  # El keyset del lector es `{inserted_at, id}` — las dos columnas juntas son
  # el orden total (ver `list_logs/1`). Media tupla es un cursor roto, así que
  # se rechaza en vez de paginar desde el principio en silencio.
  defp cursor(params) do
    case {Common.param(params, :cursor_inserted_at), Common.param(params, :cursor_id)} do
      {nil, nil} ->
        {:ok, nil}

      {inserted_at, id} when is_binary(inserted_at) and is_binary(id) ->
        case DateTime.from_iso8601(inserted_at) do
          {:ok, dt, _offset} ->
            case Ecto.UUID.cast(id) do
              {:ok, uuid} -> {:ok, {dt, uuid}}
              :error -> {:error, "invalid `cursor_id` `#{id}`: UUID expected"}
            end

          _ ->
            {:error, "invalid `cursor_inserted_at` `#{inserted_at}`: ISO-8601 expected"}
        end

      _ ->
        {:error, "`cursor_inserted_at` and `cursor_id` travel together: pass both or neither"}
    end
  end

  defp put_cursor(filters, nil), do: filters
  defp put_cursor(filters, cursor), do: Map.put(filters, :before, cursor)

  defp put_present(filters, params, keys) do
    Enum.reduce(keys, filters, fn key, acc ->
      case Common.param(params, key) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  # UUID filters are cast before the query: a non-UUID reaches the `:binary_id`
  # column as an `Ecto.Query.CastError`, not as an empty result.
  defp uuid_filters(params) do
    with {:ok, model_id} <- UUIDParam.optional(params, :model_id),
         {:ok, provider_id} <- UUIDParam.optional(params, :provider_id),
         {:ok, service_id} <- UUIDParam.optional(params, :service_id),
         {:ok, group_id} <- UUIDParam.optional(params, :group_id),
         {:ok, user_ids} <- UUIDParam.list_optional(params, :user_ids) do
      {:ok,
       %{}
       |> put_if(:model_id, model_id)
       |> put_if(:provider_id, provider_id)
       |> put_if(:service_id, service_id)
       |> put_if(:group_id, group_id)
       |> put_if(:user_ids, user_ids)}
    end
  end

  defp put_if(filters, _key, nil), do: filters
  defp put_if(filters, key, value), do: Map.put(filters, key, value)

  defp put_search(filters, nil), do: filters
  defp put_search(filters, ""), do: filters
  defp put_search(filters, search), do: Map.put(filters, :model_search, search)

  defp next_cursor([_ | _] = rows) do
    last = List.last(rows)
    %{inserted_at: Common.serialize(last.inserted_at), id: last.id}
  end

  defp next_cursor(_rows), do: nil
end
