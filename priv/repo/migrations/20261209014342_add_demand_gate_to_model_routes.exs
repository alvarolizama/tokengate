defmodule Tokengate.Repo.Migrations.AddDemandGateToModelRoutes do
  @moduledoc """
  El gate de demanda de una ruta: `> N requests en el último minuto` para que
  esa ruta sirva, con un mínimo opcional de tokens.

  Las tres columnas son nullable y `NULL` significa "la ruta no tiene gate",
  que es el comportamiento de siempre. Así esta migración no cambia el ruteo
  de ninguna ruta existente: sólo habilita la condición para quien la prenda.

  `demand_lease_seconds` es lo que dura la calificación antes de re-evaluar el
  último minuto (el "5 minutos activa" del pedido). Se guarda en segundos
  porque es lo que el operador escribe en la pantalla; el default se aplica en
  código para no reescribir filas al migrar.
  """
  use Ecto.Migration

  def change do
    alter table(:model_routes) do
      add :demand_min_requests, :integer
      add :demand_min_tokens, :integer
      add :demand_lease_seconds, :integer
    end

    # Un mínimo de cero o negativo no selecciona a nadie: sería una ruta que
    # nunca sirve. Se rechaza en la base además del changeset, porque un UPDATE
    # a mano no pasa por Ecto.
    create constraint(:model_routes, :model_routes_demand_min_requests_positive,
             check: "demand_min_requests IS NULL OR demand_min_requests > 0"
           )

    create constraint(:model_routes, :model_routes_demand_min_tokens_positive,
             check: "demand_min_tokens IS NULL OR demand_min_tokens > 0"
           )

    create constraint(:model_routes, :model_routes_demand_lease_positive,
             check: "demand_lease_seconds IS NULL OR demand_lease_seconds > 0"
           )

    # La sección "Rutas por demanda" lista justo estas filas; la tabla es chica
    # pero el índice parcial deja el filtro barato y no pesa en el resto.
    create index(:model_routes, [:model_id],
             where: "demand_min_requests IS NOT NULL",
             name: :model_routes_demand_index
           )
  end
end
