defmodule Tokengate.Limits.TokenBudgetTest do
  @moduledoc """
  Contador diario de consumo por oferta upstream.

  Los tests corren en serie (`async: false`) porque la tabla ETS es un singleton
  global del nodo y uno de los casos la borra a propósito para probar el
  fail-open. Cada caso usa su propio `provider_model_id`, así que el estado de
  un test no se cruza con el de otro.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.{Accounts, Logs}
  alias Tokengate.Limits.TokenBudget

  @table :tokengate_token_budgets

  @tokens_limit %{unit: :tokens, amount: 1_000}
  @usd_limit %{unit: :usd, amount: Decimal.new("1.00")}

  setup do
    Tokengate.Logs.PartitionWorker.ensure_partition(Date.utc_today())
    :ok
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp offer_id, do: Ecto.UUID.generate()

  defp group_member! do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      Accounts.create_group(%{
        "name" => "Group #{unique}",
        "monthly_budget_per_user_usd" => "100.00",
        "default_concurrency_limit" => 10,
        "default_rpm_limit" => 120
      })

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "budget#{unique}@example.com",
        "name" => "Budget User",
        "password" => "ValidPassword123"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

    member
  end

  # Una fila de `request_logs` es la verdad durable del consumo: el contador la
  # lee cuando siembra.
  defp log!(provider_model_id, attrs) do
    member = group_member!()

    attrs =
      Map.merge(
        %{
          group_member_id: member.id,
          subject_type: "user",
          model_requested: "gpt-4o-mini",
          status_code: 200,
          provider_model_id: provider_model_id,
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
        },
        attrs
      )

    {:ok, log} = Logs.log_request(attrs)
    log
  end

  defp stale!(provider_model_id, unit, consumed_micro) do
    yesterday = Date.add(Date.utc_today(), -1)
    :ets.insert(@table, {{provider_model_id, unit}, consumed_micro, yesterday, nil})
  end

  describe "cap set mid-day (P13)" do
    test "counts only from the moment the cap was saved, not the whole day" do
      offer = offer_id()
      since = DateTime.utc_now() |> DateTime.truncate(:second)
      limit = %{unit: :tokens, amount: 1_000, since: since}

      # Consumo de hoy ANTES de que el tope existiera: no puede contar contra
      # él, o topar una oferta con 4M ya quemados la bloquearía al instante.
      log!(offer, %{
        prompt_tokens: 5_000,
        completion_tokens: 0,
        inserted_at: DateTime.add(since, -60, :second)
      })

      # El arranque manda: la siembra desde la base no ve ese consumo.
      assert TokenBudget.load_from_db(offer, :tokens, since) == 0

      status = TokenBudget.status(offer, limit)
      assert status.used == 0
      refute status.exhausted?

      # Lo que llega después del arranque sí cuenta: se reserva y se liquida
      # como en el camino real.
      assert {:ok, hold} = TokenBudget.reserve(offer, limit, 900)
      :ok = TokenBudget.settle(hold, 900)

      status = TokenBudget.status(offer, limit)
      assert status.used == 900
      refute status.exhausted?

      # El gate rechaza cuando el contador YA está en el techo antes de la
      # request (un hold mayor al remanente pasa a propósito: lo corrige el
      # settle). Se llena hasta el tope y ahí sí se niega.
      assert {:ok, hold} = TokenBudget.reserve(offer, limit, 100)
      :ok = TokenBudget.settle(hold, 100)

      status = TokenBudget.status(offer, limit)
      assert status.used == 1_000
      assert status.exhausted?
      assert {:error, :exhausted} = TokenBudget.reserve(offer, limit, 1)
    end

    test "without a start stamp the whole UTC day counts (old behaviour)" do
      offer = offer_id()

      log!(offer, %{prompt_tokens: 5_000, completion_tokens: 0})

      assert TokenBudget.used_today(offer, :tokens) == 5_000

      assert {:error, :exhausted} =
               TokenBudget.reserve(offer, %{unit: :tokens, amount: 1_000}, 10)
    end
  end

  # ---------------------------------------------------------------------------
  # P5 — tokens: prompt + cache_creation + completion, sin doble conteo
  # ---------------------------------------------------------------------------

  describe "tokens (P5)" do
    test "sums prompt + cache_creation + completion and never adds cache_read again" do
      offer = offer_id()

      log!(offer, %{
        prompt_tokens: 1_000,
        cache_read_tokens: 800,
        cache_creation_tokens: 200,
        completion_tokens: 50
      })

      # 1000 + 200 + 50. El cache leído (800) YA vive dentro de prompt_tokens:
      # sumarlo otra vez daría 2_050, que es el error que este test congela.
      assert TokenBudget.used_today(offer, :tokens) == 1_250
    end

    test "sums across every row of the day" do
      offer = offer_id()

      log!(offer, %{prompt_tokens: 100, cache_creation_tokens: 10, completion_tokens: 1})
      log!(offer, %{prompt_tokens: 200, cache_creation_tokens: 20, completion_tokens: 2})

      assert TokenBudget.used_today(offer, :tokens) == 333
    end

    test "ignores rows from another offer, even on the same day" do
      mine = offer_id()
      other = offer_id()

      log!(mine, %{prompt_tokens: 100, completion_tokens: 1})
      log!(other, %{prompt_tokens: 9_000, completion_tokens: 1})

      assert TokenBudget.used_today(mine, :tokens) == 101
      assert TokenBudget.used_today(other, :tokens) == 9_001
    end

    test "ignores rows from a previous day" do
      offer = offer_id()
      member = group_member!()

      {:ok, _old} =
        Logs.log_request(%{
          group_member_id: member.id,
          subject_type: "user",
          model_requested: "gpt-4o-mini",
          status_code: 200,
          provider_model_id: offer,
          prompt_tokens: 5_000,
          completion_tokens: 0,
          inserted_at:
            DateTime.utc_now()
            |> DateTime.add(-2, :day)
            |> DateTime.truncate(:second)
        })

      assert TokenBudget.used_today(offer, :tokens) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # P3 — un solo contador por oferta, sin importar cuántas rutas la monten
  # ---------------------------------------------------------------------------

  describe "one counter per offer (P3)" do
    test "two routes mounting the same offer share the same counter" do
      offer = offer_id()

      # Ruta global y ruta exclusiva de un servicio: la misma fila de oferta.
      route_a = TokenBudget.reserve(offer, @tokens_limit, 300)
      route_b = TokenBudget.reserve(offer, @tokens_limit, 200)

      assert {:ok, hold_a} = route_a
      assert {:ok, hold_b} = route_b
      assert TokenBudget.used_today(offer, :tokens) == 500

      :ok = TokenBudget.settle(hold_a, 350)
      :ok = TokenBudget.settle(hold_b, 200)

      assert TokenBudget.used_today(offer, :tokens) == 550
    end

    test "another offer carries its own counter" do
      first = offer_id()
      second = offer_id()

      {:ok, hold} = TokenBudget.reserve(first, @tokens_limit, 400)
      :ok = TokenBudget.settle(hold, 400)

      assert TokenBudget.used_today(first, :tokens) == 400
      assert TokenBudget.used_today(second, :tokens) == 0
    end

    test "the cap is enforced across the whole offer, not per route" do
      offer = offer_id()

      # La ruta A se lleva los 1_000 completos...
      {:ok, hold_a} = TokenBudget.reserve(offer, @tokens_limit, 1_000)

      # ...y la ruta B, otra puerta a la MISMA oferta, ya no puede reservar.
      assert {:error, :exhausted} = TokenBudget.reserve(offer, @tokens_limit, 1)

      :ok = TokenBudget.settle(hold_a, 1_000)
      assert {:error, :exhausted} = TokenBudget.reserve(offer, @tokens_limit, 1)
    end
  end

  # ---------------------------------------------------------------------------
  # P4 — el día UTC: sello, re-siembra y reapertura sin tocar la base
  # ---------------------------------------------------------------------------

  describe "day rollover (P4)" do
    test "a counter stamped yesterday is reseeded from request_logs" do
      offer = offer_id()
      log!(offer, %{prompt_tokens: 100, cache_creation_tokens: 0, completion_tokens: 0})

      stale!(offer, :tokens, 999_999)

      assert TokenBudget.used_today(offer, :tokens) == 100
    end

    test "an offer capped yesterday serves again on the new day without a write" do
      offer = offer_id()

      {:ok, _hold} = TokenBudget.reserve(offer, @tokens_limit, 1_000)
      assert {:error, :exhausted} = TokenBudget.reserve(offer, @tokens_limit, 1)

      # Medianoche UTC: el sello deja de ser hoy. Nadie escribe en la base, no
      # hay worker de reseteo — la siguiente lectura re-siembra desde los logs.
      stale!(offer, :tokens, 1_000)

      assert {:ok, _hold} = TokenBudget.reserve(offer, @tokens_limit, 1_000)
    end

    test "a late settle from the previous day does not touch the new counter" do
      offer = offer_id()

      {:ok, hold} = TokenBudget.reserve(offer, @tokens_limit, 500)
      stale!(offer, :tokens, 0)

      # El hold es de ayer: el settle no puede descontar del contador de hoy.
      assert :ok = TokenBudget.settle(hold, 500)
      assert TokenBudget.used_today(offer, :tokens) == 0
    end

    test "resets_in counts down to the next 00:00 UTC" do
      now = DateTime.new!(Date.utc_today(), ~T[23:59:00])
      assert TokenBudget.resets_in(now) == 60

      midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00])
      assert TokenBudget.resets_in(midnight) == 86_400

      assert TokenBudget.resets_in() > 0
      assert TokenBudget.resets_in() <= 86_400
    end
  end

  # ---------------------------------------------------------------------------
  # P6 — fail-open cuando la tabla ETS no está
  # ---------------------------------------------------------------------------

  describe "fail-open (P6)" do
    test "without the ETS table the counter admits traffic and recreates the table" do
      offer = offer_id()

      # La tabla existe (la levantó la app) y arranca vacía para esta oferta.
      assert TokenBudget.used_today(offer, :tokens) == 0

      :ets.delete(@table)
      assert :ets.whereis(@table) == :undefined

      # Un guard de presupuesto no puede producir un 500: deja pasar.
      assert {:ok, hold} = TokenBudget.reserve(offer, @tokens_limit, 500)
      assert :ets.whereis(@table) != :undefined

      # Y ya con la tabla viva, el hold se liquida normal.
      assert :ok = TokenBudget.settle(hold, 500)
      assert TokenBudget.used_today(offer, :tokens) == 500
    end

    test "an offer without a cap never touches the counter" do
      offer = offer_id()

      assert {:ok, %{kind: :none}} = TokenBudget.reserve(offer, :none, 10_000)
      assert TokenBudget.used_today(offer, :tokens) == 0
    end

    test "a zero cap means zero, not unlimited" do
      offer = offer_id()

      assert {:error, :exhausted} =
               TokenBudget.reserve(offer, %{unit: :tokens, amount: 0}, 1)

      assert TokenBudget.used_today(offer, :tokens) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # P7 — la reserva es atómica
  # ---------------------------------------------------------------------------

  describe "atomic reserve (P7)" do
    test "concurrent reservations cannot jointly blow past the cap" do
      offer = offer_id()

      results =
        1..10
        |> Enum.map(fn _ ->
          Task.async(fn -> TokenBudget.reserve(offer, @tokens_limit, 200) end)
        end)
        |> Enum.map(&Task.await/1)

      granted = Enum.count(results, &match?({:ok, _}, &1))
      refused = Enum.count(results, &match?({:error, :exhausted}, &1))

      assert granted == 5
      assert refused == 5
      assert TokenBudget.used_today(offer, :tokens) == 1_000
    end
  end

  # ---------------------------------------------------------------------------
  # settle / release
  # ---------------------------------------------------------------------------

  describe "settle and release" do
    test "settle swaps the hold for the real consumption" do
      offer = offer_id()
      limit = %{unit: :tokens, amount: 5_000}

      {:ok, hold} = TokenBudget.reserve(offer, limit, 500)
      assert TokenBudget.used_today(offer, :tokens) == 500

      :ok = TokenBudget.settle(hold, 1_200)
      assert TokenBudget.used_today(offer, :tokens) == 1_200

      # Un segundo hold que sale más barato de lo reservado baja el contador por
      # la diferencia: el settle asienta el consumo real, no el estimado.
      {:ok, hold_two} = TokenBudget.reserve(offer, limit, 100)
      assert TokenBudget.used_today(offer, :tokens) == 1_300

      :ok = TokenBudget.settle(hold_two, 0)
      assert TokenBudget.used_today(offer, :tokens) == 1_200
    end

    test "release refunds the hold and floors at zero" do
      offer = offer_id()

      {:ok, hold} = TokenBudget.reserve(offer, @tokens_limit, 500)
      :ok = TokenBudget.release(hold)
      assert TokenBudget.used_today(offer, :tokens) == 0

      # Doble release no regala presupuesto: el contador se queda en 0.
      :ok = TokenBudget.release(hold)
      assert TokenBudget.used_today(offer, :tokens) == 0
    end
  end

  # ---------------------------------------------------------------------------
  # Unidad en dólares
  # ---------------------------------------------------------------------------

  describe "dollars" do
    test "adds provider_cost_usd and returns a Decimal" do
      offer = offer_id()

      log!(offer, %{
        prompt_tokens: 10,
        completion_tokens: 1,
        provider_cost_usd: Decimal.new("0.250000")
      })

      log!(offer, %{
        prompt_tokens: 10,
        completion_tokens: 1,
        provider_cost_usd: Decimal.new("0.125000")
      })

      used = TokenBudget.used_today(offer, :usd)
      assert %Decimal{} = used
      assert Decimal.equal?(used, "0.375")
    end

    test "the dollar cap is enforced against the spent dollars" do
      offer = offer_id()

      assert {:ok, hold} = TokenBudget.reserve(offer, @usd_limit, Decimal.new("0.60"))

      # El settle asienta el gasto REAL: con $1.00 gastados de $1.00, la oferta
      # queda seca hasta el día siguiente.
      :ok = TokenBudget.settle(hold, Decimal.new("1.00"))
      assert {:error, :exhausted} = TokenBudget.reserve(offer, @usd_limit, Decimal.new("0.01"))
    end

    test "tokens and dollars do not share a counter" do
      offer = offer_id()

      {:ok, hold} = TokenBudget.reserve(offer, @tokens_limit, 600)
      :ok = TokenBudget.settle(hold, 600)

      assert TokenBudget.used_today(offer, :tokens) == 600
      assert Decimal.equal?(TokenBudget.used_today(offer, :usd), 0)
    end
  end

  # ---------------------------------------------------------------------------
  # status/2 — lo que pinta la pantalla
  # ---------------------------------------------------------------------------

  describe "status/2" do
    test "an uncapped offer answers one shape with nil limit" do
      status = TokenBudget.status(offer_id(), :none)

      assert status.unit == nil
      assert status.limit == nil
      assert status.exhausted? == false
      assert status.resets_in > 0
    end

    test "a capped offer reports limit, consumed, remaining and the reset" do
      offer = offer_id()
      log!(offer, %{prompt_tokens: 250, completion_tokens: 0})

      status = TokenBudget.status(offer, @tokens_limit)

      assert status.unit == :tokens
      assert status.limit == 1_000
      assert status.used == 250
      assert status.remaining == 750
      assert status.exhausted? == false
      assert status.resets_in > 0
    end

    test "an exhausted offer reports remaining zero" do
      offer = offer_id()
      log!(offer, %{prompt_tokens: 1_000, completion_tokens: 0})

      status = TokenBudget.status(offer, @tokens_limit)

      assert status.used == 1_000
      assert status.remaining == 0
      assert status.exhausted? == true
    end
  end
end
