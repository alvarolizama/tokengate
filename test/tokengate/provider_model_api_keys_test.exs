defmodule Tokengate.ProviderModelApiKeysTest do
  @moduledoc """
  El pool ordenado de keys de una oferta (`provider_model_api_keys`):

    * `position` 1..N, único por oferta y siempre `>= 1`,
    * una key no puede montarse dos veces en la misma oferta,
    * las FKs compuestas impiden mezclar una key de otro proveedor,
    * un pool vacío deja la oferta `enabled: false`.
  """

  use Tokengate.DataCase, async: true

  alias Tokengate.Repo
  alias Tokengate.Providers
  alias Tokengate.Providers.{ProviderModelApiKey, ProviderModel}

  defp unique, do: System.unique_integer([:positive])

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "Link Provider #{unique()}",
        base_url: "https://links-#{unique()}.example.com",
        status: "active"
      })

    provider
  end

  defp api_key_fixture(provider) do
    u = unique()

    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "link-key-#{u}",
        api_key_encrypted: "sk-link-#{u}",
        status: "active"
      })

    key
  end

  defp provider_model_fixture(provider, api_key_ids \\ []) do
    {:ok, provider_model} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "link-upstream-#{unique()}",
          model_type: "llm",
          use_default_api_key: false
        },
        api_key_ids
      )

    provider_model
  end

  defp reload(provider_model_id) do
    Repo.preload(Providers.get_provider_model!(provider_model_id),
      api_key_links: :api_key,
      provider: :default_api_key
    )
  end

  test "asigna position 1..N en el orden recibido" do
    provider = provider_fixture()
    a = api_key_fixture(provider)
    b = api_key_fixture(provider)

    provider_model = provider_model_fixture(provider, [b.id, a.id])

    links =
      Repo.all(
        from(l in ProviderModelApiKey,
          where: l.provider_model_id == ^provider_model.id,
          order_by: [asc: l.position]
        )
      )

    assert Enum.map(links, &{&1.position, &1.api_key_id}) == [{1, b.id}, {2, a.id}]

    assert Enum.map(Providers.effective_api_keys(reload(provider_model.id)), & &1.id) ==
             [b.id, a.id]
  end

  test "position debe ser mayor que 0" do
    provider = provider_fixture()
    key = api_key_fixture(provider)
    provider_model = provider_model_fixture(provider)

    changeset =
      ProviderModelApiKey.changeset(%ProviderModelApiKey{}, %{
        provider_model_id: provider_model.id,
        api_key_id: key.id,
        provider_id: provider.id,
        position: 0
      })

    assert errors_on(changeset).position
  end

  test "la misma key no puede montarse dos veces en una oferta" do
    provider = provider_fixture()
    key = api_key_fixture(provider)
    provider_model = provider_model_fixture(provider, [key.id])

    assert {:error, changeset} =
             %ProviderModelApiKey{}
             |> ProviderModelApiKey.changeset(%{
               provider_model_id: provider_model.id,
               api_key_id: key.id,
               provider_id: provider.id,
               position: 2
             })
             |> Repo.insert()

    assert errors_on(changeset).provider_model_id
  end

  test "dos keys no pueden compartir la misma position" do
    provider = provider_fixture()
    first = api_key_fixture(provider)
    second = api_key_fixture(provider)
    provider_model = provider_model_fixture(provider, [first.id])

    assert {:error, changeset} =
             %ProviderModelApiKey{}
             |> ProviderModelApiKey.changeset(%{
               provider_model_id: provider_model.id,
               api_key_id: second.id,
               provider_id: provider.id,
               position: 1
             })
             |> Repo.insert()

    assert errors_on(changeset).provider_model_id
  end

  test "la FK compuesta rechaza una key de otro proveedor" do
    provider = provider_fixture()
    other_provider = provider_fixture()
    foreign_key = api_key_fixture(other_provider)
    provider_model = provider_model_fixture(provider)

    assert {:error, changeset} =
             %ProviderModelApiKey{}
             |> ProviderModelApiKey.changeset(%{
               provider_model_id: provider_model.id,
               api_key_id: foreign_key.id,
               provider_id: provider.id,
               position: 1
             })
             |> Repo.insert()

    assert errors_on(changeset).api_key_id
  end

  test "borrar la key borra sus links (CASCADE)" do
    provider = provider_fixture()
    key = api_key_fixture(provider)
    provider_model = provider_model_fixture(provider, [key.id])

    assert {:ok, _} = Providers.delete_api_key(key)

    refute Repo.exists?(
             from(l in ProviderModelApiKey, where: l.provider_model_id == ^provider_model.id)
           )
  end

  test "sin keys efectivas la oferta queda desactivada y pierde las keys al desmontarla" do
    provider = provider_fixture()
    key = api_key_fixture(provider)
    provider_model = provider_model_fixture(provider, [key.id])

    assert reload(provider_model.id).enabled

    assert {:ok, emptied} = Providers.set_provider_model_api_keys(provider_model, [])
    refute emptied.enabled

    assert Providers.effective_api_keys(reload(provider_model.id)) == []
  end

  test "sync_provider_model_activation/1 desactiva una oferta sin default key" do
    provider = provider_fixture()

    {:ok, provider_model} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "defaultless-#{unique()}",
        model_type: "llm",
        use_default_api_key: true,
        enabled: true
      })

    refute provider_model.enabled

    assert {:ok, %ProviderModel{enabled: false}} =
             Providers.sync_provider_model_activation(provider_model)
  end

  # ---------------------------------------------------------------------------
  # Herencia: la oferta sirve la cadena COMPLETA del proveedor, no una key
  # ---------------------------------------------------------------------------
  describe "herencia de la cadena del proveedor" do
    test "effective_api_keys/1 devuelve todas las keys del proveedor en orden de posición" do
      provider = provider_fixture()
      first = api_key_fixture(provider)
      second = api_key_fixture(provider)
      third = api_key_fixture(provider)

      # El orden de la cadena manda, no el orden de alta: subir la tercera la
      # deja entre la primera y la segunda.
      assert {:ok, _chain} = Providers.move_api_key(provider, third.id, :up)

      {:ok, provider_model} =
        Providers.create_provider_model(%{
          provider_id: provider.id,
          upstream_model: "inherit-#{unique()}",
          model_type: "llm",
          use_default_api_key: true,
          enabled: true
        })

      reloaded =
        Repo.preload(Providers.get_provider_model!(provider_model.id),
          provider: [:default_api_key, :api_keys]
        )

      assert Enum.map(Providers.effective_api_keys(reloaded), & &1.id) ==
               [first.id, third.id, second.id]

      assert reloaded.provider.default_api_key_id == first.id
    end

    test "sin provider.api_keys preloadado cae a la default (callers viejos)" do
      provider = provider_fixture()
      first = api_key_fixture(provider)
      _second = api_key_fixture(provider)

      {:ok, provider_model} =
        Providers.create_provider_model(%{
          provider_id: provider.id,
          upstream_model: "inherit-legacy-#{unique()}",
          model_type: "llm",
          use_default_api_key: true,
          enabled: true
        })

      legacy =
        Repo.preload(Providers.get_provider_model!(provider_model.id),
          provider: :default_api_key
        )

      assert Enum.map(Providers.effective_api_keys(legacy), & &1.id) == [first.id]
    end
  end
end
