defmodule Tokengate.ProvidersTest do
  use Tokengate.DataCase, async: true
  alias Tokengate.Providers
  alias Tokengate.Routing

  alias Tokengate.Providers.{
    ModelRoute,
    Provider,
    ProviderApiKey,
    ProviderModel,
    ProviderLimits
  }

  # ---------------------------------------------------------------------------
  # Test-only schemas for FK parent tables owned by the Accounts context.
  # These avoid depending on Tokengate.Accounts.* modules which may not be
  # compiled when this subagent runs in isolation.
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

  defmodule TestService do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key {:id, :binary_id, autogenerate: true}
    @foreign_key_type :binary_id

    schema "services" do
      field :name, :string
      timestamps(type: :utc_datetime)
    end

    def changeset(service, attrs) do
      service
      |> cast(attrs, [:name])
      |> validate_required([:name])
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  def group_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    {:ok, group} =
      %TestGroup{}
      |> TestGroup.changeset(Map.merge(%{name: "Engineering #{unique}"}, attrs))
      |> Repo.insert()

    group
  end

  def user_fixture(attrs \\ %{}) do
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

  def group_member_fixture(group \\ nil, attrs \\ %{}) do
    group = group || group_fixture()
    user = user_fixture()

    {:ok, member} =
      %TestGroupMember{}
      |> TestGroupMember.changeset(Map.merge(%{group_id: group.id, user_id: user.id}, attrs))
      |> Repo.insert()

    member
  end

  def service_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    {:ok, service} =
      %TestService{}
      |> TestService.changeset(Map.merge(%{name: "service-#{unique}"}, attrs))
      |> Repo.insert()

    service
  end

  def provider_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        name: "OpenAI #{unique}",
        base_url: "https://api.openai.com",
        status: "active"
      })

    {:ok, provider} = Providers.create_provider(attrs)
    provider
  end

  def api_key_fixture(provider \\ nil, attrs \\ %{}) do
    provider = provider || provider_fixture()
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        provider_id: provider.id,
        name: "key-#{unique}",
        api_key_encrypted: "sk-test123",
        status: "active"
      })

    {:ok, api_key} = Providers.create_api_key(attrs)
    api_key
  end

  def provider_model_fixture(provider \\ nil, attrs \\ %{}) do
    provider = provider || provider_fixture()
    api_key = api_key_fixture(provider)
    {:ok, _provider} = Providers.set_default_api_key(provider, api_key)
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        provider_id: provider.id,
        upstream_model: "gpt-4-turbo-#{unique}",
        model_type: "llm",
        enabled: true
      })

    {:ok, provider_model} = Providers.create_provider_model(attrs)
    provider_model
  end

  def model_fixture(attrs \\ %{}) do
    unique = System.unique_integer([:positive])

    attrs =
      Enum.into(attrs, %{
        name: "gpt-4-#{unique}",
        context_window: 128_000,
        model_type: "llm"
      })

    {:ok, model} = Providers.create_model(attrs)
    model
  end

  def route_fixture(model \\ nil, provider_model \\ nil, attrs \\ %{}) do
    model = model || model_fixture()
    provider_model = provider_model || provider_model_fixture()

    attrs =
      Enum.into(attrs, %{
        model_id: model.id,
        provider_model_id: provider_model.id,
        enabled: true
      })

    {:ok, route} = Providers.create_route(attrs)
    route
  end

  # ---------------------------------------------------------------------------
  # Providers
  # ---------------------------------------------------------------------------

  describe "providers" do
    test "create_provider/1 with valid attrs" do
      provider = provider_fixture(%{name: "Anthropic", base_url: "https://api.anthropic.com"})

      assert provider.name == "Anthropic"
      assert provider.base_url == "https://api.anthropic.com"
      assert provider.status == "active"
    end

    test "create_provider/1 requires name and base_url" do
      assert {:error, changeset} = Providers.create_provider(%{})
      assert %{name: ["can't be blank"], base_url: ["can't be blank"]} = errors_on(changeset)
    end

    test "list_providers/0 returns all providers" do
      provider = provider_fixture()
      assert Enum.any?(Providers.list_providers(), &(&1.id == provider.id))
    end

    test "update_provider/2 updates fields" do
      provider = provider_fixture()

      assert {:ok, updated} = Providers.update_provider(provider, %{name: "Renamed"})
      assert updated.name == "Renamed"
    end

    test "update_provider/2 toggles status" do
      provider = provider_fixture()

      assert {:ok, updated} = Providers.update_provider(provider, %{status: "disabled"})
      assert updated.status == "disabled"
    end

    test "create_provider/1 with invalid status" do
      assert {:error, changeset} =
               Providers.create_provider(%{
                 name: "Bad",
                 base_url: "https://example.com",
                 status: "nope"
               })

      assert %{status: ["is invalid"]} = errors_on(changeset)
    end

    test "delete_provider/1 deletes the provider" do
      provider = provider_fixture()

      assert {:ok, _} = Providers.delete_provider(provider)
      assert is_nil(Providers.get_provider(provider.id))
    end

    test "delete_provider/1 cascades through API keys" do
      provider = provider_fixture()
      api_key_fixture(provider)
      api_key_fixture(provider, %{name: "second"})

      assert {:ok, _} = Providers.delete_provider(provider)
      assert Providers.list_api_keys_for_provider(provider.id) == []
    end

    test "delete_provider/1 cascades through offers and routes" do
      provider = provider_fixture()
      provider_model = provider_model_fixture(provider)
      route = route_fixture(nil, provider_model)

      assert {:ok, _} = Providers.delete_provider(provider)

      assert is_nil(Providers.get_provider_model(provider_model.id))
      assert is_nil(Providers.get_route(route.id))
    end

    test "delete_provider/1 on a row that is already gone returns {:error, :not_found}" do
      provider = provider_fixture()

      assert {:ok, _} = Providers.delete_provider(provider)

      # Same struct, second delete (double click / retried request): with no
      # lock the cascade would reach Repo.delete and raise StaleEntryError.
      assert {:error, :not_found} = Providers.delete_provider(provider)
    end

    test "delete_provider/1 invalidates the routing snapshot after it commits" do
      provider = provider_fixture()
      model_id = Ecto.UUID.generate()
      key = {:model_routes, model_id, :global}

      assert Routing.Cache.fetch_routes(model_id, :global, fn -> [:warm] end) == [:warm]
      assert Routing.Cache.fetch_routes(model_id, :global, fn -> [:db] end) == [:warm]
      [{^key, [:warm], ttl_deadline}] = :ets.lookup(Routing.Cache.table(), key)

      assert {:ok, _} = Providers.delete_provider(provider)

      # invalidate_all/0 does not wipe the table (anti-stampede): it pulls every
      # routing deadline into a <=1s per-key stagger window.
      now = System.monotonic_time(:millisecond)
      assert [{^key, [:warm], deadline}] = :ets.lookup(Routing.Cache.table(), key)
      assert deadline <= now + 1_000
      assert deadline < ttl_deadline
    end

    test "delete_provider_if_unused/1 deletes a provider no route mounts" do
      provider = provider_fixture()
      api_key_fixture(provider)

      assert {:ok, _} = Providers.delete_provider_if_unused(provider)
      assert is_nil(Providers.get_provider(provider.id))
    end

    test "delete_provider_if_unused/1 blocks on a mounted offer and keeps every row" do
      provider = provider_fixture()
      provider_model = provider_model_fixture(provider)
      route = route_fixture(nil, provider_model)

      assert {:error, :in_use} = Providers.delete_provider_if_unused(provider)

      assert %Provider{} = Providers.get_provider(provider.id)
      assert %ProviderModel{} = Providers.get_provider_model(provider_model.id)
      assert %ModelRoute{} = Providers.get_route(route.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Provider limits
  # ---------------------------------------------------------------------------

  describe "provider limits" do
    test "the receive timeout is the provider's, falling back to the global default" do
      provider = provider_fixture(%{receive_timeout_ms: 5_000})

      assert ProviderLimits.effective_limits(provider, nil).receive_timeout_ms == 5_000

      provider = provider_fixture()
      defaults = ProviderLimits.effective_limits(provider, nil)
      assert defaults.receive_timeout_ms == ProviderLimits.receive_timeout_ms(provider)
    end

    test "a blank limit means 'no limit' (nil), never 0" do
      provider = provider_fixture(%{max_rpm: nil})
      assert is_nil(ProviderLimits.effective_limits(provider, nil).max_rpm)
    end
  end

  # ---------------------------------------------------------------------------
  # API keys
  # ---------------------------------------------------------------------------

  describe "api keys" do
    test "create_api_key/1 with valid attrs" do
      provider = provider_fixture()

      assert {:ok, api_key} =
               Providers.create_api_key(%{
                 provider_id: provider.id,
                 name: "prod",
                 api_key_encrypted: "sk-live-123",
                 status: "active"
               })

      assert api_key.provider_id == provider.id
      assert api_key.status == "active"
    end

    test "create_api_key/1 with invalid status" do
      provider = provider_fixture()

      assert {:error, changeset} =
               Providers.create_api_key(%{
                 provider_id: provider.id,
                 api_key_encrypted: "sk-live-123",
                 status: "nope"
               })

      assert %{status: ["is invalid"]} = errors_on(changeset)
    end

    test "a form submit cannot set the key's state (status is programmatic)" do
      provider = provider_fixture()

      assert {:ok, api_key} =
               Providers.create_api_key(%{
                 provider_id: provider.id,
                 api_key_encrypted: "sk-live-123"
               })

      # String-keyed state params (a forged form) are ignored.
      assert {:ok, updated} =
               Providers.update_api_key(api_key, %{"status" => "disabled", "name" => "renamed"})

      assert updated.status == "active"
      assert updated.name == "renamed"

      # Atom-keyed state (gateway code) is honored.
      assert {:ok, updated} = Providers.update_api_key(updated, %{status: "disabled"})
      assert updated.status == "disabled"
    end

    test "list_api_keys_for_provider/1 returns exactly the provider's keys" do
      provider = provider_fixture()
      first = api_key_fixture(provider, %{name: "first"})
      second = api_key_fixture(provider, %{name: "second"})
      other = api_key_fixture()

      ids = Providers.list_api_keys_for_provider(provider.id) |> Enum.map(& &1.id)

      assert Enum.sort(ids) == Enum.sort([first.id, second.id])
      refute other.id in ids
    end

    test "a key carries no limits of its own — it inherits the provider's" do
      provider = provider_fixture(%{max_rpm: 120})
      api_key = api_key_fixture(provider)

      refute Map.has_key?(api_key, :max_rpm)
      assert ProviderLimits.effective_limits(provider, nil).max_rpm == 120
    end

    test "set_default_api_key/2 points the provider at the key" do
      provider = provider_fixture()
      api_key = api_key_fixture(provider)

      assert {:ok, updated} = Providers.set_default_api_key(provider, api_key)
      assert updated.default_api_key_id == api_key.id
    end

    test "set_default_api_key/2 refuses a key from another provider" do
      provider = provider_fixture()
      api_key = api_key_fixture()

      assert {:error, :provider_mismatch} = Providers.set_default_api_key(provider, api_key)
    end

    test "active_api_key/1 returns an ACTIVE key of the provider" do
      provider = provider_fixture()
      first = api_key_fixture(provider, %{name: "first"})
      second = api_key_fixture(provider, %{name: "second"})
      _off = api_key_fixture(provider, %{name: "off", status: "disabled"})

      active = Providers.active_api_key(provider.id)
      assert active.status == "active"
      assert active.id in [first.id, second.id]
    end

    test "reactivate_api_key/1 clears the error bookkeeping" do
      provider = provider_fixture()

      api_key =
        api_key_fixture(provider, %{
          status: "error",
          error_reason: "auth_error",
          error_message: "401 invalid key",
          error_at: DateTime.utc_now() |> DateTime.truncate(:second)
        })

      assert {:ok, reactivated} = Providers.reactivate_api_key(api_key)
      assert reactivated.status == "active"
      assert is_nil(reactivated.error_reason)
      assert is_nil(reactivated.error_at)
    end

    test "delete_api_key/1 clears the provider default and disables keyless offers" do
      provider = provider_fixture()
      api_key = api_key_fixture(provider)
      {:ok, provider} = Providers.set_default_api_key(provider, api_key)

      {:ok, offer} =
        Providers.create_provider_model(%{
          provider_id: provider.id,
          upstream_model: "gpt-4o-delete-key",
          model_type: "llm"
        })

      # The offer inherits the provider's default key, so it starts enabled.
      assert Providers.get_provider_model!(offer.id).enabled

      assert {:ok, _} = Providers.delete_api_key(api_key)
      assert is_nil(Providers.get_api_key(api_key.id))
      refute Providers.get_provider_model!(offer.id).enabled
      assert is_nil(Providers.get_provider(provider.id).default_api_key_id)
    end

    test "count_error_api_keys/0 counts the keys in error status" do
      provider = provider_fixture()
      api_key_fixture(provider, %{status: "error", error_reason: "auth_error"})

      assert Providers.count_error_api_keys() >= 1
    end
  end

  # ---------------------------------------------------------------------------
  # Provider models (offers)
  # ---------------------------------------------------------------------------

  describe "provider models" do
    test "create_provider_model/1 stores the offer and its manual pricing" do
      provider = provider_fixture()
      api_key = api_key_fixture(provider)
      {:ok, provider} = Providers.set_default_api_key(provider, api_key)

      assert {:ok, offer} =
               Providers.create_provider_model(%{
                 provider_id: provider.id,
                 upstream_model: "gpt-4o",
                 model_type: "llm",
                 input_cost_per_million: Decimal.new("2.50"),
                 output_cost_per_million: Decimal.new("10.00")
               })

      assert offer.provider_id == provider.id
      assert offer.enabled
      assert Decimal.equal?(offer.input_cost_per_million, Decimal.new("2.50"))
      assert [%ProviderApiKey{id: id}] = Providers.effective_api_keys(offer)
      assert id == api_key.id
    end

    test "an offer with no effective keys is stored disabled" do
      provider = provider_fixture()

      assert {:ok, offer} =
               Providers.create_provider_model(%{
                 provider_id: provider.id,
                 upstream_model: "gpt-4o",
                 model_type: "llm"
               })

      refute offer.enabled
      assert Providers.effective_api_keys(offer) == []
    end

    test "create_provider_model/2 mounts the given keys in order" do
      provider = provider_fixture()
      key_b = api_key_fixture(provider, %{name: "b"})
      key_a = api_key_fixture(provider, %{name: "a"})

      assert {:ok, offer} =
               Providers.create_provider_model(
                 %{
                   provider_id: provider.id,
                   upstream_model: "gpt-4o",
                   model_type: "llm",
                   use_default_api_key: false
                 },
                 [key_b.id, key_a.id]
               )

      assert Enum.map(Providers.effective_api_keys(offer), & &1.id) == [key_b.id, key_a.id]
    end

    test "an offer is unique per provider and upstream model" do
      provider_model = provider_model_fixture()

      assert {:error, changeset} =
               Providers.create_provider_model(%{
                 provider_id: provider_model.provider_id,
                 upstream_model: provider_model.upstream_model,
                 model_type: "llm"
               })

      assert %{upstream_model: ["this model is already offered by this provider"]} =
               errors_on(changeset)
    end

    test "an offer cannot declare an unknown model type" do
      provider = provider_fixture()

      assert {:error, changeset} =
               Providers.create_provider_model(%{
                 provider_id: provider.id,
                 upstream_model: "not-a-type",
                 model_type: "hologram"
               })

      assert %{model_type: ["is invalid"]} = errors_on(changeset)
    end

    test "update_provider_model/2 updates the definition (keys untouched)" do
      offer = provider_model_fixture()

      assert {:ok, updated} =
               Providers.update_provider_model(offer, %{
                 upstream_model: "renamed-upstream",
                 output_cost_per_million: Decimal.new("3.00")
               })

      assert updated.upstream_model == "renamed-upstream"
      assert updated.output_cost_per_million == Decimal.new("3.00")
    end

    test "list_provider_models/1 returns the provider's offers by upstream model" do
      provider = provider_fixture()
      a = provider_model_fixture(provider, %{upstream_model: "aaa"})
      b = provider_model_fixture(provider, %{upstream_model: "bbb"})

      assert Enum.map(Providers.list_provider_models(provider.id), & &1.id) == [a.id, b.id]
    end

    test "list_provider_models_for_model_type/1 filters by type" do
      llm = provider_model_fixture(nil, %{model_type: "llm"})
      embedding = provider_model_fixture(nil, %{model_type: "embedding"})

      llms = Providers.list_provider_models_for_model_type("llm")
      assert Enum.any?(llms, &(&1.id == llm.id))
      refute Enum.any?(llms, &(&1.id == embedding.id))
    end

    test "delete_provider_model/1 removes an unmounted offer" do
      offer = provider_model_fixture()

      assert {:ok, _} = Providers.delete_provider_model(offer)
      assert is_nil(Providers.get_provider_model(offer.id))
    end

    test "delete_provider_model/1 refuses an offer a route mounts" do
      offer = provider_model_fixture()
      _route = route_fixture(nil, offer)

      assert {:error, :in_use} = Providers.delete_provider_model(offer)
      assert Providers.get_provider_model(offer.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Models
  # ---------------------------------------------------------------------------

  describe "models" do
    test "create_model/1 with valid attrs" do
      model = model_fixture(%{name: "claude-opus-4.7", context_window: 200_000})

      assert model.name == "claude-opus-4.7"
      assert model.context_window == 200_000
    end

    test "unique constraint on name" do
      model = model_fixture()

      assert {:error, changeset} =
               Providers.create_model(%{name: model.name, context_window: 128_000})

      assert %{name: ["has already been taken"]} = errors_on(changeset)
    end

    test "get_model_by_name/1 returns the model by name" do
      model = model_fixture()
      assert Providers.get_model_by_name(model.name).id == model.id
    end

    test "get_model_by_name/1 returns nil for unknown name" do
      assert is_nil(Providers.get_model_by_name("nope-#{System.unique_integer([:positive])}"))
    end
  end

  # ---------------------------------------------------------------------------
  # Routes
  # ---------------------------------------------------------------------------

  describe "routes" do
    test "create_route/1 mounts an offer for an alias" do
      model = model_fixture()
      offer = provider_model_fixture()

      assert {:ok, route} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 priority: 1,
                 enabled: true
               })

      assert route.model_id == model.id
      assert route.provider_model_id == offer.id
    end

    test "a route cannot mount an offer of another model type" do
      model = model_fixture(%{model_type: "llm"})
      offer = provider_model_fixture(nil, %{model_type: "embedding"})

      assert {:error, changeset} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id
               })

      assert %{provider_model_id: [message]} = errors_on(changeset)
      assert message =~ "model type mismatch"
    end

    test "a route rejects a negative priority" do
      model = model_fixture()
      offer = provider_model_fixture()

      assert {:error, changeset} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 priority: -1
               })

      assert %{priority: ["must be greater than or equal to 0"]} = errors_on(changeset)
    end

    test "list_all_routes/1 returns every route ordered by priority" do
      model = model_fixture()
      second = route_fixture(model, provider_model_fixture(), %{priority: 2})
      first = route_fixture(model, provider_model_fixture(), %{priority: 1})
      off = route_fixture(model, provider_model_fixture(), %{priority: 3, enabled: false})

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [
               first.id,
               second.id,
               off.id
             ]
    end

    test "list_routes/1 returns only the enabled routes" do
      model = model_fixture()
      enabled = route_fixture(model, provider_model_fixture(), %{priority: 1})
      _off = route_fixture(model, provider_model_fixture(), %{priority: 2, enabled: false})

      assert Enum.map(Providers.list_routes(model.id), & &1.id) == [enabled.id]
    end

    test "update_route/2 toggles the route" do
      route = route_fixture()

      assert {:ok, updated} = Providers.update_route(route, %{enabled: false})
      refute updated.enabled
      assert Providers.get_route!(route.id).enabled == false
    end

    test "delete_route/1 removes the row" do
      route = route_fixture()

      assert {:ok, _} = Providers.delete_route(route)
      assert is_nil(Providers.get_route(route.id))
    end

    test "reorder_routes/2 rewrites the priorities in the given order" do
      model = model_fixture()
      a = route_fixture(model, provider_model_fixture(), %{priority: 1})
      b = route_fixture(model, provider_model_fixture(), %{priority: 2})

      assert {:ok, _} = Providers.reorder_routes(model.id, [b.id, a.id])

      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [b.id, a.id]
    end

    test "reorder_routes/2 rejects ids from another model" do
      model = model_fixture()
      route = route_fixture(model, provider_model_fixture(), %{priority: 1})
      foreign = route_fixture(nil, provider_model_fixture(), %{priority: 1})

      assert {:error, :invalid_order} = Providers.reorder_routes(model.id, [route.id, foreign.id])
    end

    test "reorder_routes/2 rejects an empty order" do
      model = model_fixture()
      assert {:error, :invalid_order} = Providers.reorder_routes(model.id, [])
    end
  end

  # ---------------------------------------------------------------------------
  # Route scope
  # ---------------------------------------------------------------------------

  describe "route scope" do
    test "a group-exclusive route is visible only to members of that group" do
      model = model_fixture()
      group = group_fixture()
      other_group = group_fixture()
      member = group_member_fixture(group)
      other_member = group_member_fixture(other_group)

      exclusive =
        route_fixture(model, provider_model_fixture(), %{exclusive_to_group_id: group.id})

      visible = Providers.list_routes_for_member(model.id, member.id, group.id)
      hidden = Providers.list_routes_for_member(model.id, other_member.id, other_group.id)

      assert Enum.any?(visible, &(&1.id == exclusive.id))
      refute Enum.any?(hidden, &(&1.id == exclusive.id))
    end

    test "a member-exclusive route is visible only to that member" do
      model = model_fixture()
      group = group_fixture()
      member = group_member_fixture(group)
      other = group_member_fixture(group)

      exclusive =
        route_fixture(model, provider_model_fixture(), %{
          exclusive_to_group_member_id: member.id
        })

      assert Enum.any?(
               Providers.list_routes_for_member(model.id, member.id, group.id),
               &(&1.id == exclusive.id)
             )

      refute Enum.any?(
               Providers.list_routes_for_member(model.id, other.id, group.id),
               &(&1.id == exclusive.id)
             )
    end

    test "global routes stay visible alongside matching exclusives" do
      model = model_fixture()
      group = group_fixture()
      member = group_member_fixture(group)

      global = route_fixture(model, provider_model_fixture(), %{priority: 1})

      exclusive =
        route_fixture(model, provider_model_fixture(), %{
          priority: 2,
          exclusive_to_group_member_id: member.id
        })

      ids = Enum.map(Providers.list_routes_for_member(model.id, member.id, group.id), & &1.id)

      assert global.id in ids
      assert exclusive.id in ids
    end

    test "a service-exclusive route is visible only to that service" do
      model = model_fixture()
      service = service_fixture()
      other_service = service_fixture()

      exclusive =
        route_fixture(model, provider_model_fixture(), %{exclusive_to_service_id: service.id})

      assert Enum.any?(
               Providers.list_routes_for_service(model.id, service.id),
               &(&1.id == exclusive.id)
             )

      refute Enum.any?(
               Providers.list_routes_for_service(model.id, other_service.id),
               &(&1.id == exclusive.id)
             )
    end

    test "the same offer can be global and the router's route at once" do
      model = model_fixture()
      offer = provider_model_fixture()

      assert {:ok, global} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 scope: "global"
               })

      assert {:ok, router_route} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 scope: "router"
               })

      assert ModelRoute.scope(global) == :global
      assert ModelRoute.scope(router_route) == :router
      assert length(Providers.list_all_routes(model.id)) == 2
    end

    test "a router route takes no target and reads as its own scope" do
      model = model_fixture()
      offer = provider_model_fixture()

      assert {:ok, route} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 priority: 1,
                 scope: "router"
               })

      assert ModelRoute.scope(route) == :router
      assert ModelRoute.router_scope?(route)
      refute ModelRoute.global_scope?(route)

      assert [stored] = Providers.list_all_routes(model.id)
      assert stored.targets == []
    end

    test "a router route rejects a target" do
      model = model_fixture()
      group = group_fixture()

      assert {:error, changeset} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: provider_model_fixture().id,
                 scope: "router",
                 target_ids: [group.id]
               })

      assert %{target_ids: [message]} = errors_on(changeset)
      assert message =~ "takes no target"
    end

    test "list_available_provider_models_for_scope/3 leaves out the offers mounted on the router" do
      model = model_fixture()
      taken = provider_model_fixture(nil, %{model_type: "llm"})
      other = provider_model_fixture(nil, %{model_type: "llm"})

      {:ok, _} =
        Providers.create_route(%{
          model_id: model.id,
          provider_model_id: taken.id,
          scope: "router"
        })

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "router")
        |> Enum.map(& &1.id)

      refute taken.id in ids
      assert other.id in ids
    end

    test "a target mounts a fallback chain: a second offer is allowed" do
      model = model_fixture()
      group = group_fixture()
      first_offer = provider_model_fixture()
      second_offer = provider_model_fixture()

      first =
        route_fixture(model, first_offer, %{exclusive_to_group_id: group.id, priority: 1})

      assert {:ok, second} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: second_offer.id,
                 exclusive_to_group_id: group.id,
                 priority: 2
               })

      assert second.exclusive_to_group_id == group.id

      # El bloque del perfil trae las dos, en el orden de priority.
      assert Enum.map(Providers.list_all_routes(model.id), & &1.id) == [first.id, second.id]
    end

    test "the same offer cannot repeat in the same target" do
      model = model_fixture()
      group = group_fixture()
      offer = provider_model_fixture()

      _first = route_fixture(model, offer, %{exclusive_to_group_id: group.id})

      assert {:error, changeset} =
               Providers.create_route(%{
                 model_id: model.id,
                 provider_model_id: offer.id,
                 exclusive_to_group_id: group.id,
                 priority: 2
               })

      assert %{target_ids: [message]} = errors_on(changeset)
      assert message =~ "already routed to profile"
    end

    test "the same offer cannot be mounted twice as a global route" do
      model = model_fixture()
      offer = provider_model_fixture()
      _route = route_fixture(model, offer)

      assert {:error, changeset} =
               Providers.create_route(%{model_id: model.id, provider_model_id: offer.id})

      assert %{model_id: [message]} = errors_on(changeset)
      assert message =~ "already a global route"
    end

    test "list_available_provider_models_for_scope/3 excludes same-scope duplicates" do
      model = model_fixture()
      mounted = provider_model_fixture(nil, %{model_type: "llm"})
      available = provider_model_fixture(nil, %{model_type: "llm"})
      _route = route_fixture(model, mounted)

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "global")
        |> Enum.map(& &1.id)

      refute mounted.id in ids
      assert available.id in ids
    end

    test "list_available_provider_models_for_scope/3 includes the route's own offer when :exclude_route_id is given" do
      model = model_fixture()
      mounted = provider_model_fixture(nil, %{model_type: "llm"})
      other_mounted = provider_model_fixture(nil, %{model_type: "llm"})
      available = provider_model_fixture(nil, %{model_type: "llm"})
      route = route_fixture(model, mounted)
      _other_route = route_fixture(model, other_mounted)

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "global",
          exclude_route_id: route.id
        )
        |> Enum.map(& &1.id)

      assert mounted.id in ids
      refute other_mounted.id in ids
      assert available.id in ids
    end

    test "list_available_provider_models_for_scope/3 keeps an offer mounted on another target" do
      model = model_fixture()
      shared = provider_model_fixture(nil, %{model_type: "llm"})
      svc_a = service_fixture()
      svc_b = service_fixture()

      _route = route_fixture(model, shared, %{exclusive_to_service_id: svc_a.id})

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "service",
          target_id: svc_b.id
        )
        |> Enum.map(& &1.id)

      assert shared.id in ids
    end

    test "list_available_provider_models_for_scope/3 leaves out only the offers of that target" do
      model = model_fixture()
      taken = provider_model_fixture(nil, %{model_type: "llm"})
      other = provider_model_fixture(nil, %{model_type: "llm"})
      svc = service_fixture()

      route = route_fixture(model, taken, %{exclusive_to_service_id: svc.id})

      # Un target arma su cadena: la oferta ya montada no se repite, las demás sí.
      ids =
        Providers.list_available_provider_models_for_scope(model.id, "service", target_id: svc.id)
        |> Enum.map(& &1.id)

      refute taken.id in ids
      assert other.id in ids

      # Editando ESA ruta, su propia oferta vuelve a la lista (si no, el select
      # no podría representar el valor actual).
      ids =
        Providers.list_available_provider_models_for_scope(model.id, "service",
          target_id: svc.id,
          exclude_route_id: route.id
        )
        |> Enum.map(& &1.id)

      assert taken.id in ids
    end

    test "list_available_provider_models_for_scope/3 filters by the model's type" do
      model = model_fixture(%{model_type: "llm"})
      llm = provider_model_fixture(nil, %{model_type: "llm"})
      embedding = provider_model_fixture(nil, %{model_type: "embedding"})

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "global")
        |> Enum.map(& &1.id)

      assert llm.id in ids
      refute embedding.id in ids
    end

    test "list_available_provider_models_for_scope/3 leaves out keyless offers" do
      model = model_fixture()
      provider = provider_fixture()

      {:ok, keyless} =
        Providers.create_provider_model(%{
          provider_id: provider.id,
          upstream_model: "keyless",
          model_type: "llm"
        })

      ids =
        Providers.list_available_provider_models_for_scope(model.id, "global")
        |> Enum.map(& &1.id)

      refute keyless.id in ids
    end
  end

  # ---------------------------------------------------------------------------
  # Group grants
  # ---------------------------------------------------------------------------

  describe "group_models" do
    test "grant_model_to_group/2 creates a grant" do
      group = group_fixture()
      model = model_fixture()

      assert {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      assert Repo.get_by(Providers.GroupModel, group_id: group.id, model_id: model.id)
    end

    test "grant_model_to_group/2 rejects duplicate (unique constraint)" do
      group = group_fixture()
      model = model_fixture()

      assert {:ok, _} = Providers.grant_model_to_group(group.id, model.id)
      assert {:error, changeset} = Providers.grant_model_to_group(group.id, model.id)
      assert %{group_id: [_]} = errors_on(changeset)
    end

    test "revoke_model_from_group/2 removes the grant" do
      group = group_fixture()
      model = model_fixture()

      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)
      assert {:ok, _} = Providers.revoke_model_from_group(group.id, model.id)
      refute Repo.get_by(Providers.GroupModel, group_id: group.id, model_id: model.id)
    end
  end

  # ---------------------------------------------------------------------------
  # Cascade deletes
  # ---------------------------------------------------------------------------

  describe "cascade deletes" do
    alias Tokengate.Logs
    alias Tokengate.Logs.RequestLog

    @log_timestamp ~U[2026-07-26 12:00:00Z]

    test "delete_model/1 cascades to its routes" do
      model = model_fixture()
      route = route_fixture(model, provider_model_fixture())

      assert {:ok, _} = Providers.delete_model(model)
      assert is_nil(Providers.get_route(route.id))
    end

    test "delete_model/1 cascades to group_models" do
      group = group_fixture()
      model = model_fixture()
      {:ok, _} = Providers.grant_model_to_group(group.id, model.id)

      assert {:ok, _} = Providers.delete_model(model)
      refute Repo.get_by(Providers.GroupModel, group_id: group.id, model_id: model.id)
    end

    test "delete_model/1 cascades to group_member_extra_models" do
      member = group_member_fixture()
      model = model_fixture()
      {:ok, _} = Providers.grant_extra_model(member.id, model.id)

      assert {:ok, _} = Providers.delete_model(model)

      refute Repo.get_by(Providers.GroupMemberExtraModel,
               group_member_id: member.id,
               model_id: model.id
             )
    end

    # provider_id / model_id no longer carry FKs (they made provider deletion
    # O(all referenced log rows) and time out in production). The ids are kept
    # as historical data on the log rows.
    test "delete_provider/1 keeps request_logs.provider_id (no FK)" do
      member = group_member_fixture()
      provider = provider_fixture()

      {:ok, log} =
        Logs.log_request(%{
          group_member_id: member.id,
          provider_id: provider.id,
          model_requested: "gpt-4",
          inserted_at: @log_timestamp
        })

      {:ok, _} = Providers.delete_provider(provider)

      reloaded = Repo.get_by(RequestLog, id: log.id, inserted_at: log.inserted_at)
      assert reloaded != nil
      assert reloaded.provider_id == provider.id
    end

    test "delete_model/1 keeps request_logs.model_id (no FK)" do
      member = group_member_fixture()
      model = model_fixture()

      {:ok, log} =
        Logs.log_request(%{
          group_member_id: member.id,
          model_id: model.id,
          model_requested: "gpt-4",
          inserted_at: @log_timestamp
        })

      {:ok, _} = Providers.delete_model(model)

      reloaded = Repo.get_by(RequestLog, id: log.id, inserted_at: log.inserted_at)
      assert reloaded != nil
      assert reloaded.model_id == model.id
    end
  end

  # ---------------------------------------------------------------------------
  # Schemas
  # ---------------------------------------------------------------------------

  describe "routing schemas" do
    test "an offer exposes its definition, not a lane" do
      offer = provider_model_fixture()
      assert %ProviderModel{upstream_model: upstream} = offer
      assert is_binary(upstream)
      refute Map.has_key?(offer, :provider_model)
    end

    test "a route exposes priority, enabled and its scope" do
      route = route_fixture()
      assert is_integer(route.priority)
      assert ModelRoute.global_scope?(route)
    end

    test "a model exposes its routes association" do
      model = model_fixture()
      _route = route_fixture(model, provider_model_fixture())

      loaded = Repo.preload(model, :routes)
      assert length(loaded.routes) == 1
    end
  end
end
