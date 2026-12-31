defmodule Tokengate.Logs.WriteBufferTest do
  @moduledoc """
  El buffer batcheado de `request_logs`: el contrato que el pipeline tenía con
  un job de Oban por request y que ahora sostiene el lote.

  Lo que se pinea aquí es lo que el batch podría romper en silencio:

    * cada fila se escribe UNA vez, con sus tokens, costo y partición;
    * el feed en vivo recibe un `{:new_log, _}` por fila, con el mismo shape
      que armaba el worker (`group_member.user.email`, `provider.name`, …);
    * el fan-out de webhooks sigue saliendo (un job por destino y fila).

  El modo buffer está apagado en tests (`flush_ms: 0`), así que estas pruebas
  ejercitan `write_batch/1` en el proceso llamador — el mismo código que corre
  el flusher en producción.
  """

  # `async: false` a propósito: el bloque de "modo buffer" cambia config GLOBAL
  # (`flush_ms`) y el WriteBuffer es un proceso global — dos módulos async
  # verían el staging del otro.
  use Tokengate.DataCase, async: false
  use Oban.Testing, repo: Tokengate.Repo

  import Ecto.Query, only: [from: 2]

  alias Tokengate.Accounts
  alias Tokengate.Logs.{RequestLog, WriteBuffer}
  alias Tokengate.Observability
  alias Tokengate.Observability.WebhookWorker

  describe "lote" do
    test "escribe todas las filas del lote y emite un evento de feed por fila" do
      member = member_fixture()
      Phoenix.PubSub.subscribe(Tokengate.PubSub, "logs:new")

      args = for i <- 1..3, do: log_args(member, Ecto.UUID.generate(), "batch-#{i}")

      Enum.each(args, fn a -> assert :ok = WriteBuffer.push(a, context()) end)

      rows = Repo.all(from r in RequestLog, where: r.group_member_id == ^member.id)
      assert length(rows) == 3
      assert Enum.all?(rows, &(&1.prompt_tokens == 120))

      for _ <- 1..3 do
        assert_receive {:new_log, log}
        # El shape del feed: la identidad resuelta en lote, no un NotLoaded.
        assert log.group_member.user.email == member.user.email
        assert log.group_member.group.name == member.group.name
      end
    end

    test "la misma fila dos veces (mismo id) entra una sola vez" do
      member = member_fixture()
      args = log_args(member, Ecto.UUID.generate(), "dup")

      assert :ok = WriteBuffer.push(args, context())
      assert :ok = WriteBuffer.push(args, context())

      assert length(Repo.all(from r in RequestLog, where: r.group_member_id == ^member.id)) == 1
    end

    test "con un destino habilitado encola el webhook de cada fila" do
      member = member_fixture()

      {:ok, destination} =
        Observability.create_destination(%{
          name: "buffer-test",
          type: "otlp_webhook",
          url: "https://example.com/v1/hook",
          enabled: true
        })

      args = for i <- 1..2, do: log_args(member, Ecto.UUID.generate(), "hook-#{i}")
      Enum.each(args, fn a -> assert :ok = WriteBuffer.push(a, context()) end)

      jobs = all_enqueued(worker: WebhookWorker)
      assert jobs != []

      assert Enum.all?(jobs, fn job ->
               job.args["destination_id"] == destination.id and
                 length(job.args["request_log_ids"]) == 1
             end)
    end
  end

  describe "modo buffer (staging en ETS + flusher)" do
    # El modo buffer está apagado en la config de tests, así que este es el
    # único lugar donde se ejercitan el staging y el vaciado reales. El flusher
    # es un GenServer: se le presta la conexión del sandbox con `allow/3`.
    setup do
      previous = Application.get_env(:tokengate, :log_write_buffer)

      Application.put_env(:tokengate, :log_write_buffer,
        # Tick largo y lote grande a propósito: el único vaciado del test es el
        # `flush_now/0` explícito, así la aserción "nada escrito todavía" no
        # compite con el flusher.
        flush_ms: 5_000,
        max_batch: 500,
        max_retries: 3
      )

      flusher = Process.whereis(WriteBuffer)
      assert flusher, "WriteBuffer debe estar en el árbol de supervisión"
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), flusher)

      on_exit(fn ->
        WriteBuffer.flush_now()
        Application.put_env(:tokengate, :log_write_buffer, previous)
      end)

      :ok
    end

    test "acumula en ETS y el vaciado escribe el lote completo" do
      member = member_fixture()
      args = for i <- 1..5, do: log_args(member, Ecto.UUID.generate(), "buffered-#{i}")

      Enum.each(args, fn a -> assert :ok = WriteBuffer.push(a, context()) end)

      # Nada escrito todavía: la fila vive en ETS, no en Postgres.
      assert Repo.aggregate(from(r in RequestLog, where: r.group_member_id == ^member.id), :count) ==
               0

      WriteBuffer.flush_now()
      # `flush_now` es asíncrono: se espera a que el flusher procese el mensaje.
      _ = :sys.get_state(WriteBuffer)

      assert Repo.aggregate(from(r in RequestLog, where: r.group_member_id == ^member.id), :count) ==
               5

      assert WriteBuffer.pending() == 0
    end
  end

  describe "buffer cap and flush timer (P-OTP 3 / OTP-10)" do
    setup do
      previous = Application.get_env(:tokengate, :log_write_buffer)

      Application.put_env(:tokengate, :log_write_buffer,
        flush_ms: 5_000,
        max_batch: 500,
        max_retries: 3,
        max_buffered_rows: 200
      )

      flusher = Process.whereis(WriteBuffer)
      assert flusher
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), flusher)

      # Start from an empty buffer so the cap arithmetic is deterministic.
      WriteBuffer.flush_now()
      _ = :sys.get_state(WriteBuffer)
      assert WriteBuffer.pending() == 0

      on_exit(fn ->
        WriteBuffer.flush_now()
        _ = :sys.get_state(WriteBuffer)
        Application.put_env(:tokengate, :log_write_buffer, previous)
      end)

      :ok
    end

    test "drops rows above max_buffered_rows without raising, counts and telemetries them" do
      member = member_fixture()
      args = for i <- 1..500, do: log_args(member, Ecto.UUID.generate(), "cap-#{i}")
      before = WriteBuffer.dropped_count()
      test_pid = self()

      :telemetry.attach(
        "ws4-buffer-full",
        [:tokengate, :logs, :write_buffer],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:buffer_dropped, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("ws4-buffer-full") end)

      Enum.each(args, fn a ->
        assert :ok = WriteBuffer.push(a, context())
        assert WriteBuffer.pending() <= 200
      end)

      assert WriteBuffer.pending() == 200
      assert WriteBuffer.dropped_count() - before == 300

      assert_receive {:buffer_dropped, %{dropped: dropped}, %{reason: :buffer_full}}
      assert dropped >= 1
    end

    test "flush_now does not multiply the periodic flush timer" do
      pid = Process.whereis(WriteBuffer)

      # Arm the periodic tick under the current config (the test env boots with
      # flush_ms: 0, where no timer is ever scheduled).
      send(pid, :flush)
      _ = :sys.get_state(WriteBuffer)

      ref_before = :sys.get_state(WriteBuffer).timer_ref
      assert is_reference(ref_before)

      for _ <- 1..5, do: WriteBuffer.flush_now()
      _ = :sys.get_state(WriteBuffer)

      state = :sys.get_state(WriteBuffer)
      assert state.timer_ref == ref_before
      assert Process.read_timer(ref_before) > 0
      assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)

      # Leave no stale timer behind for the next file.
      Process.cancel_timer(ref_before)
    end
  end

  defp context do
    %{model_id: "00000000-0000-0000-0000-000000000001", provider_id: nil, status: 200}
  end

  defp log_args(member, id, model_requested) do
    %{
      "id" => id,
      "group_member_id" => member.id,
      "user_id" => member.user_id,
      "subject_type" => "user",
      "model_requested" => model_requested,
      "agent_type" => "cli",
      "status_code" => 200,
      "prompt_tokens" => 120,
      "completion_tokens" => 40,
      "provider_cost_usd" => "0.000150",
      "latency_ms" => 320,
      "streaming" => false,
      "request_type" => "chat",
      "inserted_at" => "2026-11-13T03:00:00Z"
    }
  end

  defp member_fixture do
    suffix = System.unique_integer([:positive])
    {:ok, group} = Accounts.create_group(%{name: "Buffer #{suffix}"})

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "buffer#{suffix}@example.com",
        "name" => "Buffer User",
        "password" => "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})
    Repo.preload(member, [:user, :group])
  end
end
