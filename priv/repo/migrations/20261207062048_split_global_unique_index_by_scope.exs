defmodule Tokengate.Repo.Migrations.SplitGlobalUniqueIndexByScope do
  @moduledoc """
  El índice único que hoy llamamos "global" no distingue global de `router`:
  los dos dejan las tres columnas `exclusive_to_*_id` en NULL, así que la misma
  oferta no podía estar a la vez como ruta global y como ruta del SmartRouter —
  y el error hablaba de "global route" aunque el choque fuera con el ruteador.

  Se parte en dos, cada uno con su predicado:

    * `model_routes_global_unique_index` → `exclusive_scope = 'global'`
    * `model_routes_router_unique_index` → `exclusive_scope = 'router'`

  Ahora la misma oferta puede servir a los consumidores directos y, aparte, ser
  la que el SmartRouter usa cuando elige el modelo: son dos rutas con destinos
  distintos (ninguno vs. el ruteador).
  """

  use Ecto.Migration

  def up do
    execute("DROP INDEX IF EXISTS model_routes_global_unique_index")

    execute("""
    CREATE UNIQUE INDEX model_routes_global_unique_index
      ON public.model_routes (model_id, provider_model_id)
      WHERE exclusive_scope = 'global'
    """)

    execute("""
    CREATE UNIQUE INDEX model_routes_router_unique_index
      ON public.model_routes (model_id, provider_model_id)
      WHERE exclusive_scope = 'router'
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS model_routes_router_unique_index")
    execute("DROP INDEX IF EXISTS model_routes_global_unique_index")

    execute("""
    CREATE UNIQUE INDEX model_routes_global_unique_index
      ON public.model_routes (model_id, provider_model_id)
      WHERE exclusive_to_group_id IS NULL
        AND exclusive_to_group_member_id IS NULL
        AND exclusive_to_service_id IS NULL
    """)
  end
end
