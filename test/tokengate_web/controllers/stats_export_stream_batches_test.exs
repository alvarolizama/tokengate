defmodule TokengateWeb.StatsExportStreamBatchesTest do
  @moduledoc """
  The log/error CSV exports must not hold a transaction (nor a pool
  connection) for the whole download.

  They used to run ONE `Repo.stream/2` cursor inside ONE `Repo.transaction/2`
  and write to the socket from inside it, so the connection and an
  `idle in transaction` snapshot stayed checked out for as long as the client
  took to receive the file. They now walk the same query in keyset batches
  (`Tokengate.Logs.ExportBatches`).

  What must NOT move: the rows, their columns and their order (the CSV is
  byte-for-byte the one the single cursor produced). These tests pin that with
  the two cases a keyset cursor can get wrong — rows sharing a `timestamp(0)`
  second, and a window that ends exactly on a batch boundary.
  """

  use TokengateWeb.ConnCase, async: false

  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Logs.ExportBatches
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Repo

  defp unique, do: System.unique_integer([:positive])

  defp member_scope do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "Batch Group #{u}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "batch-#{u}@example.com",
        name: "Batch #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})

    %{user: user, password: "password-secret-#{u}1", member: member}
  end

  defp admin_conn(conn) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "batch-admin-#{u}@example.com",
        name: "Batch Admin #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    conn
    |> post(~p"/login", %{email: user.email, password: "password-secret-#{u}1"})
    |> recycle()
  end

  # One row per timestamp passed in (duplicates mean rows sharing a second).
  defp insert_rows(member, timestamps) do
    rows =
      for at <- timestamps do
        %{
          id: Ecto.UUID.generate(),
          inserted_at: at,
          group_member_id: member.id,
          model_requested: "gpt-4o",
          agent_type: "api",
          status_code: 200,
          prompt_tokens: 1,
          completion_tokens: 1,
          latency_ms: 1,
          streaming: false,
          think: false
        }
      end

    {count, _} = Repo.insert_all(RequestLog, rows)
    count
  end

  defp filters_for(member, from, to) do
    %{group_member_ids: [member.id], from: from, to: to}
  end

  # The window as ONE query: the reference order the batches must reproduce.
  defp ordered_ids(filters) do
    filters
    |> Logs.stream_logs_for_export()
    |> select_merge([rl], %{id: rl.id})
    |> Repo.all()
    |> Enum.map(& &1.id)
  end

  defp batched_ids(filters, batch_rows) do
    filters
    |> ExportBatches.batches(batch_rows: batch_rows)
    |> Enum.flat_map(fn batch -> Enum.map(batch, & &1.id) end)
  end

  defp window_base,
    do: DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)

  describe "ExportBatches.batches/2" do
    test "walks more rows than one batch, in the cursor order, with no repeats or skips" do
      %{member: member} = member_scope()
      base = window_base()

      timestamps = for i <- 1..1_100, do: DateTime.add(base, i, :second)
      assert insert_rows(member, timestamps) == 1_100

      filters = filters_for(member, base, DateTime.add(base, 2_000, :second))

      ids = batched_ids(filters, 500)

      assert length(ids) == 1_100
      assert ids == ordered_ids(filters)
    end

    test "rows sharing a timestamp(0) second are neither skipped nor repeated" do
      %{member: member} = member_scope()
      base = window_base()

      # Seven rows pinned to the SAME second: a timestamp-only cursor would
      # either repeat or drop them.
      assert insert_rows(member, List.duplicate(base, 7)) == 7

      filters = filters_for(member, base, DateTime.add(base, 60, :second))

      ids = batched_ids(filters, 2)

      assert length(ids) == 7
      assert Enum.uniq(ids) |> length() == 7
      assert ids == ordered_ids(filters)
    end

    test "a window that ends exactly on a batch boundary emits no empty batch" do
      %{member: member} = member_scope()
      base = window_base()

      timestamps = for i <- 1..4, do: DateTime.add(base, i, :second)
      assert insert_rows(member, timestamps) == 4

      filters = filters_for(member, base, DateTime.add(base, 60, :second))

      batches = ExportBatches.batches(filters, batch_rows: 2) |> Enum.to_list()

      assert Enum.map(batches, &length/1) == [2, 2]
      assert batched_ids(filters, 2) == ordered_ids(filters)
    end
  end

  describe "logs export over a multi-batch window" do
    test "ships every row of the window in several batch queries, newest first", %{conn: conn} do
      %{member: member} = member_scope()
      base = window_base()

      timestamps = for i <- 1..1_100, do: DateTime.add(base, i, :second)
      assert insert_rows(member, timestamps) == 1_100

      conn = admin_conn(conn)

      hooked = :counters.new(1, [:atomics])
      :counters.put(hooked, 1, 0)
      handler_id = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler_id,
        [:tokengate, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:source] == "request_logs", do: :counters.add(hooked, 1, 1)
        end,
        nil
      )

      body =
        try do
          # Scoped to THIS test's group: an admin export covers every member,
          # and `request_logs` may already carry rows from outside this test,
          # so the exact count below needs a scope nothing else can write into.
          conn
          |> get(~p"/stats/export?type=logs&period=30d&group_id=#{member.group_id}")
          |> response(200)
        after
          :telemetry.detach(handler_id)
        end

      data_rows = body |> String.split("\n") |> Enum.drop(1) |> Enum.reject(&(&1 == ""))

      # Every row of the window is in the file — the keyset walk does not drop
      # the tail and does not repeat a row.
      assert length(data_rows) == 1_100

      # And it was read in batches, not by one long-lived cursor: more than one
      # `request_logs` query for the same download.
      assert :counters.get(hooked, 1) >= 2

      # Newest first: the window was inserted oldest → newest.
      assert Enum.at(data_rows, 0) =~
               Calendar.strftime(
                 DateTime.add(base, 1_100, :second),
                 "%Y-%m-%d %H:%M:%S"
               )

      assert Enum.at(data_rows, -1) =~
               Calendar.strftime(
                 DateTime.add(base, 1, :second),
                 "%Y-%m-%d %H:%M:%S"
               )
    end
  end
end
