defmodule Tokengate.Limits.DemandTest do
  @moduledoc """
  El contador de demanda y el lease del gate de ruta.

  Lo que se prueba acá es la semántica que el operador configura: "más de N
  requests en el último minuto", el mínimo opcional de tokens, y que el lease
  deje de mirar el contador mientras está vivo.
  """
  use ExUnit.Case, async: false

  alias Tokengate.Limits.Demand

  setup do
    Demand.recreate()
    Demand.reset()
    :ok
  end

  defp model_id, do: Ecto.UUID.generate()
  defp route_id, do: Ecto.UUID.generate()

  describe "subject_key/1" do
    test "users, services and any other member get their own key" do
      assert Demand.subject_key(%{user_id: "u1"}) == "user:u1"
      assert Demand.subject_key(%{user_id: nil, service_id: "s1"}) == "service:s1"
      assert Demand.subject_key(%{user_id: nil, service_id: nil, id: "m1"}) == "member:m1"
      assert Demand.subject_key(nil) == "anon"
    end
  end

  describe "usage/2" do
    test "counts requests and tokens of the current minute" do
      model = model_id()

      Demand.put_usage(model, "user:u1", 12, 4_000)

      assert %{requests: 12, tokens: 4_000} = Demand.usage(model, "user:u1")
    end

    test "a subject without traffic reads zero" do
      assert %{requests: 0, tokens: 0} = Demand.usage(model_id(), "user:nobody")
    end

    test "the counter is per (model, subject): another model or subject does not add" do
      model = model_id()
      Demand.put_usage(model, "user:u1", 5, 100)

      assert Demand.usage(model, "user:u1").requests == 5
      assert Demand.usage(model, "user:u2").requests == 0
      assert Demand.usage(model_id(), "user:u1").requests == 0
    end
  end

  describe "eligible?/4" do
    test "a route without a gate always serves" do
      assert Demand.eligible?(route_id(), model_id(), "user:u1", nil)
    end

    test "below the threshold the route does not serve" do
      model = model_id()
      route = route_id()
      config = %{min_requests: 10, min_tokens: nil, lease_seconds: 300}

      Demand.put_usage(model, "user:u1", 10, 0)
      refute Demand.eligible?(route, model, "user:u1", config)

      Demand.put_usage(model, "user:u1", 11, 0)
      assert Demand.eligible?(route, model, "user:u1", config)
    end

    test "the threshold is strict: > N, not >= N" do
      model = model_id()
      route = route_id()
      config = %{min_requests: 3, min_tokens: nil, lease_seconds: 60}

      Demand.put_usage(model, "user:u1", 3, 0)
      refute Demand.eligible?(route, model, "user:u1", config)
    end

    test "the optional token minimum has to be crossed too" do
      model = model_id()
      route = route_id()
      config = %{min_requests: 5, min_tokens: 1_000, lease_seconds: 60}

      # Muchas requests chiquitas: no alcanza el tokens.
      Demand.put_usage(model, "user:u1", 50, 900)
      refute Demand.eligible?(route, model, "user:u1", config)

      Demand.put_usage(model, "user:u1", 50, 1_001)
      assert Demand.eligible?(route, model, "user:u1", config)
    end

    test "qualifying grants a lease and the lease outlives the counter" do
      model = model_id()
      route = route_id()
      config = %{min_requests: 2, min_tokens: nil, lease_seconds: 300}

      Demand.put_usage(model, "user:u1", 3, 0)
      assert Demand.eligible?(route, model, "user:u1", config)
      assert Demand.lease?(route, "user:u1")

      # El contador se vacía, pero el lease sigue: es el "5 minutos activa".
      Demand.put_usage(model, "user:u1", 0, 0)
      assert Demand.eligible?(route, model, "user:u1", config)
    end

    test "the lease is per (route, subject): qualifying opens nobody else" do
      model = model_id()
      route = route_id()
      config = %{min_requests: 2, min_tokens: nil, lease_seconds: 300}

      Demand.put_usage(model, "user:u1", 3, 0)
      Demand.put_usage(model, "user:u2", 0, 0)

      assert Demand.eligible?(route, model, "user:u1", config)
      refute Demand.eligible?(route, model, "user:u2", config)
    end

    test "a lease on one route does not carry to another route" do
      model = model_id()
      other_route = route_id()
      config = %{min_requests: 2, min_tokens: nil, lease_seconds: 300}

      # El sujeto NO cruza el umbral por su cuenta: lo único que tiene es el
      # lease de la otra ruta, y ese no se hereda.
      Demand.put_usage(model, "user:u1", 0, 0)
      Demand.grant(route_id(), "user:u1", 300)

      refute Demand.eligible?(other_route, model, "user:u1", config)
    end
  end

  describe "active_leases/1" do
    test "counts the live leases of a route and ignores the expired ones" do
      route = route_id()

      assert Demand.active_leases(route) == 0

      Demand.grant(route, "user:u1", 300)
      Demand.grant(route, "user:u2", 300)
      assert Demand.active_leases(route) == 2

      # Un lease vencido no se pinta.
      :ets.insert(:tokengate_demand, {{:lease, route, "user:u3"}, 0})
      assert Demand.active_leases(route) == 2

      # Y las otras rutas no se mezclan.
      assert Demand.active_leases(route_id()) == 0
    end
  end

  describe "fail-open" do
    test "without the table the gate serves instead of blocking" do
      :ets.delete(:tokengate_demand)

      assert Demand.eligible?(
               route_id(),
               model_id(),
               "user:u1",
               %{min_requests: 1_000, min_tokens: nil, lease_seconds: 60}
             )

      assert %{requests: 0, tokens: 0} = Demand.usage(model_id(), "user:u1")
      assert Demand.active_leases(route_id()) == 0

      # La tabla vuelve a existir para el resto de la suite; la recrea el propio
      # GenServer, que es su dueño (si la creara la prueba, moriría con ella).
      Demand.recreate()
    end
  end
end
