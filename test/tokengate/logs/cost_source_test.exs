defmodule Tokengate.Logs.CostSourceTest do
  @moduledoc """
  `request_logs.cost_source` — el vocabulario cerrado de la procedencia y su
  pipeline de escritura.

  El riesgo número uno del contrato vivía aquí: si
  `WriteWorker.attrs_from_args/1` no nombra la llave, el campo se descarta en
  silencio entre los args del job y el changeset, y toda la cadena del proxy
  queda inerte. Estos tests cubren los dos extremos: la columna acepta
  EXACTAMENTE `upstream`, `manual`, `unpriced` y `none` (un quinto valor lo
  rechazan el changeset y el CHECK de la base), y el valor sobrevive el paso
  por el worker — por `perform/1` con la job real y por el fallback síncrono
  que comparte `attrs_from_args/1`.
  """

  # `async: false` a propósito: las filas de hoy caen en `request_logs_default`
  # (la DB de pruebas sólo tiene partición para el 26-07) y los tests de
  # `PartitionWorker` mueven/ATTACH de esa misma tabla. Correr en paralelo al
  # worker de particiones ensancha la ventana de un deadlock que la suite ya
  # traía (DDL de particiones vs INSERTs que nacen en el default).
  use Tokengate.DataCase, async: false
  use Oban.Testing, repo: Tokengate.Repo

  import ExUnit.CaptureLog

  alias Tokengate.Accounts
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Logs.WriteWorker
  alias Tokengate.Repo

  @values ~w(upstream manual unpriced none)

  describe "columna — vocabulario cerrado" do
    test "cada uno de los cuatro valores se inserta" do
      member = group_member_fixture()

      for value <- @values do
        args = log_args(member) |> Map.put("cost_source", value)

        assert :ok =
                 WriteWorker.enqueue(WriteWorker.new(args), context(), fn _ ->
                   {:error, :forced}
                 end)

        [row] = Repo.all(from rl in RequestLog, where: rl.group_member_id == ^member.id)

        assert row.cost_source == value

        Repo.delete!(row)
      end
    end

    test "un quinto valor lo rechaza el changeset" do
      changeset =
        RequestLog.changeset(
          %RequestLog{},
          base_atom_attrs() |> Map.put(:cost_source, "estimated")
        )

      refute changeset.valid?

      assert [{"is invalid", [validation: :inclusion, enum: enum]}] =
               Enum.reverse(Keyword.get_values(changeset.errors, :cost_source))

      assert enum == @values
    end

    test "un quinto valor lo rechaza el CHECK de la base (la última línea de defensa)" do
      member = group_member_fixture()

      # `insert_all` se salta el changeset a propósito: si la columna y su
      # CHECK existen y el vocabulario está cerrado, Postgres rechaza la fila.
      assert_raise Postgrex.Error, fn ->
        Repo.insert_all(RequestLog, [
          %{
            subject_type: "user",
            group_member_id: member.id,
            user_id: member.user_id,
            model_requested: "deepseek-chat",
            cost_source: "estimated",
            inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
          }
        ])
      end
    end

    test "una fila sin la columna queda en NULL (el histórico no se re-etiqueta)" do
      member = group_member_fixture()
      args = log_args(member)

      assert :ok =
               WriteWorker.enqueue(WriteWorker.new(args), context(), fn _ -> {:error, :forced} end)

      [row] = Repo.all(from rl in RequestLog, where: rl.group_member_id == ^member.id)

      assert row.cost_source == nil
    end
  end

  describe "pipeline de escritura — WriteWorker no descarta cost_source" do
    test "perform/1 escribe la fila con la procedencia que traen los args" do
      member = group_member_fixture()
      args = log_args(member) |> Map.put("cost_source", "upstream")

      assert :ok = perform_job(WriteWorker, args)

      assert [%{cost_source: "upstream", oban_job_id: job_id} = row] =
               Repo.all(from rl in RequestLog, where: rl.group_member_id == ^member.id)

      assert is_integer(job_id)
      assert Decimal.equal?(row.provider_cost_usd, Decimal.new("0.000150"))
    end

    test "el fallback síncrono (mismos args, mismo attrs_from_args) conserva la procedencia" do
      member = group_member_fixture()
      args = log_args(member) |> Map.put("cost_source", "unpriced")
      failing = fn _job -> {:error, :pool_saturated} end

      capture_log(fn ->
        assert :ok = WriteWorker.enqueue(WriteWorker.new(args), context(), failing)
      end)

      [row] = Repo.all(from rl in RequestLog, where: rl.group_member_id == ^member.id)

      assert row.cost_source == "unpriced"
      assert row.oban_job_id == nil
    end
  end

  # `attrs_from_args/1` es defp: el camino público que la ejercita es la
  # ejecución de la job Oban (`perform_job`) y el fallback de `enqueue/3` con
  # un inserter que falla — ambos leen el MISMO mapa de átomos.
  defp context do
    %{
      model_id: nil,
      provider_id: nil,
      status: 200,
      error_reason: nil
    }
  end

  # Los cambios mínimos que `RequestLog.changeset/2` necesita además del campo
  # probado (`@required` + un sujeto válido).
  defp base_atom_attrs do
    %{
      subject_type: "user",
      group_member_id: Ecto.UUID.generate(),
      model_requested: "deepseek-chat",
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }
  end

  defp log_args(member) do
    %{
      "group_member_id" => member.id,
      "user_id" => member.user_id,
      "subject_type" => "user",
      "model_requested" => "deepseek-chat",
      "agent_type" => "cli",
      "status_code" => 200,
      "prompt_tokens" => 120,
      "completion_tokens" => 40,
      "cache_read_tokens" => 0,
      "cache_creation_tokens" => 0,
      "provider_cost_usd" => "0.000150",
      "latency_ms" => 320,
      "streaming" => false,
      "cache_hit" => true,
      "request_type" => "chat",
      "inserted_at" => "2026-12-07T15:00:00Z"
    }
  end

  defp group_member_fixture do
    {:ok, group} =
      Accounts.create_group(%{name: "CostSource #{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "costsource#{System.unique_integer([:positive])}@example.com",
        "name" => "Cost Source User",
        "password" => "ValidPassword123"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

    member
  end
end
