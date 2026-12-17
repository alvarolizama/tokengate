defmodule Tokengate.ProvidersV2Test do
  @moduledoc """
  S1 — la nueva superficie del contexto `Tokengate.Providers`:

    * `provider_api_keys` (antiguo `provider_credentials` renombrado),
    * `provider_models` + `provider_model_api_keys` con orden explícito,
    * `model_routes` (ruteo alias → oferta upstream),
    * herencia de límites (`ProviderLimits.effective_limits/2`),
    * cascadas de borrado sobre las tablas nuevas.
  """

  use Tokengate.DataCase, async: true

  alias Tokengate.Repo
  alias Tokengate.Routing.Cache
  alias Tokengate.Accounts
  alias Tokengate.Logs.RequestLog

  alias Tokengate.Providers
  alias Tokengate.Providers.{Provider, ProviderApiKey, ProviderModel, ModelRoute}
  alias Tokengate.Providers.{ProviderLimits, MarketPrices}

  defp unique, do: System.unique_integer([:positive])

  defp provider_fixture(attrs \\ %{}) do
    {:ok, provider} =
      Providers.create_provider(
        Enum.into(attrs, %{
          name: "V2 Provider #{unique()}",
          base_url: "https://v2-#{unique()}.example.com",
          status: "active"
        })
      )

    provider
  end

  defp api_key_fixture(provider, attrs \\ %{}) do
    u = unique()

    {:ok, key} =
      Providers.create_api_key(
        Enum.into(attrs, %{
          provider_id: provider.id,
          name: "key-#{u}",
          api_key_encrypted: "sk-v2-#{u}",
          status: "active"
        })
      )

    key
  end

  defp model_fixture(attrs \\ %{}) do
    {:ok, model} =
      Providers.create_model(
        Enum.into(attrs, %{
          name: "v2-model-#{unique()}",
          model_type: "llm",
          context_window: 128_000
        })
      )

    model
  end

  defp provider_model_fixture(provider, attrs, api_key_ids \\ []) do
    attrs =
      case attrs do
        attrs when is_map(attrs) -> attrs
        _ -> %{}
      end

    {:ok, provider_model} =
      Providers.create_provider_model(
        Enum.into(attrs, %{
          provider_id: provider.id,
          upstream_model: "upstream-#{unique()}",
          model_type: "llm"
        }),
        api_key_ids
      )

    provider_model
  end

  defp reload_provider_model(id) do
    Repo.preload(Providers.get_provider_model!(id),
      api_key_links: :api_key,
      provider: :default_api_key
    )
  end

  defp table_exists?(table) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM information_schema.tables " <>
          "WHERE table_schema = 'public' AND table_name = $1",
        [table]
      )

    count == 1
  end

  defp column_exists?(table, column) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM information_schema.columns " <>
          "WHERE table_schema = 'public' AND table_name = $1 AND column_name = $2",
        [table, column]
      )

    count == 1
  end

  describe "migración" do
    test "crea las tablas nuevas y elimina las viejas" do
      assert table_exists?("provider_api_keys")
      assert table_exists?("provider_models")
      assert table_exists?("provider_model_api_keys")
      assert table_exists?("model_routes")

      refute table_exists?("provider_credentials")
      refute table_exists?("model_providers")
      refute table_exists?("credential_pools")
      refute table_exists?("credential_pool_members")
    end

    test "agrega providers.default_api_key_id y request_logs.provider_model_id" do
      assert column_exists?("providers", "default_api_key_id")
      assert column_exists?("request_logs", "provider_model_id")
    end

    test "agrega provider_api_keys.position con su índice (provider_id, position)" do
      assert column_exists?("provider_api_keys", "position")

      %{rows: rows} =
        Repo.query!(
          "SELECT indexname FROM pg_indexes " <>
            "WHERE schemaname = 'public' AND tablename = 'provider_api_keys'"
        )

      assert Enum.any?(rows, fn [name] -> name =~ "provider_id_position" end)
    end

    test "request_logs acepta provider_model_id" do
      id = Ecto.UUID.generate()

      changeset =
        RequestLog.changeset(%RequestLog{}, %{
          model_requested: "some-model",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          subject_type: "user",
          group_member_id: Ecto.UUID.generate(),
          provider_model_id: id
        })

      assert Ecto.Changeset.get_change(changeset, :provider_model_id) == id
    end
  end

  describe "api keys" do
    test "crea, lista y busca keys de un proveedor" do
      provider = provider_fixture()
      first = api_key_fixture(provider)
      second = api_key_fixture(provider)

      assert [%ProviderApiKey{} = a, %ProviderApiKey{} = b] =
               Providers.list_api_keys_for_provider(provider.id)

      assert MapSet.new([a.id, b.id]) == MapSet.new([first.id, second.id])
      assert Providers.get_api_key!(first.id).id == first.id
      assert Providers.get_api_key(second.id).id == second.id
      assert Providers.active_api_key(provider.id).provider_id == provider.id
    end

    test "count_error_api_keys/0 cuenta sólo las que están en error" do
      provider = provider_fixture()
      _ok = api_key_fixture(provider)

      _error =
        api_key_fixture(provider, %{status: "error", error_reason: "http_401"})

      assert Providers.count_error_api_keys() == 1
    end

    test "reactivate_api_key/1 devuelve la key a active y limpia el error" do
      provider = provider_fixture()

      key =
        api_key_fixture(provider, %{
          status: "error",
          error_reason: "http_401",
          error_message: "invalid key",
          error_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert {:ok, reactivated} = Providers.reactivate_api_key(key)
      assert reactivated.status == "active"
      assert is_nil(reactivated.error_reason)
      assert is_nil(reactivated.error_message)
      assert is_nil(reactivated.error_at)
    end

    test "delete_api_key/1 borra la key y la desmonta de sus ofertas" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      other = api_key_fixture(provider)

      provider_model =
        provider_model_fixture(provider, %{use_default_api_key: false}, [key.id, other.id])

      assert {:ok, deleted} = Providers.delete_api_key(key)
      assert deleted.id == key.id
      assert Providers.get_api_key(key.id) == nil

      reloaded = reload_provider_model(provider_model.id)
      assert Enum.map(reloaded.api_key_links, & &1.api_key_id) == [other.id]
      assert Providers.effective_api_keys(reloaded) |> Enum.map(& &1.id) == [other.id]
    end
  end

  # ---------------------------------------------------------------------------
  # Orden de las keys: una sola cadena de fallback por proveedor
  # ---------------------------------------------------------------------------
  describe "orden de keys (cadena de fallback)" do
    test "create_api_key/1 añade al final y la primera posición es la default" do
      provider = provider_fixture()

      a = api_key_fixture(provider)
      b = api_key_fixture(provider)
      c = api_key_fixture(provider)

      keys = Providers.list_api_keys_for_provider(provider.id)

      assert Enum.map(keys, & &1.id) == [a.id, b.id, c.id]
      assert Enum.map(keys, & &1.position) == [1, 2, 3]
      assert Providers.get_provider!(provider.id).default_api_key_id == a.id
    end

    test "move_api_key/3 intercambia con la vecina y la default sigue a la primera" do
      provider = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)

      assert {:ok, moved} = Providers.move_api_key(provider, b.id, :up)
      assert Enum.map(moved, & &1.id) == [b.id, a.id]
      assert Enum.map(moved, & &1.position) == [1, 2]
      assert Providers.get_provider!(provider.id).default_api_key_id == b.id

      assert {:ok, back} = Providers.move_api_key(provider, b.id, :down)
      assert Enum.map(back, & &1.id) == [a.id, b.id]
      assert Providers.get_provider!(provider.id).default_api_key_id == a.id
    end

    test "move_api_key/3 no mueve en los extremos y rechaza una key ajena" do
      provider = provider_fixture()
      other = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)
      foreign = api_key_fixture(other)

      assert {:error, :noop} = Providers.move_api_key(provider, a.id, :up)
      assert {:error, :noop} = Providers.move_api_key(provider, b.id, :down)
      assert {:error, :not_found} = Providers.move_api_key(provider, foreign.id, :up)

      keys = Providers.list_api_keys_for_provider(provider.id)
      assert Enum.map(keys, & &1.id) == [a.id, b.id]
      assert Enum.map(keys, & &1.position) == [1, 2]
    end

    test "delete_api_key/1 renumera la cadena y hereda la default al nuevo frente" do
      provider = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)
      c = api_key_fixture(provider)

      assert {:ok, _deleted} = Providers.delete_api_key(a)

      keys = Providers.list_api_keys_for_provider(provider.id)
      assert Enum.map(keys, & &1.id) == [b.id, c.id]
      assert Enum.map(keys, & &1.position) == [1, 2]
      assert Providers.get_provider!(provider.id).default_api_key_id == b.id
    end

    test "borrar la última key deja la cadena vacía y limpia la default" do
      provider = provider_fixture()
      key = api_key_fixture(provider)

      assert {:ok, _deleted} = Providers.delete_api_key(key)

      assert Providers.list_api_keys_for_provider(provider.id) == []
      assert is_nil(Providers.get_provider!(provider.id).default_api_key_id)
    end

    test "set_default_api_key/2 mueve la key al frente y sincroniza el puntero" do
      provider = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)
      c = api_key_fixture(provider)

      assert {:ok, updated} = Providers.set_default_api_key(provider, c)
      assert updated.default_api_key_id == c.id

      keys = Providers.list_api_keys_for_provider(provider.id)
      assert Enum.map(keys, & &1.id) == [c.id, a.id, b.id]
      assert Enum.map(keys, & &1.position) == [1, 2, 3]
      assert Providers.get_provider!(provider.id).default_api_key_id == c.id
    end

    test "mover keys invalida el snapshot de ruteo tras el commit" do
      provider = provider_fixture()
      _a = api_key_fixture(provider)
      b = api_key_fixture(provider)

      # Entrada de ruteo propia de este test (id único): vive 60s.
      model_id = Ecto.UUID.generate()
      cache_key = {:model_routes, model_id, :global}
      Cache.fetch_routes(model_id, :global, fn -> [:snapshot] end)

      assert [{_key, [:snapshot], expires_before}] = :ets.lookup(Cache.table(), cache_key)
      assert expires_before > System.monotonic_time(:millisecond) + 1_000

      assert {:ok, _keys} = Providers.move_api_key(provider, b.id, :up)

      # `invalidate_all/0` acorta la caducidad a la ventana de stagger (≤1s) o
      # la borra: nunca deja el snapshot a 60s.
      case :ets.lookup(Cache.table(), cache_key) do
        [] ->
          :ok

        [{_key, [:snapshot], expires_after}] ->
          assert expires_after <= System.monotonic_time(:millisecond) + 1_000
      end
    end
  end

  describe "default_api_key" do
    test "set_default_api_key/2 apunta providers.default_api_key_id a la key" do
      provider = provider_fixture()
      key = api_key_fixture(provider)

      assert {:ok, updated} = Providers.set_default_api_key(provider, key)
      assert updated.default_api_key_id == key.id
      assert Providers.get_provider!(provider.id).default_api_key_id == key.id
    end

    test "rechaza una key de otro proveedor" do
      provider = provider_fixture()
      other_provider = provider_fixture()
      foreign_key = api_key_fixture(other_provider)

      assert {:error, :provider_mismatch} = Providers.set_default_api_key(provider, foreign_key)
      assert is_nil(Providers.get_provider!(provider.id).default_api_key_id)
    end

    test "borrar la default key limpia el puntero del proveedor" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      {:ok, _} = Providers.set_default_api_key(provider, key)

      assert {:ok, _} = Providers.delete_api_key(key)
      assert is_nil(Providers.get_provider!(provider.id).default_api_key_id)
    end
  end

  describe "provider models" do
    test "con la default key del proveedor queda enabled y usa esa key" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      {:ok, _} = Providers.set_default_api_key(provider, key)

      provider_model =
        provider_model_fixture(provider, %{use_default_api_key: true})

      assert provider_model.enabled

      reloaded = reload_provider_model(provider_model.id)
      assert Enum.map(Providers.effective_api_keys(reloaded), & &1.id) == [key.id]
    end

    test "sin default key queda enabled: false" do
      provider = provider_fixture()

      provider_model = provider_model_fixture(provider, %{use_default_api_key: true})

      refute provider_model.enabled
      assert Providers.effective_api_keys(reload_provider_model(provider_model.id)) == []
    end

    test "con pool propio queda enabled y las keys respetan el orden dado" do
      provider = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)
      c = api_key_fixture(provider)

      provider_model =
        provider_model_fixture(provider, %{use_default_api_key: false}, [c.id, a.id, b.id])

      assert provider_model.enabled

      reloaded = reload_provider_model(provider_model.id)
      assert Enum.map(Providers.effective_api_keys(reloaded), & &1.id) == [c.id, a.id, b.id]
      assert Enum.map(reloaded.api_key_links, & &1.position) |> Enum.sort() == [1, 2, 3]
    end

    test "sin keys queda enabled: false aunque pida la default" do
      provider = provider_fixture()

      provider_model =
        provider_model_fixture(provider, %{use_default_api_key: false})

      refute provider_model.enabled
    end

    test "list_provider_models/1 ordena por upstream_model y preloadea keys" do
      provider = provider_fixture()
      key = api_key_fixture(provider)

      b = provider_model_fixture(provider, %{upstream_model: "b-model"}, [key.id])
      a = provider_model_fixture(provider, %{upstream_model: "a-model"}, [key.id])

      assert [%ProviderModel{id: first}, %ProviderModel{id: second}] =
               Providers.list_provider_models(provider.id)

      assert first == a.id
      assert second == b.id
      assert Providers.get_provider_model!(b.id).upstream_model == "b-model"
    end

    test "set_provider_model_api_keys/2 reemplaza el pool y desactiva si queda vacío" do
      provider = provider_fixture()
      a = api_key_fixture(provider)
      b = api_key_fixture(provider)

      provider_model = provider_model_fixture(provider, %{use_default_api_key: false}, [a.id])
      assert provider_model.enabled

      assert {:ok, emptied} = Providers.set_provider_model_api_keys(provider_model, [])
      refute emptied.enabled

      assert {:ok, refilled} = Providers.set_provider_model_api_keys(provider_model, [b.id, a.id])
      assert Enum.map(Providers.effective_api_keys(refilled), & &1.id) == [b.id, a.id]
    end

    test "rechaza keys de otro proveedor" do
      provider = provider_fixture()
      other_provider = provider_fixture()
      foreign_key = api_key_fixture(other_provider)

      provider_model = provider_model_fixture(provider, %{use_default_api_key: false})

      assert {:error, :provider_mismatch} =
               Providers.set_provider_model_api_keys(provider_model, [foreign_key.id])
    end

    test "delete_provider_model/1 rechaza una oferta montada por una ruta" do
      provider = provider_fixture()
      key = api_key_fixture(provider)

      provider_model =
        provider_model_fixture(provider, %{use_default_api_key: false}, [key.id])

      model = model_fixture()

      {:ok, _route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      assert {:error, :in_use} = Providers.delete_provider_model(provider_model)
      assert Providers.get_provider_model(provider_model.id) != nil
    end

    test "delete_provider_model/1 borra una oferta libre" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      provider_model = provider_model_fixture(provider, %{}, [key.id])

      assert {:ok, _} = Providers.delete_provider_model(provider_model)
      assert Providers.get_provider_model(provider_model.id) == nil
    end
  end

  describe "model routes" do
    test "crea una ruta global y la lista" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      provider_model = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      assert {:ok, %ModelRoute{} = route} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: provider_model.id,
                 priority: 0
               })

      assert route.model_id == model.id
      assert route.provider_model_id == provider_model.id
      assert [%ModelRoute{id: id}] = Providers.list_routes(model.id)
      assert id == route.id
      assert ModelRoute.global_scope?(route)
    end

    test "acepta los structs de model y provider_model y valida el model_type" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      llm_model = model_fixture(%{model_type: "llm"})
      llm_provider_model = provider_model_fixture(provider, %{model_type: "llm"}, [key.id])

      assert {:ok, _} =
               Providers.create_route(%{model: llm_model, provider_model: llm_provider_model})

      image_provider_model = provider_model_fixture(provider, %{model_type: "image"}, [key.id])

      assert {:error, changeset} =
               Providers.create_route(%{model: llm_model, provider_model: image_provider_model})

      assert errors_on(changeset).provider_model_id
    end

    test "rechaza dos exclusividades a la vez" do
      {:ok, group} = Accounts.create_group(%{name: "Route group #{unique()}"})
      {:ok, service} = Accounts.create_service(%{name: "Route svc #{unique()}"})

      changeset =
        Providers.change_route(%ModelRoute{}, %{
          model_id: Ecto.UUID.generate(),
          provider_model_id: Ecto.UUID.generate(),
          exclusive_to_group_id: group.id,
          exclusive_to_service_id: service.id
        })

      assert errors_on(changeset).exclusive_to_group_member_id
    end

    test "la ruta global es única por (modelo, oferta)" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      provider_model = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      assert {:ok, _} =
               Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      assert {:error, changeset} =
               Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      errors = errors_on(changeset)
      assert Map.has_key?(errors, :model_id) or Map.has_key?(errors, :provider_model_id)
    end

    test "list_routes_for_member incluye global + grupo y excluye otras ofertas" do
      {:ok, group} = Accounts.create_group(%{name: "Routes member #{unique()}"})

      {:ok, user} =
        Accounts.register_user(%{
          email: "routes-#{unique()}@example.com",
          name: "R",
          password: "password-#{unique()}-secret1"
        })

      {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})

      provider = provider_fixture()
      key = api_key_fixture(provider)
      global_pm = provider_model_fixture(provider, %{}, [key.id])
      group_pm = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      {:ok, global_route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: global_pm.id})

      {:ok, group_route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: group_pm.id,
          exclusive_to_group_id: group.id
        })

      routes = Providers.list_routes_for_member(model.id, member.id, group.id)
      ids = Enum.map(routes, & &1.id)

      assert global_route.id in ids
      assert group_route.id in ids
      assert ModelRoute.scope(group_route) == :group
    end

    test "list_routes_for_service incluye global + servicio" do
      {:ok, service} = Accounts.create_service(%{name: "Routes service #{unique()}"})

      provider = provider_fixture()
      key = api_key_fixture(provider)
      global_pm = provider_model_fixture(provider, %{}, [key.id])
      service_pm = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      {:ok, global_route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: global_pm.id})

      {:ok, service_route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: service_pm.id,
          exclusive_to_service_id: service.id
        })

      ids = Providers.list_routes_for_service(model.id, service.id) |> Enum.map(& &1.id)

      assert global_route.id in ids
      assert service_route.id in ids
    end

    test "reorder_routes/2 reescribe prioridades en el orden dado" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      pm_a = provider_model_fixture(provider, %{}, [key.id])
      pm_b = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      {:ok, route_a} =
        Providers.create_route(%{model_id: model.id, provider_model_id: pm_a.id, priority: 1})

      {:ok, route_b} =
        Providers.create_route(%{model_id: model.id, provider_model_id: pm_b.id, priority: 2})

      assert {:ok, :reordered} = Providers.reorder_routes(model.id, [route_b.id, route_a.id])

      priorities =
        Providers.list_routes(model.id)
        |> Map.new(&{&1.id, &1.priority})

      assert priorities[route_b.id] == 1
      assert priorities[route_a.id] == 2
    end

    test "delete_route/1 borra la ruta" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      provider_model = provider_model_fixture(provider, %{}, [key.id])
      model = model_fixture()

      {:ok, route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      assert {:ok, _} = Providers.delete_route(route)
      assert Providers.get_route(route.id) == nil
    end
  end

  describe "ProviderLimits.effective_limits/2" do
    test "hereda del proveedor y aplica los overrides de la oferta" do
      provider = %Provider{
        max_rpm: 100,
        max_concurrent: 10,
        max_concurrent_per_user: 2,
        receive_timeout_ms: 5_000,
        first_token_timeout_ms: 8_000
      }

      provider_model = %ProviderModel{
        max_rpm: 50,
        receive_timeout_ms: 1_500,
        first_token_timeout_ms: 45_000
      }

      assert ProviderLimits.effective_limits(provider, provider_model) == %{
               max_rpm: 50,
               max_concurrent: 10,
               max_concurrent_per_user: 2,
               receive_timeout_ms: 1_500,
               first_token_timeout_ms: 45_000,
               daily_limit: :none
             }
    end

    test "sin oferta devuelve los límites del proveedor" do
      provider = %Provider{max_rpm: 7, max_concurrent: 3}

      assert ProviderLimits.effective_limits(provider) == %{
               max_rpm: 7,
               max_concurrent: 3,
               max_concurrent_per_user: nil,
               receive_timeout_ms: ProviderLimits.default_receive_timeout_ms(),
               first_token_timeout_ms: ProviderLimits.default_first_token_timeout_ms(),
               daily_limit: :none
             }
    end

    test "los overrides nil de la oferta no pisan al proveedor" do
      provider = %Provider{max_rpm: 12, receive_timeout_ms: 9_000}
      provider_model = %ProviderModel{}

      assert ProviderLimits.effective_limits(provider, provider_model) == %{
               max_rpm: 12,
               max_concurrent: nil,
               max_concurrent_per_user: nil,
               receive_timeout_ms: 9_000,
               first_token_timeout_ms: ProviderLimits.default_first_token_timeout_ms(),
               # El tope diario no se hereda: sin unidad en la oferta, no hay
               # tope, aunque el proveedor tenga límites de tasa.
               daily_limit: :none
             }
    end

    test "first_token_timeout_ms/2 resuelve oferta → proveedor → global" do
      provider = %Provider{first_token_timeout_ms: 30_000}
      provider_model = %ProviderModel{first_token_timeout_ms: 60_000}

      assert ProviderLimits.first_token_timeout_ms(provider, provider_model) == 60_000
      assert ProviderLimits.first_token_timeout_ms(provider) == 30_000

      assert ProviderLimits.first_token_timeout_ms(%Provider{}) ==
               ProviderLimits.default_first_token_timeout_ms()

      assert ProviderLimits.first_token_timeout_ms(%Provider{}, %ProviderModel{}) ==
               ProviderLimits.default_first_token_timeout_ms()
    end

    test "best_effort_tier defaults to false and first_token_timeout_ms validates > 0" do
      provider = provider_fixture()
      key = api_key_fixture(provider)

      provider_model = provider_model_fixture(provider, %{}, [key.id])
      refute provider_model.best_effort_tier

      {:ok, flagged} =
        Providers.update_provider_model(provider_model, %{
          best_effort_tier: true,
          first_token_timeout_ms: 45_000
        })

      flagged = reload_provider_model(flagged.id)
      assert flagged.best_effort_tier
      assert flagged.first_token_timeout_ms == 45_000

      assert {:error, changeset} =
               Providers.update_provider_model(flagged, %{first_token_timeout_ms: 0})

      assert errors_on(changeset).first_token_timeout_ms
    end

    test "receive_timeout_ms/1 sigue funcionando" do
      assert ProviderLimits.receive_timeout_ms(%Provider{receive_timeout_ms: 4_000}) == 4_000

      assert ProviderLimits.receive_timeout_ms(%Provider{}) ==
               ProviderLimits.default_receive_timeout_ms()
    end
  end

  describe "delete_provider/1" do
    test "arrastra rutas, ofertas y keys del proveedor" do
      provider = provider_fixture()
      key = api_key_fixture(provider)
      {:ok, _} = Providers.set_default_api_key(provider, key)

      provider_model = provider_model_fixture(provider, %{use_default_api_key: true})
      model = model_fixture()

      {:ok, _route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      provider = Providers.get_provider!(provider.id)

      assert {:ok, _} = Providers.delete_provider(provider)
      assert Providers.get_provider(provider.id) == nil
      assert Providers.get_api_key(key.id) == nil
      assert Providers.get_provider_model(provider_model.id) == nil
      assert Providers.list_all_routes(model.id) == []
    end
  end

  describe "MarketPrices.model_lanes_for_lookup/1" do
    test "lee routes -> provider_model -> provider" do
      provider = provider_fixture(%{key: "v2-lab-#{unique()}"})
      key = api_key_fixture(provider)
      provider_model = provider_model_fixture(provider, %{upstream_model: "up-model"}, [key.id])
      model = model_fixture()

      {:ok, _route} =
        Providers.create_route(%{model_id: model.id, provider_model_id: provider_model.id})

      model =
        Repo.preload(model, routes: [provider_model: :provider])

      assert MarketPrices.model_lanes_for_lookup(model) == [{provider.key, "up-model"}]
    end
  end
end
