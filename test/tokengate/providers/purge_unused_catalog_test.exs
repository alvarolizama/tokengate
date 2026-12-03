defmodule Tokengate.Providers.PurgeUnusedCatalogTest do
  @moduledoc """
  Regresión del "Full reset" de Mantenimiento: la purga del catálogo borra
  SOLO lo que no sirve tráfico y conserva lo activo.

  Desde S1 la referencia es `model_routes` (no `model_providers`) y una key
  vive en `provider_api_keys`.
  """

  # `purge_unused_catalog/0` BORRA filas de models / providers / api keys a
  # nivel global, así que no puede correr en paralelo con el resto de la suite:
  # bajo la suite completa la purga y otro test se bloquean entre sí y Postgres
  # responde `40P01 deadlock_detected` (pasaba aislado, fallaba en el gate).
  use Tokengate.DataCase, async: false

  alias Tokengate.Providers
  alias Tokengate.Repo

  defp fixture_custom_provider(name, source \\ "custom") do
    {:ok, provider} =
      Providers.create_provider(%{name: name, base_url: "http://localhost:1", source: source})

    provider
  end

  defp api_key_fixture(provider) do
    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-#{System.unique_integer([:positive])}",
        status: "active"
      })

    key
  end

  defp model_fixture(name) do
    {:ok, model} =
      Providers.create_model(%{
        name: name,
        context_window: 128_000
      })

    model
  end

  test "borra modelos sin ruta y proveedores sin keys; conserva el resto" do
    # Proveedor ACTIVO: custom con key y una oferta ruteada.
    active = fixture_custom_provider("Active #{System.unique_integer([:positive])}")
    key = api_key_fixture(active)

    model_used = model_fixture("used-#{System.unique_integer([:positive])}")

    {:ok, provider_model} =
      Providers.create_provider_model(
        %{
          provider_id: active.id,
          upstream_model: "used",
          model_type: "llm",
          use_default_api_key: false
        },
        [key.id]
      )

    {:ok, _route} =
      Providers.create_route(%{model_id: model_used.id, provider_model_id: provider_model.id})

    # Modelo HUÉRFANO: sin ruta.
    model_orphan = model_fixture("orphan-#{System.unique_integer([:positive])}")

    # Proveedor HUÉRFANO: builtin (materializado por el catálogo) sin key ni
    # oferta. El changeset bloquea la identidad de los builtin, así que se
    # inserta directo — simula una fila materializada por CatalogSync.
    orphan_provider =
      Repo.insert!(%Providers.Provider{
        name: "Orphan #{System.unique_integer([:positive])}",
        base_url: "http://localhost:1",
        source: "builtin",
        dialect: "openai"
      })

    # Acceso otorgado sobre el modelo huérfano: sin ruta, es config muerta —
    # debe irse EN CASCADA con el modelo (FK ON DELETE CASCADE).
    {:ok, group} =
      Tokengate.Accounts.create_group(%{name: "Purge #{System.unique_integer([:positive])}"})

    group_model =
      Repo.insert!(%Tokengate.Providers.GroupModel{
        group_id: group.id,
        model_id: model_orphan.id
      })

    result = Providers.purge_unused_catalog()

    assert result.models >= 1
    assert result.providers >= 1

    # Conservados.
    assert Providers.get_provider(active.id) != nil
    assert Providers.get_model(model_used.id) != nil
    assert Providers.get_provider_model(provider_model.id) != nil
    assert Providers.get_api_key(key.id) != nil

    # Purgados.
    assert Providers.get_model(model_orphan.id) == nil
    assert Providers.get_provider(orphan_provider.id) == nil

    # Sin huérfanos: el acceso al modelo borrado cayó en cascada.
    refute Repo.get(Tokengate.Providers.GroupModel, group_model.id)
  end
end
