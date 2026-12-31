defmodule TokengateWeb.LoginRateLimitEtsWaveTest do
  @moduledoc """
  ETS ownership of the login rate-limit table (P-OTP 1): the keeper GenServer
  is the only process that creates it, so request processes can never become
  its owner (a table owned by a request dies when that request finishes,
  resetting the login lockout and crashing the keeper's sweep).

  `async: false`: the table is a named singleton shared by the whole VM.
  """

  use ExUnit.Case, async: false

  alias TokengateWeb.Plugs.LoginRateLimit.TableKeeper

  @table :tokengate_login_rate_limit

  setup do
    on_exit(fn -> restore_keeper!() end)
    :ok
  end

  test "concurrent short callers get the table created by the keeper, not by themselves" do
    keeper = Process.whereis(TableKeeper)
    assert is_pid(keeper)

    :ets.delete(@table)
    assert :ets.whereis(@table) == :undefined

    parent = self()
    n = 8
    key = {:account, "wave-#{System.unique_integer([:positive])}"}

    callers =
      for _ <- 1..n do
        spawn(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> :ok
          end

          result = TableKeeper.hit(key, 60_000, 100)
          send(parent, {:result, result})

          receive do
            :stop -> :ok
          end
        end)
      end

    for _ <- 1..n, do: assert_receive({:ready, _pid}, 5_000)
    Enum.each(callers, &send(&1, :go))

    results =
      for _ <- 1..n do
        assert_receive {:result, result}, 5_000
        result
      end

    assert Enum.all?(results, &match?({:allow, _}, &1))
    assert :ets.whereis(@table) != :undefined
    assert :ets.info(@table, :owner) == keeper

    refs = Enum.map(callers, &Process.monitor/1)
    Enum.each(callers, &send(&1, :stop))
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 5_000)

    assert :ets.whereis(@table) != :undefined
    assert :ets.info(@table, :owner) == keeper
    assert {:allow, _} = TableKeeper.hit(key, 60_000, 100)
    TableKeeper.clear(key)
  end

  test "sweep recreates a deleted table and keeps the keeper alive" do
    keeper = Process.whereis(TableKeeper)
    :ets.delete(@table)
    assert :ets.whereis(@table) == :undefined

    send(keeper, :sweep)
    _ = :sys.get_state(keeper)

    assert Process.alive?(keeper)
    assert :ets.whereis(@table) != :undefined
    assert :ets.info(@table, :owner) == keeper

    key = {:account, "wave-sweep-#{System.unique_integer([:positive])}"}
    assert {:allow, 1} = TableKeeper.hit(key, 60_000, 10)
    TableKeeper.clear(key)
    assert :ets.lookup(@table, key) == []
  end

  defp restore_keeper! do
    if :ets.whereis(@table) == :undefined do
      case Process.whereis(TableKeeper) do
        pid when is_pid(pid) -> restart_keeper!(pid)
        _ -> :ok
      end
    end

    :ok
  end

  defp restart_keeper!(old) do
    ref = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old, _reason}, 5_000
    wait_for_table!(old, 200)
  end

  defp wait_for_table!(_old, 0) do
    flunk("login rate limit keeper did not recreate its ETS table in time")
  end

  defp wait_for_table!(old, attempts) do
    new = Process.whereis(TableKeeper)

    if is_pid(new) and new != old and :ets.whereis(@table) != :undefined do
      :ok
    else
      receive do
      after
        5 -> :ok
      end

      wait_for_table!(old, attempts - 1)
    end
  end
end
