defmodule Tokengate.Repo.Migrations.AddRouterScopeToModelRoutes do
  @moduledoc """
  El scope de una ruta pasa a vivir en `model_routes.exclusive_scope`
  (`global | group | member | service | router`).

  Hasta ahora el tipo se deducía de CUÁL de las tres columnas
  `exclusive_to_*_id` venía llena, y eso se rompe con un scope sin destino: una
  ruta `router` no apunta a nadie (es una propiedad de la ruta: "cuando el
  SmartRouter elija este modelo, la oferta sale por aquí"), así que las tres
  columnas quedan nulas y la ruta se leería como global.

  Las tres columnas se quedan: son el espejo del PRIMER destino de una ruta
  exclusiva y los únicos índices parciales que garantizan "la misma oferta no se
  repite en el mismo destino" en la base.
  """

  use Ecto.Migration

  @kinds ~w(global group member service router)

  def up do
    alter table(:model_routes) do
      add :exclusive_scope, :string, null: false, default: "global"
    end

    execute("""
    UPDATE model_routes
    SET exclusive_scope = CASE
      WHEN exclusive_to_group_member_id IS NOT NULL THEN 'member'
      WHEN exclusive_to_group_id IS NOT NULL THEN 'group'
      WHEN exclusive_to_service_id IS NOT NULL THEN 'service'
      ELSE 'global'
    END
    """)

    create constraint(:model_routes, :model_routes_exclusive_scope_kind_check,
             check: "exclusive_scope IN (#{Enum.map_join(@kinds, ", ", &"'#{&1}'")})"
           )
  end

  def down do
    drop constraint(:model_routes, :model_routes_exclusive_scope_kind_check)

    alter table(:model_routes) do
      remove :exclusive_scope
    end
  end
end
