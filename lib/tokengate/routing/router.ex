defmodule Tokengate.Routing.Router do
  @moduledoc """
  Resolves a requested model name to a concrete upstream destination: the
  `model_route`, the `provider_model` (offer) that serves it, the provider and
  the API KEY that goes on the wire.

  ## Public API

    * `route/3` — resolve a `model_requested` for a `group_member`.
    * `route_by_model_id/4` — resolve a concrete model id (SmartRouter door).
    * `record_outcome/2` — record a success or failure against the serving API
      key's circuit breaker.
    * `models_for/1` — shape the accessible models for the `/v1/models` API.

  ## Shape of a route

      %{
        model: %Model{},
        model_route: %ModelRoute{},
        provider_model: %ProviderModel{},
        provider: %Provider{},
        api_key: %ProviderApiKey{},
        model_responded: "upstream-model-id"
      }

  `model` is the ALIAS the client asked for; `model_responded` is the id that
  travels in the body (`provider_models.upstream_model`, verbatim).

  ## Access control

  A group member can only route to models returned by
  `Tokengate.Providers.list_accessible_models/1` — the union of models
  granted to their group plus any extra models granted to them individually.

  ## Route selection

  `Tokengate.Routing.Priority` ranks `model_routes` (healthy first, then
  `priority` ASC, then route id) and, inside the winning route, picks the FIRST
  eligible key of its `provider_model` — the provider's default key or its own
  ordered pool (`position ASC`). So one offer can serve N keys: a failed key is
  retried with the next key of the SAME offer before the cascade moves to
  another `provider_model`.

  ### Exclusive scope

  Routes can be scoped to serve only specific consumers:

    * Global (no scope) — available to all members with access.
    * Member-exclusive — only the specified group member sees it.
    * Group-exclusive — only members of the specified group see it.
    * Service-exclusive — only the specified service sees it.

  A model can carry a global route plus several exclusive ones, and an
  exclusive target can mount SEVERAL offers: its own fallback chain. Exclusive
  routes rank ahead of the global ones (`Candidates.sort_key/2` puts the scope
  tier first) and, inside the tier, by `priority` ASC — so a service tries its
  first offer, then its second, before the global pool takes over.

  ## Fallback / retry

  Callers thread `:exclude_api_key_ids` (API key ids the cascade already
  tried) and `:exclude_provider_model_ids` (offers already rejected by their
  own limits) in `request_context` or as keyword options to `route/3`. Both
  drop candidates before selection, so a retry never re-picks what just failed.
  The proxy threads ONE list of ids through both slots: an id belongs to
  exactly one table, so a key id never matches an offer and vice versa.
  """

  alias Tokengate.Limits.Demand
  alias Tokengate.Limits.TokenBudget
  alias Tokengate.Providers
  alias Tokengate.Providers.{ModelRoute, ProviderLimits}

  alias Tokengate.Routing.{
    Cache,
    Candidates,
    CircuitBreakerManager,
    CredentialHealth,
    Priority,
    StickyTracker
  }

  @type route :: %{
          model: Tokengate.Providers.Model.t(),
          model_route: ModelRoute.t(),
          provider_model: Tokengate.Providers.ProviderModel.t(),
          provider: Tokengate.Providers.Provider.t(),
          api_key: Tokengate.Providers.ProviderApiKey.t(),
          model_responded: String.t()
        }

  @default_breaker CircuitBreakerManager

  @doc """
  Resolves `model_requested` for `group_member`, returning a route map.

  ## Options (`request_context`)

    * `:api_key_hash` – opaque hash identifying the API key (for sticky
      routing under the priority strategy). May be nil.
    * `:exclude_api_key_ids` – API key ids the cascade already tried (may be
      passed as `:exclude_credential_ids`, the pre-S2 name).
    * `:exclude_provider_model_ids` – offer ids already rejected by their own
      limits.
    * `:breaker` – a module implementing the breaker API
      (`usable?/1`, `record_success/1`, `record_failure/2`) used in place of
      `CircuitBreakerManager` (test injection). Defaults to the real manager.
    * `:capability` – the required `model_type` of the model (`"llm"`,
      `"embedding"`). Defaults to `"llm"` (chat completions).
      When the model exists but its `model_type` differs, returns
      `{:error, :model_type_mismatch}`.

  ## Returns

    * `{:ok, route}` – the resolved route.
    * `{:error, :model_not_found}` – no accessible model with that name.
    * `{:error, :model_type_mismatch}` – model exists but serves a
      different capability than requested.
    * `{:error, :no_providers_configured}` – model has no enabled route to an
      enabled offer of an active provider.
    * `{:error, :no_available_provider}` – all candidates were filtered out
      (no active key, breaker open, or excluded).

  """
  @spec route(String.t(), map(), map(), keyword()) ::
          {:ok, route()}
          | {:error,
             :model_not_found
             | :model_type_mismatch
             | :no_providers_configured
             | :no_available_provider}
  def route(model_requested, group_member, request_context \\ %{}, opts \\ []) do
    breaker = Keyword.get(opts, :breaker, Map.get(request_context, :breaker, @default_breaker))

    capability =
      request_context
      |> Map.get(:capability, "llm")
      |> List.wrap()
      |> Enum.map(&to_string/1)

    # Ensure group is preloaded (callers may not have preloaded it).
    group_member = maybe_preload_group(group_member)

    accessible = accessible_models(group_member)

    case find_alias_by_name(accessible, model_requested) do
      nil ->
        {:error, :model_not_found}

      %{model_type: type} = model ->
        if is_binary(type) and type in capability do
          route_model(model, group_member, request_context, breaker, opts)
        else
          {:error, :model_type_mismatch}
        end
    end
  end

  @doc """
  Resolves a **model id** for `group_member`, bypassing the model ACL.

  This is the SmartRouter door: the decision engine already picked a concrete
  model (it only ranks models with a global, healthy lane), so the model-grant
  check (`accessible_models/1`) must not veto a destination the router was
  allowed to choose. Everything else is the SAME pipeline as `route/4`:

    * the model's `model_type` is checked against `:capability` (an LLM-only
      alias never lands on an embedding model);
    * `visible_to_member?/3` still runs, so a route exclusive to another
      member, group or service is NEVER leaked — the ACL bypass stops at the
      model, not at the key.

  Returns the same route map and error vocabulary as `route/4`;
  `:model_not_found` now means "no such model row", not "not granted".
  """
  @spec route_by_model_id(String.t(), map(), map(), keyword()) ::
          {:ok, route()}
          | {:error,
             :model_not_found
             | :model_type_mismatch
             | :no_providers_configured
             | :no_available_provider}
  def route_by_model_id(model_id, group_member, request_context \\ %{}, opts \\ []) do
    breaker = Keyword.get(opts, :breaker, Map.get(request_context, :breaker, @default_breaker))

    capability =
      request_context
      |> Map.get(:capability, "llm")
      |> List.wrap()
      |> Enum.map(&to_string/1)

    group_member = maybe_preload_group(group_member)

    case model_by_id(model_id) do
      nil ->
        {:error, :model_not_found}

      %{model_type: type} = model ->
        if is_binary(type) and type in capability do
          route_model(model, group_member, request_context, breaker, opts)
        else
          {:error, :model_type_mismatch}
        end
    end
  end

  @doc """
  Whether `model_id` is directly reachable by `group_member` (it is in
  `accessible_models/1`, the cached model ACL).

  The router logs it as `request_logs.router_direct_access`: `false` means the
  subject reached the serving model ONLY through the router. Reads the same
  ETS cache as `route/4`, so it costs no extra query on the hot path.
  """
  @spec direct_access?(String.t(), map() | nil) :: boolean()
  def direct_access?(model_id, group_member) do
    group_member = maybe_preload_group(group_member)
    Enum.any?(accessible_models(group_member), &(&1.id == model_id))
  end

  @doc """
  The pricing of the route `route_by_model_id(model_id, group_member)` would
  serve FIRST for this member (highest priority among the routes visible to
  them), or `nil` when the model has no visible servable route.

  Used for the router's frozen counterfactual: the savings baseline is priced
  with the BASELINE model's own primary route rates and the request's real
  usage. `nil` when there is no route — a baseline is never invented.
  """
  @spec primary_tariff(String.t(), map() | nil) ::
          %{
            input_cost_per_million: term(),
            output_cost_per_million: term(),
            cache_cost_per_million: term(),
            cache_write_cost_per_million: term(),
            pricing_unit: String.t() | nil,
            unit_cost: term(),
            provider_model: String.t() | nil
          }
          | nil
  def primary_tariff(model_id, group_member) do
    group_member = maybe_preload_group(group_member)

    with model when not is_nil(model) <- model_by_id(model_id),
         %ModelRoute{provider_model: provider_model} <-
           primary_route(model, group_member) do
      %{
        input_cost_per_million: provider_model.input_cost_per_million,
        output_cost_per_million: provider_model.output_cost_per_million,
        cache_cost_per_million: provider_model.cache_cost_per_million,
        cache_write_cost_per_million: provider_model.cache_write_cost_per_million,
        pricing_unit: provider_model.pricing_unit,
        unit_cost: provider_model.unit_cost,
        provider_model: provider_model.upstream_model
      }
    else
      _ -> nil
    end
  end

  @doc """
  Records the outcome of a routed request against the serving API key's
  circuit breaker, and — for successes — against the key's soft health
  (`Tokengate.Routing.CredentialHealth`).

    * `:success` → `breaker.record_success(key.id)`. When `:latency_ms` is
      passed in `opts`, a slow success degrades the key (it sinks below healthy
      candidates) and a fast one heals it.
    * `{:failure, reason}` → `breaker.record_failure(key.id, reason)`.
    * `{:failure, reason, error_message}` → same, also storing the upstream
      error message in the breaker state for observability.

  ### Rate limits

  A `:rate_limited` failure feeds the circuit breaker like any other failure
  reason — routing does not distinguish a subscription provider. A 429 is a
  provider signal, and the breaker's cooldown/fallback handles it.

  Always returns `:ok`. The caller decides whether to re-route (using
  `:exclude_api_key_ids` / `:exclude_provider_model_ids` to skip what failed)
  or surface the error to the client.

  `reason` is one of `:server_error`, `:timeout`, `:rate_limited`,
  `:client_error`, `:bad_request`, `:auth_error`.

  ## Options

    * `:latency_ms` — end-to-end latency of a successful upstream call.
      Compared against `slow_threshold_ms` (config `:tokengate, :routing`).
  """
  @spec record_outcome(
          route(),
          :success | {:failure, atom()} | {:failure, atom(), String.t() | nil},
          keyword()
        ) ::
          :ok
  def record_outcome(route, outcome, opts \\ []) do
    key_id = api_key_id(route)
    breaker_opts = Keyword.take(opts, [:epoch, :retry_after_ms, :source])

    case outcome do
      :success ->
        @default_breaker.record_success(key_id, breaker_opts)

        case Keyword.get(opts, :latency_ms) do
          nil ->
            :ok

          latency_ms ->
            CredentialHealth.record_success(
              key_id,
              latency_ms,
              Keyword.take(opts, [:streaming])
            )
        end

      {:failure, reason} ->
        record_failure_outcome(key_id, reason, nil, breaker_opts)

      {:failure, reason, error_message} ->
        record_failure_outcome(key_id, reason, error_message, breaker_opts)
    end

    :ok
  end

  # Every failure reason feeds the breaker — billing surface no longer makes a
  # 429 special. The breaker's cooldown and the routing cascade provide the
  # fallback a saturated key needs.
  defp record_failure_outcome(key_id, reason, error_message, breaker_opts) do
    @default_breaker.record_failure(key_id, reason, error_message, breaker_opts)
  end

  # The key that served, tolerating the pre-S2 shapes (`route.credential`) and
  # a bare id/struct so an old caller never crashes here.
  defp api_key_id(%{api_key: %{id: id}}), do: id
  defp api_key_id(%{credential: %{id: id}}), do: id
  defp api_key_id(%{id: id}), do: id

  @doc """
  Returns the accessible models for `group_member` shaped for the
  OpenAI-compatible `/v1/models` API.

  The reserved `"router"` alias is appended **only** when the router is on
  (`Tokengate.SmartRouter.enabled?/0`) AND the subject opted in
  (`Tokengate.Accounts.router_enabled?/1`): discovery and authorization are the
  same predicate, so a client never sees an alias the proxy would refuse.
  """
  @spec models_for(map()) :: [map()]
  def models_for(group_member) do
    group_member = maybe_preload_group(group_member)

    models =
      group_member
      |> accessible_models()
      |> Enum.map(fn model_ ->
        %{
          id: model_.name,
          object: "model",
          context_window: model_.context_window,
          model_type: model_.model_type,
          owned_by: "tokengate"
        }
      end)

    if router_visible?(group_member), do: models ++ [router_entry()], else: models
  end

  # The alias is a gateway pseudo-model, not a `models` row: no id, no lane.
  @router_entry %{
    id: "router",
    object: "model",
    model_type: "router",
    owned_by: "tokengate"
  }

  defp router_entry, do: @router_entry

  defp router_visible?(group_member) do
    Tokengate.SmartRouter.enabled?() and Tokengate.Accounts.router_enabled?(group_member)
  rescue
    # Discovery must never break because the router tables/config are missing
    # (a node mid-migration): the alias simply is not advertised.
    _ -> false
  end

  # La consulta de accesibles es un UNION de tres tablas + EXCEPT y se
  # ejecutaba en CADA request (y en cada reintento de la cascada). El cache ETS
  # existe para esto y sus invalidaciones ya están cableadas en
  # `Tokengate.Providers` (grants/revokes de grupo, extras, denies, service y
  # cambios de modelo/proveedor). La clave es (group_id, member_id); un
  # service virtual member no tiene grupo, así que usa `:global` — el mismo
  # contrato con el que el cache invalida por `(nil, service_id)`.
  defp accessible_models(group_member) do
    member_id = group_member && group_member.id

    group_id =
      case group_member do
        %{service_name: name} when is_binary(name) -> nil
        %{group: %{id: id}} -> id
        _ -> nil
      end

    Cache.fetch_accessible_models(group_id, member_id, fn ->
      Providers.list_accessible_models(group_member)
    end)
  end

  # ---------------------------------------------------------------------------
  # Internal: model resolution
  # ---------------------------------------------------------------------------

  defp route_model(model, group_member, request_context, breaker, opts) do
    routes = routes_for(model, group_member)

    visible =
      routes
      |> Enum.filter(&Candidates.servable?/1)
      |> Enum.filter(&visible_to_member?(&1, group_member, from_router?(request_context, opts)))

    cond do
      routes == [] or visible == [] ->
        {:error, :no_providers_configured}

      true ->
        excluded_offers = exclude_provider_model_ids(request_context, opts)

        candidates =
          visible
          |> Enum.reject(&(&1.provider_model.id in excluded_offers))
          |> demand_filter(model, group_member, request_context)

        if candidates == [] do
          {:error, :no_available_provider}
        else
          select_and_build_route(model, candidates, request_context, breaker, opts)
        end
    end
  end

  # Gate de demanda: una ruta puede pedir que el sujeto traiga más de N
  # requests (y opcionalmente más de X tokens) en el último minuto para
  # servirle. Es una reserva de la bolsa de una oferta limitada, no un castigo:
  # si el filtro deja la lista VACÍA se devuelve la lista original — mejor
  # servir por la ruta de demanda que dejar al cliente sin ninguna.
  #
  # Las rutas sin gate pasan siempre y en el mismo orden: `Enum.filter/2`
  # preserva la lista, así que lo único que cambia es cuáles quedan.
  defp demand_filter(candidates, model, group_member, request_context) do
    gated = Enum.filter(candidates, &ModelRoute.demand?/1)

    if gated == [] do
      candidates
    else
      subject_key = Demand.subject_key(group_member)

      eligible =
        Enum.filter(candidates, fn route ->
          cond do
            not ModelRoute.demand?(route) ->
              true

            # Una oferta seca no puede servir: no se le da lease a nadie. Si no,
            # el gate reparte permisos para una ruta que la cascada descarta dos
            # líneas después (`provider_daily_limit_exhausted`) y la pantalla
            # muestra "holding" de gente que nunca va a llegar.
            not demand_servable?(route) ->
              false

            true ->
              Demand.eligible?(
                route.id,
                model.id,
                subject_key,
                ModelRoute.demand_config(route)
              )
          end
        end)

      cond do
        eligible == [] ->
          candidates

        true ->
          release_pin_for_better(eligible, gated, model, request_context)
          eligible
      end
    end
  end

  # Un lease recién dado no cambia nada si el cliente está pegado a otra ruta:
  # `Priority` prefiere el pin sobre la prioridad, así que la ruta de demanda
  # esperaría hasta 3 minutos. Cuando la mejor ruta con gate es MEJOR que la
  # pegada (menor `priority`) se suelta el pin y el switch es inmediato.
  #
  # El costo es real y es el que el operador aceptó al ponerle prioridad a la
  # ruta: se pierde la afinidad de caché de prompt de ese salto. Por eso sólo se
  # suelta cuando la ruta con gate GANA por prioridad; si la pegada sigue siendo
  # mejor, no se toca nada.
  defp release_pin_for_better(eligible, gated, model, request_context) do
    with hash when is_binary(hash) <- Map.get(request_context, :api_key_hash),
         pinned_id when is_binary(pinned_id) <- safe_sticky_get(hash, model.id),
         %ModelRoute{} = pinned <- Enum.find(eligible, &(&1.id == pinned_id)),
         %ModelRoute{} = best_gated <- best_gated_eligible(gated, eligible),
         true <- best_gated.priority < pinned.priority do
      safe_sticky_clear(hash, model.id)
    else
      _no_switch -> :ok
    end
  end

  # ¿La oferta de esta ruta puede servir hoy? Es el mismo contador del tope
  # diario: si ya se lo comió, la cascada la va a descartar igual, así que el
  # gate no debe repartir leases para ella. ETS puro: no toca la base.
  defp demand_servable?(route) do
    case Map.get(route, :provider_model) do
      %{id: id} = provider_model ->
        case ProviderLimits.daily_limit(provider_model) do
          :none -> true
          limit -> not TokenBudget.status(id, limit).exhausted?
        end

      _not_loaded ->
        true
    end
  end

  defp best_gated_eligible(gated, eligible) do
    eligible_ids = MapSet.new(eligible, & &1.id)

    gated
    |> Enum.filter(&MapSet.member?(eligible_ids, &1.id))
    |> Enum.min_by(& &1.priority, fn -> nil end)
  end

  # `StickyTracker` puede no estar corriendo (tests aislados): igual que en
  # `Priority`, un miss es un miss y nunca tumba el ruteo.
  defp safe_sticky_get(hash, model_id) do
    StickyTracker.get(hash, model_id)
  catch
    :exit, _reason -> nil
  end

  defp safe_sticky_clear(hash, model_id) do
    StickyTracker.clear(hash, model_id)
    :ok
  catch
    :exit, _reason -> :ok
  end

  # The route list of `model` as `group_member` may see it, cached per scope.
  # Exclusive rows of ANOTHER consumer may still arrive in a shared cache entry
  # (a group entry carries every member's exclusive row), so
  # `visible_to_member?/3` filters them per request.
  #
  # The scope is `{:service, service_id}` for a service, the group id for a
  # group member and `:global` only when neither applies. A service MUST NOT
  # share the `:global` entry: two services with their own service-exclusive
  # route for the same model would otherwise overwrite each other's list for a
  # minute and one of them would see the other's route.
  defp routes_for(model, group_member) do
    group_id = group_id_of(group_member)
    service_id = service_id_of(group_member)

    scope =
      cond do
        service_id -> {:service, service_id}
        group_id -> group_id
        true -> :global
      end

    Cache.fetch_routes(model.id, scope, fn ->
      list_routes(model.id, group_member, group_id, service_id)
    end)
  end

  defp list_routes(model_id, group_member, group_id, service_id) do
    routes =
      cond do
        service_id ->
          # Services are group-independent: global rows + their own
          # service-exclusive rows (no group/member exclusives).
          Providers.list_routes_for_service(model_id, service_id)

        group_id ->
          Providers.list_routes_for_member(model_id, group_member.id, group_id)

        true ->
          # No group, no service: here belong the GLOBAL routes and the ROUTER
          # ones (a router request may arrive without a group). An unfiltered
          # list would cache another group's/service's exclusive route into
          # `:global` and leak it to whoever reads that key.
          model_id
          |> Providers.list_routes()
          |> Enum.filter(&(ModelRoute.global_scope?(&1) or ModelRoute.router_scope?(&1)))
      end

    Tokengate.Repo.preload(routes, route_preloads())
  end

  # The keys of an offer live behind the provider's ordered chain
  # (`provider.api_keys`, `position ASC` — inherited) or its own `api_key_links`
  # pool, so the routing cache entry is complete: no per-request query for keys,
  # pricing or limits.
  defp route_preloads do
    [
      targets: [],
      provider_model: [
        provider: [:default_api_key, :api_keys],
        api_key_links: :api_key
      ]
    ]
  end

  # The model row behind `route_by_model_id/4`, cached for a minute. The router
  # resolves by id on every attempted hop of its fallback chain, so without the
  # cache a cascading request would pay one query per hop instead of none
  # (the model ACL path already reads a cached list).
  @model_cache_ttl_ms 60_000

  defp model_by_id(nil), do: nil

  defp model_by_id(model_id) when is_binary(model_id) do
    Tokengate.Cache.fetch({:router_model_by_id, model_id}, @model_cache_ttl_ms, fn ->
      Providers.get_model(model_id)
    end)
  end

  defp model_by_id(_), do: nil

  defp select_and_build_route(model, candidates, request_context, breaker, opts) do
    # Use side-effect-free usable?/1 when supported so Priority never consumes a
    # :half_open probe slot during selection. Probe lease acquisition happens
    # right before the upstream HTTP call in ProxyController.
    use_usable? = Code.ensure_loaded?(breaker) and function_exported?(breaker, :usable?, 1)

    available? = fn api_key_id ->
      if use_usable?, do: breaker.usable?(api_key_id), else: breaker.allow?(api_key_id)
    end

    strategy_opts = %{
      api_key_hash: Map.get(request_context, :api_key_hash),
      model_id: model.id,
      available?: available?,
      exclude_api_key_ids: exclude_api_key_ids(request_context, opts)
    }

    case Priority.select(candidates, strategy_opts) do
      {:ok, model_route, api_key} ->
        provider_model = model_route.provider_model

        {:ok,
         %{
           model: model,
           model_route: model_route,
           provider_model: provider_model,
           provider: provider_model.provider,
           api_key: api_key,
           model_responded: provider_model.upstream_model
         }}

      {:error, :no_available_provider} = error ->
        error
    end
  end

  # The primary route for a member: the same list and cache entry `route/3`
  # reads, ranked the way selection ranks (scope tier, health, then priority).
  defp primary_route(model, group_member) do
    model
    |> routes_for(group_member)
    |> Enum.filter(&Candidates.servable?/1)
    |> Enum.filter(&(Candidates.eligible_keys(&1, %{}) != []))
    |> Enum.filter(&visible_to_member?(&1, group_member, false))
    |> Enum.min_by(&Candidates.sort_key(&1, Candidates.eligible_keys(&1, %{})), fn -> nil end)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp find_alias_by_name(accessible, name) do
    Enum.find(accessible, fn model_ -> model_.name == name end)
  end

  # Exclusive scoping for the cached route list. A cached entry is keyed by
  # (model_id, scope), so the raw list may still contain routes exclusive to
  # ANOTHER consumer: the group entry may carry a route exclusive to a
  # different member of the group, and `:global`/a corrupted entry may carry one
  # exclusive to any group or service. Global rows and group-exclusive rows of
  # the SAME group are visible to everyone in that group; member-exclusive rows
  # only to their owner; service-exclusive rows only to their service.
  defp visible_to_member?(%ModelRoute{} = route, group_member, from_router?) do
    case ModelRoute.scope(route) do
      :global ->
        true

      # La ruta del ruteador sólo existe para las peticiones que el SmartRouter
      # decidió: en una petición directa no aplica, y el consumidor sigue
      # cayendo en su exclusiva o en la global.
      :router ->
        from_router?

      :service ->
        serves_target?(route, "service", service_id_of(group_member))

      # Same rule `service_id` and `group_member_id` already follow: a route
      # scoped to a group is invisible outside it, whatever list it arrived in.
      :group ->
        serves_target?(route, "group", group_id_of(group_member))

      :member ->
        group_member != nil and serves_target?(route, "member", group_member.id)
    end
  end

  # Una ruta puede servir a VARIOS destinos del mismo tipo, así que la
  # pregunta se contesta contra el conjunto (`model_route_targets`). Si la
  # asociación no vino preloadeada — o la fila no tiene destinos en la puente
  # todavía — se cae al espejo de un solo destino.
  defp serves_target?(%ModelRoute{} = route, type, id) when is_binary(id) do
    case Map.get(route, :targets) do
      [] ->
        id in ModelRoute.target_ids(route)

      targets when is_list(targets) ->
        Enum.any?(targets, &(&1.target_type == type and &1.target_id == id))

      _ ->
        id in ModelRoute.target_ids(route)
    end
  end

  defp serves_target?(_route, _type, _id), do: false

  # El SmartRouter marca sus peticiones (contexto u opción): una ruta `router`
  # sólo aplica ahí, nunca a una petición directa.
  defp from_router?(request_context, opts) do
    Map.get(request_context, :from_router, false) || Keyword.get(opts, :from_router, false)
  end

  # Service virtual members carry the service's id as their group_member id.
  defp service_id_of(%{service_name: name} = group_member) when is_binary(name),
    do: group_member.id

  defp service_id_of(_), do: nil

  # The group a member routes as. A service virtual member has NO group even
  # when a caller passes one: its routes are service/global scoped only.
  defp group_id_of(%{service_name: name}) when is_binary(name), do: nil

  defp group_id_of(%{group: %{id: id}}), do: id
  defp group_id_of(_), do: nil

  defp maybe_preload_group(%{service_name: name} = group_member) when is_binary(name),
    do: group_member

  defp maybe_preload_group(group_member) do
    cond do
      group_member.group != nil and Ecto.assoc_loaded?(group_member.group) ->
        group_member

      true ->
        Tokengate.Repo.preload(group_member, [:group], force: true)
    end
  end

  # ONE flat list reaches both slots on purpose: the proxy threads a single
  # `exclude` list through the cascade, and an id belongs to exactly one table
  # (a key id never equals an offer id), so nothing is excluded twice by
  # accident.
  defp exclude_api_key_ids(request_context, opts) do
    from_opts =
      List.wrap(Keyword.get(opts, :exclude_api_key_ids, [])) ++
        List.wrap(Keyword.get(opts, :exclude_credential_ids, []))

    from_ctx =
      List.wrap(Map.get(request_context, :exclude_api_key_ids, [])) ++
        List.wrap(Map.get(request_context, :exclude_credential_ids, []))

    from_opts ++ from_ctx ++ MapSet.to_list(Cache.disabled_api_key_ids())
  end

  defp exclude_provider_model_ids(request_context, opts) do
    List.wrap(Keyword.get(opts, :exclude_provider_model_ids, [])) ++
      List.wrap(Map.get(request_context, :exclude_provider_model_ids, []))
  end
end
