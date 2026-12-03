defmodule Tokengate.Providers.ProviderModelApiKey do
  @moduledoc """
  Monta una API key de un proveedor en un `provider_model`, con un orden
  explícito (`position`, 1..N). El orden es lo que antes no existía en los
  pools: el router rota las keys en el orden en que el operador las puso.

  Las FKs son COMPUESTAS — `(provider_model_id, provider_id)` y
  `(api_key_id, provider_id)` — así que la DB misma impide montar una key de
  otro proveedor, aunque un escritor se salte el contexto.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "provider_model_api_keys" do
    field :position, :integer

    belongs_to :provider_model, Tokengate.Providers.ProviderModel
    belongs_to :api_key, Tokengate.Providers.ProviderApiKey
    belongs_to :provider, Tokengate.Providers.Provider

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(link, attrs) do
    link
    |> cast(attrs, [:provider_model_id, :api_key_id, :provider_id, :position])
    |> validate_required([:provider_model_id, :api_key_id, :provider_id, :position])
    |> validate_number(:position, greater_than: 0)
    |> foreign_key_constraint(:provider_model_id,
      name: :provider_model_api_keys_provider_model_id_provider_id_fkey
    )
    |> foreign_key_constraint(:api_key_id,
      name: :provider_model_api_keys_api_key_id_provider_id_fkey
    )
    |> unique_constraint([:provider_model_id, :api_key_id],
      name: :provider_model_api_keys_provider_model_id_api_key_id_index,
      message: "this key is already mounted on this provider model"
    )
    |> unique_constraint([:provider_model_id, :position],
      name: :provider_model_api_keys_provider_model_id_position_index,
      message: "another key already has this position"
    )
  end
end
