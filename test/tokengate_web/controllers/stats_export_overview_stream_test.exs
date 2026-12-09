defmodule TokengateWeb.StatsExportOverviewStreamTest do
  @moduledoc """
  The 30d export must not die on one failed part, and the download must start
  before the heavy reads do.

  Two things used to happen on `/stats/export?type=overview&period=30d`:

    * the consumer/requests fan-out collected its results with
      `Map.new(fn {:ok, {k, v}} -> ... end)`. A part that raised inside its task
      arrives as `{:exit, reason}`, which is not that shape: FunctionClauseError
      in the controller, so the whole CSV answered 500/505 instead of the parts
      that worked. The screen had the same crash (fixed in
      `Activity.run_parts/1`); the export never got the fix.
    * the rows were built BEFORE `send_chunked/2`, so the socket said nothing
      for as long as the Overview bundle took: no download in the browser, no
      feedback on the button, and a gateway in front hanging up first.

  The rows are now lazy — the header row is the first thing on the wire — and a
  failing part is logged and left out.
  """

  use TokengateWeb.ConnCase, async: false

  alias Tokengate.Accounts
  alias TokengateWeb.StatsExportController

  defp unique, do: System.unique_integer([:positive])

  defp admin_conn(conn) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "export-stream-#{u}@example.com",
        name: "Export #{u}",
        password: "password-secret-#{u}1",
        global_role: "admin"
      })

    conn
    |> post(~p"/login", %{email: user.email, password: "password-secret-#{u}1"})
    |> recycle()
  end

  describe "run_parts/2" do
    test "a part that raises is left out and the rest survives" do
      parts = [:ok, :boom, :other]

      fun = fn
        :boom -> raise "no such table"
        part -> part
      end

      assert StatsExportController.run_parts(parts, fun) == %{ok: :ok, other: :other}
    end

    test "a part that throws or exits is left out too" do
      fun = fn
        :throw -> throw(:nope)
        :exit -> exit(:nope)
        part -> part
      end

      assert StatsExportController.run_parts([:throw, :exit, :fine], fun) == %{fine: :fine}
    end

    test "all parts failing yields an empty map, not a crash" do
      assert StatsExportController.run_parts([:a, :b], fn _ -> raise "boom" end) == %{}
    end
  end

  describe "overview export" do
    test "30d answers a CSV, and the header is the first line", %{conn: conn} do
      conn = admin_conn(conn)

      response =
        conn
        |> get(~p"/stats/export?type=overview&period=30d")
        |> response(200)

      [header | _rest] = String.split(response, "\n")

      assert header =~ "seccion"
      assert header =~ "costo_usd"
      assert header =~ "cambio_pct"
    end

    test "an unknown type is still a 400 before anything is streamed", %{conn: conn} do
      conn = admin_conn(conn)

      response =
        conn
        |> get(~p"/stats/export?type=not_a_type&period=30d")
        |> response(400)

      assert response =~ "tipo de exportación desconocido"
    end
  end
end
