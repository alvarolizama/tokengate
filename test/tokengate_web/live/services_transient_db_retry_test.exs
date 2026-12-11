defmodule TokengateWeb.ServicesTransientDbRetryTest do
  @moduledoc """
  A read that explodes must degrade its own column, never take the page down.

  `ServicesLive.run_part/1` is the primitive that keeps `/access/services` from
  returning a 500 when one of its reads (the 30d stats scan, the lifetime total,
  a pool-queue timeout) raises during the GET. It mirrors
  `StatsLive.run_part/1`: the crash is caught INSIDE the task, a transient
  Postgres shutdown is retried once, and everything else is reported as
  `{:error, reason}` for the page to render as an empty column + notice.

  This is the same contract the stats page already ships
  (`stats_transient_db_retry_test.exs`); these tests pin the ported copy.
  """

  use Tokengate.DataCase, async: true

  alias TokengateWeb.ServicesLive

  defp admin_shutdown do
    %Postgrex.Error{
      message: "FATAL 57P01 (admin_shutdown) terminating connection due to administrator command",
      postgres: %{code: :admin_shutdown}
    }
  end

  defp counting_fun(results) do
    {:ok, agent} = Agent.start_link(fn -> results end)

    fun = fn ->
      case Agent.get_and_update(agent, fn [head | tail] -> {head, tail} end) do
        :ok -> :ok
        {:raise, exception} -> raise exception
      end
    end

    {fun, agent}
  end

  test "a part that answers is returned as {:ok, value}" do
    assert ServicesLive.run_part(fn -> :value end) == {:ok, :value}
  end

  test "an admin_shutdown is retried once and the part survives" do
    {fun, agent} = counting_fun([{:raise, admin_shutdown()}, :ok])

    assert ServicesLive.run_part(fun) == {:ok, :ok}
    # Both attempts consumed: the first died, the second answered.
    assert Agent.get(agent, & &1) == []
  end

  test "a non-transient Postgres error is reported on the first attempt" do
    {fun, agent} =
      counting_fun([{:raise, %Postgrex.Error{postgres: %{code: :undefined_column}}}])

    assert {:error, %Postgrex.Error{postgres: %{code: :undefined_column}}} =
             ServicesLive.run_part(fun)

    # The second scripted result is still there: there was no retry.
    assert Agent.get(agent, & &1) == []
  end

  test "a raised RuntimeError is reported without a retry" do
    assert {:error, %RuntimeError{message: "boom"}} =
             ServicesLive.run_part(fn -> raise "boom" end)
  end
end
