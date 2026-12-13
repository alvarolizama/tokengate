defmodule Tokengate.Providers.ModelRouteTarget do
  @moduledoc """
  Un destino de una ruta exclusiva: un perfil, un usuario o un servicio.

  Una ruta puede servir a VARIOS destinos del mismo tipo, así que el conjunto
  vive aquí y no en columnas de `model_routes`. Las tres columnas
  `exclusive_to_*_id` de la ruta son el espejo del PRIMER destino (lo que lee
  `ModelRoute.scope/1` sin preload); la fuente de verdad del conjunto es esta
  tabla, y la escribe `Tokengate.Providers` dentro de la misma transacción que
  guarda la ruta.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "model_route_targets" do
    field :target_type, :string
    field :target_id, :binary_id

    belongs_to :model_route, Tokengate.Providers.ModelRoute

    timestamps(type: :utc_datetime)
  end
end
