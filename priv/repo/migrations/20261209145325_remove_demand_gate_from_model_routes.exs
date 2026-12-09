defmodule Tokengate.Repo.Migrations.RemoveDemandGateFromModelRoutes do
  @moduledoc """
  Quita el gate de demanda de una ruta: el umbral de requests/tokens por minuto,
  su lease y el índice que listaba esas filas.

  El ruteo vuelve a ser lo que era: las rutas de un modelo se sirven en orden de
  prioridad, sin condiciones por consumo del sujeto. El tope diario por oferta
  (`provider_models.daily_limit_*`) no se toca: ése sigue siendo el único freno
  por consumo y lo aplica la cascada, no la selección de ruta.

  `down` recrea las columnas vacías: los umbrales que hubiera configurados no se
  recuperan, porque la funcionalidad ya no existe en el código.
  """
  use Ecto.Migration

  def up do
    # Los constraints y el índice cuelgan de las columnas; se van con ellas.
    alter table(:model_routes) do
      remove_if_exists :demand_min_requests, :integer
      remove_if_exists :demand_min_tokens, :integer
      remove_if_exists :demand_lease_seconds, :integer
    end
  end

  def down do
    alter table(:model_routes) do
      add_if_not_exists :demand_min_requests, :integer
      add_if_not_exists :demand_min_tokens, :integer
      add_if_not_exists :demand_lease_seconds, :integer
    end

    create constraint(:model_routes, :model_routes_demand_min_requests_positive,
             check: "demand_min_requests IS NULL OR demand_min_requests > 0"
           )

    create constraint(:model_routes, :model_routes_demand_min_tokens_positive,
             check: "demand_min_tokens IS NULL OR demand_min_tokens > 0"
           )

    create constraint(:model_routes, :model_routes_demand_lease_positive,
             check: "demand_lease_seconds IS NULL OR demand_lease_seconds > 0"
           )

    create_if_not_exists index(:model_routes, [:model_id],
                           where: "demand_min_requests IS NOT NULL",
                           name: :model_routes_demand_index
                         )
  end
end
