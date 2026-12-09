defmodule TokengateWeb.ModelProvidersLive do
  @moduledoc """
  La página de un modelo: **ruteo puro**.

  Un alias (`models`) se sirve montando una o más RUTAS (`model_routes`) hacia
  OFERTAS upstream (`provider_models`). Esta pantalla administra esas rutas y
  nada más:

    * qué oferta sirve al alias (filtrada al MISMO tipo del modelo y sin
      duplicar una oferta ya montada en el mismo scope),
    * en qué orden (prioridad / subir-bajar),
    * para quién (global, perfil, usuario, servicio),
    * y si está prendida.

  La oferta —`upstream_model`, tarifas, límites, overrides de payload, y las
  API keys que la montan— se define en el tab Modelos de la página de su
  proveedor (`/catalog/providers/<id>/models`). Aquí se muestra su resumen y
  su estado EFECTIVO (ruta prendida + oferta prendida + al menos una key
  activa) y se enlaza para editarla.

  El alias en sí (nombre, tipo, contexto, guard rails) se edita en
  `/catalog/models` — esta página sólo lo muestra en el encabezado.
  """
  use TokengateWeb, :live_view

  import TokengateWeb.AdminComponents

  import TokengateWeb.ModelPicker,
    except: [dom_key: 1, type_endpoint: 1, type_endpoint_pairs: 0]

  alias Tokengate.Limits.Demand
  alias Tokengate.Providers
  alias Tokengate.Providers.{Model, ModelRoute, Pricing, ProviderModel}
  alias Tokengate.Repo
  alias TokengateWeb.ModelPicker

  defdelegate dom_key(key), to: ModelPicker
  defdelegate type_endpoint(type), to: ModelPicker

  # Todo lo que una fila necesita: la oferta, su proveedor y las keys que la
  # montan (para el estado efectivo y el conteo).
  @route_preload [
    provider_model: [provider: :default_api_key, api_key_links: :api_key]
  ]

  @scopes ~w(router global group member service)

  # Orden en el que se apilan los bloques de la tabla: de lo más general a lo
  # más específico. Es el mismo orden en el que el router resuelve visibilidad.
  @scope_order Enum.map(@scopes, &String.to_atom/1)

  @impl true
  def mount(%{"id" => model_id}, _session, socket) do
    user = socket.assigns[:current_user]
    is_admin = user && user.global_role == "admin"

    case fetch_model(model_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That model does not exist."))
         |> push_navigate(to: ~p"/catalog/models")}

      model ->
        socket =
          socket
          |> assign(:page_title, model.name <> " · Tokengate")
          |> assign(:is_admin, is_admin)
          |> assign(:model, model)
          |> assign(:labs_by_key, Map.new(Providers.list_labs(), &{&1.key, &1}))
          |> assign(:routes, [])
          |> assign(:route_form, nil)
          |> assign(:editing_route_id, nil)
          |> assign(:route_scope, "global")
          |> assign(:offers, [])
          |> assign(:form_notice, nil)
          |> assign(:delete_target, nil)
          |> assign_scope_data()
          |> load_routes()

        {:ok, socket}
    end
  end

  # Un id de modelo que llega del cliente se castea ANTES de tocar la DB: uno
  # que ni siquiera es UUID revienta con CastError y uno inexistente con
  # NoResultsError, y los dos se llevan la LiveView.
  defp fetch_model(model_id) do
    with {:ok, id} <- Ecto.UUID.cast(model_id) do
      Providers.get_model(id)
    else
      _ -> nil
    end
  end

  # La ruta llega con su modelo y su oferta: el changeset compara los TIPOS
  # (un alias llm no puede montar una oferta de imagen) y el form necesita la
  # oferta para representar su valor actual.
  defp fetch_route(route_id) do
    with {:ok, id} <- Ecto.UUID.cast(route_id),
         %ModelRoute{} = route <- Providers.get_route(id) do
      Repo.preload(route, [
        :model,
        provider_model: [provider: :default_api_key, api_key_links: :api_key]
      ])
    else
      _ -> nil
    end
  end

  ## Data loading ---------------------------------------------------------

  defp load_routes(socket) do
    routes =
      socket.assigns.model.id
      |> Providers.list_all_routes()
      |> Repo.preload(@route_preload)

    socket
    |> assign(:routes, routes)
    |> assign(:route_blocks, build_route_blocks(routes, socket.assigns))
    |> assign(:demand_routes, demand_routes(routes))
  end

  # Lo que la sección "Rutas por demanda" muestra: sólo las rutas con gate, con
  # cuántos sujetos tienen lease vivo ahora mismo. Es lectura del ETS, no de la
  # base: la tabla sale con el estado que hay en este segundo.
  defp demand_routes(routes) do
    routes
    |> Enum.filter(&ModelRoute.demand?/1)
    |> Enum.sort_by(fn route -> {route.priority, route.id} end)
    |> Enum.map(fn route -> %{route: route, leases: Demand.active_leases(route.id)} end)
  end

  # Un bloque por CONJUNTO de destinos: global (sin destinos) y uno por cada
  # combinación de perfiles/usuarios/servicios que comparten tabla. Una ruta que
  # sirve a los perfiles Alpha y Beta arma el bloque "Alpha, Beta", distinto del
  # de Alpha solo — cada conjunto ordena sus prioridades por separado.
  #
  # Un destino monta su propia cadena de fallback (varias ofertas), así que
  # cualquier bloque puede traer varias filas y ordenarlas con las flechas.
  defp build_route_blocks(routes, assigns) do
    routes
    |> Enum.group_by(&block_key/1)
    |> Enum.map(fn {key = {scope, target_ids}, block_routes} ->
      %{
        id: block_id(key),
        key: key,
        scope: scope,
        target: target_label(scope, target_ids, assigns),
        routes: block_routes
      }
    end)
    |> Enum.sort_by(fn block ->
      {scope_rank(block.scope), String.downcase(block.target || "")}
    end)
  end

  # Identidad del bloque: el scope y el conjunto de destinos (ordenado, para que
  # el mismo conjunto caiga siempre en la misma tabla).
  defp block_key(route) do
    case ModelRoute.scope(route) do
      kind when kind in [:global, :router] -> {kind, []}
      scope -> {scope, route |> ModelRoute.target_ids() |> Enum.sort()}
    end
  end

  defp block_id({:global, _target_ids}), do: "global"
  defp block_id({:router, _target_ids}), do: "router"
  defp block_id({scope, target_ids}), do: "#{scope}-#{Enum.join(target_ids, "-")}"

  defp target_label(_scope, [], _assigns), do: nil

  defp target_label(scope, target_ids, assigns) do
    Enum.map_join(target_ids, ", ", &target_name(scope, &1, assigns))
  end

  defp scope_rank(scope), do: Enum.find_index(@scope_order, &(&1 == scope))

  # Las ofertas que el form puede montar para el scope elegido: mismo tipo que
  # el modelo, con keys efectivas, y sin repetir una oferta en el mismo destino
  # — el destino monta su propia cadena, así que una oferta ya montada en uno de
  # los destinos elegidos no vuelve a ofrecerse; en otro destino sí. Al EDITAR,
  # la oferta de la ruta en edición vuelve a la lista (si no, el select no podría
  # representar el valor actual y guardar lo cambiaría).
  defp load_offers(socket) do
    model = socket.assigns.model
    scope = socket.assigns.route_scope
    editing = socket.assigns.editing_route_id
    target_ids = form_target_ids(socket, scope)

    available =
      Providers.list_available_provider_models_for_scope(model.id, scope,
        exclude_route_id: editing,
        target_ids: target_ids
      )

    current =
      case editing && Enum.find(socket.assigns.routes, &(&1.id == editing)) do
        %ModelRoute{provider_model: %ProviderModel{} = pm} -> [pm]
        _ -> []
      end

    offers =
      (current ++ available)
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(fn pm ->
        {String.downcase((pm.provider && pm.provider.name) || ""), pm.upstream_model}
      end)

    assign(socket, :offers, offers)
  end

  # Los destinos elegidos en el form ([] en global o antes de elegir alguno).
  defp form_target_ids(_socket, scope) when scope in ["global", "router"], do: []

  defp form_target_ids(socket, _scope) do
    case socket.assigns[:route_form] do
      nil -> []
      form -> scope_target_value(form)
    end
  end

  ## Events — form --------------------------------------------------------

  @impl true
  def handle_event("new_route", _params, socket) do
    if socket.assigns.is_admin do
      priority = next_priority(socket.assigns.routes)

      socket =
        socket
        |> assign(:editing_route_id, nil)
        |> assign(:route_scope, "global")
        |> assign(:form_notice, nil)
        |> assign_new_route_form(%{
          "priority" => priority,
          "enabled" => "true",
          "scope" => "global"
        })
        |> load_offers()

      {:noreply, socket}
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("edit_route", %{"id" => route_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_route(route_id) do
        nil ->
          {:noreply, socket}

        route ->
          {:noreply,
           socket
           |> assign(:editing_route_id, route.id)
           |> assign(:route_scope, Atom.to_string(ModelRoute.scope(route)))
           |> assign(:form_notice, nil)
           |> assign(
             :route_form,
             to_form(
               Providers.change_route(route, %{"target_ids" => ModelRoute.target_ids(route)}),
               as: :route
             )
           )
           |> load_offers()}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("edit_route", _params, socket), do: {:noreply, socket}

  def handle_event("validate_route", %{"route" => route_params}, socket) do
    if socket.assigns.is_admin and socket.assigns.route_form do
      scope = scope_of(route_params)
      route_params = normalize_scope(route_params, scope, socket.assigns.route_scope)

      {:noreply,
       socket
       |> assign(:route_scope, scope)
       |> assign(:form_notice, nil)
       |> put_route_form(route_params)
       |> load_offers()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("validate_route", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_route", _params, socket) do
    {:noreply,
     socket
     |> assign(:route_form, nil)
     |> assign(:editing_route_id, nil)
     |> assign(:route_scope, "global")
     |> assign(:form_notice, nil)
     |> assign(:offers, [])}
  end

  def handle_event("save_route", %{"route" => route_params}, socket) do
    cond do
      not socket.assigns.is_admin ->
        {:noreply,
         put_flash(socket, :error, gettext("You do not have permission for this action."))}

      is_nil(socket.assigns.route_form) ->
        {:noreply, socket}

      true ->
        scope = scope_of(route_params)
        route_params = normalize_scope(route_params, scope, socket.assigns.route_scope)

        case target_error(scope, route_params) do
          nil ->
            persist_route(socket, scope, route_params)

          message ->
            {:noreply,
             socket
             |> assign(:route_scope, scope)
             |> assign(:form_notice, message)
             |> put_route_form(route_params)}
        end
    end
  end

  def handle_event("save_route", _params, socket), do: {:noreply, socket}

  ## Events — rows -------------------------------------------------------

  def handle_event("toggle_route", %{"id" => route_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_route(route_id) do
        nil ->
          {:noreply, socket}

        route ->
          case Providers.update_route(route, %{enabled: !route.enabled}) do
            {:ok, updated} ->
              audit(socket, "model_route.toggle", "model_route", updated.id, %{
                "model_id" => socket.assigns.model.id,
                "enabled" => updated.enabled
              })

              {:noreply, load_routes(socket)}

            {:error, _changeset} ->
              {:noreply, put_flash(socket, :error, gettext("Could not update the route."))}
          end
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("toggle_route", _params, socket), do: {:noreply, socket}

  def handle_event("move_route", %{"id" => route_id, "direction" => direction}, socket)
      when direction in ~w(up down) do
    if socket.assigns.is_admin do
      {:noreply, move_route(socket, route_id, direction)}
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("move_route", _params, socket), do: {:noreply, socket}

  def handle_event("confirm_delete", %{"id" => route_id}, socket) do
    if socket.assigns.is_admin do
      case Enum.find(socket.assigns.routes, &(&1.id == route_id)) do
        nil -> {:noreply, socket}
        route -> {:noreply, assign(socket, :delete_target, route)}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("confirm_delete", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :delete_target, nil)}
  end

  def handle_event("delete_route", %{"id" => route_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_route(route_id) do
        nil ->
          {:noreply, assign(socket, :delete_target, nil)}

        route ->
          case Providers.delete_route(route) do
            {:ok, deleted} ->
              audit(socket, "model_route.delete", "model_route", deleted.id, %{
                "model_id" => socket.assigns.model.id
              })

              {:noreply,
               socket
               |> assign(:delete_target, nil)
               |> put_flash(:info, gettext("Route deleted."))
               |> load_routes()}

            {:error, _reason} ->
              {:noreply,
               socket
               |> assign(:delete_target, nil)
               |> put_flash(:error, gettext("Could not delete the route."))}
          end
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("delete_route", _params, socket), do: {:noreply, socket}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp persist_route(socket, scope, route_params) do
    attrs = Map.put(route_params, "model_id", socket.assigns.model.id)
    editing_id = socket.assigns.editing_route_id

    result =
      case editing_id do
        nil ->
          Providers.create_route(attrs)

        route_id ->
          case fetch_route(route_id) do
            nil -> {:error, :not_found}
            route -> Providers.update_route(route, attrs)
          end
      end

    case result do
      {:ok, route} ->
        audit(
          socket,
          if(is_nil(editing_id), do: "model_route.create", else: "model_route.update"),
          "model_route",
          route.id,
          %{
            "model_id" => socket.assigns.model.id,
            "provider_model_id" => route.provider_model_id,
            "scope" => scope
          }
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Route saved."))
         |> assign(:route_form, nil)
         |> assign(:editing_route_id, nil)
         |> assign(:route_scope, "global")
         |> assign(:offers, [])
         |> load_routes()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:route_scope, scope)
         |> assign(:form_notice, changeset_message(changeset))
         |> assign(:route_form, to_form(changeset, as: :route))}

      {:error, :not_found} ->
        {:noreply, socket}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:form_notice, gettext("The route could not be saved."))
         |> put_route_form(route_params)}
    end
  end

  ## Form helpers --------------------------------------------------------

  defp assign_new_route_form(socket, params) do
    data = %ModelRoute{model_id: socket.assigns.model.id}
    changeset = Providers.change_route(data, params)
    assign(socket, :route_form, to_form(changeset, as: :route))
  end

  defp put_route_form(socket, params) do
    case socket.assigns[:route_form] do
      nil ->
        assign_new_route_form(socket, params)

      form ->
        changeset = Providers.change_route(form.source.data, params)
        assign(socket, :route_form, to_form(changeset, as: :route))
    end
  end

  defp scope_of(params) do
    case Map.get(params, "scope") do
      scope when scope in @scopes -> scope
      _ -> "global"
    end
  end

  # Cambiar de scope DESCARTA los destinos del scope anterior: un id de perfil
  # no vale como id de servicio, y el operador no espera arrastrar la elección
  # previa. En global no hay destinos.
  defp normalize_scope(params, scope, previous_scope) do
    params =
      Map.drop(params, [
        "exclusive_to_group_id",
        "exclusive_to_group_member_id",
        "exclusive_to_service_id"
      ])

    cond do
      scope in ["global", "router"] -> Map.put(params, "target_ids", [])
      previous_scope not in [nil, scope] -> Map.put(params, "target_ids", [])
      true -> params
    end
  end

  defp target_error(scope, params) when scope in ["group", "member", "service"] do
    if Enum.reject(List.wrap(params["target_ids"]), &blank?/1) == [] do
      case scope do
        "group" -> gettext("Choose the limit profile this route is exclusive to.")
        "member" -> gettext("Choose the user this route is exclusive to.")
        "service" -> gettext("Choose the service this route is exclusive to.")
      end
    end
  end

  defp target_error(_scope, _params), do: nil

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp changeset_message(%Ecto.Changeset{errors: errors}) do
    errors
    |> Enum.map(fn {field, {message, opts}} -> "#{field}: #{interpolate(message, opts)}" end)
    |> Enum.join(" · ")
  end

  defp interpolate(message, opts) do
    Enum.reduce(opts, message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp next_priority(routes) do
    case Enum.map(routes, & &1.priority) do
      [] -> 1
      priorities -> Enum.max(priorities) + 1
    end
  end

  # Subir/bajar mueve la fila DENTRO de su bloque: el vecino se busca entre las
  # rutas del MISMO scope y el MISMO target, no en la tabla completa.
  defp move_route(socket, route_id, direction) do
    routes = socket.assigns.routes

    with index when is_integer(index) <- Enum.find_index(routes, &(&1.id == route_id)),
         %ModelRoute{} <- Enum.at(routes, index),
         target when is_integer(target) <- sibling_index(routes, index, direction) do
      ids = Enum.map(routes, & &1.id)
      reordered = ids |> List.delete_at(index) |> List.insert_at(target, route_id)

      case Providers.reorder_routes(socket.assigns.model.id, reordered) do
        {:ok, _} ->
          audit(socket, "model_route.reorder", "model", socket.assigns.model.id, %{
            "order" => reordered
          })

          load_routes(socket)

        {:error, _reason} ->
          put_flash(socket, :error, gettext("Could not reorder the routes."))
      end
    else
      _ -> socket
    end
  end

  # Índice de la ruta vecina más cercana del MISMO bloque (scope + target) en
  # la dirección pedida. `nil` cuando la fila ya está en el borde de su bloque.
  defp sibling_index(routes, index, direction) do
    last = length(routes) - 1
    key = routes |> Enum.at(index) |> block_key()

    candidates =
      case direction do
        "up" -> (index - 1)..0//-1
        _ -> (index + 1)..last
      end

    Enum.find(candidates, fn candidate ->
      candidate >= 0 and candidate <= last and
        block_key(Enum.at(routes, candidate)) == key
    end)
  end

  ## Row helpers ---------------------------------------------------------

  @doc """
  Estado EFECTIVO de una ruta: `:active`, `:route_disabled`, `:offer_disabled` o
  `:no_keys`. Una ruta puede estar prendida y aun así no servir nada porque su
  oferta está apagada o se quedó sin keys activas.
  """
  def route_state(%ModelRoute{} = route) do
    pm = route.provider_model

    cond do
      not match?(%ProviderModel{}, pm) -> :offer_disabled
      not route.enabled -> :route_disabled
      not pm.enabled -> :offer_disabled
      not Enum.any?(Providers.effective_api_keys(pm), &(&1.status == "active")) -> :no_keys
      true -> :active
    end
  end

  @doc "Clase del badge de estado efectivo."
  def route_state_badge(:active), do: "badge-success"
  def route_state_badge(:route_disabled), do: "badge-ghost"
  def route_state_badge(_), do: "badge-warning"

  @doc "Rótulo del estado efectivo."
  def route_state_label(:active), do: gettext("Active")
  def route_state_label(:route_disabled), do: gettext("Route off")
  def route_state_label(:offer_disabled), do: gettext("Offer disabled")
  def route_state_label(:no_keys), do: gettext("No active keys")

  @doc "Cantidad de keys activas que montan la oferta de la ruta."
  def active_key_count(%ModelRoute{provider_model: %ProviderModel{} = pm}) do
    pm
    |> Providers.effective_api_keys()
    |> Enum.count(&(&1.status == "active"))
  end

  def active_key_count(_route), do: 0

  @doc "Rótulo del conteo de keys activas."
  def active_key_label(count) when count == 1, do: gettext("1 active key")
  def active_key_label(count), do: gettext("%{count} active keys", count: count)

  @doc "Nombre del proveedor de la ruta."
  def provider_name(%ModelRoute{provider_model: %ProviderModel{provider: %{name: name}}})
      when is_binary(name),
      do: name

  def provider_name(_route), do: "—"

  @doc "Upstream model que la ruta monta."
  def upstream_model(%ModelRoute{provider_model: %ProviderModel{upstream_model: upstream}})
      when is_binary(upstream),
      do: upstream

  def upstream_model(_route), do: "—"

  @doc "Resumen read-only de la tarifa de la oferta."
  def offer_price_summary(%ProviderModel{} = pm) do
    unit = pm.pricing_unit || Pricing.default_unit()

    if Pricing.token_unit?(unit) do
      "#{money(pm.input_cost_per_million)} in · #{money(pm.output_cost_per_million)} out /#{Pricing.unit_short(unit)}"
    else
      "#{money(pm.unit_cost)} /#{Pricing.unit_short(unit)}"
    end
  end

  def offer_price_summary(_), do: "—"

  defp money(nil), do: "—"
  defp money(%Decimal{} = amount), do: "$#{ModelPicker.fmt_price(amount)}"
  defp money(other), do: "$#{other}"

  @doc "Rótulo corto del destino de una ruta exclusiva."
  # Nombre de un destino para mostrarlo: el email del usuario, el nombre del
  # perfil o del servicio. Si no lo tenemos cargado, el id (mejor que nada).
  def target_name(_scope, nil, _assigns), do: nil

  def target_name(:member, id, assigns) do
    case Map.get(assigns[:members_by_id] || %{}, id) do
      %{user: %{email: email}} -> email
      _ -> id
    end
  end

  def target_name(:group, id, assigns) do
    case Map.get(assigns[:groups_by_id] || %{}, id) do
      %{name: name} when is_binary(name) -> name
      _ -> id
    end
  end

  def target_name(:service, id, assigns) do
    case Map.get(assigns[:services_by_id] || %{}, id) do
      %{name: name} when is_binary(name) -> name
      _ -> id
    end
  end

  def target_name(_scope, id, _assigns), do: id

  def scope_target(%ModelRoute{} = route, assigns) do
    cond do
      route.exclusive_to_group_member_id ->
        case Map.get(assigns[:members_by_id] || %{}, route.exclusive_to_group_member_id) do
          %{user: %{email: email}} -> email
          _ -> route.exclusive_to_group_member_id
        end

      route.exclusive_to_group_id ->
        case Map.get(assigns[:groups_by_id] || %{}, route.exclusive_to_group_id) do
          %{name: name} when is_binary(name) -> name
          _ -> route.exclusive_to_group_id
        end

      route.exclusive_to_service_id ->
        case Map.get(assigns[:services_by_id] || %{}, route.exclusive_to_service_id) do
          %{name: name} when is_binary(name) -> name
          _ -> route.exclusive_to_service_id
        end

      true ->
        nil
    end
  end

  def scope_target(_route, _assigns), do: nil

  @doc "Rótulo del scope (`Global`, `Profile exclusive`, …)."
  def scope_label(:router), do: gettext("Smart router")
  def scope_label(:global), do: gettext("Global")
  def scope_label(:group), do: gettext("Profile exclusive")
  def scope_label(:member), do: gettext("User exclusive")
  def scope_label(:service), do: gettext("Service exclusive")
  def scope_label(_), do: gettext("Global")

  def scope_badge(:router), do: "badge-success"
  def scope_badge(:global), do: "badge-ghost"
  def scope_badge(:group), do: "badge-info"
  def scope_badge(:member), do: "badge-warning"
  def scope_badge(:service), do: "badge-secondary"
  def scope_badge(_), do: "badge-ghost"

  @doc "Conteo de rutas de un bloque de la tabla."
  def route_count_label(1), do: gettext("1 route")
  def route_count_label(count), do: gettext("%{count} routes", count: count)

  @doc """
  Qué significa el bloque: las rutas exclusivas se inyectan con prioridad -1 y
  ganan sobre las globales para su target, por eso se ordenan aparte.
  """
  def scope_hint(:global), do: gettext("Serves every consumer with access to the model.")
  def scope_hint(:group), do: gettext("Wins over global routes for the chosen profile.")
  def scope_hint(:member), do: gettext("Wins over global routes for the chosen user.")
  def scope_hint(:service), do: gettext("Wins over global routes for the chosen service.")

  def scope_hint(:router),
    do:
      gettext(
        "Only when the SmartRouter picks this model: the request leaves through this offer."
      )

  def scope_hint(_), do: nil

  def scope_options do
    [
      {gettext("Smart router only"), "router"},
      {gettext("Global — every consumer with access"), "global"},
      {gettext("Profile exclusive"), "group"},
      {gettext("User exclusive"), "member"},
      {gettext("Service exclusive"), "service"}
    ]
  end

  def scope_target_options("group", assigns) do
    Enum.map(assigns[:groups_for_select] || [], &{&1.name, &1.id})
  end

  def scope_target_options("member", assigns) do
    Enum.map(assigns[:members_for_select] || [], fn member ->
      label =
        case member.user do
          %{email: email} -> email
          _ -> member.id
        end

      {label, member.id}
    end)
  end

  def scope_target_options("service", assigns) do
    Enum.map(assigns[:services_for_select] || [], &{&1.name, &1.id})
  end

  def scope_target_options(_scope, _assigns), do: []

  @doc "Nombre del multi-select de destinos (el tipo lo lleva `route[scope]`)."
  def scope_target_field(scope) when scope in ["global", "router"], do: nil
  def scope_target_field(_scope), do: "route[target_ids][]"

  @doc "Destinos ya elegidos en el form, como lista."
  def scope_target_value(nil), do: []

  def scope_target_value(form) do
    case form[:target_ids].value do
      nil -> []
      values when is_list(values) -> values
      value -> [value]
    end
  end

  @doc "True cuando ese destino ya está marcado en el form."
  def target_selected?(form, id), do: id in scope_target_value(form)

  @doc "Opciones del select de oferta, agrupadas por proveedor."
  def offer_options(offers) do
    offers
    |> Enum.group_by(&provider_name_of/1)
    |> Enum.sort_by(fn {name, _} -> String.downcase(name) end)
    |> Enum.map(fn {name, pms} ->
      {name, Enum.map(pms, &{offer_option_label(&1), &1.id})}
    end)
  end

  defp offer_option_label(pm) do
    keys =
      pm
      |> Providers.effective_api_keys()
      |> Enum.count(&(&1.status == "active"))

    state =
      cond do
        keys == 0 and pm.enabled -> gettext("0 keys · disabled")
        keys == 0 -> gettext("disabled · no keys")
        pm.enabled -> gettext("%{count} key(s) · enabled", count: keys)
        true -> gettext("%{count} key(s) · disabled", count: keys)
      end

    "#{pm.upstream_model} · #{offer_price_summary(pm)} · #{state}"
  end

  # El lease es lo que dura la calificación antes de volver a mirar el último
  # minuto. Sin valor guardado rige el default del gate (5 minutos).
  defp demand_lease_label(%{demand_lease_seconds: seconds}) when is_integer(seconds) do
    human_lease(seconds)
  end

  defp demand_lease_label(_route), do: human_lease(300)

  defp human_lease(seconds) when seconds < 60, do: "#{seconds}s"
  defp human_lease(seconds), do: "#{div(seconds, 60)} min"

  defp provider_name_of(%ProviderModel{provider: %{name: name}}) when is_binary(name), do: name
  defp provider_name_of(_pm), do: "—"

  ## Render ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.dashboard
      flash={@flash}
      current_scope={@current_user}
      impersonator={@impersonator}
      current_path={@current_path}
    >
      <div class="space-y-5" id="model-detail">
        <%!-- Mismo arquetipo que el detalle de proveedor: breadcrumb + cabecera
             de entidad (marca, nombre, tipo, contexto/endpoint) + contenido. --%>
        <nav class="text-sm text-base-content/60">
          <.link navigate={~p"/catalog/models"} id="back-to-models" class="link link-hover">
            ← {gettext("Models")}
          </.link>
          <span class="mx-1">/</span>
          <span class="text-base-content">{@model.name}</span>
        </nav>

        <header id="model-detail-header" class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body flex flex-col gap-4 p-5 sm:flex-row sm:items-start">
            <% mark = Model.mark(@model, @labs_by_key) %>
            <.logo_chip
              id="model-detail-mark"
              logo_url={if(elem(mark, 0) == :logo, do: elem(mark, 1))}
              icon={if(elem(mark, 0) == :icon, do: elem(mark, 1), else: "hero-server-stack")}
              size="xl"
            />

            <div class="min-w-0 flex-1">
              <div class="flex flex-wrap items-center gap-2">
                <h1 id="detail-model-name" class="truncate text-xl font-semibold">{@model.name}</h1>
                <span
                  id="detail-model-type"
                  class="badge badge-sm badge-outline badge-info"
                  title={@model.model_type}
                >
                  {model_type_label(@model.model_type)}
                </span>
                <span :if={@model.pinned} class="text-warning shrink-0" title={gettext("Pinned")}>
                  <.icon name="hero-star-solid" class="w-3 h-3" />
                </span>
              </div>

              <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/50">
                <span :if={Model.uses_context_window?(@model)} id="model-ctx">
                  {format_compact(@model.context_window)} ctx
                </span>
                <span
                  :if={endpoint = type_endpoint(@model.model_type)}
                  class="font-mono"
                >
                  {endpoint}
                </span>
                <span :if={lab = Map.get(@labs_by_key, @model.lab_key)} id="detail-model-lab">
                  {lab.name}
                </span>
              </div>
            </div>

            <.link
              :if={@is_admin}
              navigate={~p"/catalog/models?edit=#{@model.id}"}
              class="btn btn-soft btn-primary btn-sm shrink-0"
              id="configure-model"
            >
              <.icon name="hero-adjustments-horizontal" class="w-4 h-4" />
              {gettext("Configure model")}
            </.link>
          </div>
        </header>

        <div
          :if={@model.guard_rails}
          id="model-guard-rails"
          class="card bg-base-100 border border-base-300 shadow-sm"
        >
          <div class="card-body p-4">
            <h4 class="text-xs font-semibold uppercase tracking-wide text-base-content/50 mb-1">
              {gettext("Guard Rails")}
            </h4>
            <p class="text-sm whitespace-pre-line">{@model.guard_rails}</p>
          </div>
        </div>

        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body p-4">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <div class="min-w-0">
                <h4 class="text-xs font-semibold uppercase tracking-wide text-base-content/50">
                  {gettext("Routes (offers that serve this model)")}
                </h4>
                <.link
                  navigate={~p"/catalog/providers"}
                  class="link link-hover text-xs text-base-content/60"
                  id="routes-providers-link"
                >
                  <.icon name="hero-server-stack" class="w-3.5 h-3.5" />
                  {gettext("Manage offers in Providers")}
                </.link>
              </div>
              <.button :if={@is_admin} phx-click="new_route" id="new-route-btn">
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("New route")}
              </.button>
            </div>

            <%= if @route_blocks == [] do %>
              <div id={"routes-#{@model.id}-empty"} class="text-center py-12 text-base-content/40">
                <.icon name="hero-arrows-right-left" class="w-10 h-10 mx-auto mb-2 opacity-40" />
                <p>{gettext("No routes yet: nothing can serve this model.")}</p>
              </div>
            <% else %>
              <%!-- Un bloque por destino: global, y uno por cada perfil, usuario o
                   servicio al que se le dio una ruta exclusiva. Cada bloque
                   ordena sus prioridades solo. --%>
              <div class="mt-3 space-y-4">
                <%= for block <- @route_blocks do %>
                  <section
                    id={"routes-block-#{block.id}"}
                    class="rounded-box border border-base-300/70 bg-base-100"
                  >
                    <header class="flex flex-wrap items-center gap-x-2 gap-y-1 border-b border-base-300/70 bg-base-200/40 px-3 py-2">
                      <span
                        class={["badge badge-sm", scope_badge(block.scope)]}
                        id={"routes-block-badge-#{block.id}"}
                      >
                        {scope_label(block.scope)}
                      </span>
                      <span
                        :if={block.target}
                        class="text-sm font-medium truncate max-w-[20rem]"
                        id={"routes-block-target-#{block.id}"}
                        title={block.target}
                      >
                        {block.target}
                      </span>
                      <span
                        class="text-xs tabular-nums text-base-content/50"
                        id={"routes-block-count-#{block.id}"}
                      >
                        {route_count_label(length(block.routes))}
                      </span>
                      <span class="ml-auto text-[11px] text-base-content/40">
                        {scope_hint(block.scope)}
                      </span>
                    </header>

                    <div class="overflow-x-auto">
                      <.table
                        id={"routes-#{@model.id}-#{block.id}"}
                        rows={block.routes}
                        row_id={fn route -> "route-#{route.id}" end}
                        row_class="align-top"
                      >
                        <:col :let={route} label={gettext("Order")}>
                          <div class="flex items-center gap-1">
                            <span
                              class="font-mono text-xs tabular-nums"
                              id={"route-priority-#{route.id}"}
                            >
                              {route.priority}
                            </span>
                            <button
                              :if={@is_admin and length(block.routes) > 1}
                              type="button"
                              phx-click="move_route"
                              phx-value-id={route.id}
                              phx-value-direction="up"
                              class="btn btn-xs btn-ghost"
                              id={"route-up-#{route.id}"}
                              title={gettext("Move up")}
                              aria-label={gettext("Move up")}
                            >
                              <.icon name="hero-chevron-up" class="w-3 h-3" />
                            </button>
                            <button
                              :if={@is_admin and length(block.routes) > 1}
                              type="button"
                              phx-click="move_route"
                              phx-value-id={route.id}
                              phx-value-direction="down"
                              class="btn btn-xs btn-ghost"
                              id={"route-down-#{route.id}"}
                              title={gettext("Move down")}
                              aria-label={gettext("Move down")}
                            >
                              <.icon name="hero-chevron-down" class="w-3 h-3" />
                            </button>
                          </div>
                        </:col>

                        <:col :let={route} label={gettext("Provider")}>
                          <div class="flex items-center gap-2">
                            <.logo_chip
                              logo_url={
                                route.provider_model && route.provider_model.provider &&
                                  route.provider_model.provider.logo_url
                              }
                              size="md"
                            />
                            <span class="text-sm" id={"route-provider-#{route.id}"}>
                              {provider_name(route)}
                            </span>
                          </div>
                        </:col>

                        <:col :let={route} label={gettext("Offer")}>
                          <div class="flex flex-col gap-0.5">
                            <span class="font-mono text-xs" id={"route-upstream-#{route.id}"}>
                              {upstream_model(route)}
                            </span>
                            <span
                              class="text-[10px] text-base-content/50"
                              id={"route-price-#{route.id}"}
                            >
                              {offer_price_summary(route.provider_model)}
                            </span>
                            <span
                              :if={daily_capped?(route.provider_model)}
                              class="text-[10px] tabular-nums text-base-content/50"
                              id={"route-daily-cap-#{route.id}"}
                              title={
                                gettext("Daily cap of this offer: every route mounting it shares it")
                              }
                            >
                              {daily_cap_label(route.provider_model)}
                            </span>
                            <.link
                              :if={route.provider_model && route.provider_model.provider_id}
                              navigate={
                        "/catalog/providers/#{route.provider_model.provider_id}/models"
                      }
                              class="text-[10px] link link-hover"
                              id={"route-configure-offer-#{route.id}"}
                            >
                              {gettext("Configure offer")}
                            </.link>
                          </div>
                        </:col>

                        <:col :let={route} label={gettext("State")}>
                          <div class="flex flex-col gap-1">
                            <span
                              class={["badge badge-sm", route_state_badge(route_state(route))]}
                              id={"route-state-#{route.id}"}
                              title={route_state_label(route_state(route))}
                            >
                              {route_state_label(route_state(route))}
                            </span>
                            <span
                              class="text-[10px] text-base-content/50"
                              id={"route-keys-#{route.id}"}
                            >
                              {active_key_label(active_key_count(route))}
                            </span>
                          </div>
                        </:col>

                        <:action :let={route} :if={@is_admin}>
                          <button
                            phx-click="toggle_route"
                            phx-value-id={route.id}
                            class="btn btn-xs btn-ghost"
                            id={"toggle-route-#{route.id}"}
                            title={if route.enabled, do: gettext("Disable"), else: gettext("Enable")}
                            aria-label={
                              if route.enabled, do: gettext("Disable"), else: gettext("Enable")
                            }
                          >
                            <.icon
                              name={if route.enabled, do: "hero-pause", else: "hero-play"}
                              class="w-3.5 h-3.5"
                            />
                          </button>
                          <button
                            phx-click="edit_route"
                            phx-value-id={route.id}
                            class="btn btn-xs btn-ghost"
                            id={"edit-route-#{route.id}"}
                            title={gettext("Edit")}
                            aria-label={gettext("Edit")}
                          >
                            <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
                          </button>
                          <button
                            phx-click="confirm_delete"
                            phx-value-id={route.id}
                            class="btn btn-xs btn-ghost text-error"
                            id={"delete-route-#{route.id}"}
                            title={gettext("Delete")}
                            aria-label={gettext("Delete")}
                          >
                            <.icon name="hero-trash" class="w-3.5 h-3.5" />
                          </button>
                        </:action>
                      </.table>
                    </div>
                  </section>
                <% end %>
              </div>
            <% end %>
          </div>
        </div>

        <%!-- Sección propia para las rutas con gate de demanda: son las que
             reservan la bolsa de una oferta limitada para quien de verdad está
             consumiendo el modelo. Sólo aparece si hay alguna. --%>
        <section :if={@demand_routes != []} id="demand-routes" class="mt-5">
          <header class="flex flex-wrap items-center gap-x-2 gap-y-1 mb-2">
            <h3 class="text-sm font-semibold">{gettext("Routes by demand")}</h3>
            <span class="badge badge-sm badge-ghost" id="demand-routes-count">
              {length(@demand_routes)}
            </span>
            <span class="ml-auto text-[11px] text-base-content/40">
              {gettext("They only serve subjects above the threshold in the last minute.")}
            </span>
          </header>

          <div class="overflow-x-auto rounded-box border border-base-300/70 bg-base-100">
            <.table
              id={"demand-routes-#{@model.id}"}
              rows={@demand_routes}
              row_id={fn row -> "demand-route-#{row.route.id}" end}
            >
              <:col :let={row} label={gettext("Offer")}>
                <span class="text-sm font-medium">{row.route.provider_model.upstream_model}</span>
                <span class="block text-[11px] text-base-content/50">
                  {provider_name(row.route)}
                </span>
              </:col>
              <:col :let={row} label={gettext("Order")}>
                <span class="font-mono text-xs tabular-nums">{row.route.priority}</span>
              </:col>
              <:col :let={row} label={gettext("Min requests/min")}>
                <span class="tabular-nums" id={"demand-min-requests-#{row.route.id}"}>
                  &gt; {row.route.demand_min_requests}
                </span>
              </:col>
              <:col :let={row} label={gettext("Min tokens/min")}>
                <span class="tabular-nums" id={"demand-min-tokens-#{row.route.id}"}>
                  {if row.route.demand_min_tokens,
                    do: "&gt; #{row.route.demand_min_tokens}",
                    else: "—"}
                </span>
              </:col>
              <:col :let={row} label={gettext("Lease")}>
                <span class="tabular-nums">
                  {demand_lease_label(row.route)}
                </span>
              </:col>
              <:col :let={row} label={gettext("Holding now")}>
                <span class="badge badge-sm" id={"demand-leases-#{row.route.id}"}>
                  {row.leases}
                </span>
              </:col>
            </.table>
          </div>
        </section>

        <.modal
          :if={@route_form}
          id="route-modal"
          title={if @editing_route_id, do: gettext("Edit route"), else: gettext("New route")}
          on_close="cancel_route"
          max_w="max-w-3xl"
        >
          <.form
            for={@route_form}
            id="model-provider-form"
            phx-change="validate_route"
            phx-submit="save_route"
          >
            <p :if={@form_notice} id="route-form-notice" class="text-sm text-error mb-3">
              {@form_notice}
            </p>

            <.input
              field={@route_form[:provider_model_id]}
              type="select"
              label={gettext("Offer (provider model)")}
              options={offer_options(@offers)}
              prompt={gettext("— Pick an offer —")}
              hint={
                gettext(
                  "Only offers of this model's type (%{type}) that are not already routed in this scope are listed.",
                  type: @model.model_type
                )
              }
            />

            <p
              :if={@offers == []}
              id="route-no-offers"
              class="text-xs text-warning mt-1"
            >
              {gettext("No offers available for this type and scope.")}
              <.link navigate={~p"/catalog/providers"} class="link link-hover">
                {gettext("Create or enable an offer in Providers")}
              </.link>
            </p>

            <div class="grid sm:grid-cols-2 gap-x-6 gap-y-1 mt-2">
              <.input
                field={@route_form[:priority]}
                type="number"
                min="0"
                label={gettext("Priority")}
                hint={gettext("Lower runs first. 0 is the highest priority a global route can have.")}
              />
              <.input
                field={@route_form[:sticky_ttl_seconds]}
                type="number"
                min="1"
                label={gettext("Sticky TTL (seconds)")}
                hint={gettext("Optional: keeps a session on this route for a while.")}
              />
            </div>

            <%!-- Gate de demanda: la ruta sirve SÓLO a quien trae más de N
                 requests en el último minuto (y, si se pone, más de X tokens).
                 Vacío en los tres = la ruta sirve como siempre. --%>
            <div class="mt-3 rounded-lg border border-base-300/70 bg-base-200/30 p-3">
              <p class="text-xs font-semibold text-base-content/70 mb-1">
                {gettext("Demand gate (optional)")}
              </p>
              <p class="text-[11px] text-base-content/50 mb-2">
                {gettext(
                  "The route only serves subjects above the threshold in the last minute. Empty = no gate. Once a subject qualifies it keeps the route for the lease, then it is re-checked."
                )}
              </p>

              <div class="grid sm:grid-cols-3 gap-x-4 gap-y-1">
                <.input
                  field={@route_form[:demand_min_requests]}
                  type="number"
                  min="1"
                  label={gettext("Min requests/min")}
                  placeholder="10"
                />
                <.input
                  field={@route_form[:demand_min_tokens]}
                  type="number"
                  min="1"
                  label={gettext("Min tokens/min")}
                  placeholder={gettext("no minimum")}
                />
                <.input
                  field={@route_form[:demand_lease_seconds]}
                  type="number"
                  min="1"
                  label={gettext("Lease (seconds)")}
                  placeholder="300"
                />
              </div>
            </div>

            <.input field={@route_form[:enabled]} type="checkbox" label={gettext("Route enabled")} />

            <div class="mt-2 space-y-1">
              <div class="grid sm:grid-cols-2 gap-x-6">
                <.input
                  name="route[scope]"
                  value={@route_scope}
                  type="select"
                  label={gettext("Scope")}
                  options={scope_options()}
                  id="route-scope"
                  hint={gettext("Global routes serve everyone with access to the model.")}
                />
              </div>

              <%!-- Los destinos son chips que HACEN WRAP: el multi-select nativo
                   empujaba la fila más allá del modal y cortaba el último
                   nombre. Con muchas opciones scrollea en vertical, nunca en
                   horizontal. --%>
              <div :if={@route_scope not in ["global", "router"]} class="min-w-0">
                <span class="block text-xs font-medium text-base-content/70 mb-1">
                  {gettext("Exclusive to")}
                </span>

                <div
                  id="route-scope-target"
                  class="flex flex-wrap items-center gap-1.5 max-h-40 overflow-y-auto rounded-lg border border-base-300/70 bg-base-100 p-2"
                >
                  <p
                    :if={scope_target_options(@route_scope, assigns) == []}
                    id="route-scope-target-empty"
                    class="text-xs text-base-content/50 px-1"
                  >
                    {gettext("Nothing to pick here yet.")}
                  </p>

                  <label
                    :for={{label, id} <- scope_target_options(@route_scope, assigns)}
                    id={"route-target-pick-#{id}"}
                    class={[
                      "inline-flex items-center gap-1.5 max-w-full min-w-0 rounded-full border px-2.5 py-1 text-xs cursor-pointer transition-colors",
                      if(target_selected?(@route_form, id),
                        do: "border-primary/60 bg-primary/10 text-primary",
                        else: "border-base-300 hover:border-base-content/30"
                      )
                    ]}
                  >
                    <input
                      type="checkbox"
                      name={scope_target_field(@route_scope)}
                      value={id}
                      checked={target_selected?(@route_form, id)}
                      class="checkbox checkbox-xs"
                    />
                    <span class="truncate">{label}</span>
                  </label>
                </div>

                <p class="text-xs text-base-content/50 mt-1">
                  {gettext("Pick one or more: the route serves all of them.")}
                </p>
              </div>
            </div>

            <div class="flex gap-2 mt-4 justify-end">
              <button type="button" phx-click="cancel_route" class="btn btn-ghost btn-sm">
                {gettext("Cancel")}
              </button>
              <button type="submit" class="btn btn-primary btn-sm" id="save-route-btn">
                {gettext("Save")}
              </button>
            </div>
          </.form>
        </.modal>

        <.admin_delete_modal
          :if={@delete_target}
          id="delete-route-modal"
          on_close="cancel_delete"
          title={gettext("Delete route")}
          target_label={upstream_model(@delete_target)}
          target_span_id="delete-route-target"
          confirm_event="delete_route"
          confirm_value={@delete_target.id}
          confirm_button_id="confirm-delete-route"
          cancel_button_id="cancel-delete-route"
          warning_title={gettext("This action cannot be undone.")}
          warning_intro={gettext("Traffic will no longer use this route.")}
        />
      </div>
    </Layouts.dashboard>
    """
  end
end
