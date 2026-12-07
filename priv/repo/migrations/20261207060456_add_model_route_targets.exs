defmodule Tokengate.Repo.Migrations.AddModelRouteTargets do
  @moduledoc """
  Una ruta exclusiva puede servir a VARIOS destinos del mismo tipo (varios
  perfiles, varios usuarios o varios servicios), no a uno solo.

  La tabla puente `model_route_targets` guarda ese conjunto: un renglón por
  (ruta, tipo, target). Las tres columnas de `model_routes` quedan como espejo
  del PRIMER destino — lo único que necesita una lectura pura del tipo de scope
  (`ModelRoute.scope/1`) sin preload — y las escribe el changeset, nunca a mano.

  El único `(ruta, tipo, target)` evita repetir un destino dentro de la misma
  ruta. El "(modelo, oferta, destino)" único lo valida el changeset, porque el
  modelo y la oferta viven en la ruta, no en la puente.
  """

  use Ecto.Migration

  def up do
    create table(:model_route_targets, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :model_route_id, references(:model_routes, type: :binary_id, on_delete: :delete_all),
        null: false

      add :target_type, :string, null: false
      add :target_id, :binary_id, null: false

      timestamps(type: :utc_datetime)
    end

    create constraint(:model_route_targets, :model_route_targets_type_check,
             check: "target_type IN ('group', 'member', 'service')"
           )

    create unique_index(:model_route_targets, [:model_route_id, :target_type, :target_id],
             name: :model_route_targets_route_target_unique_index
           )

    create index(:model_route_targets, [:target_type, :target_id],
             name: :model_route_targets_target_index
           )

    # Backfill: cada ruta con destino único entra a la puente.
    for {type, column} <- [
          {"group", "exclusive_to_group_id"},
          {"member", "exclusive_to_group_member_id"},
          {"service", "exclusive_to_service_id"}
        ] do
      execute("""
      INSERT INTO model_route_targets (id, model_route_id, target_type, target_id, inserted_at, updated_at)
      SELECT gen_random_uuid(), r.id, '#{type}', r.#{column}, now(), now()
      FROM model_routes r
      WHERE r.#{column} IS NOT NULL
      ON CONFLICT DO NOTHING
      """)
    end
  end

  def down do
    drop table(:model_route_targets)
  end
end
