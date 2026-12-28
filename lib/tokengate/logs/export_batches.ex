defmodule Tokengate.Logs.ExportBatches do
  @moduledoc """
  Keyset batches for the CSV exports of `request_logs`.

  The exports used to run ONE `Repo.stream/2` cursor inside ONE
  `Repo.transaction/2`, and they wrote to the socket from INSIDE that
  transaction: the pool connection and an `idle in transaction` snapshot stayed
  checked out for as long as the client took to download the file (the budget
  is ten minutes). Two or three concurrent downloads were enough to drain the
  pool shared with `/stats` and with the proxy's inserts.

  This module walks the same query keyset-style instead: every batch is a
  SHORT `Repo.all/2` OUTSIDE any transaction, so the connection goes back to
  the pool between batches and the memory stays bounded to one batch.

  The rows, their columns and their order are the ones
  `Tokengate.Logs.stream_logs_for_export/1` produces — that function still
  builds the query (joins resolved by the database, `ORDER BY inserted_at DESC,
  id DESC`, no preloads), and the cursor is the `{inserted_at, id}` pair its
  `:before` filter already understands (`maybe_before/2`). Only two things are
  added on top of that query:

    * a `LIMIT` — one batch per query;
    * `id` in the `select` — the tiebreak of the keyset, which the plain
      timestamp cannot provide because `inserted_at` is `timestamp(0)` (rows
      sharing a second repeat under a timestamp-only cursor, so a bare
      timestamp would either duplicate or skip them). The extra key is not read
      by any CSV row function, so the file is unaffected.

  A cursor descending on `(inserted_at, id)` can never see a row inserted later
  with a newer timestamp (those sort above the first batch), so the file is the
  same snapshot the single cursor read.
  """

  import Ecto.Query

  alias Tokengate.Logs
  alias Tokengate.Repo

  # Rows per batch. Mirrors the chunk size of the previous `Repo.stream/2`
  # cursor (`max_rows: 500`).
  @batch_rows 500

  # Budget of ONE batch query. The default DBConnection timeout (15s) aborts a
  # cold 30d window halfway through the file; each batch carries the export's
  # own budget instead — the same reasoning as the old cursor's timeout, minus
  # the transaction that held it open between fetches.
  @default_timeout 600_000

  @doc """
  Rows fetched per batch query.
  """
  def batch_rows, do: @batch_rows

  @doc """
  Enumerates the export rows as batches (lists of row maps), newest first.

  `filters` is the same map `Tokengate.Logs.stream_logs_for_export/1` takes;
  the `:before` cursor is managed here and must NOT be passed in.

  Options:

    * `:batch_rows` — rows per batch query (default `#{@batch_rows}`);
    * `:timeout`    — budget of a single batch query (default
      `#{@default_timeout}` ms).

  The enumeration is lazy: a batch query runs only when its batch is consumed,
  and the last (short or empty) batch ends it — no query runs beyond the
  window.
  """
  def batches(filters, opts \\ []) do
    limit = Keyword.get(opts, :batch_rows, @batch_rows)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    Stream.resource(
      fn -> :start end,
      fn
        :done ->
          {:halt, :done}

        cursor ->
          rows = fetch(filters, cursor, limit, timeout)

          cond do
            # Nothing left: the previous batch happened to land exactly on the
            # window boundary. Emitting an empty batch would append a blank
            # line to the CSV.
            rows == [] ->
              {:halt, :done}

            # A short batch is the end of the window: the next query would
            # return nothing, so we do not run it.
            #
            # `Stream.resource/3` emits the ELEMENTS of the list the next
            # function returns, so a batch has to be wrapped in a list: without
            # the wrapper every row would come out as its own "batch" and the
            # caller would map a single row as if it were the whole batch.
            length(rows) < limit ->
              {[rows], :done}

            true ->
              {[rows], cursor_of(List.last(rows))}
          end
      end,
      fn _state -> :ok end
    )
  end

  @doc """
  One batch: the export query with the keyset cursor and a `LIMIT`.

  Exposed for tests and for callers that want a single page.
  """
  def fetch(filters, :start, limit, timeout) do
    filters
    |> Logs.stream_logs_for_export()
    |> batch_query(limit)
    |> Repo.all(timeout: timeout)
  end

  def fetch(filters, {inserted_at, id}, limit, timeout) do
    filters
    |> Map.put(:before, {inserted_at, id})
    |> Logs.stream_logs_for_export()
    |> batch_query(limit)
    |> Repo.all(timeout: timeout)
  end

  defp batch_query(query, limit) do
    query
    |> select_merge([rl], %{id: rl.id})
    |> limit(^limit)
  end

  defp cursor_of(row), do: {Map.fetch!(row, :inserted_at), Map.fetch!(row, :id)}
end
