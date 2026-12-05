defmodule Tokengate.Routing.BreakerEventTest do
  @moduledoc """
  The durable history of circuit breaker transitions.

  The writer runs in its own process, so the assertions poll the stored row
  instead of sleeping on the writer: the row (or its absence, fenced by a row
  that did land) is the synchronization point.
  """

  use Tokengate.DataCase, async: false

  import ExUnit.CaptureLog

  alias Tokengate.Providers
  alias Tokengate.Repo
  alias Tokengate.Routing.BreakerEvent
  alias Tokengate.Routing.CircuitBreaker

  @minute 60

  setup do
    _ =
      Process.whereis(Tokengate.Routing.CircuitBreakerRegistry) ||
        start_supervised!(
          {Registry, keys: :unique, name: Tokengate.Routing.CircuitBreakerRegistry}
        )

    Application.delete_env(:tokengate, :breaker_event_retry_backoff_ms)
    :ok
  end

  describe "record_transition/1 from the breaker" do
    test "every transition leaves one row with credential, states, reason and time" do
      key = credential_fixture("transitions")
      breaker = start_breaker(key.id, cooldown_ms: 200, max_cooldown_ms: 300)

      # :closed -> :open at the configured threshold.
      CircuitBreaker.record_failure(breaker, :server_error, "upstream said 500")
      CircuitBreaker.record_failure(breaker, :server_error, "upstream said 500")
      assert CircuitBreaker.status(breaker) == :open

      # :open -> :half_open once the cooldown elapses.
      wait_until(fn -> CircuitBreaker.status(breaker) == :half_open end)

      # :half_open -> :open on a failed probe.
      {:ok, _epoch} = CircuitBreaker.claim_probe(breaker, self())
      CircuitBreaker.record_failure(breaker, :timeout, "probe timed out")
      assert CircuitBreaker.status(breaker) == :open

      # :half_open -> :closed when an admin resets it.
      wait_until(fn -> CircuitBreaker.status(breaker) == :half_open end)
      :ok = CircuitBreaker.reset(breaker)
      assert CircuitBreaker.status(breaker) == :closed

      events = wait_for_events(key.id, 4)
      transitions = Enum.map(events, &{&1.previous_state, &1.new_state})

      assert List.first(transitions) == {:closed, :open}
      assert List.last(transitions) == {:half_open, :closed}

      for transition <- [
            {:closed, :open},
            {:open, :half_open},
            {:half_open, :open},
            {:half_open, :closed}
          ] do
        assert transition in transitions
      end

      assert Enum.all?(events, &(&1.credential_id == key.id))
      assert Enum.all?(events, &recent?(&1.inserted_at))

      open_event = Enum.find(events, &(&1.new_state == :open and &1.previous_state == :closed))
      assert open_event.reason =~ "server_error"
      assert open_event.reason =~ "upstream said 500"

      reset_event = List.last(events)
      assert reset_event.reason == "admin_reset"
    end

    test "a :bad_request never counts for the breaker and leaves no row" do
      bad = credential_fixture("bad-request")
      other = credential_fixture("fence")
      breaker = start_breaker(bad.id, threshold: 2)

      for _ <- 1..10 do
        CircuitBreaker.record_failure(breaker, :bad_request, "unknown model")
      end

      assert CircuitBreaker.status(breaker) == :closed

      # The fence: a real transition recorded after the bad requests. Once it
      # lands, any writer spawned by a :bad_request would have landed too.
      {:ok, _pid} =
        BreakerEvent.record_transition(%{
          credential_id: other.id,
          previous_state: :closed,
          new_state: :open,
          reason: :server_error
        })

      assert [_event] = wait_for_events(other.id, 1)

      assert BreakerEvent.list_events([bad.id], from: minutes_ago(now(), 10), to: in_a_minute()) ==
               []
    end

    test "the stored reason is scrubbed and truncated before it is persisted" do
      key = credential_fixture("scrubbed")
      secret = "sk-live-ABC123def456ghi789"
      message = "upstream rejected #{secret} " <> String.duplicate("detail ", 200)

      {:ok, _pid} =
        BreakerEvent.record_transition(%{
          credential_id: key.id,
          previous_state: :closed,
          new_state: :open,
          reason: :server_error,
          error_message: message
        })

      assert [event] = wait_for_events(key.id, 1)

      refute event.reason =~ secret
      refute event.reason =~ "sk-live"
      assert event.reason =~ "[REDACTED]"
      assert event.reason =~ "server_error"
      assert String.length(event.reason) <= 501
    end
  end

  describe "record_transition/1 when the database is unreachable" do
    test "the caller returns at once and the loss is logged with credential and transition" do
      # Shorten the retry budget so the loss is logged quickly.
      Application.put_env(:tokengate, :breaker_event_retry_backoff_ms, [0, 50])
      on_exit(fn -> Application.delete_env(:tokengate, :breaker_event_retry_backoff_ms) end)

      key = credential_fixture("database-down")

      # Deterministic connection-level failure: the table is not there for the
      # duration of the writer's attempts (a real Postgrex error, rolled back
      # with the sandbox).
      unavailable_table()

      log =
        capture_log(fn ->
          {micros, result} =
            :timer.tc(fn ->
              BreakerEvent.record_transition(%{
                credential_id: key.id,
                previous_state: :closed,
                new_state: :open,
                reason: :server_error,
                error_message: "upstream said 500"
              })
            end)

          # The breaker path never waits for the database and never raises.
          assert {:ok, pid} = result
          assert micros < 250_000

          # The writer retried, gave up and exited normally — no crash.
          ref = Process.monitor(pid)
          assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2_000
          assert reason in [:normal, :shutdown] or match?({:shutdown, _}, reason)
        end)

      table_available()

      assert log =~ "breaker event lost"
      assert log =~ key.id
      assert log =~ ":closed"
      assert log =~ ":open"
      assert log =~ "server_error"
    end

    test "an insert that fails is retried and recovered on the next attempt" do
      Application.put_env(:tokengate, :breaker_event_retry_backoff_ms, [0, 300])
      on_exit(fn -> Application.delete_env(:tokengate, :breaker_event_retry_backoff_ms) end)

      key = credential_fixture("retry")
      attempts = :counters.new(1, [])

      insert_fun = fn event ->
        :counters.add(attempts, 1, 1)

        if :counters.get(attempts, 1) == 1 do
          raise DBConnection.ConnectionError, message: "pool unavailable"
        else
          BreakerEvent.create_event(event)
        end
      end

      {:ok, pid} =
        BreakerEvent.record_transition(
          %{
            credential_id: key.id,
            previous_state: :closed,
            new_state: :open,
            reason: :server_error
          },
          insert_fun
        )

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2_000
      assert reason == :normal

      assert :counters.get(attempts, 1) == 2
      assert [event] = wait_for_events(key.id, 1)
      assert event.previous_state == :closed
      assert event.new_state == :open
    end
  end

  describe "list_events/2" do
    test "returns the events of the given credentials inside the window, oldest first" do
      one = credential_fixture("window-one")
      two = credential_fixture("window-two")
      now = DateTime.utc_now()

      for {credential_id, minutes_ago} <- [
            {one.id, 30},
            {one.id, 10},
            {one.id, 90},
            {two.id, 20}
          ] do
        {:ok, _event} =
          BreakerEvent.create_event(%{
            credential_id: credential_id,
            previous_state: :closed,
            new_state: :open,
            reason: :server_error,
            inserted_at: minutes_ago(now, minutes_ago)
          })
      end

      events = BreakerEvent.list_events([one.id, two.id], from: minutes_ago(now, 60), to: now)

      assert Enum.map(events, &{&1.credential_id, &1.inserted_at}) == [
               {one.id, minutes_ago(now, 30)},
               {two.id, minutes_ago(now, 20)},
               {one.id, minutes_ago(now, 10)}
             ]
    end
  end

  ## Helpers #################################################################

  defp start_breaker(credential_id, opts) do
    start_supervised!(
      {CircuitBreaker,
       Keyword.merge(
         [
           credential_id: credential_id,
           threshold: 2,
           cooldown_ms: 100,
           rate_limit_cooldown_ms: 20,
           max_cooldown_ms: 300
         ],
         opts
       )}
    )
  end

  defp credential_fixture(name) do
    unique = System.unique_integer([:positive])

    {:ok, provider} =
      Providers.create_provider(%{
        name: "Breaker event #{name} #{unique}",
        base_url: "https://breaker-event-#{unique}.example.com/v1"
      })

    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: name,
        api_key_encrypted: "***",
        status: "active"
      })

    key
  end

  # The writer is asynchronous: wait on the stored row (the brief's
  # synchronization point) instead of on the process.
  defp wait_for_events(credential_id, count, attempts \\ 200) do
    events =
      BreakerEvent.list_events([credential_id], from: minutes_ago(now(), 60), to: in_a_minute())

    cond do
      length(events) >= count ->
        events

      attempts == 0 ->
        flunk("expected #{count} breaker events for #{credential_id}, got #{length(events)}")

      true ->
        Process.sleep(10)
        wait_for_events(credential_id, count, attempts - 1)
    end
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition was not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)
    end
  end

  defp unavailable_table do
    Repo.query!("ALTER TABLE breaker_events RENAME TO breaker_events_unreachable")
  end

  defp table_available do
    Repo.query!("ALTER TABLE breaker_events_unreachable RENAME TO breaker_events")
  end

  defp recent?(%DateTime{} = inserted_at) do
    DateTime.diff(DateTime.utc_now(), inserted_at) < 60
  end

  defp now, do: DateTime.utc_now()

  defp in_a_minute, do: DateTime.add(now(), @minute, :second)

  defp minutes_ago(%DateTime{} = base, minutes),
    do: DateTime.add(base, -minutes * @minute, :second)
end
