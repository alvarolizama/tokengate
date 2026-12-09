defmodule Tokengate.Providers do
  @moduledoc """
  The Providers context.

  Manages the catalog and routing domain:

    * `provider_api_keys` — the keys of a provider (with a default pointer on
      the provider itself);
    * `provider_models` + `provider_model_api_keys` — what a provider offers
      upstream (pricing, overrides, inheritable limits) and the ordered key
      pool that serves each offer;
    * `model_routes` — how a public alias (`models`) reaches those offers:
      priority, enabled and exclusive scope;
    * group/member/service model grants.

  Uses `ProviderApiKey`, `ProviderModel`, `ProviderModelApiKey` and `ModelRoute`.

  ## Cost model (since 2026-07-30)

  Per-provider pricing rows (`model_pricing`) and per-model market prices
  have been removed. `provider_cost_usd` is whatever the upstream reports
  in its response body (`usage.cost` for OpenAI-compatible gateways).

  All `belongs_to` references to `Tokengate.Accounts.*` modules resolve at
  runtime — the Accounts context may not be compiled when this module is.
  """

  import Ecto.Query, warn: false
  alias Tokengate.Repo

  alias Tokengate.Providers.{
    Provider,
    Model,
    ProviderApiKey,
    ProviderModel,
    ProviderModelApiKey,
    ModelRoute,
    ModelRouteTarget,
    ServiceModel,
    GroupModel,
    GroupMemberExtraModel,
    GroupMemberDeniedModel,
    CatalogProvider,
    CatalogRefreshWorker,
    CatalogSyncState,
    Lab
  }

  # ---------------------------------------------------------------------------
  # Providers
  # ---------------------------------------------------------------------------

  def list_providers, do: Repo.all(Provider)

  @doc """
  Capacidades EFECTIVAS de un proveedor: lo que realmente puede servir.

    * **builtin** — las declaradas en código (`Catalog.capabilities/1`), que es
      lo que `CatalogSync` copia a la fila. Un builtin sin entrada se trata como
      chat, igual que en el catálogo.
    * **custom** — las de su propia fila (`providers.capabilities`), que el
      operador elige al crearlo.

  Nunca devuelve `[]`: sin dato, el proveedor es chat. Eso mantiene un único
  significado para "no declara nada" en todo el sistema.
  """
  @spec effective_capabilities(Provider.t() | map()) :: [String.t()]
  def effective_capabilities(%Provider{source: "builtin", key: key}) when is_binary(key) do
    case Tokengate.Providers.Catalog.capabilities(key) do
      [] -> ["llm"]
      caps -> caps
    end
  end

  def effective_capabilities(%Provider{capabilities: caps}) when is_list(caps) and caps != [] do
    caps
  end

  def effective_capabilities(_provider), do: ["llm"]

  @doc "True cuando el proveedor declara la capability `type`."
  @spec declares?(Provider.t() | map(), String.t()) :: boolean()
  def declares?(provider, type), do: type in effective_capabilities(provider)

  @doc """
  Los proveedores activos que declaran `type`.

  Es el paso "proveedor" del modal de modelo: elegido el TIPO, sólo tiene
  sentido ofrecer quien puede servir ese servicio — un `fireworks-ai` no sirve
  `image`, y ofrecerlo produce un callejón sin salida. Las credenciales viajan
  preloadeadas porque la fila del selector muestra cuántas keys tiene.
  """
  @spec providers_declaring(String.t()) :: [Provider.t()]
  def providers_declaring(type) when is_binary(type) do
    from(p in Provider,
      where: p.status == "active",
      order_by: [asc: p.name],
      preload: [:api_keys]
    )
    |> Repo.all()
    |> Enum.filter(&declares?(&1, type))
  end

  @doc """
  Purga del catálogo **sin uso**: borra modelos sin rutas (`model_routes`)
  y proveedores sin claves (`provider_api_keys`) ni ofertas
  (`provider_models`) — es decir, registros que no sirven tráfico y de los
  que no queda nada que conservar. Para el reset de Mantenimiento ("dejar
  todo en cero manteniendo lo activo"): tras truncar los logs, estos
  registros son puro ruido de catálogo.

  Conserva siempre: proveedores con claves (aunque estén inactivas — la
  clave existe y es configuración), modelos con rutas, y cualquier fila
  `source: "custom"` (creación manual deliberada).

  Devuelve `%{models: n, providers: m}` con las filas borradas.
  """
  def purge_unused_catalog do
    # Postgres no soporta left_join en delete_all: se usan subqueries NOT IN
    # (ids acotados — tablas de catálogo, no de uso).
    #
    # Ambos deletes van en UNA transacción: contra un CatalogSync concurrente
    # (lockea models y providers en otro orden) un delete suelto puede
    # deadlockar — y sin transacción el primero quedaba commitado y el segundo
    # no, dejando el catálogo a medias. Con transacción el deadlock se revierte
    # entero y el caller puede reintentar.
    {models_deleted, providers_deleted} =
      Repo.transaction(fn ->
        models =
          Repo.delete_all(
            from(m in Model,
              where: m.id not in subquery(from(r in ModelRoute, select: r.model_id))
            )
          )

        providers =
          Repo.delete_all(
            from(p in Provider,
              where:
                p.source != "custom" and
                  p.id not in subquery(from(k in ProviderApiKey, select: k.provider_id)) and
                  p.id not in subquery(from(pm in ProviderModel, select: pm.provider_id))
            )
          )

        {elem(models, 0), elem(providers, 0)}
      end)
      |> case do
        {:ok, counts} -> counts
        {:error, reason} -> raise "purge_unused_catalog failed: #{inspect(reason)}"
      end

    Tokengate.Routing.Cache.invalidate_all()

    %{models: models_deleted, providers: providers_deleted}
  end

  def get_provider!(id), do: Repo.get!(Provider, id)
  def get_provider(id), do: Repo.get(Provider, id)

  def create_provider(attrs) do
    %Provider{}
    |> Provider.changeset(attrs)
    |> Repo.insert()
  end

  # Limits live on the provider and the proxy reads them from the cached
  # (model_routes → provider_models → provider) snapshot, so a limits change must
  # drop that cache or the new throttle would only apply after its 60s TTL.
  def update_provider(%Provider{} = provider, attrs) do
    provider
    |> Provider.changeset(attrs)
    |> Repo.update()
    |> case do
      {:ok, provider} ->
        Tokengate.Routing.Cache.invalidate_all()
        {:ok, provider}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Deletes a provider and every row that depends on it.

  The cascade is manual because `model_routes` RESTRICTs `provider_models`.
  Order:

    1. routes mounted on any of the provider's offers
       (`model_routes.provider_model_id` → `provider_models`);
    2. the offer/key links (`provider_model_api_keys`), then the offers
       themselves (`provider_models`);
    3. `providers.default_api_key_id` is cleared, then the provider's keys
       (`provider_api_keys`);
    4. the provider row.

  Sticky entries that pointed at the deleted routes are cleared after the
  delete, so a recreated route never inherits an old pin.

  The provider row is locked `FOR UPDATE` before anything is collected, so two
  deletes of the same provider serialize: the loser finds no row and returns
  `{:error, :not_found}` instead of raising `Ecto.StaleEntryError` from inside
  the cascade. The routing cache is dropped only after the transaction
  commits — a rolled-back delete leaves the snapshot alone.
  """
  @spec delete_provider(Provider.t()) ::
          {:ok, Provider.t()} | {:error, :not_found} | {:error, Ecto.Changeset.t()}
  def delete_provider(%Provider{} = provider) do
    delete_locked(provider, fn -> delete_provider_rows(provider) end)
  end

  @doc """
  Deletes a provider only when no route mounts one of its offers.

  Same cascade and the same row lock as `delete_provider/1`, but the "is it in
  use" check runs INSIDE the transaction and under that lock, so the answer
  cannot go stale between the check and the delete. The admin UI uses this:
  deleting a provider that serves traffic must not silently take its routes
  with it.

  A provider counts as in use when any `model_route` points at one of its
  `provider_models`.
  """
  @spec delete_provider_if_unused(Provider.t()) ::
          {:ok, Provider.t()}
          | {:error, :in_use | :not_found}
          | {:error, Ecto.Changeset.t()}
  def delete_provider_if_unused(%Provider{} = provider) do
    delete_locked(provider, fn ->
      if provider_in_use?(provider.id) do
        Repo.rollback(:in_use)
      else
        delete_provider_rows(provider)
      end
    end)
  end

  # One transaction, one lock, one place that invalidates: both deletes above
  # differ only in the guard they run while holding the row.
  defp delete_locked(%Provider{id: provider_id}, delete_fun) do
    result =
      Repo.transaction(fn ->
        case lock_provider(provider_id) do
          nil ->
            Repo.rollback(:not_found)

          _provider_id ->
            case delete_fun.() do
              {:ok, deleted} -> deleted
              {:error, reason} -> Repo.rollback(reason)
            end
        end
      end)

    case result do
      {:ok, deleted} ->
        Tokengate.Routing.Cache.invalidate_all()
        {:ok, deleted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_provider(provider_id) do
    from(p in Provider, where: p.id == ^provider_id, select: p.id, lock: "FOR UPDATE")
    |> Repo.one()
  end

  # Runs inside the delete transaction: every statement here must roll back
  # with it, or a half-deleted provider would commit.
  #
  # Order matters: `model_routes` RESTRICTs `provider_models`, the key links
  # CASCADE from both sides, and `providers.default_api_key_id` is cleared
  # before the keys go.
  defp delete_provider_rows(%Provider{} = provider) do
    provider_model_ids =
      from(pm in ProviderModel, where: pm.provider_id == ^provider.id, select: pm.id)
      |> Repo.all()

    # Collect the route ids BEFORE deleting: the sticky tracker is keyed by
    # them and the rows are gone by the time it runs.
    route_ids =
      if provider_model_ids == [] do
        []
      else
        from(r in ModelRoute,
          where: r.provider_model_id in ^provider_model_ids,
          select: r.id
        )
        |> Repo.all()
      end

    if route_ids != [] do
      from(r in ModelRoute, where: r.id in ^route_ids) |> Repo.delete_all()
    end

    if provider_model_ids != [] do
      from(k in ProviderModelApiKey, where: k.provider_model_id in ^provider_model_ids)
      |> Repo.delete_all()

      from(pm in ProviderModel, where: pm.id in ^provider_model_ids)
      |> Repo.delete_all()
    end

    from(p in Provider, where: p.id == ^provider.id)
    |> Repo.update_all(set: [default_api_key_id: nil])

    from(k in ProviderApiKey, where: k.provider_id == ^provider.id)
    |> Repo.delete_all()

    case Repo.delete(provider) do
      {:ok, _} ->
        # Clear sticky routing entries pointing at deleted routes
        if route_ids != [] do
          Tokengate.Routing.StickyTracker.clear_all_for_provider(route_ids)
        end

        {:ok, provider}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # Routes mounted on any of this provider's offers.
  defp provider_in_use?(provider_id) do
    provider_model_ids =
      from(pm in ProviderModel, where: pm.provider_id == ^provider_id, select: pm.id)

    Repo.exists?(
      from(r in ModelRoute, where: r.provider_model_id in subquery(provider_model_ids))
    )
  end

  def change_provider(%Provider{} = provider, attrs \\ %{}),
    do: Provider.changeset(provider, attrs)

  # ---------------------------------------------------------------------------
  # Provider catalog (models.dev mirror)
  # ---------------------------------------------------------------------------

  @doc """
  Every provider models.dev publishes, ordered by name — the source list for
  the add-provider modal.

  Filtering happens in memory on purpose: the mirror is a few hundred rows and
  the search must feel instant on every keystroke.
  """
  def list_catalog_providers do
    Repo.all(from c in CatalogProvider, order_by: [asc: c.name])
  end

  @doc "Number of mirror rows in the given status (\"active\" | \"stale\")."
  def count_catalog_providers(status) when status in ~w(active stale) do
    Repo.aggregate(from(c in CatalogProvider, where: c.status == ^status), :count)
  end

  @doc "Outcome of the last catalog refresh (nil before the first run)."
  def catalog_sync_state, do: CatalogSyncState.get()

  @doc """
  Enqueues a models.dev catalog refresh. Debounced by the worker's Oban
  uniqueness window, so a double click cannot queue two downloads.
  """
  def request_catalog_refresh do
    %{}
    |> CatalogRefreshWorker.new()
    |> Oban.insert()
  end

  @doc "True when a refresh job is queued or running."
  def catalog_refresh_in_flight?, do: CatalogRefreshWorker.in_flight?()

  # ---------------------------------------------------------------------------
  # Lab catalog (models.dev labs + custom labs)
  # ---------------------------------------------------------------------------

  @doc """
  Every lab, ordered by name.

  Options:

    * `:source` — `"builtin"` | `"custom"`
    * `:status` — `"active"` | `"stale"`
    * `:search` — case-insensitive match on the name or the key

  The catalog is a few dozen rows, so the filters run in the query and the
  result is small enough to hand straight to a view.
  """
  def list_labs(opts \\ []) do
    Lab
    |> order_by([l], asc: l.name)
    |> filter_lab_source(Keyword.get(opts, :source))
    |> filter_lab_status(Keyword.get(opts, :status))
    |> search_labs(Keyword.get(opts, :search))
    |> Repo.all()
  end

  defp filter_lab_source(query, nil), do: query
  defp filter_lab_source(query, source), do: from(l in query, where: l.source == ^source)

  defp filter_lab_status(query, nil), do: query
  defp filter_lab_status(query, status), do: from(l in query, where: l.status == ^status)

  defp search_labs(query, nil), do: query
  defp search_labs(query, ""), do: query

  defp search_labs(query, search) do
    pattern = "%#{search |> String.trim() |> String.downcase()}%"

    from(l in query,
      where: ilike(l.name, ^pattern) or ilike(l.key, ^pattern)
    )
  end

  @doc "A lab by its models.dev key (nil when unknown)."
  def get_lab(key) when is_binary(key), do: Repo.get(Lab, key)
  def get_lab(_), do: nil

  @doc "A lab by its models.dev key, raising when unknown."
  def get_lab!(key), do: Repo.get!(Lab, key)

  @doc "Number of labs in the given status (`\"active\"` | `\"stale\"`)."
  def count_labs(status) when status in ~w(active stale) do
    Repo.aggregate(from(l in Lab, where: l.status == ^status), :count)
  end

  @doc """
  Creates a CUSTOM lab — one models.dev does not publish.

  `source` is forced to `"custom"` here, not taken from the attrs: a row the
  operator creates must never look like a catalog row (a refresh would ignore
  it either way, but the distinction is what the UI keys off). `name` is
  required, `key` is the slug (`"my-lab"`), and `logo_url`/`icon` are the two
  ways to give it a mark — the URL wins when both are set.
  """
  def create_custom_lab(attrs) do
    %Lab{}
    |> Lab.changeset(force_source(attrs, "custom"))
    |> Repo.insert()
  end

  @doc """
  Updates a custom lab. A builtin lab is catalog-owned: it returns a changeset
  carrying a `:builtin` error instead of silently dropping the changes.
  """
  def update_custom_lab(%Lab{source: "custom"} = lab, attrs) do
    lab
    |> Lab.changeset(force_source(attrs, "custom"))
    |> Repo.update()
  end

  def update_custom_lab(%Lab{}, _attrs) do
    {:error,
     %Lab{}
     |> Ecto.Changeset.change()
     |> Ecto.Changeset.add_error(:builtin, "it comes from the catalog: it cannot be edited")}
  end

  @doc "Deletes a custom lab (builtin rows: `{:error, :builtin}`)."
  def delete_custom_lab(%Lab{source: "custom"} = lab), do: Repo.delete(lab)
  def delete_custom_lab(%Lab{}), do: {:error, :builtin}

  @doc "Changeset for the custom-lab form."
  def change_lab(%Lab{} = lab, attrs \\ %{}), do: Lab.changeset(lab, attrs)

  # `source` is owned by this context, not by the attrs. Both spellings of the
  # key are cleared, so a form param named "source" cannot slip through beside
  # the forced value.
  defp force_source(attrs, source) do
    attrs
    |> Map.drop(["source", :source])
    |> Map.put("source", source)
  end

  # ---------------------------------------------------------------------------
  # Model Aliases
  # ---------------------------------------------------------------------------

  def list_models, do: Repo.all(Model)

  def get_model!(id), do: Repo.get!(Model, id)
  def get_model(id), do: Repo.get(Model, id)

  @doc """
  Returns the model model with the given `name`, or nil.
  Alias names are unique.
  """
  def get_model_by_name(name) when is_binary(name) do
    Repo.one(from(ma in Model, where: ma.name == ^name))
  end

  @doc "Cached lookup of model id by unique model name (for cold gate-error logs)."
  def get_model_id_by_name(nil), do: nil

  def get_model_id_by_name(name) when is_binary(name) do
    Tokengate.Cache.fetch({:model_id_by_name, name}, :timer.minutes(5), fn ->
      Repo.one(from(ma in Model, where: ma.name == ^name, select: ma.id))
    end)
  end

  def create_model(attrs) do
    %Model{}
    |> Model.changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, ma} = ok ->
        Tokengate.Cache.invalidate({:model_id_by_name, ma.name})
        ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def update_model(%Model{} = model, attrs) do
    model
    |> Model.changeset(attrs)
    |> Repo.update()
    |> case do
      {:ok, ma} = ok ->
        Tokengate.Cache.invalidate({:model_id_by_name, model.name})
        Tokengate.Cache.invalidate({:model_id_by_name, ma.name})
        # The router snapshot embeds model name/type/context/prices and is
        # cached for a minute: a model edit must not keep routing on the old
        # row, and the per-id cache S3 reads has to drop with it.
        Tokengate.Cache.invalidate({:router_model_by_id, model.id})
        Tokengate.Routing.Cache.invalidate_all()
        Tokengate.SmartRouter.invalidate()
        ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def delete_model(%Model{} = model) do
    # request_logs no longer carries an FK on model_id (dropped in
    # 20260901161239 — the SET NULL made model deletion O(referenced logs)
    # and timed out in production), so log rows keep the model id as
    # historical data and cannot block the delete.
    #
    # The SmartRouter bindings DO restrict: `router_use_case_models.target_model_id`
    # is `ON DELETE RESTRICT`, because silently emptying a use case is a
    # routing failure, not a cleanup. Declaring the constraint on a changeset is
    # what turns that into `{:error, %Ecto.Changeset{}}` (a form error) instead
    # of an `Ecto.ConstraintError` (a 500). The name is Postgres' default for
    # the column's FK and is asserted by the migration test.
    model
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.foreign_key_constraint(:id,
      name: :router_use_case_models_target_model_id_fkey,
      message: "the model is still assigned to a SmartRouter use case"
    )
    |> Repo.delete()
    |> case do
      {:ok, _ma} = ok ->
        Tokengate.Cache.invalidate({:model_id_by_name, model.name})
        Tokengate.Cache.invalidate({:router_model_by_id, model.id})
        Tokengate.Routing.Cache.invalidate_all()
        Tokengate.SmartRouter.invalidate()
        ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def change_model(%Model{} = model, attrs \\ %{}),
    do: Model.changeset(model, attrs)

  # ---------------------------------------------------------------------------
  # Group Member Extra Aliases
  # ---------------------------------------------------------------------------

  @doc """
  Returns model ids granted as extra models to a specific group member.
  """
  def list_extra_model_ids_for_member(group_member_id) do
    from(tmea in GroupMemberExtraModel,
      where: tmea.group_member_id == ^group_member_id,
      select: tmea.model_id
    )
    |> Repo.all()
  end

  @doc """
  Grants an extra model model to an individual group member with no budget.
  Idempotent: returns `{:error, :already_granted}` if the grant already exists.
  """
  def grant_extra_model(group_member_id, model_id) do
    %GroupMemberExtraModel{}
    |> GroupMemberExtraModel.changeset(%{
      group_member_id: group_member_id,
      model_id: model_id
    })
    |> Repo.insert()
    |> case do
      {:ok, _tmea} = ok ->
        Tokengate.Routing.Cache.invalidate_accessible_models(nil, group_member_id)
        ok

      other ->
        normalize_unique_error(other)
    end
  end

  @doc """
  Revokes an extra model model from a group member. Idempotent.
  """
  def revoke_extra_model(group_member_id, model_id) do
    case Repo.get_by(GroupMemberExtraModel,
           group_member_id: group_member_id,
           model_id: model_id
         ) do
      nil ->
        {:error, :not_found}

      record ->
        case Repo.delete(record) do
          {:ok, _tmea} = ok ->
            Tokengate.Routing.Cache.invalidate_accessible_models(nil, group_member_id)
            ok

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Group Member Denied Models
  # ---------------------------------------------------------------------------

  @doc """
  Returns model ids denied to a specific group member.
  """
  def list_denied_model_ids_for_member(group_member_id) do
    from(tmda in GroupMemberDeniedModel,
      where: tmda.group_member_id == ^group_member_id,
      select: tmda.model_id
    )
    |> Repo.all()
  end

  @doc """
  Revokes a model from an individual group member: adds a deny row for it
  (regardless of whether the access came from the group or from an extra
  grant), so effective access = (group ∪ extras) − denied.

  Idempotent: returns `{:error, :already_denied}` when the deny already
  exists. Invalidates the routing cache for the member.
  """
  def deny_model(group_member_id, model_id) do
    # Un sujeto o un modelo inexistente es `:not_found`, no un changeset con
    # error de FK: el llamador (y la UI) distingue "no existe" de "ya estaba
    # denegado". Se comprueba antes de insertar para no depender del texto del
    # error de Postgres.
    with {:ok, _member} <- fetch_group_member(group_member_id),
         {:ok, _model} <- fetch_model(model_id) do
      %GroupMemberDeniedModel{}
      |> GroupMemberDeniedModel.changeset(%{
        group_member_id: group_member_id,
        model_id: model_id
      })
      |> Repo.insert()
      |> case do
        {:ok, _tmda} = ok ->
          Tokengate.Routing.Cache.invalidate_accessible_models(nil, group_member_id)
          ok

        other ->
          normalize_unique_error(other, :already_denied)
      end
    end
  end

  defp fetch_group_member(id) do
    case Tokengate.Accounts.get_group_member(id) do
      nil -> {:error, :not_found}
      member -> {:ok, member}
    end
  end

  defp fetch_model(id) do
    case Repo.get(Model, id) do
      nil -> {:error, :not_found}
      model -> {:ok, model}
    end
  end

  @doc """
  Restores a model's access for an individual group member by removing the
  deny row (undeny). Idempotent: returns `{:ok, nil}` when there was nothing
  to remove. Invalidates the routing cache for the member.
  """
  def allow_model(group_member_id, model_id) do
    case Repo.get_by(GroupMemberDeniedModel,
           group_member_id: group_member_id,
           model_id: model_id
         ) do
      nil ->
        {:ok, nil}

      record ->
        case Repo.delete(record) do
          {:ok, tmda} ->
            Tokengate.Routing.Cache.invalidate_accessible_models(nil, group_member_id)
            {:ok, tmda}

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Group Model Aliases
  # ---------------------------------------------------------------------------

  def grant_model_to_group(group_id, model_id) do
    %GroupModel{}
    |> GroupModel.changeset(%{group_id: group_id, model_id: model_id})
    |> Repo.insert()
    |> case do
      {:ok, _tma} = ok ->
        Tokengate.Routing.Cache.invalidate_accessible_models(group_id, nil)
        ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def revoke_model_from_group(group_id, model_id) do
    case Repo.get_by(GroupModel,
           group_id: group_id,
           model_id: model_id
         ) do
      nil ->
        {:ok, nil}

      tma ->
        case Repo.delete(tma) do
          {:ok, _} = ok ->
            Tokengate.Routing.Cache.invalidate_accessible_models(group_id, nil)
            ok

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Service Model Aliases
  # ---------------------------------------------------------------------------

  def grant_model_to_service(service_id, model_id) do
    %ServiceModel{}
    |> ServiceModel.changeset(%{service_id: service_id, model_id: model_id})
    |> Repo.insert()
    |> case do
      {:ok, _sma} = ok ->
        Tokengate.Routing.Cache.invalidate_accessible_models(nil, service_id)
        ok

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def revoke_model_from_service(service_id, model_id) do
    case Repo.get_by(ServiceModel,
           service_id: service_id,
           model_id: model_id
         ) do
      nil ->
        {:ok, nil}

      sma ->
        case Repo.delete(sma) do
          {:ok, _} = ok ->
            Tokengate.Routing.Cache.invalidate_accessible_models(nil, service_id)
            ok

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  @doc """
  Map `%{service_id => [model_id, ...]}` of the models granted to each of the
  given services. One query for the whole set — the read-only supervisor area
  draws badges per service from this instead of one query per card.
  """
  @spec granted_models_by_service([binary()]) :: %{binary() => [binary()]}
  def granted_models_by_service(service_ids) when is_list(service_ids) do
    if service_ids == [] do
      %{}
    else
      Repo.all(
        from sma in ServiceModel,
          where: sma.service_id in ^service_ids,
          select: {sma.service_id, sma.model_id}
      )
      |> Enum.group_by(fn {service_id, _} -> service_id end, fn {_, model_id} -> model_id end)
    end
  end

  @doc """
  Models of the catalog for the given ids, ordered by name. Returns `[]` for an
  empty list (no `IN ()` round-trip).
  """
  @spec models_by_ids([binary()]) :: [Model.t()]
  def models_by_ids([]), do: []

  def models_by_ids(model_ids) when is_list(model_ids) do
    Repo.all(from m in Model, where: m.id in ^model_ids, order_by: [asc: m.name])
  end

  # ---------------------------------------------------------------------------
  # Accessible Aliases
  # ---------------------------------------------------------------------------

  @doc """
  Returns the union of models accessible to a group member:
  those granted to their group plus any extra models granted individually.
  A service virtual member (`service_name` set) gets only its own
  service_models — services are group-independent.
  Returns distinct Model structs.
  """
  def list_accessible_models(%{service_name: name} = member) when is_binary(name) do
    # Service (virtual group member) — service_models only.
    service_id = member.id

    alias_ids =
      from(sma in ServiceModel,
        where: sma.service_id == ^service_id,
        select: sma.model_id
      )

    from(ma in Model,
      join: id in subquery(alias_ids),
      on: ma.id == id.model_id
    )
    |> Repo.all()
    |> Enum.uniq_by(& &1.id)
  end

  def list_accessible_models(group_member) do
    member_id = group_member.id
    group_id = group_member.group.id

    group_alias_ids =
      from(tma in GroupModel,
        where: tma.group_id == ^group_id,
        select: tma.model_id
      )

    member_alias_ids =
      from(tmea in GroupMemberExtraModel,
        where: tmea.group_member_id == ^member_id,
        select: tmea.model_id
      )

    denied_alias_ids =
      from(tmda in GroupMemberDeniedModel,
        where: tmda.group_member_id == ^member_id,
        select: tmda.model_id
      )

    all_ids =
      group_alias_ids
      |> union(^member_alias_ids)
      |> except(^denied_alias_ids)

    from(ma in Model,
      join: id in subquery(all_ids),
      on: ma.id == id.model_id
    )
    |> Repo.all()
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  Effective model access for ONE group member:
  `(group grants ∪ individual extras) − individual denies`.

  Returns `{accessible_models, extra_ids, denied_ids}` — the union-minus-
  denied list plus the ids of both individual sets, so callers (LiveView
  picker) can render the 3 states (granted / extra / denied) without extra
  queries.
  """
  @spec list_accessible_models_for_member(map()) :: {[Model.t()], [binary()], [binary()]}
  def list_accessible_models_for_member(%{service_name: name} = member)
      when is_binary(name) do
    # Service (virtual group member) — service_models only; denies are a
    # group-member concept and do not apply.
    service_id = member.id

    alias_ids =
      from(sma in ServiceModel,
        where: sma.service_id == ^service_id,
        select: sma.model_id
      )

    models =
      from(ma in Model,
        join: id in subquery(alias_ids),
        on: ma.id == id.model_id
      )
      |> Repo.all()
      |> Enum.uniq_by(& &1.id)

    {models, [], []}
  end

  def list_accessible_models_for_member(group_member) do
    member_id = group_member.id
    group_id = group_member.group.id

    group_alias_ids =
      from(tma in GroupModel,
        where: tma.group_id == ^group_id,
        select: tma.model_id
      )

    member_alias_ids =
      from(tmea in GroupMemberExtraModel,
        where: tmea.group_member_id == ^member_id,
        select: tmea.model_id
      )

    denied_alias_ids =
      from(tmda in GroupMemberDeniedModel,
        where: tmda.group_member_id == ^member_id,
        select: tmda.model_id
      )

    all_ids =
      group_alias_ids
      |> union(^member_alias_ids)
      |> except(^denied_alias_ids)

    accessible =
      from(ma in Model,
        join: id in subquery(all_ids),
        on: ma.id == id.model_id
      )
      |> Repo.all()
      |> Enum.uniq_by(& &1.id)

    denied_ids =
      from(tmda in GroupMemberDeniedModel,
        where: tmda.group_member_id == ^member_id,
        select: tmda.model_id
      )
      |> Repo.all()

    extra_ids =
      from(tmea in GroupMemberExtraModel,
        where: tmea.group_member_id == ^member_id,
        select: tmea.model_id
      )
      |> Repo.all()

    {accessible, extra_ids, denied_ids}
  end

  @doc """
  Batch variant of `list_accessible_models_for_member/1` for a list of group
  members (e.g. all memberships of one user). Runs a constant number of
  queries regardless of membership count — one for group grants, one for
  individual grants, one for individual denies, one for the models — instead
  of 3N+1.

  Returns `%{member_id => [model, ...]}` with the EFFECTIVE access per member:
  `(their group's grants ∪ their extras) − their denies`. Service virtual
  members get their own service_models (group-independent, no denies).
  """
  def list_accessible_models_for_members(members) when is_list(members) do
    {service_members, real_members} =
      Enum.split_with(members, &is_binary(&1.service_name))

    # Real members carry their group grants; service members are
    # group-independent and only get service_models.
    group_ids =
      real_members
      |> Enum.map(& &1.group.id)
      |> Enum.uniq()

    member_ids = Enum.map(real_members, & &1.id)
    service_ids = Enum.map(service_members, & &1.id)

    group_ids_by_group =
      if group_ids == [] do
        %{}
      else
        Repo.all(
          from tma in GroupModel,
            where: tma.group_id in ^group_ids,
            select: {tma.group_id, tma.model_id}
        )
        |> Enum.group_by(fn {group_id, _} -> group_id end, fn {_, model_id} -> model_id end)
      end

    extra_by_member =
      if member_ids == [] do
        %{}
      else
        Repo.all(
          from tmea in GroupMemberExtraModel,
            where: tmea.group_member_id in ^member_ids,
            select: {tmea.group_member_id, tmea.model_id}
        )
        |> Enum.group_by(fn {member_id, _} -> member_id end, fn {_, model_id} -> model_id end)
      end

    denied_by_member =
      if member_ids == [] do
        %{}
      else
        Repo.all(
          from tmda in GroupMemberDeniedModel,
            where: tmda.group_member_id in ^member_ids,
            select: {tmda.group_member_id, tmda.model_id}
        )
        |> Enum.group_by(fn {member_id, _} -> member_id end, fn {_, model_id} -> model_id end)
      end

    service_ids_by_service =
      if service_ids == [] do
        %{}
      else
        Repo.all(
          from sma in ServiceModel,
            where: sma.service_id in ^service_ids,
            select: {sma.service_id, sma.model_id}
        )
        |> Enum.group_by(fn {service_id, _} -> service_id end, fn {_, model_id} -> model_id end)
      end

    # Effective ids per member = (their group grants ∪ their extras) − their
    # denies. A denied model id without a corresponding grant is a no-op for
    # that member (`--` on a smaller list).
    effective_ids_by_member =
      Map.new(real_members, fn member ->
        granted =
          Enum.uniq(
            Map.get(group_ids_by_group, member.group.id, []) ++
              Map.get(extra_by_member, member.id, [])
          )

        {member.id, granted -- Map.get(denied_by_member, member.id, [])}
      end)

    all_ids =
      effective_ids_by_member
      |> Map.values()
      |> Kernel.++(Map.values(service_ids_by_service))
      |> List.flatten()
      |> Enum.uniq()

    if all_ids == [] do
      %{}
    else
      models_by_id =
        Map.new(Repo.all(from ma in Model, where: ma.id in ^all_ids), fn model ->
          {model.id, model}
        end)

      Map.merge(effective_ids_by_member, service_ids_by_service, fn _id,
                                                                    member_ids,
                                                                    service_ids ->
        Enum.uniq(member_ids ++ service_ids)
      end)
      |> Map.new(fn {member_id, ids} ->
        models =
          ids
          |> Enum.flat_map(fn id ->
            case Map.fetch(models_by_id, id) do
              {:ok, model} -> [model]
              :error -> []
            end
          end)
          |> Enum.sort_by(& &1.name)

        {member_id, models}
      end)
    end
  end

  # ---------------------------------------------------------------------------
  # Provider API keys (provider_api_keys)
  # ---------------------------------------------------------------------------

  @doc "Count of API keys in `error` status (auto-disabled after auth/billing failures)."
  def count_error_api_keys do
    Repo.aggregate(from(k in ProviderApiKey, where: k.status == "error"), :count)
  end

  @doc """
  Keys of a provider in fallback order (`position ASC`, ties by insertion).

  The order IS the fallback chain: an offer that inherits the provider's keys is
  served by this list, and `providers.default_api_key_id` mirrors its head.
  """
  def list_api_keys_for_provider(provider_id) when is_binary(provider_id) do
    Repo.all(
      from(k in ProviderApiKey,
        where: k.provider_id == ^provider_id,
        order_by: [asc: k.position, asc: k.inserted_at, asc: k.id]
      )
    )
  end

  def get_api_key!(id), do: Repo.get!(ProviderApiKey, id)
  def get_api_key(id), do: Repo.get(ProviderApiKey, id)

  @doc """
  First active key of a provider in fallback order, or nil.
  """
  def active_api_key(provider_id) when is_binary(provider_id) do
    Repo.one(
      from(k in ProviderApiKey,
        where: k.provider_id == ^provider_id and k.status == "active",
        order_by: [asc: k.position, asc: k.inserted_at, asc: k.id],
        limit: 1
      )
    )
  end

  @doc """
  Creates a key at the END of the provider's fallback chain.

  Runs in one transaction with the provider row locked `FOR UPDATE`, so two
  concurrent creates cannot read the same tail position. When the provider had
  no default key yet, the new key becomes it: the default always mirrors
  position 1. The routing cache is dropped only after the transaction commits.
  """
  def create_api_key(attrs) do
    result =
      Repo.transaction(fn ->
        provider_id = lock_api_key_provider(attrs)

        key =
          %ProviderApiKey{}
          |> ProviderApiKey.changeset(attrs)
          |> Ecto.Changeset.put_change(:position, next_api_key_position(provider_id))
          |> Repo.insert()
          |> case do
            {:ok, key} -> key
            {:error, changeset} -> Repo.rollback(changeset)
          end

        sync_default_api_key(provider_id)
        key
      end)

    case result do
      {:ok, key} -> invalidate_keys_on_ok({:ok, key})
      {:error, _reason} = error -> error
    end
  end

  def update_api_key(%ProviderApiKey{} = api_key, attrs) do
    api_key
    |> ProviderApiKey.update_changeset(attrs)
    |> Repo.update()
    |> invalidate_keys_on_ok()
  end

  @doc """
  Reactivates a key that was automatically disabled (status "error") after a
  401/402/403 from the provider. Clears the error fields, sets the status back
  to "active" and resets the circuit breaker.
  """
  def reactivate_api_key(%ProviderApiKey{} = api_key) do
    case update_api_key(api_key, %{
           status: "active",
           error_reason: nil,
           error_message: nil,
           error_at: nil
         }) do
      {:ok, key} ->
        Tokengate.Routing.CircuitBreakerManager.reset(api_key.id)
        {:ok, key}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Deletes a key and every link that mounted it.

  In one transaction, under the provider's row lock: deletes its
  `provider_model_api_keys` rows, deletes the key, closes the gap it left in the
  fallback chain (positions renumbered 1..N), repoints
  `providers.default_api_key_id` at the new head (or clears it when no key is
  left), and finally runs `sync_provider_models_activation_for_provider/1` so
  every offer left without effective keys is disabled instead of failing at
  request time. The routing cache is dropped only after the transaction
  commits.
  """
  def delete_api_key(%ProviderApiKey{} = api_key) do
    result =
      Repo.transaction(fn ->
        _provider_id = lock_provider(api_key.provider_id)
        now = now()

        from(p in Provider, where: p.default_api_key_id == ^api_key.id)
        |> Repo.update_all(set: [default_api_key_id: nil, updated_at: now])

        from(k in ProviderModelApiKey, where: k.api_key_id == ^api_key.id)
        |> Repo.delete_all()

        case Repo.delete(api_key) do
          {:ok, deleted} ->
            renumber_api_keys(api_key.provider_id)
            sync_default_api_key(api_key.provider_id)
            sync_provider_models_activation_for_provider(api_key.provider_id)
            deleted

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, deleted} -> invalidate_catalog({:ok, deleted})
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Moves a key one slot up or down its provider's fallback chain.

  Swaps it with the neighbouring key inside one transaction that holds the
  provider row `FOR UPDATE`, so concurrent moves serialize and no two keys can
  read the same neighbour; the chain is then renumbered 1..N. `{:error,
  :noop}` when the key is already at that edge, `{:error, :not_found}` when it
  is not a key of `provider`. A move that changes position 1 repoints
  `providers.default_api_key_id` at the new head. Returns the chain in its new
  order; the routing cache is dropped only after commit.
  """
  @spec move_api_key(Provider.t(), Ecto.UUID.t(), :up | :down) ::
          {:ok, [ProviderApiKey.t()]} | {:error, :not_found | :noop}
  def move_api_key(%Provider{id: provider_id}, key_id, direction)
      when direction in [:up, :down] and is_binary(key_id) do
    result =
      Repo.transaction(fn ->
        case lock_provider(provider_id) do
          nil -> Repo.rollback(:not_found)
          _provider_id -> swap_api_key_position(provider_id, key_id, direction)
        end
      end)

    case result do
      {:ok, keys} ->
        Tokengate.Routing.Cache.invalidate_all()
        {:ok, keys}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def change_api_key(%ProviderApiKey{} = api_key, attrs \\ %{}),
    do: ProviderApiKey.changeset(api_key, attrs)

  @doc """
  Makes `api_key` the provider's default by moving it to the HEAD of the chain.

  The default is not a free pointer: it is position 1 of the fallback chain, so
  this runs in one transaction under the provider row lock, rewrites positions
  1..N with the key first and repoints `providers.default_api_key_id` at it.
  Refuses a key that belongs to another provider (`{:error,
  :provider_mismatch}`: a default key is part of the provider's configuration,
  not a free pointer).
  """
  @spec set_default_api_key(Provider.t(), ProviderApiKey.t()) ::
          {:ok, Provider.t()} | {:error, :provider_mismatch}
  def set_default_api_key(%Provider{} = provider, %ProviderApiKey{} = api_key) do
    if api_key.provider_id == provider.id do
      result =
        Repo.transaction(fn ->
          _provider_id = lock_provider(provider.id)

          ordered_ids =
            provider.id
            |> ordered_api_key_ids()
            |> then(&[api_key.id | List.delete(&1, api_key.id)])

          put_api_key_positions(provider.id, ordered_ids)

          from(p in Provider, where: p.id == ^provider.id)
          |> Repo.update_all(set: [default_api_key_id: api_key.id])

          Repo.get!(Provider, provider.id)
        end)

      case result do
        {:ok, updated} ->
          sync_provider_models_activation_for_provider(provider.id)
          invalidate_catalog({:ok, updated})

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :provider_mismatch}
    end
  end

  @doc """
  Disables every offer of `provider_id` that has no effective keys.

  An offer with `use_default_api_key: true` needs the provider to have a
  default key; one with `use_default_api_key: false` needs at least one row in
  `provider_model_api_keys`. Returns the number of offers disabled.
  """
  def sync_provider_models_activation_for_provider(provider_id) when is_binary(provider_id) do
    now = now()

    {links, _} =
      Repo.update_all(
        from(pm in ProviderModel,
          where:
            pm.provider_id == ^provider_id and pm.enabled == true and
              pm.use_default_api_key == false,
          where:
            fragment(
              "NOT EXISTS (SELECT 1 FROM provider_model_api_keys k WHERE k.provider_model_id = ?)",
              pm.id
            )
        ),
        set: [enabled: false, updated_at: now]
      )

    default_missing =
      if Repo.one(from(p in Provider, where: p.id == ^provider_id, select: p.default_api_key_id)) do
        0
      else
        {count, _} =
          Repo.update_all(
            from(pm in ProviderModel,
              where:
                pm.provider_id == ^provider_id and pm.enabled == true and
                  pm.use_default_api_key == true
            ),
            set: [enabled: false, updated_at: now]
          )

        count
      end

    links + default_missing
  end

  def sync_provider_models_activation_for_provider(_provider_id), do: 0

  # --- fallback-chain ordering (provider_api_keys.position) -----------------
  #
  # Every helper below runs INSIDE a transaction that already holds the
  # provider row `FOR UPDATE`; they only touch keys of that provider.

  # Casts the provider id before locking: a malformed id must fall through to
  # the changeset's own validation instead of raising from the row lock.
  defp lock_api_key_provider(attrs) do
    with id when is_binary(id) <- attrs_param(attrs, :provider_id),
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      _provider_id = lock_provider(uuid)
      uuid
    else
      _ -> nil
    end
  end

  # The new key always lands at the tail: after the current last position.
  defp next_api_key_position(provider_id) when is_binary(provider_id) do
    last =
      Repo.one(
        from(k in ProviderApiKey,
          where: k.provider_id == ^provider_id,
          select: max(k.position)
        )
      )

    (last || 0) + 1
  end

  defp next_api_key_position(_provider_id), do: 1

  # Swaps `key_id` with its neighbour and renumbers 1..N. Rewriting the whole
  # chain (instead of swapping two values) also heals any tie a legacy row
  # could carry.
  defp swap_api_key_position(provider_id, key_id, direction) do
    keys = list_api_keys_for_provider(provider_id)
    index = Enum.find_index(keys, &(&1.id == key_id))

    neighbour =
      case {index, direction} do
        {nil, _} -> nil
        {0, :up} -> nil
        {i, :down} when i == length(keys) - 1 -> nil
        {i, :up} -> i - 1
        {i, :down} -> i + 1
      end

    cond do
      is_nil(index) ->
        Repo.rollback(:not_found)

      is_nil(neighbour) ->
        Repo.rollback(:noop)

      true ->
        ordered_ids =
          keys
          |> Enum.map(& &1.id)
          |> List.replace_at(index, Enum.at(keys, neighbour).id)
          |> List.replace_at(neighbour, key_id)

        put_api_key_positions(provider_id, ordered_ids)
        sync_default_api_key(provider_id)
        list_api_keys_for_provider(provider_id)
    end
  end

  # Closes the gap a delete left behind: positions 1..N in current order.
  defp renumber_api_keys(provider_id) when is_binary(provider_id) do
    provider_id
    |> ordered_api_key_ids()
    |> then(&put_api_key_positions(provider_id, &1))
  end

  defp ordered_api_key_ids(provider_id) when is_binary(provider_id) do
    Repo.all(
      from(k in ProviderApiKey,
        where: k.provider_id == ^provider_id,
        order_by: [asc: k.position, asc: k.inserted_at, asc: k.id],
        select: k.id
      )
    )
  end

  defp put_api_key_positions(_provider_id, []), do: :ok

  defp put_api_key_positions(provider_id, ordered_ids) when is_binary(provider_id) do
    ordered_ids
    |> Enum.with_index(1)
    |> Enum.each(fn {key_id, position} ->
      from(k in ProviderApiKey, where: k.id == ^key_id and k.provider_id == ^provider_id)
      |> Repo.update_all(set: [position: position])
    end)

    :ok
  end

  # The default key IS the head of the chain: any mutation that can change
  # position 1 repoints the provider at whatever now sits there, and clears it
  # when the provider has no keys left.
  defp sync_default_api_key(provider_id) when is_binary(provider_id) do
    first_id =
      Repo.one(
        from(k in ProviderApiKey,
          where: k.provider_id == ^provider_id,
          order_by: [asc: k.position, asc: k.inserted_at, asc: k.id],
          limit: 1,
          select: k.id
        )
      )

    from(p in Provider, where: p.id == ^provider_id)
    |> Repo.update_all(set: [default_api_key_id: first_id])
  end

  defp sync_default_api_key(_provider_id), do: {0, nil}

  # ---------------------------------------------------------------------------
  # Provider models (provider_models)
  # ---------------------------------------------------------------------------

  @provider_model_preloads [api_key_links: :api_key, provider: :default_api_key]

  @doc """
  Offers of a provider, ordered by `upstream_model`, with their key links and
  the provider's default key preloaded.
  """
  def list_provider_models(provider_id) when is_binary(provider_id) do
    Repo.all(
      from(pm in ProviderModel,
        where: pm.provider_id == ^provider_id,
        order_by: [asc: pm.upstream_model],
        preload: ^@provider_model_preloads
      )
    )
  end

  @doc "Offers of a given model type across providers (order: upstream model)."
  def list_provider_models_by_type(model_type) when is_binary(model_type) do
    Repo.all(
      from(pm in ProviderModel,
        where: pm.model_type == ^model_type,
        order_by: [asc: pm.upstream_model],
        preload: ^@provider_model_preloads
      )
    )
  end

  def list_provider_models_for_model_type(model_type),
    do: list_provider_models_by_type(model_type)

  def get_provider_model!(id), do: Repo.get!(ProviderModel, id)
  def get_provider_model(id), do: Repo.get(ProviderModel, id)

  @doc """
  Creates an offer for `attrs.provider_id`.

  `api_key_ids` (optional) mounts keys in the given ORDER (`position` 1..N).
  The offer is stored `enabled: false` when it has no effective keys:
  `use_default_api_key: true` requires the provider to already have a default
  key, and `use_default_api_key: false` requires a non-empty key list.
  """
  def create_provider_model(attrs, api_key_ids \\ [])

  def create_provider_model(attrs, api_key_ids) when is_list(api_key_ids) do
    provider_id = attrs_param(attrs, :provider_id)
    attrs = drop_attrs(attrs, [:provider_id, :api_key_ids])

    result =
      Repo.transaction(fn ->
        changeset =
          %ProviderModel{provider_id: provider_id}
          |> ProviderModel.changeset(attrs)

        case Repo.insert(changeset) do
          {:ok, provider_model} ->
            with {:ok, provider_model} <- put_provider_model_keys(provider_model, api_key_ids) do
              provider_model
              |> force_activation_if_no_keys!()
              |> Repo.preload(@provider_model_preloads)
            else
              {:error, reason} -> Repo.rollback(reason)
            end

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, provider_model} -> invalidate_catalog({:ok, provider_model})
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reinicia el contador del tope diario de una oferta sin borrar nada: el
  arranque pasa a ser AHORA y el contador se re-siembra, así que la siguiente
  lectura ya marca cero.

  `request_logs` no se toca — lo consumido hoy se sigue pudiendo auditar; lo que
  se reinicia es la ventana que mide el tope.
  """
  @spec reset_daily_limit_counter(ProviderModel.t()) ::
          {:ok, ProviderModel.t()} | {:error, Ecto.Changeset.t()}
  def reset_daily_limit_counter(%ProviderModel{} = provider_model) do
    case provider_model |> ProviderModel.reset_daily_limit_counter() |> Repo.update() do
      {:ok, updated} = ok ->
        reseed_daily_counter(updated)
        invalidate_catalog(ok)

      error ->
        error
    end
  end

  # El contador ETS se re-siembra solo al ver el `since` cambiado; forzarlo aquí
  # deja la pantalla en cero de inmediato en vez de en la próxima lectura.
  defp reseed_daily_counter(provider_model) do
    case Tokengate.Providers.ProviderLimits.daily_limit(provider_model) do
      %{unit: unit, since: since} ->
        # `force: true` es lo que hace que el reinicio sea un reinicio: si el
        # `since` nuevo cae en el mismo segundo que el viejo, la siembra normal
        # lo tomaría por una lectura vieja y no tocaría el contador.
        Tokengate.Limits.TokenBudget.reseed(provider_model.id, unit, since, force: true)

      :none ->
        :ok
    end
  end

  @doc "Updates an offer's definition (keys untouched)."
  def update_provider_model(%ProviderModel{} = provider_model, attrs) do
    result =
      provider_model
      |> ProviderModel.changeset(attrs)
      |> Repo.update()

    case result do
      {:ok, updated} ->
        sync_provider_model_activation(updated)
        invalidate_catalog({:ok, updated})

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Updates an offer AND replaces its key pool in one transaction. `api_key_ids`
  is the final ordered list (`position` 1..N).
  """
  def update_provider_model_with_keys(%ProviderModel{} = provider_model, attrs, api_key_ids) do
    result =
      Repo.transaction(fn ->
        case Repo.update(ProviderModel.changeset(provider_model, attrs)) do
          {:ok, updated} ->
            with {:ok, updated} <- put_provider_model_keys(updated, api_key_ids) do
              updated
              |> force_activation_if_no_keys!()
              |> Repo.preload(@provider_model_preloads)
            else
              {:error, reason} -> Repo.rollback(reason)
            end

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, updated} -> invalidate_catalog({:ok, updated})
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replaces the ordered key pool of an offer: deletes the current links and
  inserts `api_key_ids` with `position` 1..N.

  The offer is disabled when the resulting pool is empty.
  """
  def set_provider_model_api_keys(%ProviderModel{} = provider_model, api_key_ids)
      when is_list(api_key_ids) do
    result =
      Repo.transaction(fn ->
        with {:ok, provider_model} <- put_provider_model_keys(provider_model, api_key_ids) do
          provider_model
          |> force_activation_if_no_keys!()
          |> Repo.preload(@provider_model_preloads)
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, updated} -> invalidate_catalog({:ok, updated})
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Disables `provider_model` when it has no effective keys. Returns
  `{:ok, provider_model}` (disabled or untouched).
  """
  def sync_provider_model_activation(%ProviderModel{} = provider_model) do
    provider_model =
      Repo.get!(ProviderModel, provider_model.id)
      |> Repo.preload(@provider_model_preloads)

    if ProviderModel.effective_api_keys(provider_model) == [] and provider_model.enabled do
      provider_model
      |> Ecto.Changeset.change(enabled: false)
      |> Repo.update()
    else
      {:ok, provider_model}
    end
  end

  @doc """
  Deletes an offer that no route mounts. A mounted offer returns
  `{:error, :in_use}` (its routes are configuration, not garbage).
  """
  def delete_provider_model(%ProviderModel{} = provider_model) do
    result =
      Repo.transaction(fn ->
        if Repo.exists?(from(r in ModelRoute, where: r.provider_model_id == ^provider_model.id)) do
          Repo.rollback(:in_use)
        else
          from(k in ProviderModelApiKey, where: k.provider_model_id == ^provider_model.id)
          |> Repo.delete_all()

          case Repo.delete(provider_model) do
            {:ok, deleted} -> deleted
            {:error, changeset} -> Repo.rollback(changeset)
          end
        end
      end)

    case result do
      {:ok, deleted} -> invalidate_catalog({:ok, deleted})
      {:error, reason} -> {:error, reason}
    end
  end

  def change_provider_model(%ProviderModel{} = provider_model, attrs \\ %{}),
    do: ProviderModel.changeset(provider_model, attrs)

  @doc "Effective keys of an offer (provider default or the ordered pool)."
  def effective_api_keys(%ProviderModel{} = provider_model) do
    ProviderModel.effective_api_keys(provider_model)
  end

  # ---------------------------------------------------------------------------
  # Model routes (model_routes)
  # ---------------------------------------------------------------------------

  @route_preloads [provider_model: :provider, targets: []]

  @doc "Enabled routes of a model, ordered by priority."
  def list_routes(model_id) when is_binary(model_id) do
    from(r in ModelRoute,
      where: r.model_id == ^model_id and r.enabled == true,
      order_by: [asc: r.priority, asc: r.id],
      preload: ^@route_preloads
    )
    |> Repo.all()
  end

  @doc "Every route of a model (enabled and disabled), ordered by priority."
  def list_all_routes(model_id) when is_binary(model_id) do
    from(r in ModelRoute,
      where: r.model_id == ^model_id,
      order_by: [asc: r.priority, asc: r.id],
      preload: ^@route_preloads
    )
    |> Repo.all()
  end

  def get_route!(id), do: Repo.get!(ModelRoute, id)
  def get_route(id), do: Repo.get(ModelRoute, id)

  def create_route(attrs) do
    attrs = attach_route_refs(%ModelRoute{}, attrs)

    %ModelRoute{}
    |> ModelRoute.changeset(attrs)
    |> validate_targets_free()
    |> persist_with_targets(&Repo.insert/1, attrs)
    |> invalidate_catalog()
  end

  def update_route(%ModelRoute{} = route, attrs) do
    attrs = attach_route_refs(route, attrs)

    route
    |> ModelRoute.changeset(attrs)
    |> validate_targets_free()
    |> persist_with_targets(&Repo.update/1, attrs)
    |> invalidate_catalog()
  end

  # Una oferta no se monta dos veces en el mismo destino. La DB lo garantiza
  # para el destino del espejo (`model_routes_*_exclusive_offer_unique_index`);
  # esto cubre los demás destinos de la ruta, que no caben en un índice.
  defp validate_targets_free(changeset) do
    type = Ecto.Changeset.get_field(changeset, :scope)
    ids = Ecto.Changeset.get_field(changeset, :target_ids) || []

    if type in ["global", nil] or ids == [] do
      changeset
    else
      case taken_targets(changeset, type, ids) do
        [] ->
          changeset

        taken ->
          Ecto.Changeset.add_error(
            changeset,
            :target_ids,
            "this offer is already routed to %{targets}",
            targets: target_names(type, taken)
          )
      end
    end
  end

  # Nombre del destino para el mensaje: el operador reconoce "Alpha" antes que
  # un uuid.
  defp target_names("group", ids) do
    from(g in Tokengate.Accounts.Group, where: g.id in ^ids, select: g.name)
    |> Repo.all()
    |> Enum.map_join(", ", &"profile #{&1}")
  end

  defp target_names("member", ids) do
    from(m in Tokengate.Accounts.GroupMember,
      where: m.id in ^ids,
      join: u in assoc(m, :user),
      select: u.email
    )
    |> Repo.all()
    |> Enum.map_join(", ", &"user #{&1}")
  end

  defp target_names("service", ids) do
    from(s in Tokengate.Accounts.Service, where: s.id in ^ids, select: s.name)
    |> Repo.all()
    |> Enum.map_join(", ", &"service #{&1}")
  end

  defp target_names(_type, ids), do: Enum.join(ids, ", ")

  defp taken_targets(changeset, type, ids) do
    model_id = Ecto.Changeset.get_field(changeset, :model_id)
    pm_id = Ecto.Changeset.get_field(changeset, :provider_model_id)
    route_id = changeset.data.id

    query =
      from(t in ModelRouteTarget,
        join: r in ModelRoute,
        on: r.id == t.model_route_id,
        where: r.model_id == ^model_id and r.provider_model_id == ^pm_id,
        where: t.target_type == ^type and t.target_id in ^ids,
        select: t.target_id
      )

    query =
      if is_binary(route_id),
        do: from([t, _r] in query, where: t.model_route_id != ^route_id),
        else: query

    Repo.all(query)
  end

  # La ruta y sus destinos entran juntos: si la puente falla, la ruta tampoco
  # se guarda. Cuando el params NO trae destinos (editar prioridad o enabled),
  # la puente se respeta tal cual está — el espejo de columnas sólo guarda el
  # primero, así que reescribirla truncaría la lista.
  defp persist_with_targets(changeset, fun, attrs) do
    type = Ecto.Changeset.get_field(changeset, :scope)
    target_ids = Ecto.Changeset.get_field(changeset, :target_ids) || []
    replace? = targets_submitted?(attrs)

    Repo.transaction(fn ->
      case fun.(changeset) do
        {:ok, route} ->
          if replace?, do: replace_targets!(route, type, target_ids)
          Repo.preload(route, @route_preloads, force: true)

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, route} -> {:ok, route}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp targets_submitted?(attrs) when is_map(attrs) do
    Enum.any?(
      [
        :target_ids,
        "target_ids",
        :scope,
        "scope",
        :exclusive_to_group_id,
        "exclusive_to_group_id",
        :exclusive_to_group_member_id,
        "exclusive_to_group_member_id",
        :exclusive_to_service_id,
        "exclusive_to_service_id"
      ],
      &Map.has_key?(attrs, &1)
    )
  end

  defp replace_targets!(%ModelRoute{id: route_id}, type, target_ids) do
    Repo.delete_all(from(t in ModelRouteTarget, where: t.model_route_id == ^route_id))

    if type != "global" do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      rows =
        Enum.map(target_ids, fn target_id ->
          %{
            id: Ecto.UUID.generate(),
            model_route_id: route_id,
            target_type: type,
            target_id: target_id,
            inserted_at: now,
            updated_at: now
          }
        end)

      if rows != [], do: Repo.insert_all(ModelRouteTarget, rows)
    end

    :ok
  end

  defp attach_route_refs(%ModelRoute{} = route, attrs) when is_map(attrs) do
    model_id = Map.get(attrs, :model_id) || Map.get(attrs, "model_id") || route.model_id

    pm_id =
      Map.get(attrs, :provider_model_id) || Map.get(attrs, "provider_model_id") ||
        route.provider_model_id

    model =
      Map.get(attrs, :model) || Map.get(attrs, "model") ||
        (is_binary(model_id) && get_model(model_id)) || nil

    pm =
      Map.get(attrs, :provider_model) || Map.get(attrs, "provider_model") ||
        (is_binary(pm_id) && Repo.get(ProviderModel, pm_id)) || nil

    string_keys? = Enum.any?(Map.keys(attrs), &is_binary/1)

    attrs
    |> put_ref(if(string_keys?, do: "model", else: :model), model)
    |> put_ref(if(string_keys?, do: "provider_model", else: :provider_model), pm)
  end

  defp attach_route_refs(_route, attrs), do: attrs

  defp put_ref(attrs, _key, nil), do: attrs
  defp put_ref(attrs, key, value), do: Map.put_new(attrs, key, value)

  def delete_route(%ModelRoute{} = route) do
    result =
      Repo.transaction(fn ->
        case Repo.delete(route) do
          {:ok, deleted} ->
            Tokengate.Routing.StickyTracker.clear_all_for_provider([route.id])
            deleted

          {:error, changeset} ->
            Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, deleted} -> invalidate_catalog({:ok, deleted})
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Reorders a model's routes: `ids` is the final order (priority 1..N)."
  def reorder_routes(model_id, ids) when is_binary(model_id) and is_list(ids) do
    with {:ok, model_id} <- Ecto.UUID.cast(model_id),
         true <- ids != [] do
      valid_ids =
        from(r in ModelRoute, where: r.model_id == ^model_id, select: r.id)
        |> Repo.all()
        |> MapSet.new()

      if Enum.all?(ids, &MapSet.member?(valid_ids, &1)) do
        now = now()

        {:ok, _} =
          Repo.transaction(fn ->
            from(r in ModelRoute,
              where: r.model_id == ^model_id and r.id in ^ids,
              update: [
                set: [
                  priority: fragment("array_position(?::text[], ?::text)", ^ids, r.id),
                  updated_at: ^now
                ]
              ]
            )
            |> Repo.update_all([])
          end)

        invalidate_catalog({:ok, :reordered})
      else
        {:error, :invalid_order}
      end
    else
      _ -> {:error, :invalid_order}
    end
  end

  def reorder_routes(_model_id, _ids), do: {:error, :invalid_order}

  def change_route(%ModelRoute{} = route, attrs \\ %{}), do: ModelRoute.changeset(route, attrs)

  @doc """
  Routes visible to a group member: global + member-exclusive + their
  group's exclusive. Member-exclusive rows sort first.
  """
  def list_routes_for_member(model_id, group_member_id, group_id)
      when is_binary(model_id) and is_binary(group_member_id) and is_binary(group_id) do
    routes_serving(model_id, [{"member", group_member_id}, {"group", group_id}])
  end

  @doc "Routes visible to a service: global + service-exclusive."
  def list_routes_for_service(model_id, service_id)
      when is_binary(model_id) and is_binary(service_id) do
    routes_serving(model_id, [{"service", service_id}])
  end

  # Globales + las exclusivas que sirven a alguno de esos destinos. El destino
  # se busca en la puente y no en el espejo de columnas, así que una ruta con
  # tres perfiles sirve a los tres.
  defp routes_serving(model_id, targets) do
    from(r in ModelRoute,
      as: :route,
      where: r.model_id == ^model_id and r.enabled == true,
      where:
        r.exclusive_scope in ["global", "router"] or
          exists(
            from(t in ModelRouteTarget,
              where: t.model_route_id == parent_as(:route).id,
              where: ^serves_any(targets)
            )
          ),
      order_by: [asc: r.priority, asc: r.id],
      preload: ^@route_preloads
    )
    |> Repo.all()
  end

  # `(tipo, id)` para cada destino pedido, como OR de comparaciones de campo:
  # así Ecto castea los uuid solo y no hace falta un fragment con arrays.
  defp serves_any(targets) do
    Enum.reduce(targets, dynamic(false), fn {type, id}, acc ->
      dynamic([t], ^acc or (t.target_type == ^type and t.target_id == ^id))
    end)
  end

  @doc """
  Enabled offers that can still be routed for `model_id` in `scope`
  (`"global" | "member" | "group" | "service"`): same model type and keyed.

  Options:

    * `:exclude_route_id` — ignores the route being edited.
    * `:target_id` — the exclusive target picked in the form. A target mounts
      its own fallback chain, so only the offers ALREADY routed to that same
      target are left out; an offer mounted on another target stays available.

  The collision unit is always (modelo, target, oferta), the same the partial
  unique indexes enforce — `model_routes_global_unique_index` for the global
  scope, `model_routes_*_exclusive_offer_unique_index` for each exclusive one.
  """
  def list_available_provider_models_for_scope(model_id, scope, opts \\ []) do
    model = Repo.get(Model, model_id)
    blocked_ids = blocked_offers(model_id, scope, opts)

    from(pm in ProviderModel,
      where: pm.enabled == true and pm.id not in ^blocked_ids,
      order_by: [asc: pm.upstream_model],
      preload: ^@provider_model_preloads
    )
    |> maybe_filter_model_type(model && model.model_type)
    |> Repo.all()
    |> Enum.filter(&(ProviderModel.effective_api_keys(&1) != []))
  end

  # Las ofertas ya montadas en ESE scope+target: la misma oferta no se repite,
  # pero el target sí admite varias (su cadena de fallback).
  defp blocked_offers(model_id, scope, opts) when scope in ["global", "router"] do
    from(r in ModelRoute, where: r.model_id == ^model_id, select: r.provider_model_id)
    |> scope_filter(scope)
    |> maybe_exclude_route(Keyword.get(opts, :exclude_route_id))
    |> Repo.all()
  end

  defp blocked_offers(model_id, scope, opts) do
    target_ids = target_ids_opt(opts)

    if target_ids == [] do
      # Sin destino elegido todavía no hay nada que colisione.
      []
    else
      from(r in ModelRoute,
        as: :route,
        where: r.model_id == ^model_id,
        where:
          exists(
            from(t in ModelRouteTarget,
              where: t.model_route_id == parent_as(:route).id,
              where: t.target_type == ^scope and t.target_id in ^target_ids
            )
          ),
        select: r.provider_model_id
      )
      |> maybe_exclude_route(Keyword.get(opts, :exclude_route_id))
      |> Repo.all()
    end
  end

  defp target_ids_opt(opts) do
    case Keyword.get(opts, :target_ids) do
      ids when is_list(ids) -> Enum.reject(ids, &(&1 in [nil, ""]))
      _ -> List.wrap(Keyword.get(opts, :target_id) || nil) |> Enum.reject(&is_nil/1)
    end
  end

  # ---------------------------------------------------------------------------
  # New-model helpers
  # ---------------------------------------------------------------------------

  defp scope_filter(query, kind) when kind in ["member", "group", "service", "router"],
    do: from(r in query, where: r.exclusive_scope == ^kind)

  defp scope_filter(query, _global),
    do: from(r in query, where: r.exclusive_scope == "global")

  defp maybe_filter_model_type(query, type) when is_binary(type),
    do: from(pm in query, where: pm.model_type == ^type)

  defp maybe_filter_model_type(query, _type), do: query

  defp maybe_exclude_route(query, nil), do: query

  defp maybe_exclude_route(query, route_id),
    do: from(r in query, where: r.id != ^route_id)

  defp put_provider_model_keys(provider_model, api_key_ids) do
    ids = Enum.uniq(api_key_ids)
    keys = Repo.all(from(k in ProviderApiKey, where: k.id in ^ids))

    cond do
      length(keys) != length(ids) ->
        {:error, :api_key_not_found}

      Enum.any?(keys, &(&1.provider_id != provider_model.provider_id)) ->
        {:error, :provider_mismatch}

      true ->
        now = now()

        from(k in ProviderModelApiKey, where: k.provider_model_id == ^provider_model.id)
        |> Repo.delete_all()

        entries =
          ids
          |> Enum.with_index(1)
          |> Enum.map(fn {api_key_id, position} ->
            %{
              id: Ecto.UUID.generate(),
              provider_model_id: provider_model.id,
              api_key_id: api_key_id,
              provider_id: provider_model.provider_id,
              position: position,
              inserted_at: now,
              updated_at: now
            }
          end)

        if entries != [], do: Repo.insert_all(ProviderModelApiKey, entries)

        {:ok, provider_model}
    end
  end

  # Stored `enabled` must never promise a lane that cannot authenticate.
  #
  # The row is RE-READ from the database: the struct passed in may still carry
  # the associations it had before the keys were replaced, and `Repo.preload/2`
  # never reloads an already-loaded association — keeping the stale links would
  # make a just-emptied offer look like it still has keys.
  defp force_activation_if_no_keys!(%ProviderModel{id: id}) do
    provider_model =
      case Repo.get(ProviderModel, id) do
        nil -> Repo.rollback(:not_found)
        fresh -> Repo.preload(fresh, @provider_model_preloads)
      end

    if ProviderModel.effective_api_keys(provider_model) == [] do
      case provider_model
           |> Ecto.Changeset.change(enabled: false)
           |> Repo.update() do
        {:ok, updated} -> updated
        {:error, changeset} -> Repo.rollback(changeset)
      end
    else
      provider_model
    end
  end

  defp attrs_param(attrs, field) when is_map(attrs) do
    Map.get(attrs, field) || Map.get(attrs, Atom.to_string(field))
  end

  defp attrs_param(attrs, field) when is_list(attrs), do: Keyword.get(attrs, field)
  defp attrs_param(_attrs, _field), do: nil

  defp drop_attrs(attrs, fields) when is_map(attrs) do
    Enum.reduce(fields, attrs, fn field, acc ->
      acc |> Map.delete(field) |> Map.delete(Atom.to_string(field))
    end)
  end

  defp drop_attrs(attrs, _fields), do: attrs

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp invalidate_keys_on_ok({:ok, _} = result) do
    Tokengate.Routing.Cache.invalidate(:disabled_credentials)
    invalidate_catalog(result)
  end

  defp invalidate_keys_on_ok({:error, _} = error), do: error

  # A catalog/route mutation changes the routing snapshot and the Smart Router
  # snapshot built from it: drop both. Errors leave the caches alone.
  defp invalidate_catalog({:ok, value}) do
    Tokengate.Routing.Cache.invalidate_all()
    # The Smart Router snapshot embeds offer prices, key pools and route
    # priority for a minute: an offer or route edit must not keep ranking on
    # the stale row.
    Tokengate.SmartRouter.invalidate()
    {:ok, value}
  end

  defp invalidate_catalog({:error, _} = error), do: error

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp normalize_unique_error({:error, %{errors: [unique: _]}}),
    do: {:error, :already_granted}

  defp normalize_unique_error(error), do: error

  # Same as `normalize_unique_error/1` but with a custom reason for the
  # unique-violation case (e.g. `:already_denied` for deny rows).
  # El changeset marca el índice único como `constraint: :unique` (con el
  # nombre del índice), no como `unique: [...]`: se aceptan ambas formas para
  # no depender de cómo Ecto reporte el conflicto.
  defp normalize_unique_error({:error, %Ecto.Changeset{} = cs}, reason) do
    if Enum.any?(cs.errors, fn
         {_field, {_msg, opts}} -> Keyword.get(opts, :constraint) == :unique
         _ -> false
       end) do
      {:error, reason}
    else
      {:error, cs}
    end
  end

  defp normalize_unique_error(error, _reason), do: error
end
