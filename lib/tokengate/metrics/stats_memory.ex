defmodule Tokengate.Metrics.StatsMemory do
  @moduledoc """
  Sort/hash budget for the Stats reads.

  The period aggregates (`Activity.Subject.raw_rows/2`, `rollup_rows/2`,
  `StatsQueries.raw_summary/1`) group a wide window by four dimensions. With the
  connection's default `work_mem` (4MB in a stock instance) a 30-day window over
  ~1.2M rows plans as `GroupAggregate` over a sort that does not fit: measured
  two external merge sorts of ~36MB per worker per read, ~103MB of temp files,
  and 953ms of wall time. The same statement at 64MB goes to `HashAggregate`
  with no spill and lands in 369ms — a 61% cut for a flag flip, without touching
  the query.

  ## Why `SET LOCAL` and not the repo or the role

  `work_mem` is per sort/hash OPERATOR, not per connection: a session-level
  value leaks into every proxy statement on that connection (auth, budget
  reservations, log writes) and multiplies by the pool. A `SET LOCAL` inside the
  transaction that runs the read bounds the exposure to the statements that
  actually sort, and the transaction closes it.

  Worst case with `pool_size: 10` is 10 concurrent stats reads holding their own
  budget — that is the number to keep under the instance's RAM headroom, which
  is why the default is 64MB and not 512MB.

  ## Configuration

      config :tokengate, :stats_work_mem, "64MB"

  The value is validated against a `\\d+ (kB|MB|GB)` shape; anything else falls
  back to the default instead of reaching `SET LOCAL` as SQL.
  """

  alias Tokengate.Repo

  @default "64MB"
  @valid ~r/^\d{1,6}(kB|MB|GB)$/

  @doc """
  Runs `fun` inside a transaction whose `work_mem` is the stats budget.

  Everything `fun` returns is returned untouched.

  ## Nested transactions restore the outer value

  `SET LOCAL` is transaction-scoped, and a nested transaction is a SAVEPOINT,
  not a new scope: without putting the previous value back, the budget would
  survive the release of the savepoint and stay elevated for the rest of the
  OUTER transaction — including whatever the caller runs next. So the previous
  value is read first and restored afterwards (also on raise), which makes the
  budget invisible to anyone outside the call.
  """
  @spec with_sort_budget((-> result)) :: result when result: var
  def with_sort_budget(fun) when is_function(fun, 0) do
    case Repo.transaction(fn -> run_with_budget(fun) end, timeout: :infinity) do
      {:ok, result} ->
        result

      {:error, reason} ->
        raise "stats read did not complete inside its sort-budget transaction: #{inspect(reason)}"
    end
  end

  defp run_with_budget(fun) do
    previous = current_work_mem()
    Repo.query!("SET LOCAL work_mem = '#{budget()}'")

    result =
      try do
        fun.()
      catch
        kind, reason ->
          restore_quietly(previous)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    restore_quietly(previous)
    result
  end

  # The server hands this back as e.g. "4MB"; anything else is not restored
  # rather than interpolated into a statement.
  defp current_work_mem do
    %{rows: [[value]]} = Repo.query!("SHOW work_mem")

    if Regex.match?(@valid, value), do: value, else: nil
  end

  defp restore_quietly(nil), do: :ok

  defp restore_quietly(value) do
    Repo.query!("SET LOCAL work_mem = '#{value}'")
    :ok
  rescue
    # The transaction may already be aborted (the caller raised); the caller's
    # own error is the one that must reach the surface.
    _error -> :ok
  end

  @doc "The budget in force, as the string handed to `SET LOCAL`."
  @spec budget() :: String.t()
  def budget do
    case Application.get_env(:tokengate, :stats_work_mem, @default) do
      value when is_binary(value) ->
        if Regex.match?(@valid, value), do: value, else: @default

      _other ->
        @default
    end
  end
end
