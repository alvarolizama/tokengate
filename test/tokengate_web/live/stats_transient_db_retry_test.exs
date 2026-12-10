defmodule TokengateWeb.StatsTransientDbRetryTest do
  @moduledoc """
  A connection killed by the database administrator is retried once, not reported.

  Production showed the banner with `FATAL 57P01 (admin_shutdown) terminating
  connection due to administrator command`: the AlloyDB instance restarting
  (maintenance, failover, a manual restart). The query never ran, so the part
  failing is an infrastructure event, not a broken read — and the page should
  survive it instead of painting "could not load this period" until someone
  clicks Retry.

  Only the transient codes are retried; a real error (`undefined_column`,
  a raised RuntimeError) is reported on the first attempt, because retrying it
  just doubles the cost of a failure that will not change.
  """

  use Tokengate.DataCase, async: true

  alias TokengateWeb.StatsLive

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

  test "an admin_shutdown is retried once and the part survives" do
    {fun, agent} = counting_fun([{:raise, admin_shutdown()}, :ok])

    assert StatsLive.run_part(fun) == {:ok, :ok}
    # Both attempts consumed: the first died, the second answered.
    assert Agent.get(agent, & &1) == []
  end

  test "a non-transient Postgres error is reported on the first attempt" do
    {fun, agent} =
      counting_fun([{:raise, %Postgrex.Error{postgres: %{code: :undefined_column}}}])

    assert {:error, %Postgrex.Error{postgres: %{code: :undefined_column}}} =
             StatsLive.run_part(fun)

    # The second scripted result is still there: there was no retry.
    assert Agent.get(agent, & &1) == []
  end

  test "a raised RuntimeError is still reported without a retry" do
    assert {:error, %RuntimeError{message: "boom"}} =
             StatsLive.run_part(fn -> raise "boom" end)
  end
end
