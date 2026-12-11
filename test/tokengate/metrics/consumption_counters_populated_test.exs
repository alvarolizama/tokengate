defmodule Tokengate.Metrics.ConsumptionCountersPopulatedTest do
  @moduledoc """
  P4 — `ConsumptionCounters.populated?/0` memoiza su veredicto.

  El veredicto sólo cambia en el backfill, pero una carga fría de /services lo
  consultaba una vez por eje de crédito (usuarios, servicios, totales): dos o
  tres `EXISTS` idénticos por página. El memo (TTL corto en `Tokengate.Cache`)
  los colapsa a uno; `backfill/0` lo suelta, así que el cambio al camino de
  contadores sigue ocurriendo en la escritura que los hace autoritativos.

  `Tokengate.DataCase` vacía `Tokengate.Cache` en cada setup, así que cada test
  arranca en frío.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts.{Group, GroupMember, Service, User}
  alias Tokengate.Credits
  alias Tokengate.Logs
  alias Tokengate.Metrics.{ConsumptionCounter, ConsumptionCounters}
  alias Tokengate.Repo

  defp insert_user! do
    Repo.insert!(%User{
      email: "populated-#{System.unique_integer([:positive])}@test.local",
      name: "Populated Test"
    })
  end

  defp insert_service! do
    Repo.insert!(%Service{name: "populated-#{System.unique_integer([:positive])}"})
  end

  defp insert_member!(user) do
    group = Repo.insert!(%Group{name: "populated-#{System.unique_integer([:positive])}"})

    Repo.insert!(%GroupMember{user_id: user.id, group_id: group.id})
  end

  defp log!(attrs) do
    base = %{
      model_requested: "gpt-4",
      inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
      subject_type: "user",
      status_code: 200
    }

    {:ok, log} = Logs.log_request(Map.merge(base, attrs))
    log
  end

  # Cuenta las Ecto queries por tabla de origen mientras corre `fun` (mismo
  # mecanismo que usa `credits_test`: el evento lo emite el repo).
  defp count_queries(sources, fun) do
    counters = Map.new(sources, &{&1, :counters.new(1, [:atomics])})
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        case Map.fetch(counters, metadata[:source]) do
          {:ok, counter} -> :counters.add(counter, 1, 1)
          :error -> :ok
        end
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    Map.new(counters, fn {source, counter} -> {source, :counters.get(counter, 1)} end)
  end

  test "una segunda lectura dentro del TTL no repite el EXISTS" do
    user = insert_user!()
    member = insert_member!(user)

    log!(%{user_id: user.id, group_member_id: member.id, provider_cost_usd: Decimal.new("0.5")})

    # Frío: el veredicto se paga con un `EXISTS` sobre los contadores.
    cold =
      count_queries(["consumption_counters"], fn ->
        assert ConsumptionCounters.populated?()
      end)

    assert cold == %{"consumption_counters" => 1}

    # Caliente: las consultas siguientes de la misma carga no vuelven a
    # preguntar (es el `EXISTS` duplicado que costaba cada eje de crédito).
    warm =
      count_queries(["consumption_counters"], fn ->
        assert ConsumptionCounters.populated?()
        assert ConsumptionCounters.populated?()
      end)

    assert warm == %{"consumption_counters" => 0}
  end

  test "con TTL vencido vuelve a preguntar (fail-open, nunca un veredicto rancio eterno)" do
    Application.put_env(:tokengate, :consumption_counters_populated_ttl_ms, 0)

    on_exit(fn ->
      Application.delete_env(:tokengate, :consumption_counters_populated_ttl_ms)
    end)

    counts =
      count_queries(["consumption_counters"], fn ->
        ConsumptionCounters.populated?()
        ConsumptionCounters.populated?()
      end)

    assert counts == %{"consumption_counters" => 2}
  end

  test "backfill/0 suelta el memo: el veredicto cambia sin esperar el TTL" do
    # Punto de partida explícito: contadores vacíos (deploy sin backfill).
    Repo.delete_all(ConsumptionCounter)
    ConsumptionCounters.forget_populated?()
    refute ConsumptionCounters.populated?()

    user = insert_user!()
    member = insert_member!(user)

    log!(%{user_id: user.id, group_member_id: member.id, provider_cost_usd: Decimal.new("0.25")})

    assert {:ok, %{user_rows: _}} = ConsumptionCounters.backfill()

    assert ConsumptionCounters.populated?()
  end

  test "forget_populated?/0 suelta el memo sin backfill" do
    Repo.delete_all(ConsumptionCounter)
    ConsumptionCounters.forget_populated?()
    refute ConsumptionCounters.populated?()

    user = insert_user!()
    member = insert_member!(user)

    log!(%{user_id: user.id, group_member_id: member.id, provider_cost_usd: Decimal.new("0.25")})

    assert :ok = ConsumptionCounters.forget_populated?()

    assert ConsumptionCounters.populated?()
  end

  test "una lectura de crédito de las dos mitades paga un solo EXISTS" do
    user = insert_user!()
    member = insert_member!(user)
    service = insert_service!()

    log!(%{
      user_id: user.id,
      group_member_id: member.id,
      service_id: service.id,
      provider_cost_usd: Decimal.new("0.10")
    })

    counts =
      count_queries(["consumption_counters"], fn ->
        %{spend: spend, limit_spend: limit_spend} =
          Credits.spend_and_limit_by_subjects([{:user, user.id}, {:service, service.id}])

        assert Decimal.equal?(spend[{:user, user.id}], Decimal.new("0.100000"))
        assert Decimal.equal?(limit_spend[{:service, service.id}], Decimal.new("0.100000"))
      end)

    # 1 `EXISTS` (una vez, no una por eje) + 2 agregados (uno por tipo de sujeto).
    assert counts == %{"consumption_counters" => 3}
  end
end
