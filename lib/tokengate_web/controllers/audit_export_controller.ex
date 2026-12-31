defmodule TokengateWeb.AuditExportController do
  @moduledoc """
  CSV export for the audit log viewer (`/operations/audit/export`).

  Admin-only (the route runs behind the `:admin_auth` pipeline). Accepts the
  same filters as the viewer: `actor_email`, `entity_type`, `action`,
  `target_label`, `ip`, `from`, `to`.

  ## Streaming

  The rows are walked in keyset batches (`batches/2`) instead of one
  `Repo.stream/2` cursor inside a `Repo.transaction/2`: every batch is a short
  `Repo.all/2` OUTSIDE any transaction, so the pool connection goes back to the
  pool between batches and no `idle in transaction` snapshot stays open while
  the client downloads the file (same recipe as `Tokengate.Logs.ExportBatches`).
  The cursor is the `{inserted_at, id}` pair of the last row of the batch,
  matching the `ORDER BY inserted_at DESC, id DESC` of `Auditing.audit_logs_query/1`:
  `inserted_at` is `timestamp(0)`, so rows sharing a second need the `id`
  tiebreak to be neither skipped nor repeated.
  """

  use TokengateWeb, :controller

  import Ecto.Query
  require Logger

  alias Tokengate.Auditing
  alias Tokengate.Repo
  alias TokengateWeb.TimezoneHelper

  @header [
    "inserted_at",
    "actor_email",
    "actor_role",
    "acting_as_email",
    "action",
    "entity_type",
    "entity_id",
    "target_label",
    "origin",
    "ip",
    "user_agent",
    "changes"
  ]

  # Rows per batch query (and per socket chunk). Read at runtime through
  # `Application.get_env(:tokengate, :audit_export, [])[:batch_size]` so a test
  # can lower it instead of seeding thousands of rows.
  @batch_rows 500

  # Budget of ONE batch query. The default DBConnection timeout (15s) can abort
  # a long window mid-file; there is no transaction left to hold open between
  # batches.
  @export_timeout_ms 600_000

  def export(conn, params) do
    user = conn.assigns[:current_user]
    timezone = (user && user.timezone) || "Etc/UTC"
    filters = parse_filters(params, timezone)

    conn =
      conn
      |> put_resp_content_type("text/csv", "utf-8")
      |> put_resp_header("content-disposition", "attachment; filename=\"auditoria.csv\"")
      |> send_chunked(200)

    header_line = Enum.map_join(@header, ",", &escape/1) <> "\n"

    case chunk(conn, header_line) do
      {:ok, conn} -> write_batches(conn, filters)
      {:error, _reason} -> conn
    end
  end

  @doc """
  Enumerates the audit rows matching `filters` as batches (lists of
  `%Auditing.AuditLog{}`), newest first.

  Lazy: a batch query runs only when its batch is consumed, and a short (or
  empty) batch ends the walk without a trailing query. Exposed so tests can
  assert the batching and the cursor directly.
  """
  def batches(filters, opts \\ []) do
    limit = Keyword.get(opts, :batch_rows, batch_size())
    timeout = Keyword.get(opts, :timeout, @export_timeout_ms)

    Stream.resource(
      fn -> :start end,
      fn
        :done ->
          {:halt, :done}

        cursor ->
          rows = fetch_batch(filters, cursor, limit, timeout)

          cond do
            rows == [] -> {:halt, :done}
            length(rows) < limit -> {[rows], :done}
            true -> {[rows], cursor_of(List.last(rows))}
          end
      end,
      fn _state -> :ok end
    )
  end

  @doc "One keyset batch: the filtered query plus the cursor predicate and a LIMIT."
  def fetch_batch(filters, cursor, limit \\ nil, timeout \\ nil) do
    limit = limit || batch_size()
    timeout = timeout || @export_timeout_ms

    filters
    |> Auditing.audit_logs_query()
    |> before(cursor)
    |> limit(^limit)
    |> Repo.all(timeout: timeout)
  end

  # `(inserted_at, id) < (cursor_ts, cursor_id)` with the direction of the
  # ORDER BY (`DESC, DESC`). The explicit `inserted_at <= ts` is implied by the
  # pair but gives the planner a bound on the partition key, so only the
  # partitions at or before the cursor are opened.
  defp before(query, :start), do: query

  defp before(query, {inserted_at, id}) do
    where(
      query,
      [al],
      al.inserted_at <= ^inserted_at and
        (al.inserted_at < ^inserted_at or al.id < ^id)
    )
  end

  defp cursor_of(row), do: {row.inserted_at, row.id}

  defp batch_size do
    case Application.get_env(:tokengate, :audit_export, [])[:batch_size] do
      n when is_integer(n) and n > 0 -> n
      _ -> @batch_rows
    end
  end

  # Each batch is written as it arrives, OUTSIDE any transaction: the chunk to
  # the client never pins a pool connection or an open snapshot.
  defp write_batches(conn, filters) do
    try do
      filters
      |> batches()
      |> Enum.reduce_while(conn, fn batch, acc_conn ->
        case chunk(acc_conn, Enum.map_join(batch, "\n", &row_line/1) <> "\n") do
          {:ok, next_conn} -> {:cont, next_conn}
          {:error, _reason} -> {:halt, acc_conn}
        end
      end)
    rescue
      error ->
        # The status and the first rows are already on the wire: log it loudly
        # instead of pretending the file is whole.
        Logger.error("audit export failed mid-stream: #{inspect(error)}")
        conn
    catch
      kind, reason ->
        Logger.error("audit export failed mid-stream: #{inspect({kind, reason})}")
        conn
    end
  end

  defp parse_filters(params, timezone) do
    params
    |> Map.take(~w(actor_email entity_type action target_label ip q))
    |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
    |> Map.new()
    |> put_from(params["from"], timezone)
    |> put_to(params["to"], timezone)
  end

  defp put_from(filters, value, timezone) do
    with v when v not in [nil, ""] <- value,
         %DateTime{} = dt <- TimezoneHelper.parse_local_date(v, timezone, :start_of_day) do
      Map.put(filters, :from, dt)
    else
      _ -> filters
    end
  end

  defp put_to(filters, value, timezone) do
    with v when v not in [nil, ""] <- value,
         {:ok, date} <- Date.from_iso8601(v),
         %DateTime{} = dt <-
           TimezoneHelper.local_time_to_utc(Date.add(date, 1), ~T[00:00:00], timezone) do
      Map.put(filters, :to, dt)
    else
      _ -> filters
    end
  end

  defp row_line(log) do
    [
      to_iso(log.inserted_at),
      log.actor_email,
      log.actor_role,
      log.acting_as_email,
      log.action,
      log.entity_type,
      log.entity_id,
      log.target_label,
      log.origin,
      log.ip,
      log.user_agent,
      encode_changes(log.changes)
    ]
    |> Enum.map_join(",", &escape/1)
  end

  defp to_iso(nil), do: nil
  defp to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  defp encode_changes(changes) when changes in [nil, %{}], do: nil
  defp encode_changes(changes), do: Jason.encode!(changes)

  # El escape vive en `TokengateWeb.CSV` (una sola implementación compartida con
  # el export de stats). Antes esta copia solo citaba comas y comillas: los
  # campos que manda el cliente (`user_agent`, `origin`, `target_label`) podían
  # empezar con `=` y el spreadsheet los evaluaba al abrir el archivo.
  defp escape(value), do: TokengateWeb.CSV.escape(value)
end
