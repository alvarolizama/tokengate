defmodule Tokengate.Repo.Migrations.AllowMultipleOffersPerExclusiveTarget do
  @moduledoc """
  Un target exclusivo (perfil, usuario o servicio) puede montar VARIAS ofertas
  del mismo modelo: esa es su cadena de fallback, en el orden de `priority`,
  igual que la cadena global.

  Antes había a lo sumo una ruta por (modelo, target), así que un servicio no
  tenía plan B si su única oferta se caía. Lo que sigue prohibido es repetir la
  OFERTA en el mismo target — el mismo criterio que ya aplica `global` con
  `model_routes_global_unique_index`.
  """

  use Ecto.Migration

  @dropped [
    "model_routes_group_exclusive_target_unique_index",
    "model_routes_member_exclusive_target_unique_index",
    "model_routes_service_exclusive_target_unique_index"
  ]

  @created [
    {"model_routes_group_exclusive_offer_unique_index", "exclusive_to_group_id"},
    {"model_routes_member_exclusive_offer_unique_index", "exclusive_to_group_member_id"},
    {"model_routes_service_exclusive_offer_unique_index", "exclusive_to_service_id"}
  ]

  def up do
    for name <- @dropped, do: execute("DROP INDEX IF EXISTS #{name}")

    for {name, column} <- @created do
      execute("""
      CREATE UNIQUE INDEX #{name}
        ON public.model_routes (model_id, #{column}, provider_model_id)
        WHERE #{column} IS NOT NULL
      """)
    end
  end

  def down do
    for {name, _column} <- @created, do: execute("DROP INDEX IF EXISTS #{name}")

    for {name, column} <- @dropped_targets() do
      execute("""
      CREATE UNIQUE INDEX #{name}
        ON public.model_routes (model_id, #{column})
        WHERE #{column} IS NOT NULL
      """)
    end
  end

  defp dropped_targets do
    [
      {"model_routes_group_exclusive_target_unique_index", "exclusive_to_group_id"},
      {"model_routes_member_exclusive_target_unique_index", "exclusive_to_group_member_id"},
      {"model_routes_service_exclusive_target_unique_index", "exclusive_to_service_id"}
    ]
  end
end
