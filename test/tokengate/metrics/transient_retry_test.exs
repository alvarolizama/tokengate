defmodule Tokengate.Metrics.TransientRetryTest do
  use ExUnit.Case, async: true

  alias Tokengate.Metrics.TransientRetry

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

  defp attempts(agent), do: Agent.get(agent, fn state -> state end)

  test "retries once on pg_code 57P01/57P03 and admin_shutdown atom" do
    for error <- [
          %Postgrex.Error{postgres: %{pg_code: "57P01"}},
          %Postgrex.Error{postgres: %{pg_code: "57P03"}},
          %Postgrex.Error{postgres: %{code: :admin_shutdown}},
          %DBConnection.ConnectionError{reason: :connection_failure, message: "closed"}
        ] do
      {fun, agent} = counting_fun([{:raise, error}, :ok])

      assert TransientRetry.run(fun, backoff_ms: 0) == {:ok, :ok}
      assert attempts(agent) == []
    end
  end

  test "does not retry statement timeouts, runtime errors or queue timeouts" do
    for error <- [
          %Postgrex.Error{postgres: %{pg_code: "57014", code: :query_canceled}},
          %RuntimeError{message: "boom"},
          %DBConnection.ConnectionError{reason: :queue_timeout, message: "queue timeout"}
        ] do
      {fun, agent} = counting_fun([{:raise, error}, :ok])

      assert {:error, ^error} = TransientRetry.run(fun, backoff_ms: 0)
      assert length(attempts(agent)) == 1
    end
  end

  test "stops after two attempts when the transient error persists" do
    error = %Postgrex.Error{postgres: %{pg_code: "57P01"}}
    {fun, agent} = counting_fun([{:raise, error}, {:raise, error}, :ok])

    assert {:error, ^error} = TransientRetry.run(fun, backoff_ms: 0)
    assert length(attempts(agent)) == 1
  end

  test "keeps the catch contract for throw/exit" do
    assert TransientRetry.run(fn -> throw(:nope) end, backoff_ms: 0) == {:error, {:throw, :nope}}
  end
end
