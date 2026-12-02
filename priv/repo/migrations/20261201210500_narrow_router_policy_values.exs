defmodule Tokengate.Repo.Migrations.NarrowRouterPolicyValues do
  use Ecto.Migration

  # La política global sólo tenía dos comportamientos reales: más barato sano del
  # tier ganador, o desempate hacia el tier más capaz (`quality_first`). El motor
  # ramifica en UNO solo (`Engine`/`CostRanker`), así que `balanced` (el default
  # viejo) y `latency_first` ordenaban EXACTAMENTE igual que `cost_first` — y
  # `latency_first` nombraba una medición que el motor no toma.
  #
  # Normalizar los datos no cambia ninguna decisión: sólo deja de haber filas con
  # un valor que el vocabulario ya no acepta (el changeset los rechazaría al
  # editar la versión, y `Config.policies/0` ya no los publica).
  def up do
    execute("UPDATE router_configs SET policy = 'cost_first' WHERE policy <> 'quality_first'")

    alter table(:router_configs) do
      modify :policy, :string, null: false, default: "cost_first"
    end
  end

  def down do
    alter table(:router_configs) do
      modify :policy, :string, null: false, default: "balanced"
    end

    # La vuelta es de forma, no de información: `balanced` y `latency_first` se
    # comportaban igual que `cost_first`, y cuál de los dos era no se guardó.
    execute("UPDATE router_configs SET policy = 'balanced' WHERE policy = 'cost_first'")
  end
end
