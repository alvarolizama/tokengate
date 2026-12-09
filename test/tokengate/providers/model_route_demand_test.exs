defmodule Tokengate.Providers.ModelRouteDemandTest do
  @moduledoc """
  El gate de demanda visto desde la ruta: cuándo se prende, qué defaults
  rellena y qué rechaza. Sin base: cambios puros.
  """
  use ExUnit.Case, async: true

  alias Tokengate.Providers.ModelRoute

  defp attrs(extra \\ %{}) do
    Map.merge(
      %{
        model_id: Ecto.UUID.generate(),
        provider_model_id: Ecto.UUID.generate(),
        priority: 1,
        enabled: true
      },
      extra
    )
  end

  describe "sin gate" do
    test "una ruta sin umbrales no tiene gate y sirve como siempre" do
      cs = ModelRoute.changeset(%ModelRoute{}, attrs())

      assert cs.valid?
      refute ModelRoute.demand?(Ecto.Changeset.apply_changes(cs))
      assert ModelRoute.demand_config(Ecto.Changeset.apply_changes(cs)) == nil
    end
  end

  describe "con gate" do
    test "el umbral de requests es lo que prende el gate" do
      cs = ModelRoute.changeset(%ModelRoute{}, attrs(%{demand_min_requests: 10}))

      assert cs.valid?
      route = Ecto.Changeset.apply_changes(cs)

      assert ModelRoute.demand?(route)

      assert %{min_requests: 10, min_tokens: nil, lease_seconds: 300} =
               ModelRoute.demand_config(route)
    end

    test "el lease vacío toma el default de 5 minutos" do
      cs = ModelRoute.changeset(%ModelRoute{}, attrs(%{demand_min_requests: 25}))
      route = Ecto.Changeset.apply_changes(cs)

      assert ModelRoute.demand_config(route).lease_seconds == 300
    end

    test "un lease explícito manda sobre el default" do
      cs =
        ModelRoute.changeset(
          %ModelRoute{},
          attrs(%{demand_min_requests: 25, demand_lease_seconds: 60})
        )

      assert ModelRoute.demand_config(Ecto.Changeset.apply_changes(cs)).lease_seconds == 60
    end

    test "poner sólo el mínimo de tokens prende el gate con 10 requests" do
      cs = ModelRoute.changeset(%ModelRoute{}, attrs(%{demand_min_tokens: 5_000}))

      assert cs.valid?

      assert %{min_requests: 10, min_tokens: 5_000} =
               ModelRoute.demand_config(Ecto.Changeset.apply_changes(cs))
    end

    test "un cero o negativo en cualquier umbral se rechaza" do
      for field <- [:demand_min_requests, :demand_min_tokens, :demand_lease_seconds] do
        cs = ModelRoute.changeset(%ModelRoute{}, attrs(%{field => 0}))

        refute cs.valid?, "#{field} = 0 debería ser inválido"
        assert cs.errors[field], "#{field} = 0 debería traer error"
      end
    end

    test "quitar los umbrales apaga el gate y limpia los defaults" do
      con_gate =
        Ecto.Changeset.apply_changes(
          ModelRoute.changeset(%ModelRoute{}, attrs(%{demand_min_requests: 10}))
        )

      cs = ModelRoute.changeset(con_gate, %{demand_min_requests: nil, demand_min_tokens: nil})

      assert cs.valid?
      route = Ecto.Changeset.apply_changes(cs)

      # El lease queda guardado (es la duración de la próxima calificación),
      # pero sin umbral de requests no hay gate: la ruta sirve a todos.
      refute ModelRoute.demand?(route)
      assert ModelRoute.demand_config(route) == nil
    end
  end
end
