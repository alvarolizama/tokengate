defmodule Tokengate.Routing.CacheSweepTest do
  @moduledoc """
  The routing cache expires entries lazily on read; its owner also sweeps so a
  key that is never read again (a member who left, a deleted model) does not
  hold its value forever.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Routing.Cache

  @table :tokengate_routing_cache

  test "the sweep drops expired entries and keeps live ones" do
    now = System.monotonic_time(:millisecond)
    unique = System.unique_integer([:positive])
    expired = {:accessible_models, "sweep-expired-#{unique}", nil}
    live = {:accessible_models, "sweep-live-#{unique}", nil}

    :ets.insert(@table, {expired, [:stale], now - 1})
    :ets.insert(@table, {live, [:fresh], now + 60_000})

    # The owner sweeps on its own timer once a minute: poke it directly.
    send(Cache, :sweep)
    _ = :sys.get_state(Cache)

    assert :ets.lookup(@table, expired) == []
    assert [{^live, [:fresh], _deadline}] = :ets.lookup(@table, live)
  end
end
