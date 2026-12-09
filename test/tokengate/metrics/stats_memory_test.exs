defmodule Tokengate.Metrics.StatsMemoryTest do
  @moduledoc """
  The sort budget handed to the heavy Stats reads: it must be a value Postgres
  accepts, it must be asked for per transaction (`SET LOCAL`), and it must never
  reach the connection as unvalidated SQL.
  """

  # DataCase: `with_sort_budget/1` opens a transaction, so these examples need
  # the sandbox connection the rest of the suite owns.
  use Tokengate.DataCase, async: false

  alias Tokengate.Metrics.StatsMemory

  setup do
    previous = Application.get_env(:tokengate, :stats_work_mem)
    on_exit(fn -> restore(previous) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(:tokengate, :stats_work_mem)
  defp restore(value), do: Application.put_env(:tokengate, :stats_work_mem, value)

  describe "budget/0" do
    test "defaults to 64MB when unset" do
      Application.delete_env(:tokengate, :stats_work_mem)

      assert StatsMemory.budget() == "64MB"
    end

    test "accepts a configured size" do
      Application.put_env(:tokengate, :stats_work_mem, "128MB")

      assert StatsMemory.budget() == "128MB"
    end

    test "falls back instead of letting anything reach SET LOCAL as SQL" do
      for bad <- ["128MB'; DROP TABLE request_logs; --", "", "mucho", "12", 128] do
        Application.put_env(:tokengate, :stats_work_mem, bad)

        assert StatsMemory.budget() == "64MB"
      end
    end
  end

  describe "with_sort_budget/1" do
    test "runs the function and returns its result untouched" do
      Application.put_env(:tokengate, :stats_work_mem, "32MB")

      assert StatsMemory.with_sort_budget(fn -> %{rows: [1, 2, 3]} end) == %{rows: [1, 2, 3]}
    end

    test "the budget reaches the query inside and does not leak to the caller" do
      Application.put_env(:tokengate, :stats_work_mem, "32MB")

      inside =
        StatsMemory.with_sort_budget(fn ->
          %{rows: [[value]]} = Tokengate.Repo.query!("SHOW work_mem")
          value
        end)

      %{rows: [[outside]]} = Tokengate.Repo.query!("SHOW work_mem")

      assert inside == "32MB"
      assert outside != "32MB", "SET LOCAL leaked out of the nested transaction"
    end

    test "a caller's raise still restores the outer value" do
      Application.put_env(:tokengate, :stats_work_mem, "32MB")

      assert_raise RuntimeError, "boom", fn ->
        StatsMemory.with_sort_budget(fn -> raise "boom" end)
      end

      %{rows: [[outside]]} = Tokengate.Repo.query!("SHOW work_mem")
      assert outside != "32MB"
    end
  end
end
