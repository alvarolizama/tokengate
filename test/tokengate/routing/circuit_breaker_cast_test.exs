defmodule Tokengate.Routing.CircuitBreakerCastTest do
  @moduledoc """
  Tests that `Tokengate.Routing.CircuitBreaker.record_success/2` is a
  fire-and-forget `:gen_statem.cast` and that the breaker's behaviour is
  unchanged by the delivery mechanism.

  The old implementation used `:gen_statem.call/2`, so the request process
  waited for the per-credential breaker process (one process serializing every
  request of that key) even though, in `:closed`, the handler only reset
  counters — a pure round-trip. These tests pin the two properties that matter:

    * the caller never blocks on the breaker (proved by tracing what lands in
      the breaker's mailbox: a `$gen_cast` and no `$gen_call`), and
    * message order between failures (still `call`) and successes (now `cast`)
      from one caller is preserved, so counting, opening and probing behave
      exactly as before.

  No `Process.sleep/1`: synchronization uses `:sys.get_state/1`, which is a
  message from the same caller and therefore ordered after the cast.
  """

  use ExUnit.Case, async: false
  alias Tokengate.Routing.CircuitBreaker

  @threshold 3
  @cooldown_ms 50
  @rate_limit_cooldown_ms 20

  setup do
    prev = Application.get_env(:tokengate, :circuit_breaker)

    Application.put_env(:tokengate, :circuit_breaker,
      cooldown_ms: @cooldown_ms,
      threshold: @threshold,
      rate_limit_cooldown_ms: @rate_limit_cooldown_ms
    )

    on_exit(fn ->
      if prev do
        Application.put_env(:tokengate, :circuit_breaker, prev)
      else
        Application.delete_env(:tokengate, :circuit_breaker)
      end
    end)

    _pid =
      Process.whereis(Tokengate.Routing.CircuitBreakerRegistry) ||
        start_supervised!(
          {Registry, keys: :unique, name: Tokengate.Routing.CircuitBreakerRegistry}
        )

    credential_id = "cred-cast-#{System.unique_integer([:positive])}"

    {:ok, breaker} = start_supervised({CircuitBreaker, credential_id: credential_id})

    _ = :sys.get_state(breaker)
    {:ok, breaker: breaker, credential_id: credential_id}
  end

  describe "record_success/2 is a cast" do
    test "sends a cast and never blocks on the breaker process", %{breaker: breaker} do
      # With the old `:gen_statem.call/2` the caller queued behind every other
      # request of that credential. Trace what actually lands in the breaker's
      # mailbox: it must be a `$gen_cast`, never a `$gen_call`.
      :erlang.trace(breaker, true, [:receive])

      on_exit(fn ->
        # `start_supervised/1` has already stopped the breaker by the time
        # `on_exit/1` runs, and tracing a dead pid raises.
        if Process.alive?(breaker), do: :erlang.trace(breaker, false, [:receive])
      end)

      assert CircuitBreaker.record_success(breaker, epoch: 1) == :ok

      assert_receive {:trace, ^breaker, :receive, {:"$gen_cast", {:record_success, [epoch: 1]}}}

      refute_receive {:trace, _, :receive, {:"$gen_call", _, {:record_success, _}}}

      sync(breaker)
    end

    test "the cast is applied once the breaker processes it", %{breaker: breaker} do
      for _ <- 1..(@threshold - 1) do
        CircuitBreaker.record_failure(breaker, :server_error)
      end

      assert CircuitBreaker.details(breaker).failures == @threshold - 1

      CircuitBreaker.record_success(breaker)
      # `:sys.get_state/1` is sent by this process, so the cast above is
      # already processed: no sleep, no polling.
      sync(breaker)

      assert CircuitBreaker.details(breaker).failures == 0
      assert CircuitBreaker.status(breaker) == :closed
    end
  end

  describe "ordering against record_failure/4 (still a call)" do
    test "failures recorded before a success stay reset", %{breaker: breaker} do
      for _ <- 1..(@threshold - 1) do
        CircuitBreaker.record_failure(breaker, :server_error)
      end

      sync(breaker)
      CircuitBreaker.record_success(breaker)

      # Same caller, same mailbox: the cast is processed before the two calls
      # below, so the breaker resets first and counts from 0 again.
      for _ <- 1..(@threshold - 1) do
        CircuitBreaker.record_failure(breaker, :server_error)
      end

      sync(breaker)
      assert CircuitBreaker.status(breaker) == :closed
      assert CircuitBreaker.details(breaker).failures == @threshold - 1
    end

    test "a :half_open probe success still closes the breaker", %{breaker: breaker} do
      trip_to_open(breaker)
      assert_eventually(fn -> CircuitBreaker.status(breaker) == :half_open end)

      assert {:ok, epoch} = CircuitBreaker.claim_probe(breaker, self())
      CircuitBreaker.record_success(breaker, epoch: epoch)
      sync(breaker)

      assert CircuitBreaker.status(breaker) == :closed
      assert CircuitBreaker.details(breaker).failures == 0
    end

    test "a :half_open probe failure still reopens the breaker", %{breaker: breaker} do
      trip_to_open(breaker)
      assert_eventually(fn -> CircuitBreaker.status(breaker) == :half_open end)

      assert {:ok, epoch} = CircuitBreaker.claim_probe(breaker, self())
      CircuitBreaker.record_failure(breaker, :server_error, "boom", epoch: epoch)
      sync(breaker)

      assert CircuitBreaker.status(breaker) == :open
    end

    test "a stale-epoch success cast is ignored in :half_open", %{breaker: breaker} do
      trip_to_open(breaker)
      assert_eventually(fn -> CircuitBreaker.status(breaker) == :half_open end)

      assert {:ok, epoch} = CircuitBreaker.claim_probe(breaker, self())
      CircuitBreaker.record_success(breaker, epoch: epoch - 1)
      sync(breaker)

      assert CircuitBreaker.status(breaker) == :half_open
      assert CircuitBreaker.details(breaker).probe_in_flight? == true
    end
  end

  ## Helpers ##################################################################

  defp trip_to_open(breaker) do
    for _ <- 1..@threshold do
      CircuitBreaker.record_failure(breaker, :server_error)
    end

    sync(breaker)
    assert CircuitBreaker.status(breaker) == :open
  end

  # Synchronize with the breaker so prior casts have been processed. This is a
  # system message from the calling process, so it is ordered after a cast sent
  # by the same process (AGENTS.md: use :sys.get_state/1, never Process.sleep/1).
  defp sync(breaker) do
    _ = :sys.get_state(breaker)
    :ok
  end

  # Poll a predicate until it returns true, bounded to ~2s. Timeouts (state
  # transitions driven by `state_timeout`) need the gen_statem to be scheduled;
  # this is a receive-based pause, not `Process.sleep/1`.
  defp assert_eventually(predicate, attempts \\ 0)

  defp assert_eventually(_predicate, 400) do
    flunk("assert_eventually: condition never became true after ~2s of polling")
  end

  defp assert_eventually(predicate, attempts) do
    if predicate.() do
      :ok
    else
      receive do
      after
        5 -> :ok
      end

      assert_eventually(predicate, attempts + 1)
    end
  end
end
