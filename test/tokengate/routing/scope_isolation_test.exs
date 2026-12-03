defmodule Tokengate.Routing.ScopeIsolationTest do
  @moduledoc """
  Route isolation in `Tokengate.Routing.Router`.

  Three invariants that a cached route list can break if nothing enforces them:

    * a route exclusive to a GROUP is invisible outside that group, whatever
      list it arrived in (the cache is keyed per scope, but a list can still
      carry a foreign row);
    * a SERVICE has its own cache scope — two services with a service-exclusive
      route for the SAME model never read each other's list, and `:global` never
      carries an exclusive route at all;
    * the group-less scope serves global routes only.

  `async: false`: the routing cache and the circuit breaker are app-tree
  singletons shared by every test process.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Accounts.GroupMember
  alias Tokengate.Providers.{ModelRoute, ProviderApiKey, ProviderModel}
  alias Tokengate.Routing.{Cache, Router}

  @context_window 128_000

  setup do
    # The cache survives the sandbox: clear it so a fixture from another test
    # can't answer for this one.
    Cache.invalidate_all()
    :ok
  end

  defp unique, do: System.unique_integer([:positive])

  defp group_fixture(name) do
    {:ok, group} =
      Accounts.create_group(%{
        name: "#{name} #{unique()}",
        default_rpm_limit: 600,
        default_concurrency_limit: 10,
        unlimited_spend: true
      })

    group
  end

  defp member_fixture(group) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "scope-#{u}@example.com",
        name: "Scope #{u}",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    member
  end

  defp service_fixture(name) do
    {:ok, service} = Accounts.create_service(%{name: "#{name} #{unique()}"})
    service
  end

  # The virtual member the proxy builds for a service: no group, no user, the
  # service's own name and id.
  defp service_member(service) do
    %GroupMember{
      id: service.id,
      group_id: nil,
      user_id: nil,
      status: "active",
      service_name: service.name,
      group: nil,
      user: nil,
      api_key: nil
    }
  end

  defp model_fixture do
    {:ok, model} =
      Tokengate.Providers.create_model(%{
        name: "scope-model-#{unique()}",
        model_type: "llm",
        context_window: @context_window
      })

    model
  end

  # A route with `provider_model` (and the offer's keys) preloaded — the shape
  # the router's cache stores and reads.
  defp route_fixture(model, attrs) do
    {:ok, provider} =
      Tokengate.Providers.create_provider(%{
        name: "P route #{unique()}",
        base_url: "http://localhost:1"
      })

    {:ok, api_key} =
      Tokengate.Providers.create_api_key(%{
        provider_id: provider.id,
        name: "key-#{unique()}",
        api_key_encrypted: "sk-route-#{unique()}"
      })

    {:ok, provider_model} =
      Tokengate.Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "upstream-#{unique()}",
          model_type: "llm",
          use_default_api_key: false
        },
        [api_key.id]
      )

    {:ok, route} =
      Tokengate.Providers.create_route(
        Map.merge(
          %{
            model_id: model.id,
            provider_model_id: provider_model.id,
            priority: 1,
            enabled: true
          },
          attrs
        )
      )

    route =
      Repo.preload(route, provider_model: [provider: :default_api_key, api_key_links: :api_key])

    %{route: route, api_key: api_key, provider_model: provider_model, provider: provider}
  end

  defp global_route?(%ModelRoute{} = route), do: ModelRoute.global_scope?(route)

  describe "group-exclusive routes" do
    test "a route exclusive to another group is never served, even from a cached list" do
      group_a = group_fixture("Group A")
      group_b = group_fixture("Group B")
      member_a = member_fixture(group_a) |> Repo.preload(:group)

      model = model_fixture()
      global = route_fixture(model, %{})
      foreign = route_fixture(model, %{exclusive_to_group_id: group_b.id})

      # A list that (wrongly) carries group B's exclusive route under group A's
      # cache key: the visibility check — not the query — must drop it. The
      # exclusive route also wins on priority (-1), so without the guard it
      # would be selected.
      Cache.fetch_routes(model.id, group_a.id, fn -> [foreign.route, global.route] end)

      assert {:ok, route} = Router.route_by_model_id(model.id, member_a)
      assert route.api_key.id == global.api_key.id
      assert %ProviderApiKey{} = route.api_key
      assert %ProviderModel{} = route.provider_model
    end

    test "the same model still serves its own group's exclusive route first" do
      group_b = group_fixture("Group B")
      member_b = member_fixture(group_b) |> Repo.preload(:group)

      model = model_fixture()
      _global = route_fixture(model, %{})
      owned = route_fixture(model, %{exclusive_to_group_id: group_b.id})

      Cache.fetch_routes(model.id, group_b.id, fn -> [owned.route] end)

      assert {:ok, route} = Router.route_by_model_id(model.id, member_b)
      assert route.api_key.id == owned.api_key.id
    end
  end

  describe "service routes" do
    test "two services with their own exclusive route never share a cache entry" do
      model = model_fixture()

      service_a = service_fixture("Service A")
      service_b = service_fixture("Service B")

      route_a = route_fixture(model, %{exclusive_to_service_id: service_a.id})
      route_b = route_fixture(model, %{exclusive_to_service_id: service_b.id})

      assert {:ok, resolved_a} = Router.route_by_model_id(model.id, service_member(service_a))
      assert resolved_a.api_key.id == route_a.api_key.id

      # Before the scope fix both services shared `:global`, so B would have
      # read A's list (and either leaked A's route or found nothing at all).
      assert {:ok, resolved_b} = Router.route_by_model_id(model.id, service_member(service_b))
      assert resolved_b.api_key.id == route_b.api_key.id

      assert [_entry] =
               :ets.lookup(Cache.table(), {:model_routes, model.id, {:service, service_a.id}})

      assert [_entry] =
               :ets.lookup(Cache.table(), {:model_routes, model.id, {:service, service_b.id}})

      # Neither service polluted the group-less scope.
      assert [] = :ets.lookup(Cache.table(), {:model_routes, model.id, :global})
    end

    test "a service never sees a group-exclusive route" do
      group = group_fixture("Group A")
      service = service_fixture("Service A")

      model = model_fixture()
      _group_route = route_fixture(model, %{exclusive_to_group_id: group.id})
      service_route = route_fixture(model, %{exclusive_to_service_id: service.id})

      assert {:ok, route} = Router.route_by_model_id(model.id, service_member(service))
      assert route.api_key.id == service_route.api_key.id
    end
  end

  describe "the group-less scope" do
    test ":global carries only routes with no exclusive scope" do
      model = model_fixture()
      group = group_fixture("Group A")
      owner = member_fixture(group)

      global = route_fixture(model, %{})
      _group_route = route_fixture(model, %{exclusive_to_group_id: group.id})
      _member_route = route_fixture(model, %{exclusive_to_group_member_id: owner.id})

      # A member with no group and no service is the only consumer that reads
      # the `:global` scope.
      ghost = %GroupMember{
        id: Ecto.UUID.generate(),
        group_id: nil,
        user_id: nil,
        status: "active",
        service_name: nil,
        group: nil,
        user: nil,
        api_key: nil
      }

      assert {:ok, route} = Router.route_by_model_id(model.id, ghost)
      assert route.api_key.id == global.api_key.id

      assert [{_key, routes, _expires_at}] =
               :ets.lookup(Cache.table(), {:model_routes, model.id, :global})

      assert Enum.map(routes, & &1.id) == [global.route.id]
      assert Enum.all?(routes, &global_route?/1)
    end
  end
end
