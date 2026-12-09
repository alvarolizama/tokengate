defmodule Tokengate.Routing.RouterTest do
  @moduledoc """
  Tests for `Tokengate.Routing.Router`.

  A route is `model_route → provider_model → provider + api_key`: the model
  alias mounts OFFERS (`provider_models`) through ROUTES (`model_routes`), and
  each offer carries the keys that may serve it (the provider's default key or
  its own ordered pool).

  Uses the real `CircuitBreakerManager` (started by the app tree) with unique
  key ids per test to avoid state leakage. The `StickyTracker` singleton is also
  live (priority stickiness); tests that need determinism pass a nil
  api_key_hash or unique hashes.

  async: false because the app-tree singletons (StickyTracker ETS table,
  CircuitBreakerManager, CredentialHealth) are shared process state not
  isolated per-test.
  """

  use Tokengate.DataCase, async: false
  alias Tokengate.Providers
  alias Tokengate.Routing.{Router, CircuitBreakerManager, CredentialHealth, StickyTracker}

  setup do
    # The Routing.Cache ETS table persists across tests (it's owned by the
    # app-tree GenServer, not the test). Clear it so fixtures from one test
    # don't leak into the next through the 60s cache TTL.
    Tokengate.Routing.Cache.invalidate_all()

    # Soft health is also app-tree state: a degraded mark from one test would
    # sink a same-named key in the next one.
    if :ets.whereis(:tokengate_credential_health) != :undefined do
      :ets.delete_all_objects(:tokengate_credential_health)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Test-only schemas for FK parent tables owned by the Accounts context.
  # (Same pattern as ProvidersTest — avoids depending on Accounts context
  # which may not be compiled in isolation.)
  # ---------------------------------------------------------------------------

  defmodule TestGroup do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key {:id, :binary_id, autogenerate: true}
    @foreign_key_type :binary_id

    schema "groups" do
      field :name, :string
      field :default_concurrency_limit, :integer, default: 5
      field :default_rpm_limit, :integer, default: 60
      timestamps(type: :utc_datetime)
    end

    def changeset(group, attrs) do
      group
      |> cast(attrs, [:name, :default_concurrency_limit, :default_rpm_limit])
      |> validate_required([:name])
    end
  end

  defmodule TestUser do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key {:id, :binary_id, autogenerate: true}
    @foreign_key_type :binary_id

    schema "users" do
      field :email, :string
      field :name, :string
      field :password_hash, :string
      field :global_role, :string, default: "user"
      timestamps(type: :utc_datetime)
    end

    def changeset(user, attrs) do
      user
      |> cast(attrs, [:email, :name, :password_hash, :global_role])
      |> validate_required([:email, :name, :password_hash])
    end
  end

  defmodule TestGroupMember do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key {:id, :binary_id, autogenerate: true}
    @foreign_key_type :binary_id

    schema "group_members" do
      field :extra_concurrency, :integer
      field :status, :string, default: "active"
      belongs_to :group, TestGroup
      belongs_to :user, TestUser
      timestamps(type: :utc_datetime)
    end

    def changeset(member, attrs) do
      member
      |> cast(attrs, [:group_id, :user_id, :status])
      |> validate_required([:group_id, :user_id])
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp group_fixture(attrs \\ %{}) do
    {:ok, group} =
      %TestGroup{}
      |> TestGroup.changeset(Map.merge(%{name: "Engineering"}, attrs))
      |> Repo.insert()

    group
  end

  defp user_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    {:ok, user} =
      %TestUser{}
      |> TestUser.changeset(
        Map.merge(
          %{email: "user-#{unique}@example.com", name: "User #{unique}", password_hash: "hash"},
          attrs
        )
      )
      |> Repo.insert()

    user
  end

  defp group_member_fixture(group, attrs \\ %{}) do
    {:ok, member} =
      %TestGroupMember{}
      |> TestGroupMember.changeset(
        Map.merge(%{group_id: group.id, user_id: user_fixture().id}, attrs)
      )
      |> Repo.insert()

    member
  end

  defp provider_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        name: "Provider-#{unique}",
        base_url: "https://api.example.com"
      })

    {:ok, provider} = Providers.create_provider(attrs)
    provider
  end

  defp api_key_fixture(provider, attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        provider_id: provider.id,
        name: "key-#{unique}",
        api_key_encrypted: "sk-test-#{unique}",
        status: "active"
      })

    {:ok, api_key} = Providers.create_api_key(attrs)
    api_key
  end

  defp model_fixture(attrs) do
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        name: "model-#{unique}",
        context_window: 128_000
      })

    {:ok, model} = Providers.create_model(attrs)
    model
  end

  # One OFFER of `provider` (`upstream_model`) with `keys` as its ordered pool,
  # mounted on `model` through a route. `attrs` may carry `:upstream_model`,
  # `:priority`, `:enabled` and any exclusive scope id.
  defp route_fixture(model, provider, keys, attrs \\ %{}) do
    keys = List.wrap(keys)
    unique = System.unique_integer([:positive])

    {:ok, provider_model} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: Map.get(attrs, :upstream_model, "upstream-#{unique}"),
          model_type: model.model_type,
          use_default_api_key: false,
          enabled: true
        },
        Enum.map(keys, & &1.id)
      )

    {:ok, route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: provider_model.id,
        priority: Map.get(attrs, :priority, 1),
        enabled: Map.get(attrs, :enabled, true),
        scope: Map.get(attrs, :scope),
        exclusive_to_group_id: Map.get(attrs, :exclusive_to_group_id),
        exclusive_to_group_member_id: Map.get(attrs, :exclusive_to_group_member_id),
        exclusive_to_service_id: Map.get(attrs, :exclusive_to_service_id)
      })

    %{route: route, provider_model: provider_model, api_key: hd(keys)}
  end

  # One OFFER of `provider` that INHERITS the provider's key chain
  # (`use_default_api_key: true`), mounted on `model` through a route. The chain
  # itself is the provider's ordered `provider_api_keys`.
  defp inherit_route_fixture(model, provider, attrs) do
    unique = System.unique_integer([:positive])

    {:ok, provider_model} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: Map.get(attrs, :upstream_model, "inherited-#{unique}"),
        model_type: model.model_type,
        use_default_api_key: true,
        enabled: true
      })

    {:ok, route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: provider_model.id,
        priority: Map.get(attrs, :priority, 1),
        enabled: true
      })

    %{route: route, provider_model: provider_model}
  end

  # Builds a full routing fixture: group, member, model (granted to group),
  # provider + active key, an offer for `upstream_model` and a global route.
  defp full_setup(opts \\ []) do
    group = group_fixture()
    member = group_member_fixture(group)

    model_name = Keyword.get(opts, :model_name, "gpt-4")
    model = model_fixture(%{name: model_name})
    {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

    provider = provider_fixture()
    api_key = api_key_fixture(provider, %{status: "active"})

    mounted =
      route_fixture(model, provider, [api_key], %{
        upstream_model: Keyword.get(opts, :provider_model, "gpt-4-turbo"),
        priority: Keyword.get(opts, :priority, 1)
      })

    member = Repo.preload(member, [:group])

    %{
      group: group,
      member: member,
      model: model,
      provider: provider,
      api_key: api_key,
      route: mounted.route,
      provider_model: mounted.provider_model
    }
  end

  # ---------------------------------------------------------------------------
  # route/3 happy path
  # ---------------------------------------------------------------------------

  describe "route/3 capability sets" do
    test "chat capability [llm, decision] accepts a decision model" do
      setup = full_setup(model_name: "jev-#{System.unique_integer([:positive])}")

      setup.model
      |> Ecto.Changeset.change(model_type: "decision")
      |> Repo.update!()

      assert {:ok, route} =
               Router.route(setup.model.name, setup.member, %{capability: ["llm", "decision"]})

      assert route.model.name == setup.model.name
    end

    test "embedding capability still rejects a decision model" do
      setup = full_setup(model_name: "jev-#{System.unique_integer([:positive])}")

      setup.model
      |> Ecto.Changeset.change(model_type: "decision")
      |> Repo.update!()

      assert {:error, :model_type_mismatch} =
               Router.route(setup.model.name, setup.member, %{capability: "embedding"})
    end
  end

  describe "route/3 happy path" do
    test "resolves model, route, offer, provider and key" do
      f = full_setup()

      assert {:ok, route} = Router.route(f.model.name, f.member)

      assert route.model.id == f.model.id
      assert route.model_route.id == f.route.id
      assert route.provider_model.id == f.provider_model.id
      assert route.provider.id == f.provider.id
      assert route.api_key.id == f.api_key.id
      assert route.model_responded == "gpt-4-turbo"
    end

    test "works without group preloaded (preloads internally)" do
      f = full_setup()
      member = Map.put(f.member, :group, nil)

      assert {:ok, route} = Router.route(f.model.name, member)
      assert route.model.id == f.model.id
    end

    test "a lab-prefixed upstream id travels to the wire UNCHANGED (no stripping)" do
      f = full_setup()

      # The id saved for the offer carries a lab prefix; the gateway must NOT
      # de-prefix it — the upstream is the only authority on its own ids.
      {:ok, _} =
        f.provider_model
        |> Ecto.Changeset.change(upstream_model: "zai/glm-5.3")
        |> Repo.update()

      assert {:ok, route} = Router.route(f.model.name, f.member)

      assert route.model_responded == "zai/glm-5.3"
    end

    test "route_by_model_id resolves a model the member was not granted" do
      f = full_setup()
      other_group = group_fixture(%{name: "Other"})
      stranger = group_member_fixture(other_group)
      stranger = Repo.preload(stranger, [:group])

      # Not in the stranger's ACL...
      assert {:error, :model_not_found} = Router.route(f.model.name, stranger)

      # ...but the SmartRouter door resolves it by id.
      assert {:ok, route} = Router.route_by_model_id(f.model.id, stranger)
      assert route.model.id == f.model.id
    end
  end

  # ---------------------------------------------------------------------------
  # model_not_found / access control
  # ---------------------------------------------------------------------------

  describe "access control" do
    test "returns model_not_found when model is not accessible (no group grant)" do
      group = group_fixture()
      member = group_member_fixture(group)

      model = model_fixture(%{name: "claude"})

      member = Repo.preload(member, [:group])

      assert {:error, :model_not_found} = Router.route(model.name, member)
    end

    test "extra model grant makes an otherwise-ungranted model accessible" do
      group = group_fixture()
      member = group_member_fixture(group)

      model = model_fixture(%{name: "claude"})
      {:ok, _} = Providers.grant_extra_model(member.id, model.id)

      provider = provider_fixture()
      api_key = api_key_fixture(provider, %{status: "active"})

      route_fixture(model, provider, [api_key], %{upstream_model: "claude-3"})

      member = Repo.preload(member, [:group])

      assert {:ok, route} = Router.route(model.name, member)
      assert route.model.id == model.id
      assert route.model_responded == "claude-3"
    end

    test "returns model_not_found for a name that does not exist at all" do
      f = full_setup()

      assert {:error, :model_not_found} = Router.route("nonexistent-model", f.member)
    end

    # C6: la lista de accesibles se consultaba en CADA request (y en cada
    # reintento). `route/3` debe poblarla en el cache ETS con la clave
    # (group_id, member_id) — la misma con la que Providers invalida.
    test "route/3 caches the accessible models per (group, member)" do
      f = full_setup()

      assert {:ok, _route} = Router.route(f.model.name, f.member)

      key = {:accessible_models, f.group.id, f.member.id}

      assert [{^key, models, _expires_at}] =
               :ets.lookup(Tokengate.Routing.Cache.table(), key)

      assert Enum.any?(models, &(&1.id == f.model.id))
    end

    test "route/3 caches the routes per (model, scope)" do
      f = full_setup()

      assert {:ok, _route} = Router.route(f.model.name, f.member)

      key = {:model_routes, f.model.id, f.group.id}

      assert [{^key, routes, _expires_at}] = :ets.lookup(Tokengate.Routing.Cache.table(), key)
      assert Enum.any?(routes, &(&1.id == f.route.id))
    end

    test "an expired entry is treated as a miss (TTL on read)" do
      table = Tokengate.Routing.Cache.table()
      stale_deadline = System.monotonic_time(:millisecond) - 1

      :ets.insert(
        table,
        {{:accessible_models, "group-expired", "member-expired"}, [:stale], stale_deadline}
      )

      computed =
        Tokengate.Routing.Cache.fetch_accessible_models("group-expired", "member-expired", fn ->
          [:fresh]
        end)

      assert computed == [:fresh]
    end
  end

  # ---------------------------------------------------------------------------
  # no_providers_configured / no eligible key
  # ---------------------------------------------------------------------------

  describe "provider / key errors" do
    test "returns no_providers_configured when the model has no enabled route" do
      f = full_setup()
      {:ok, _} = Providers.update_route(f.route, %{enabled: false})

      assert {:error, :no_providers_configured} = Router.route(f.model.name, f.member)
    end

    test "returns no_providers_configured when the only offer is disabled" do
      f = full_setup()
      {:ok, _} = Providers.update_provider_model(f.provider_model, %{enabled: false})

      assert {:error, :no_providers_configured} = Router.route(f.model.name, f.member)
    end

    test "returns no_providers_configured when the provider is not active" do
      f = full_setup()
      {:ok, _} = Providers.update_provider(f.provider, %{status: "disabled"})

      assert {:error, :no_providers_configured} = Router.route(f.model.name, f.member)
    end

    test "an offer without an active key is dropped" do
      group = group_fixture()
      member = group_member_fixture(group)

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider = provider_fixture()
      disabled = api_key_fixture(provider, %{status: "disabled"})

      route_fixture(model, provider, [disabled])

      member = Repo.preload(member, [:group])

      assert {:error, :no_available_provider} = Router.route(model.name, member)
    end

    test "a key disabled AFTER the routes were cached stops serving" do
      f = full_setup()
      assert {:ok, _route} = Router.route(f.model.name, f.member)

      # Auto-disabled by the proxy (401/402/403): the disabled set is read on
      # every request, so the cached route list cannot resurrect it.
      {:ok, _} = Providers.update_api_key(f.api_key, %{status: "error"})

      assert {:error, :no_available_provider} = Router.route(f.model.name, f.member)
    end
  end

  # ---------------------------------------------------------------------------
  # Strategy: priority
  # ---------------------------------------------------------------------------

  describe "priority selection" do
    test "picks the best-priority route" do
      f = full_setup()

      provider2 = provider_fixture()
      key2 = api_key_fixture(provider2, %{status: "active"})
      second = route_fixture(f.model, provider2, [key2], %{priority: 10})

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.priority == 1
      assert route.model_route.id == f.route.id
      assert is_binary(second.route.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Two-level failover: key -> next key -> next offer
  # ---------------------------------------------------------------------------

  describe "key-level failover" do
    test "an offer with two keys serves the second once the first is excluded" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "multi-key"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider = provider_fixture()
      key1 = api_key_fixture(provider)
      key2 = api_key_fixture(provider)

      mounted = route_fixture(model, provider, [key1, key2], %{upstream_model: "multi"})

      member = Repo.preload(member, [:group])

      assert {:ok, first} = Router.route(model.name, member)
      assert first.api_key.id == key1.id
      assert first.model_route.id == mounted.route.id
      assert first.model_responded == "multi"

      # The first key failed upstream: the SAME offer answers with key #2.
      assert {:ok, second} =
               Router.route(model.name, member, %{exclude_api_key_ids: [key1.id]})

      assert second.api_key.id == key2.id
      assert second.model_route.id == mounted.route.id
    end

    test "an inherited offer burns the provider's whole chain before the next offer" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "inherited-chain"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider_a = provider_fixture()
      key1 = api_key_fixture(provider_a)
      key2 = api_key_fixture(provider_a)

      inherited =
        inherit_route_fixture(model, provider_a, %{priority: 1, upstream_model: "inherit-a"})

      provider_b = provider_fixture()
      key_b = api_key_fixture(provider_b)
      fallback = route_fixture(model, provider_b, [key_b], %{priority: 5})

      member = Repo.preload(member, [:group])

      # 1) The head of the provider's chain serves the inherited offer.
      assert {:ok, first} = Router.route(model.name, member)
      assert first.model_route.id == inherited.route.id
      assert first.api_key.id == key1.id
      assert first.model_responded == "inherit-a"

      # 2) The first key failed upstream: the SAME offer answers with the
      #    provider's SECOND key (the inherited chain, not just the default).
      assert {:ok, second} =
               Router.route(model.name, member, %{exclude_api_key_ids: [key1.id]})

      assert second.model_route.id == inherited.route.id
      assert second.api_key.id == key2.id
      assert second.model_responded == "inherit-a"

      # 3) Chain exhausted: only now does the cascade jump to the next offer.
      assert {:ok, third} =
               Router.route(model.name, member, %{
                 exclude_api_key_ids: [key1.id, key2.id]
               })

      assert third.model_route.id == fallback.route.id
      assert third.api_key.id == key_b.id
    end

    test "excluding both keys falls through to the next offer" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "failover"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider_a = provider_fixture()
      key1 = api_key_fixture(provider_a)
      key2 = api_key_fixture(provider_a)
      route_a = route_fixture(model, provider_a, [key1, key2], %{priority: 1})

      provider_b = provider_fixture()
      key_b = api_key_fixture(provider_b)
      route_b = route_fixture(model, provider_b, [key_b], %{priority: 5})

      member = Repo.preload(member, [:group])

      assert {:ok, route} =
               Router.route(model.name, member, %{
                 exclude_api_key_ids: [key1.id, key2.id]
               })

      assert route.model_route.id == route_b.route.id
      assert route.api_key.id == key_b.id
      refute route.model_route.id == route_a.route.id
    end

    test "excluding the provider_model drops the whole offer, keys included" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "pm-exclude"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider_a = provider_fixture()
      key_a1 = api_key_fixture(provider_a)
      key_a2 = api_key_fixture(provider_a)
      route_a = route_fixture(model, provider_a, [key_a1, key_a2], %{priority: 1})

      provider_b = provider_fixture()
      key_b = api_key_fixture(provider_b)
      route_b = route_fixture(model, provider_b, [key_b], %{priority: 5})

      member = Repo.preload(member, [:group])

      # A provider-side limit (RPM/concurrency) is a property of the OFFER: its
      # sibling key would hit the same gate, so the cascade skips it whole.
      assert {:ok, route} =
               Router.route(model.name, member, %{
                 exclude_provider_model_ids: [route_a.provider_model.id]
               })

      assert route.model_route.id == route_b.route.id
    end

    test "excluding every candidate returns no_available_provider" do
      f = full_setup()

      provider2 = provider_fixture()
      key2 = api_key_fixture(provider2, %{status: "active"})
      route_fixture(f.model, provider2, [key2], %{priority: 10})

      assert {:error, :no_available_provider} =
               Router.route(f.model.name, f.member, %{
                 exclude_api_key_ids: [f.api_key.id, key2.id]
               })
    end

    test "the legacy :exclude_credential_ids key still excludes keys" do
      f = full_setup()

      provider2 = provider_fixture()
      key2 = api_key_fixture(provider2, %{status: "active"})
      route_fixture(f.model, provider2, [key2], %{priority: 10})

      assert {:ok, route} =
               Router.route(f.model.name, f.member, %{}, exclude_credential_ids: [f.api_key.id])

      assert route.api_key.id == key2.id
    end
  end

  # ---------------------------------------------------------------------------
  # record_outcome / breaker integration
  # ---------------------------------------------------------------------------

  describe "record_outcome/2" do
    test "success records to the breaker" do
      f = full_setup()

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert :ok = Router.record_outcome(route, :success)

      assert CircuitBreakerManager.status(route.api_key.id) == :closed
    end

    test "failure records to the breaker; consecutive server_errors trip it to :open" do
      f = full_setup()

      assert {:ok, route} = Router.route(f.model.name, f.member)
      key_id = route.api_key.id

      CircuitBreakerManager.reset(key_id)

      for _ <- 1..15 do
        assert :ok = Router.record_outcome(route, {:failure, :server_error})
      end

      assert CircuitBreakerManager.status(key_id) == :open
      assert CircuitBreakerManager.allow?(key_id) == false
    end

    test "rate_limited failures trip the breaker" do
      f = full_setup()

      assert {:ok, route} = Router.route(f.model.name, f.member)
      key_id = route.api_key.id

      CircuitBreakerManager.reset(key_id)

      for _ <- 1..15 do
        assert :ok = Router.record_outcome(route, {:failure, :rate_limited})
      end

      assert CircuitBreakerManager.status(key_id) == :open
      assert CircuitBreakerManager.allow?(key_id) == false
    end

    test "record_outcome tolerates the pre-S2 `credential` shape" do
      f = full_setup()
      key_id = f.api_key.id

      CircuitBreakerManager.reset(key_id)

      assert :ok =
               Router.record_outcome(%{credential: %{id: key_id}}, {:failure, :server_error})

      assert CircuitBreakerManager.details(key_id).failures == 1
    end
  end

  # ---------------------------------------------------------------------------
  # models_for/1
  # ---------------------------------------------------------------------------

  describe "models_for/1" do
    test "returns only accessible models with correct shape" do
      group = group_fixture()
      member = group_member_fixture(group)

      model1 = model_fixture(%{name: "gpt-4", context_window: 128_000})
      _alias2 = model_fixture(%{name: "claude-3", context_window: 200_000})

      {:ok, _} = Providers.grant_model_to_group(group.id, model1.id)

      member = Repo.preload(member, [:group])

      models = Router.models_for(member)
      names = Enum.map(models, & &1.id)

      assert "gpt-4" in names
      refute "claude-3" in names

      [model] = models
      assert model.object == "model"
      assert model.context_window == 128_000
      assert model.owned_by == "tokengate"
    end

    test "includes extra-model grants" do
      group = group_fixture()
      member = group_member_fixture(group)

      model1 = model_fixture(%{name: "gpt-4", context_window: 128_000})
      model2 = model_fixture(%{name: "claude-3", context_window: 200_000})

      {:ok, _} = Providers.grant_model_to_group(group.id, model1.id)
      {:ok, _} = Providers.grant_extra_model(member.id, model2.id)

      member = Repo.preload(member, [:group])

      ids = Router.models_for(member) |> Enum.map(& &1.id) |> MapSet.new()

      assert MapSet.member?(ids, "gpt-4")
      assert MapSet.member?(ids, "claude-3")
    end
  end

  # ---------------------------------------------------------------------------
  # Exclusive scope
  # ---------------------------------------------------------------------------

  describe "router scope" do
    test "a router route serves only requests the SmartRouter decided" do
      group = group_fixture(%{name: "Group A"})
      member = Repo.preload(group_member_fixture(group), [:group])

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      global_provider = provider_fixture()
      global_key = api_key_fixture(global_provider)

      global =
        route_fixture(model, global_provider, [global_key], %{
          upstream_model: "gpt-4-global",
          priority: 1
        })

      router_provider = provider_fixture()
      router_key = api_key_fixture(router_provider)

      routed =
        route_fixture(model, router_provider, [router_key], %{
          upstream_model: "gpt-4-router",
          priority: 1,
          scope: "router"
        })

      # Petición directa: la ruta del ruteador no aplica.
      assert {:ok, direct} = Router.route(model.name, member)
      assert direct.model_route.id == global.route.id
      assert direct.model_responded == "gpt-4-global"

      # Petición que decidió el SmartRouter: sale por la oferta que el operador
      # amarró al modelo.
      assert {:ok, via_router} = Router.route(model.name, member, %{from_router: true})
      assert via_router.model_route.id == routed.route.id
      assert via_router.api_key.id == router_key.id
      assert via_router.model_responded == "gpt-4-router"
    end

    test "the router route wins over the consumer's exclusive route" do
      group = group_fixture(%{name: "Group A"})
      member = Repo.preload(group_member_fixture(group), [:group])

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      group_provider = provider_fixture()
      group_key = api_key_fixture(group_provider)

      exclusive =
        route_fixture(model, group_provider, [group_key], %{
          upstream_model: "gpt-4-group",
          priority: 1,
          exclusive_to_group_id: group.id
        })

      router_provider = provider_fixture()
      router_key = api_key_fixture(router_provider)

      routed =
        route_fixture(model, router_provider, [router_key], %{
          upstream_model: "gpt-4-router",
          priority: 1,
          scope: "router"
        })

      assert {:ok, direct} = Router.route(model.name, member)
      assert direct.model_route.id == exclusive.route.id

      assert {:ok, via_router} = Router.route(model.name, member, %{from_router: true})
      assert via_router.model_route.id == routed.route.id
    end
  end

  describe "exclusive scope" do
    test "a group-exclusive route is never selected for a member of another group" do
      group_a = group_fixture(%{name: "Group A"})
      group_b = group_fixture(%{name: "Group B"})
      member_b = group_member_fixture(group_b)

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group_a.id, model.id)
      {:ok, _} = Providers.grant_model_to_group(group_b.id, model.id)

      global_provider = provider_fixture()
      global_key = api_key_fixture(global_provider)

      global =
        route_fixture(model, global_provider, [global_key], %{
          upstream_model: "gpt-4-global",
          priority: 1
        })

      group_a_provider = provider_fixture()
      group_a_key = api_key_fixture(group_a_provider)

      route_fixture(model, group_a_provider, [group_a_key], %{
        upstream_model: "gpt-4-group-a",
        priority: 1,
        exclusive_to_group_id: group_a.id
      })

      member_b = Repo.preload(member_b, [:group])

      assert {:ok, route} = Router.route(model.name, member_b)
      assert route.model_route.id == global.route.id
      assert route.api_key.id == global_key.id
      assert route.model_responded == "gpt-4-global"
    end

    test "a group-exclusive route is picked first (priority -1) for its own group" do
      group_a = group_fixture(%{name: "Group A"})
      member_a = group_member_fixture(group_a)

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group_a.id, model.id)

      global_provider = provider_fixture()
      global_key = api_key_fixture(global_provider)

      route_fixture(model, global_provider, [global_key], %{
        upstream_model: "gpt-4-global",
        priority: 1
      })

      group_a_provider = provider_fixture()
      group_a_key = api_key_fixture(group_a_provider)

      exclusive =
        route_fixture(model, group_a_provider, [group_a_key], %{
          upstream_model: "gpt-4-group-a",
          priority: 1,
          exclusive_to_group_id: group_a.id
        })

      member_a = Repo.preload(member_a, [:group])

      assert {:ok, route} = Router.route(model.name, member_a)
      assert route.model_route.id == exclusive.route.id
      assert route.api_key.id == group_a_key.id
      assert route.model_responded == "gpt-4-group-a"
    end

    test "member-exclusive route is picked for the owner but skipped for groupmates" do
      group = group_fixture()
      owner = group_member_fixture(group)
      groupmate = group_member_fixture(group)

      model = model_fixture(%{name: "gpt-4"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      global_provider = provider_fixture()
      global_key = api_key_fixture(global_provider)

      global =
        route_fixture(model, global_provider, [global_key], %{
          upstream_model: "gpt-4-global",
          priority: 1
        })

      member_provider = provider_fixture()
      member_key = api_key_fixture(member_provider)

      route_fixture(model, member_provider, [member_key], %{
        upstream_model: "gpt-4-owner",
        priority: 1,
        exclusive_to_group_member_id: owner.id
      })

      owner = Repo.preload(owner, [:group])
      groupmate = Repo.preload(groupmate, [:group])

      assert {:ok, owner_route} = Router.route(model.name, owner)
      assert owner_route.model_responded == "gpt-4-owner"

      assert {:ok, mate_route} = Router.route(model.name, groupmate)
      assert mate_route.model_route.id == global.route.id
      assert mate_route.model_responded == "gpt-4-global"
    end
  end

  # ---------------------------------------------------------------------------
  # primary_tariff
  # ---------------------------------------------------------------------------

  describe "primary_tariff/2" do
    test "reads the rates of the top visible offer" do
      f = full_setup()

      {:ok, _} =
        Providers.update_provider_model(f.provider_model, %{
          input_cost_per_million: Decimal.new("3"),
          output_cost_per_million: Decimal.new("15")
        })

      Tokengate.Routing.Cache.invalidate_all()

      assert %{provider_model: "gpt-4-turbo"} =
               tariff = Router.primary_tariff(f.model.id, f.member)

      assert Decimal.equal?(tariff.input_cost_per_million, Decimal.new("3"))
      assert Decimal.equal?(tariff.output_cost_per_million, Decimal.new("15"))
    end

    test "nil when the model has no visible route" do
      group = group_fixture()
      member = group_member_fixture(group)
      member = Repo.preload(member, [:group])

      model = model_fixture(%{name: "unrouted"})

      assert Router.primary_tariff(model.id, member) == nil
    end
  end

  # ---------------------------------------------------------------------------
  # Health
  # ---------------------------------------------------------------------------

  describe "health-aware selection" do
    test "a degraded offer sinks below a healthy one with worse priority" do
      f = full_setup()

      provider2 = provider_fixture()
      key2 = api_key_fixture(provider2, %{status: "active"})
      route_fixture(f.model, provider2, [key2], %{priority: 5})

      :ok = CredentialHealth.mark_slow(f.api_key.id)
      _ = :sys.get_state(GenServer.whereis(CredentialHealth))

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.api_key.id == key2.id
    end

    test "a two-key offer stays healthy while one of its keys is degraded" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "health"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider_a = provider_fixture()
      key1 = api_key_fixture(provider_a)
      key2 = api_key_fixture(provider_a)
      multi = route_fixture(model, provider_a, [key1, key2], %{priority: 1})

      provider_b = provider_fixture()
      key_b = api_key_fixture(provider_b)
      route_fixture(model, provider_b, [key_b], %{priority: 5})

      # The better-priority offer loses its FIRST key, but key #2 is healthy:
      # the offer is still healthy, so it keeps winning — and it serves with
      # its first eligible key, in `position` order.
      :ok = CredentialHealth.mark_slow(key1.id)
      _ = :sys.get_state(GenServer.whereis(CredentialHealth))

      member = Repo.preload(member, [:group])

      assert {:ok, route} = Router.route(model.name, member)
      assert route.model_route.id == multi.route.id
      assert route.api_key.id == key1.id
    end

    test "an offer whose EVERY key is degraded loses to a healthy worse-priority route" do
      group = group_fixture()
      member = group_member_fixture(group)
      model = model_fixture(%{name: "health-all"})
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      provider_a = provider_fixture()
      key1 = api_key_fixture(provider_a)
      key2 = api_key_fixture(provider_a)
      route_fixture(model, provider_a, [key1, key2], %{priority: 1})

      provider_b = provider_fixture()
      key_b = api_key_fixture(provider_b)
      healthy = route_fixture(model, provider_b, [key_b], %{priority: 5})

      :ok = CredentialHealth.mark_slow(key1.id)
      :ok = CredentialHealth.mark_slow(key2.id)
      _ = :sys.get_state(GenServer.whereis(CredentialHealth))

      member = Repo.preload(member, [:group])

      assert {:ok, route} = Router.route(model.name, member)
      assert route.model_route.id == healthy.route.id
      assert route.api_key.id == key_b.id
    end
  end

  # ---------------------------------------------------------------------------
  # Sticky routing
  # ---------------------------------------------------------------------------

  describe "sticky routing" do
    defp open_breaker(api_key) do
      CircuitBreakerManager.reset(api_key.id)

      for _ <- 1..15 do
        :ok = CircuitBreakerManager.record_failure(api_key.id, :server_error)
      end

      refute CircuitBreakerManager.allow?(api_key.id)
      :ok
    end

    test "a live stick to a worse-priority route beats priority" do
      f = full_setup()

      other_provider = provider_fixture()
      other_key = api_key_fixture(other_provider)
      other = route_fixture(f.model, other_provider, [other_key], %{priority: 5})

      hash = "sticky-worse-#{System.unique_integer([:positive])}"

      # First route with the priority-1 key down: it sticks to the priority-5.
      open_breaker(f.api_key)
      assert {:ok, first} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert first.model_route.id == other.route.id
      assert first.api_key.id == other_key.id

      # The priority-1 key recovers; the live stick still prefers the 5.
      CircuitBreakerManager.reset(f.api_key.id)
      assert {:ok, second} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert second.model_route.id == other.route.id
      assert second.api_key.id == other_key.id
    end

    test "a single-route model sticks across requests and stores the route id" do
      f = full_setup()

      hash = "sticky-hash-#{System.unique_integer([:positive])}"

      assert {:ok, first} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert {:ok, second} = Router.route(f.model.name, f.member, %{api_key_hash: hash})

      assert first.api_key.id == f.api_key.id
      assert second.api_key.id == f.api_key.id
      assert second.model_route.id == f.route.id

      _ = :sys.get_state(StickyTracker)
      assert StickyTracker.get(hash, f.model.id) == f.route.id
    end
  end

  # ---------------------------------------------------------------------------
  # Gate de demanda: una ruta reservada a quien trae más de N requests/minuto
  # ---------------------------------------------------------------------------

  describe "demand gate" do
    # Monta una oferta extra del mismo modelo, con su propia key activa.
    defp extra_route(model, provider, attrs) do
      key = api_key_fixture(provider, %{status: "active"})
      unique = System.unique_integer([:positive])

      {:ok, provider_model} =
        Providers.create_provider_model(
          %{
            provider_id: provider.id,
            upstream_model: "extra-#{unique}",
            model_type: model.model_type,
            use_default_api_key: false,
            enabled: true
          },
          [key.id]
        )

      {:ok, route} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: provider_model.id,
          priority: Map.get(attrs, :priority, 9),
          enabled: true,
          demand_min_requests: Map.get(attrs, :demand_min_requests),
          demand_min_tokens: Map.get(attrs, :demand_min_tokens),
          demand_lease_seconds: Map.get(attrs, :demand_lease_seconds)
        })

      Tokengate.Routing.Cache.invalidate_all()
      route
    end

    test "a subject below the threshold skips the gated route" do
      f = full_setup()
      gated = extra_route(f.model, f.provider, %{priority: 0, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()

      # Prioridad 0 (la más alta) pero sin tráfico: no califica, así que sirve
      # la otra ruta del modelo.
      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.id == f.route.id
      refute route.model_route.id == gated.id
    end

    test "a subject above the threshold gets the gated route" do
      f = full_setup()
      gated = extra_route(f.model, f.provider, %{priority: 0, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()

      Tokengate.Limits.Demand.put_usage(
        f.model.id,
        Tokengate.Limits.Demand.subject_key(f.member),
        11,
        0
      )

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.id == gated.id
    end

    test "the token floor also has to be crossed" do
      f = full_setup()

      gated =
        extra_route(f.model, f.provider, %{
          priority: 0,
          demand_min_requests: 2,
          demand_min_tokens: 10_000
        })

      Tokengate.Limits.Demand.reset()

      # Muchas requests, pocos tokens.
      Tokengate.Limits.Demand.put_usage(
        f.model.id,
        Tokengate.Limits.Demand.subject_key(f.member),
        50,
        900
      )

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.id == f.route.id
      refute route.model_route.id == gated.id
    end

    test "the lease keeps the route on after the counter dries up" do
      f = full_setup()
      gated = extra_route(f.model, f.provider, %{priority: 0, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()
      subject_key = Tokengate.Limits.Demand.subject_key(f.member)

      Tokengate.Limits.Demand.put_usage(f.model.id, subject_key, 11, 0)
      assert {:ok, first} = Router.route(f.model.name, f.member)
      assert first.model_route.id == gated.id

      # El minuto se vació, pero el lease sigue vivo: la ruta continúa sirviendo.
      Tokengate.Limits.Demand.put_usage(f.model.id, subject_key, 0, 0)
      assert {:ok, second} = Router.route(f.model.name, f.member)
      assert second.model_route.id == gated.id
    end

    test "crossing the threshold releases a pin the better gated route would lose to" do
      f = full_setup()
      # Prioridad 0: la ruta de demanda GANA por prioridad a la ruta normal.
      gated = extra_route(f.model, f.provider, %{priority: 0, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()

      hash = "pin-#{System.unique_integer([:positive])}"
      subject_key = Tokengate.Limits.Demand.subject_key(f.member)

      # Primera request sin demanda: sirve la ruta normal y deja el pin puesto.
      assert {:ok, first} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert first.model_route.id == f.route.id
      assert StickyTracker.get(hash, f.model.id) == f.route.id

      # Al cruzar el umbral el pin se suelta: el switch es inmediato, no dentro
      # de 3 minutos.
      Tokengate.Limits.Demand.put_usage(f.model.id, subject_key, 11, 0)

      assert {:ok, second} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert second.model_route.id == gated.id
    end

    test "a gated route with worse priority leaves the pin alone" do
      f = full_setup()
      # Prioridad 9: la ruta de demanda NO gana por prioridad, así que aunque el
      # sujeto califique no hay razón para romper la afinidad de caché.
      gated = extra_route(f.model, f.provider, %{priority: 9, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()

      hash = "pin-#{System.unique_integer([:positive])}"
      subject_key = Tokengate.Limits.Demand.subject_key(f.member)

      assert {:ok, first} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert first.model_route.id == f.route.id

      Tokengate.Limits.Demand.put_usage(f.model.id, subject_key, 11, 0)

      assert {:ok, second} = Router.route(f.model.name, f.member, %{api_key_hash: hash})
      assert second.model_route.id == f.route.id
      refute second.model_route.id == gated.id
      assert StickyTracker.get(hash, f.model.id) == f.route.id
    end

    test "a gated route whose offer burned its daily cap grants no lease" do
      f = full_setup()
      gated = extra_route(f.model, f.provider, %{priority: 0, demand_min_requests: 10})

      Tokengate.Limits.Demand.reset()

      # La oferta con gate se queda con un tope chico y ya lo gastó: la cascada
      # la va a descartar, así que el gate no debe repartir permisos para ella.
      offer = Providers.get_provider_model!(gated.provider_model_id)

      {:ok, offer} =
        Providers.update_provider_model(offer, %{
          daily_limit_unit: "tokens",
          daily_limit_amount: "1000"
        })

      limit = Tokengate.Providers.ProviderLimits.daily_limit(offer)
      {:ok, hold} = Tokengate.Limits.TokenBudget.reserve(offer.id, limit, 1_000)
      :ok = Tokengate.Limits.TokenBudget.settle(hold, 1_000)
      assert Tokengate.Limits.TokenBudget.status(offer.id, limit).exhausted?

      subject_key = Tokengate.Limits.Demand.subject_key(f.member)
      Tokengate.Limits.Demand.put_usage(f.model.id, subject_key, 11, 0)

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.id == f.route.id
      refute Tokengate.Limits.Demand.lease?(gated.id, subject_key)
    end

    test "with no other route the gated one serves anyway (last resort)" do
      f = full_setup()
      Tokengate.Limits.Demand.reset()

      # La ÚNICA ruta del modelo lleva el gate y el sujeto no califica: mejor
      # servir que dejar al cliente sin nada.
      {:ok, _} = Providers.update_route(f.route, %{demand_min_requests: 10})
      Tokengate.Routing.Cache.invalidate_all()

      assert {:ok, route} = Router.route(f.model.name, f.member)
      assert route.model_route.id == f.route.id
    end
  end
end
