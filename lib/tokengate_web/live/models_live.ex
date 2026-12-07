defmodule TokengateWeb.ModelsLive do
  @moduledoc """
  El catálogo de modelos como TABLA: una fila por modelo.

  Aquí vive lo que el modelo ES (nombre, tipo, contexto, lab/icono, guard
  rails, política de esfuerzo) y su alta/edición. Lo que hace que el modelo sea
  ruteable — las RUTAS (`model_routes`) hacia ofertas (`provider_models`) con
  su prioridad y alcance — vive en `TokengateWeb.ModelProvidersLive`
  (`/catalog/models/:id`).

  La tabla no consulta por fila: `models_with_routes_query/0` trae los modelos
  con sus rutas precargadas en UNA query y los contadores (`lane_count/1`,
  `active_route_count/1`, `lane_provider_count/1`, `price_summary/1`) se
  calculan en memoria sobre eso.

  ## Cost model

  The primary cost source is the upstream provider's `usage.cost` report.
  Manual pricing lives on the OFFER (`provider_models`): per million tokens
  when the unit is token-denominated, `unit_cost` otherwise. Every provider is
  priced by the same chain (upstream report → offer pricing → $0), with no
  billing-surface exemption.

  ## Exclusive scope

  A route can be scoped to serve only specific consumers:
    * Global — available to all group members with access.
    * Member-exclusive — only the specified group member sees it.
    * Group-exclusive — only members of the specified group see it.
    * Service-exclusive — only that service sees it.
  """
  use TokengateWeb, :live_view

  import Ecto.Query, only: [from: 2]
  import TokengateWeb.AdminComponents

  # Las piezas compartidas con la página del modelo (descubrimiento de modelos
  # del proveedor, dom_key, máscara de key, formatters) viven en ModelPicker.
  import TokengateWeb.ModelPicker,
    except: [
      dom_key: 1,
      list_provider_models: 3,
      model_type_for: 1,
      type_endpoint: 1,
      type_endpoint_pairs: 0
    ]

  alias Tokengate.Providers
  alias TokengateWeb.ModelPicker

  # Reexportadas: son el contrato que los tests citan de este módulo.
  defdelegate dom_key(key), to: ModelPicker
  defdelegate list_provider_models(provider, api_key, type), to: ModelPicker
  defdelegate model_type_for(model_id), to: ModelPicker
  defdelegate type_endpoint(type), to: ModelPicker
  defdelegate type_endpoint_pairs(), to: ModelPicker

  alias Tokengate.Providers.{
    Lab,
    MarketPrices,
    Model,
    ModelRoute,
    Pricing
  }

  alias Tokengate.Repo

  # Paleta del picker de icono: la misma lista curada que el modal de labs
  # (`LabsLive.@icon_choices`) — una marca de modelo hace el mismo trabajo que
  # una de lab. Cualquier otro hero icon sigue siendo válido por changeset (el
  # campo de texto lo acepta).
  @icon_choices ~w(
    hero-beaker hero-sparkles hero-cube hero-cpu-chip hero-globe-alt
    hero-academic-cap hero-light-bulb hero-rocket-launch hero-fire hero-bolt
    hero-circle-stack hero-squares-2x2 hero-command-line hero-window
    hero-paint-brush hero-wrench-screwdriver
  )

  # Preload de una ruta: la oferta con su proveedor (y la key por defecto del
  # proveedor) y el pool ordenado de keys de la oferta. Es lo que la fila del
  # modelo cuenta (`active_route_count/1`, `price_summary/1`).
  @route_preload [
    provider_model: [provider: :default_api_key, api_key_links: :api_key]
  ]

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]
    is_admin = user && user.global_role == "admin"

    socket =
      socket
      |> assign(:page_title, gettext("Models") <> " · Tokengate")
      |> assign(:is_admin, is_admin)
      |> assign(:form, nil)
      |> assign(:editing_model_id, nil)
      |> assign(:created_model_id, nil)
      |> assign(:guard_rails_form, nil)
      |> assign(:guard_rails_model_id, nil)
      |> assign(:market_lanes, [])
      |> assign(:labs_by_key, %{})
      |> assign(:lab_choices, [])
      |> assign(:icon_choices, @icon_choices)
      |> assign(:search_query, "")
      |> assign(:filter_type, "all")
      |> assign(:lab_headers, %{})
      |> assign(:sort_field, nil)
      |> assign(:sort_direction, :asc)
      |> assign(:delete_target, nil)
      |> assign(:all_models, [])
      |> assign(:active_model_types, [])
      |> assign(:market_lookup_loading, false)
      |> assign(:market_lookup_status, nil)
      |> load_labs()
      |> load_models_data()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    q = Map.get(params, "q") || ""

    {:noreply,
     socket
     |> assign(:search_query, q)
     |> maybe_open_model_edit(Map.get(params, "edit"))
     |> stream_models()}
  end

  # `?edit=<id>` abre el formulario del modelo sin pasar por la lista: es el
  # botón "Configure model" de la página de rutas. Un id forjado o un usuario
  # sin permiso es un no-op.
  defp maybe_open_model_edit(socket, model_id) when is_binary(model_id) do
    cond do
      not socket.assigns.is_admin ->
        socket

      socket.assigns[:editing_model_id] == model_id ->
        socket

      model = fetch_model(model_id) ->
        open_model_form(socket, model)

      true ->
        socket
    end
  end

  defp maybe_open_model_edit(socket, _model_id), do: socket

  # Abrir el formulario del modelo es el mismo camino para el clic de la lista y
  # para `?edit=<id>` de la página de rutas: una sola definición.
  defp open_model_form(socket, model) do
    changeset = Providers.change_model(model)

    socket
    |> assign(:form, to_form(changeset, as: :model))
    |> assign(:editing_model_id, model.id)
    |> assign(:created_model_id, nil)
    |> assign(:market_lanes, market_lanes_for_model(model.id))
    |> assign(:market_lookup_loading, false)
    |> assign(:market_lookup_status, nil)
  end

  # Alta: el tipo arranca en `llm` (el más común) y se cambia en el mismo form.
  defp open_new_model_form(socket) do
    changeset = Providers.change_model(%Model{}, %{"model_type" => "llm"})

    socket
    |> assign(:form, to_form(changeset, as: :model))
    |> assign(:editing_model_id, :new)
    |> assign(:created_model_id, nil)
    |> assign(:market_lanes, [])
    |> assign(:market_lookup_loading, false)
    |> assign(:market_lookup_status, nil)
  end

  ## Data loading ---------------------------------------------------------

  # Un id de modelo que llega del cliente se castea ANTES de tocar la DB: uno que
  # ni siquiera es UUID revienta con CastError y uno inexistente con
  # NoResultsError, y los dos se llevan la LiveView. `nil` es el "nada que hacer"
  # que todos los handlers de abajo comparten.
  defp fetch_model(model_id) do
    with {:ok, id} <- Ecto.UUID.cast(model_id) do
      Providers.get_model(id)
    else
      _ -> nil
    end
  end

  # Orden canónico de tipos = el del picker de alta (`model_type_choices/0`),
  # crudo porque un atributo de módulo no puede evaluar gettext.
  @type_order ~w(llm embedding decision stt tts image)

  @sort_fields %{
    "name" => :name,
    "model_type" => :model_type,
    "keys" => :keys,
    "providers" => :providers
  }

  defp load_models(socket) do
    socket
    |> load_models_data()
    |> stream_models()
  end

  defp load_models_data(socket) do
    models = Repo.all(models_with_routes_query())

    socket
    |> assign(:all_models, models)
    |> assign(:active_model_types, compute_active_model_types(models))
  end

  defp stream_models(socket) do
    models =
      socket.assigns.all_models
      |> filter_models_by_type(socket.assigns.filter_type)
      |> filter_models_by_query(socket.assigns.search_query, socket.assigns.labs_by_key)
      |> sort_models(socket.assigns.sort_field, socket.assigns.sort_direction)

    {models, lab_headers} = group_by_lab(models, socket.assigns.labs_by_key)

    socket
    |> stream(:models, models, reset: true, dom_id: & &1.id)
    |> assign(:lab_headers, lab_headers)
    |> assign(:models_empty?, models == [])
  end

  # El catálogo se recorre por laboratorio: decenas de marcas no se leen en una
  # lista plana. `.table` no dibuja filas separadoras, así que el encabezado de
  # cada grupo viaja en la PRIMERA fila del grupo (`@lab_headers`). Los modelos
  # sin lab van al final, y dentro de cada marca los de estrella abren el
  # bloque.
  defp group_by_lab(models, labs_by_key) do
    groups =
      models
      |> Enum.group_by(& &1.lab_key)
      |> Enum.sort_by(fn {key, _group} ->
        {if(is_nil(key), do: 1, else: 0), lab_group_label(key, labs_by_key) |> String.downcase()}
      end)
      |> Enum.map(fn {key, group} -> {key, pinned_first(group)} end)

    headers =
      for {key, group} <- groups,
          {model, index} <- Enum.with_index(group),
          index == 0,
          into: %{},
          do: {model.id, lab_group_label(key, labs_by_key)}

    {Enum.flat_map(groups, fn {_key, group} -> group end), headers}
  end

  # Estrella arriba DENTRO del laboratorio. `sort_models/3` ya pone los pinned
  # primero cuando no hay columna elegida, pero al ordenar por una columna esa
  # regla se perdía y el destacado se hundía en su grupo. `Enum.sort_by/2` es
  # estable, así que esto sólo separa los dos bloques (destacados / resto) y
  # cada uno conserva el orden que el usuario pidió.
  defp pinned_first(group), do: Enum.sort_by(group, fn model -> model.pinned != true end)

  # Un `lab_key` sin fila en el catálogo es válido (el vínculo es blando): se
  # rotula con la clave cruda en vez de esconder el grupo.
  defp lab_group_label(nil, _labs_by_key), do: gettext("No lab")

  defp lab_group_label(lab_key, labs_by_key) do
    case Map.get(labs_by_key || %{}, lab_key) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> lab_key
    end
  end

  defp compute_active_model_types(models) do
    counts = Enum.frequencies_by(models, & &1.model_type)

    model_type_choices()
    |> Enum.flat_map(fn {label, type, _icon} ->
      case Map.get(counts, type, 0) do
        0 -> []
        count -> [{type, label, count}]
      end
    end)
  end

  defp filter_models_by_type(models, "all"), do: models
  defp filter_models_by_type(models, nil), do: models

  defp filter_models_by_type(models, type) do
    Enum.filter(models, &(&1.model_type == type))
  end

  defp filter_models_by_query(models, query, labs_by_key) do
    needle = query |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      models
    else
      Enum.filter(models, fn model ->
        lab = Map.get(labs_by_key || %{}, model.lab_key)
        lab_name = if lab, do: lab.name, else: ""

        String.contains?(String.downcase(model.name || ""), needle) or
          String.contains?(String.downcase(model.lab_key || ""), needle) or
          String.contains?(String.downcase(lab_name || ""), needle)
      end)
    end
  end

  defp sort_models(models, nil, _direction) do
    Enum.sort_by(models, &{not &1.pinned, type_rank(&1.model_type), String.downcase(&1.name)})
  end

  defp sort_models(models, field, direction) do
    Enum.sort_by(
      models,
      fn model -> {model_sort_value(model, field), String.downcase(model.name || "")} end,
      fn {val_a, name_a}, {val_b, name_b} ->
        cond do
          val_a == val_b -> name_a <= name_b
          direction == :asc -> val_a < val_b
          true -> val_a > val_b
        end
      end
    )
  end

  defp model_sort_value(model, :name), do: String.downcase(model.name || "")
  defp model_sort_value(model, :model_type), do: type_rank(model.model_type)
  defp model_sort_value(model, :keys), do: lane_count(model)
  defp model_sort_value(model, :providers), do: lane_provider_count(model)

  defp type_rank(type), do: Enum.find_index(@type_order, &(&1 == type)) || length(@type_order)

  # El vínculo modelo→lab es blando (`lab_key`), así que la marca se resuelve
  # contra un índice cargado una vez: los labs se editan en otra página, no
  # aquí. Sin labs no hay selector y todo cae al icono propio.
  defp load_labs(socket) do
    labs = Providers.list_labs()

    socket
    |> assign(:labs_by_key, Map.new(labs, &{&1.key, &1}))
    |> assign(:lab_choices, Enum.map(labs, &{"#{&1.name} (#{&1.key})", &1.key}))
  end

  # Los tipos que el alta ofrece. Un tipo SIN ruta en el gateway (ningún endpoint
  # en `ModelPicker.type_endpoint/1`) es una promesa que nada sirve — el error
  # que el propio catálogo prohíbe (una capability declarada sin superficie).
  def model_type_choices do
    Enum.filter(all_type_choices(), fn {_label, type, _icon} -> type_endpoint(type) != nil end)
  end

  defp all_type_choices do
    [
      {gettext("LLM (chat)"), "llm", "hero-chat-bubble-left-right"},
      {gettext("Embedding"), "embedding", "hero-squares-2x2"},
      {gettext("Decisions"), "decision", "hero-scale"},
      {gettext("Transcription"), "stt", "hero-microphone"},
      {gettext("Speech"), "tts", "hero-speaker-wave"},
      {gettext("Images"), "image", "hero-photo"}
    ]
  end

  # ¿El tipo del modelo (el que está en el form, incluyendo un cambio sin
  # guardar) declara context window? Sólo esos lo piden.
  defp context_window_applies?(form) do
    form[:model_type].value in Model.context_window_types()
  end

  # Options of the operator effort-policy selects (`effort_default` /
  # `effort_override`). The empty prompt = no-op, submitted as "" and stored
  # as nil by the changeset.
  defp effort_policy_options do
    Enum.map(Model.effort_levels(), &{String.upcase(&1), &1})
  end

  # UNA query: el modelo con sus rutas — cada ruta con su oferta, el proveedor
  # de la oferta (y su key por defecto) y el pool de keys de la oferta. Los
  # contadores de la fila se calculan en memoria sobre esto.
  defp models_with_routes_query do
    from(m in Model,
      preload: [
        routes:
          ^from(r in ModelRoute,
            order_by: [asc: r.priority, asc: r.id],
            preload: ^@route_preload
          )
      ],
      order_by: [desc: m.pinned, asc: m.name]
    )
  end

  ## Events — model CRUD -------------------------------------------------

  @impl true
  def handle_event("new_model", _params, socket) do
    if socket.assigns.is_admin do
      {:noreply, open_new_model_form(socket)}
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  # Elegir lab o icono reescribe el changeset del formulario abierto (nada se
  # guarda hasta el submit): la vista previa y el propio campo reflejan la
  # elección al instante. El vínculo con el catálogo viaja en un hidden, así que
  # revalidar con los params del formulario no lo pierde.
  def handle_event("validate_model", %{"model" => model_params}, socket) do
    if socket.assigns.is_admin and socket.assigns.form do
      model_params = normalize_market_source_on_edit(socket.assigns.form.source, model_params)
      changeset = Providers.change_model(socket.assigns.form.source.data, model_params)

      {:noreply, assign(socket, :form, to_form(changeset, as: :model))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("fetch_market_price", _params, socket) do
    if socket.assigns.is_admin and socket.assigns.form do
      changeset = socket.assigns.form.source
      name = Ecto.Changeset.get_field(changeset, :name)
      lab_key = Ecto.Changeset.get_field(changeset, :lab_key)
      lanes = socket.assigns[:market_lanes] || []

      {:noreply,
       socket
       |> assign(:market_lookup_loading, true)
       |> assign(:market_lookup_status, nil)
       |> start_async(:market_price_lookup, fn ->
         MarketPrices.fetch_and_lookup(name: name, lab_key: lab_key, lanes: lanes)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("pick_model_icon", %{"icon" => icon}, socket) when is_binary(icon) do
    if socket.assigns.is_admin and socket.assigns.form do
      changeset = Ecto.Changeset.put_change(socket.assigns.form.source, :icon, icon)

      {:noreply, assign(socket, :form, to_form(changeset, as: :model))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:form, nil)
     |> assign(:editing_model_id, nil)
     |> assign(:market_lookup_loading, false)
     |> assign(:market_lookup_status, nil)
     |> assign(:market_lanes, [])}
  end

  def handle_event("toggle_pin", %{"id" => model_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_model(model_id) do
        nil ->
          {:noreply, socket}

        model ->
          new_pinned = !model.pinned

          case Providers.update_model(model, %{pinned: new_pinned}) do
            {:ok, _updated} ->
              audit(socket, "model.pin_toggle", "model", model.id, %{
                "name" => model.name,
                "pinned" => new_pinned
              })

              {:noreply, load_models(socket)}

            {:error, _changeset} ->
              {:noreply, put_flash(socket, :error, gettext("Could not update the model."))}
          end
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("toggle_pin", _params, socket), do: {:noreply, socket}

  def handle_event("edit_guard_rails", %{"id" => model_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_model(model_id) do
        nil ->
          {:noreply, socket}

        model ->
          changeset = Providers.change_model(model)

          {:noreply,
           socket
           |> assign(:guard_rails_form, to_form(changeset, as: :model))
           |> assign(:guard_rails_model_id, model.id)}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("edit_guard_rails", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_guard_rails", _params, socket) do
    {:noreply,
     socket
     |> assign(:guard_rails_form, nil)
     |> assign(:guard_rails_model_id, nil)}
  end

  def handle_event("save_guard_rails", %{"model" => model_params}, socket) do
    cond do
      # `cancel_guard_rails` limpia el id; un submit encolado detrás de
      # Cancelar llega con nil y no puede reventar en get_model!/1.
      is_nil(socket.assigns.guard_rails_model_id) ->
        {:noreply, socket}

      not socket.assigns.is_admin ->
        {:noreply,
         put_flash(socket, :error, gettext("You do not have permission for this action."))}

      true ->
        case fetch_model(socket.assigns.guard_rails_model_id) do
          nil ->
            {:noreply, socket}

          model ->
            case Providers.update_model(model, model_params) do
              {:ok, _updated} ->
                audit(socket, "model.guard_rails_update", "model", model.id, %{
                  "name" => model.name,
                  "changes" =>
                    Map.take(model_params, [
                      "guard_rails",
                      "prompt_cache_enabled",
                      "lazy_cleanup_enabled"
                    ])
                })

                {:noreply,
                 socket
                 |> put_flash(:info, gettext("Guard rails updated."))
                 |> assign(:guard_rails_form, nil)
                 |> assign(:guard_rails_model_id, nil)
                 |> load_models()}

              {:error, changeset} ->
                {:noreply, assign(socket, :guard_rails_form, to_form(changeset, as: :model))}
            end
        end
    end
  end

  # Editing opens the SAME modal as creating, picker included: an existing model
  # can be linked or re-linked to the catalog from here.
  def handle_event("edit_model", %{"id" => model_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_model(model_id) do
        # Id forjado o borrado entre el render y el click: no-op.
        nil ->
          {:noreply, socket}

        model ->
          {:noreply, open_model_form(socket, model)}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("edit_model", _params, socket), do: {:noreply, socket}

  # "Manage routes": las rutas del modelo viven en su propia página.
  def handle_event("manage_routes", %{"id" => model_id}, socket) do
    case fetch_model(model_id) do
      nil -> {:noreply, socket}
      model -> {:noreply, push_navigate(socket, to: ~p"/catalog/models/#{model.id}")}
    end
  end

  def handle_event("manage_routes", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("save_model", %{"model" => model_params}, socket) do
    if socket.assigns.is_admin do
      save_model(socket, socket.assigns.editing_model_id, model_params)
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("search_models", params, socket) do
    {:noreply,
     socket
     |> assign(:search_query, query_param(params))
     |> stream_models()}
  end

  def handle_event("filter_model_type", %{"type" => type}, socket) do
    if type == "all" or type_endpoint(type) != nil do
      {:noreply,
       socket
       |> assign(:filter_type, type)
       |> stream_models()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("filter_model_type", _params, socket), do: {:noreply, socket}

  def handle_event("sort_models", %{"field" => field}, socket) do
    case Map.fetch(@sort_fields, field) do
      {:ok, sort_atom} ->
        {sort_field, sort_direction} =
          if socket.assigns.sort_field == sort_atom do
            {sort_atom, if(socket.assigns.sort_direction == :asc, do: :desc, else: :asc)}
          else
            default_dir = if sort_atom in [:keys, :providers], do: :desc, else: :asc
            {sort_atom, default_dir}
          end

        {:noreply,
         socket
         |> assign(:sort_field, sort_field)
         |> assign(:sort_direction, sort_direction)
         |> stream_models()}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("sort_models", _params, socket), do: {:noreply, socket}

  def handle_event("confirm_delete", %{"id" => model_id}, socket) do
    if socket.assigns.is_admin do
      case fetch_model(model_id) do
        nil -> {:noreply, socket}
        model -> {:noreply, assign(socket, :delete_target, model)}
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

  def handle_event("delete_model", %{"id" => model_id}, socket) do
    if socket.assigns.is_admin do
      case delete_model_locked(model_id) do
        {:ok, model} ->
          audit(socket, "model.delete", "model", model.id, %{"name" => model.name})

          {:noreply,
           socket
           |> assign(:delete_target, nil)
           |> put_flash(:info, gettext("Model deleted."))
           |> load_models()}

        {:error, :has_routes} ->
          {:noreply,
           socket
           |> assign(:delete_target, nil)
           |> put_flash(
             :error,
             gettext("Cannot delete: the model has routes assigned. Remove them first.")
           )}

        # Id forjado o modelo inexistente: no-op.
        {:error, :not_found} ->
          {:noreply, assign(socket, :delete_target, nil)}

        {:error, _reason} ->
          {:noreply,
           socket
           |> assign(:delete_target, nil)
           |> put_flash(:error, gettext("Could not delete the model."))}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("You do not have permission for this action."))}
    end
  end

  def handle_event("delete_model", _params, socket), do: {:noreply, socket}

  # Check-then-delete bajo lock: el `FOR UPDATE` sobre la fila del modelo
  # serializa dos borrados (y cualquier alta de ruta que tome el mismo modelo),
  # así que la comprobación de rutas y el DELETE ven el MISMO estado. Sin el
  # lock, dos submits simultáneos podían pasar los dos el `Repo.exists?` y uno
  # borraba con rutas recién asignadas.
  defp delete_model_locked(model_id) do
    case fetch_model(model_id) do
      nil ->
        {:error, :not_found}

      model ->
        Repo.transaction(fn ->
          case Repo.one(from(m in Model, where: m.id == ^model.id, lock: "FOR UPDATE")) do
            nil ->
              Repo.rollback(:not_found)

            %Model{} = locked ->
              if Repo.exists?(from(r in ModelRoute, where: r.model_id == ^locked.id)) do
                Repo.rollback(:has_routes)
              else
                case Providers.delete_model(locked) do
                  {:ok, deleted} -> deleted
                  {:error, reason} -> Repo.rollback({:delete_failed, reason})
                end
              end
          end
        end)
        |> case do
          {:ok, deleted} -> {:ok, deleted}
          {:error, :not_found} -> {:error, :not_found}
          {:error, :has_routes} -> {:error, :has_routes}
          {:error, {:delete_failed, _reason}} -> {:error, :delete_failed}
        end
    end
  end

  ## Private helpers — model save ----------------------------------------

  defp save_model(socket, :new, model_params) do
    case Providers.create_model(model_params) do
      {:ok, model} ->
        audit(socket, "model.create", "model", model.id, %{"name" => model.name})

        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Model created. Add its routes to start serving it.")
         )
         |> assign(:form, nil)
         |> assign(:editing_model_id, nil)
         |> assign(:created_model_id, model.id)
         |> assign(:market_lanes, [])
         |> load_models()}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset, as: :model))}
    end
  end

  # Un submit con id stale no debe tirar la LiveView con un FunctionClauseError.
  defp save_model(socket, nil, _model_params), do: {:noreply, socket}

  defp save_model(socket, model_id, model_params) when is_binary(model_id) do
    case fetch_model(model_id) do
      nil ->
        {:noreply, socket}

      model_record ->
        case Providers.update_model(model_record, model_params) do
          {:ok, updated} ->
            audit(socket, "model.update", "model", updated.id, %{
              "name" => updated.name,
              "changes" =>
                Map.take(model_params, [
                  "name",
                  "context_window",
                  "model_type",
                  "lab_key",
                  "icon"
                ])
            })

            {:noreply,
             socket
             |> put_flash(:info, gettext("Model updated."))
             |> assign(:form, nil)
             |> assign(:editing_model_id, nil)
             |> load_models()}

          {:error, changeset} ->
            {:noreply, assign(socket, :form, to_form(changeset, as: :model))}
        end
    end
  end

  @impl true
  def handle_async(:market_price_lookup, {:ok, {:ok, entry}}, socket) do
    socket = assign(socket, :market_lookup_loading, false)

    case socket.assigns[:form] do
      nil ->
        {:noreply, socket}

      form ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        changeset =
          form.source
          |> then(fn cs ->
            if is_integer(entry.context_window) and entry.context_window > 0 and
                 is_nil(Ecto.Changeset.get_field(cs, :context_window)) do
              Ecto.Changeset.put_change(cs, :context_window, entry.context_window)
            else
              cs
            end
          end)
          |> then(fn cs ->
            if is_nil(entry.input) and is_nil(entry.output) and is_nil(entry.cache) do
              cs
            else
              cs
              |> Ecto.Changeset.put_change(:market_input_price_per_1m, entry.input)
              |> Ecto.Changeset.put_change(:market_output_price_per_1m, entry.output)
              |> Ecto.Changeset.put_change(:market_cache_price_per_1m, entry.cache)
              |> Ecto.Changeset.put_change(:market_price_source, "models.dev")
              |> Ecto.Changeset.put_change(:market_price_synced_at, now)
            end
          end)

        {:noreply,
         socket
         |> assign(:form, to_form(changeset, as: :model))
         |> assign(:market_lookup_status, {:found, entry.provider_key, entry.model_id})}
    end
  end

  def handle_async(:market_price_lookup, {:ok, :not_found}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> assign(:market_lookup_status, :not_found)}
  end

  def handle_async(:market_price_lookup, {:ok, {:error, _reason}}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> assign(:market_lookup_status, :error)}
  end

  def handle_async(:market_price_lookup, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> assign(:market_lookup_status, :error)}
  end

  @impl true
  def handle_info(_event, socket), do: {:noreply, socket}

  defp normalize_market_source_on_edit(changeset, model_params) do
    edited_market? =
      Enum.any?(
        ~w(market_input_price_per_1m market_output_price_per_1m market_cache_price_per_1m),
        fn key ->
          atom_key = String.to_existing_atom(key)
          old_val = changeset |> Ecto.Changeset.get_field(atom_key) |> decimal_param_str()
          new_val = model_params |> Map.get(key) |> decimal_param_str()
          old_val != new_val
        end
      )

    any_present? =
      Enum.any?(
        ~w(market_input_price_per_1m market_output_price_per_1m market_cache_price_per_1m),
        fn key -> (model_params[key] || "") |> to_string() |> String.trim() != "" end
      )

    cond do
      not any_present? ->
        model_params
        |> Map.put("market_price_source", "")
        |> Map.put("market_price_synced_at", nil)

      edited_market? ->
        Map.put(model_params, "market_price_source", "manual")

      true ->
        model_params
    end
  end

  defp decimal_param_str(nil), do: ""

  defp decimal_param_str(%Decimal{} = d),
    do: d |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp decimal_param_str(v) when is_binary(v) do
    trimmed = String.trim(v)

    case Decimal.parse(trimmed) do
      {d, ""} -> d |> Decimal.normalize() |> Decimal.to_string(:normal)
      _ -> trimmed
    end
  end

  defp decimal_param_str(v), do: to_string(v)

  # Las pistas (proveedor, upstream model) con las que models.dev resuelve un
  # precio: las rutas REALES del modelo, no una elección del form.
  defp market_lanes_for_model(model_id) do
    model_id
    |> Providers.list_all_routes()
    |> Enum.map(fn route ->
      pm = route.provider_model
      {pm.provider && pm.provider.key, pm.upstream_model}
    end)
    |> Enum.filter(fn {key, upstream} -> is_binary(key) and is_binary(upstream) end)
    |> Enum.uniq()
  end

  # La marca: logo remoto si es el del lab, si no un hero icon. Delega en el
  # chip compartido (CoreComponents.logo_chip) — mismo criterio que las cards
  # de labs/proveedores. size sm→md (32px), md→lg (40px, preview).
  attr :mark, :any, required: true
  attr :id, :string, required: true
  attr :size, :string, default: "sm"

  defp mark_badge(assigns) do
    assigns =
      assign(assigns,
        logo_url: if(elem(assigns.mark, 0) == :logo, do: elem(assigns.mark, 1)),
        icon:
          if(elem(assigns.mark, 0) == :icon,
            do: elem(assigns.mark, 1),
            else: "hero-server-stack"
          ),
        chip_size: if(assigns.size == "md", do: "lg", else: "md")
      )

    ~H"""
    <.logo_chip id={@id} logo_url={@logo_url} icon={@icon} size={@chip_size} />
    """
  end

  # El formulario abierto manda sobre la fila guardada: lo que se elige se ve en
  # la vista previa antes de guardar.
  #
  # Los blanks llegan como `""` (el valor del form sale de los params crudos,
  # no del changeset normalizado), y `""` es truthy: sin este filtro la vista
  # previa le pasaría `name: ""` a `<.icon>` y el render crashearía la vista
  # entera — el modal «se reinicia» al primer teclado en la pestaña custom.
  defp preview_model(form) do
    %Model{
      lab_key: blank_to_nil(form[:lab_key].value),
      icon: blank_to_nil(form[:icon].value)
    }
  end

  defp blank_to_nil(value) when is_binary(value),
    do: if(value == "", do: nil, else: value)

  defp blank_to_nil(value), do: value

  defp linked_lab(form, labs_by_key) do
    Map.get(labs_by_key || %{}, form[:lab_key].value)
  end

  # Un `lab_key` que no está en la tabla (el vínculo es blando) se ofrece igual:
  # si no, el select no podría representarlo y guardar lo borraría en silencio.
  defp lab_options(form, lab_choices) do
    key = form[:lab_key].value
    choices = lab_choices || []

    if is_binary(key) and key != "" and not Enum.any?(choices, fn {_label, k} -> k == key end) do
      choices ++ [{"#{key} (#{gettext("unknown lab")})", key}]
    else
      choices
    end
  end

  defp mark_origin(form, labs_by_key) do
    case linked_lab(form, labs_by_key) do
      %Lab{} = lab ->
        gettext("Lab badge: %{lab}.", lab: lab.name)

      nil ->
        case form[:icon].value do
          icon when is_binary(icon) and icon != "" -> gettext("The model's own icon.")
          _ -> gettext("Generic icon: link a lab or pick one from the palette.")
        end
    end
  end

  def empty_state_message, do: gettext("No models configured.")

  ## Contadores de la tabla ------------------------------------------------

  @doc "Cuántas rutas (`model_routes`) sirven a este modelo."
  def lane_count(%{routes: routes}), do: length(routes || [])
  def lane_count(_model), do: 0

  @doc """
  Cuántas rutas están EFECTIVAS: la ruta habilitada, la oferta habilitada y al
  menos una key activa. Una ruta que no puede servir se cuenta aparte en la UI.
  """
  def active_route_count(%{routes: routes}) do
    routes
    |> List.wrap()
    |> Enum.count(&active_route?/1)
  end

  def active_route_count(_model), do: 0

  @doc "True cuando la ruta puede servir tráfico ahora mismo."
  def active_route?(route) do
    route.enabled and
      match?(%{enabled: true}, route.provider_model) and
      Enum.any?(Providers.effective_api_keys(route.provider_model), &(&1.status == "active"))
  end

  @doc "Cuántos proveedores distintos sirven a este modelo."
  def lane_provider_count(%{routes: routes}) do
    routes
    |> List.wrap()
    |> Enum.map(&route_provider_id/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> length()
  end

  def lane_provider_count(_model), do: 0

  defp route_provider_id(%{provider_model: %{provider_id: provider_id}})
       when is_binary(provider_id),
       do: provider_id

  defp route_provider_id(_route), do: nil

  @doc """
  El precio más barato de las rutas GLOBALES efectivas, como `{unidad, monto}`.

  `:mixed` cuando las rutas cobran en unidades distintas — no hay nada que
  comparar y un número inventado sería peor que decirlo. `nil` cuando ninguna
  ruta tiene precio capturado.
  """
  def price_summary(%{routes: routes}) do
    priced =
      routes
      |> List.wrap()
      |> Enum.filter(&active_route?/1)
      # Sólo rutas globales: el precio de una ruta exclusiva (perfil, miembro o
      # servicio) es una tarifa negociada que el consumidor común no paga, y
      # usarla como referencia anunciaba un precio que nadie obtiene.
      |> Enum.filter(&ModelRoute.global_scope?/1)
      |> Enum.map(&route_price/1)
      |> Enum.reject(fn {_unit, amount} -> is_nil(amount) end)

    case priced do
      [] ->
        nil

      [{unit, amount}] ->
        {unit, amount}

      [{unit, _} | _] = all ->
        if Enum.all?(all, fn {u, _} -> u == unit end) do
          {unit, all |> Enum.map(&elem(&1, 1)) |> Enum.min_by(&Decimal.to_float/1)}
        else
          :mixed
        end
    end
  end

  def price_summary(_model), do: nil

  defp route_price(route) do
    pm = route.provider_model
    unit = pm.pricing_unit || Pricing.default_unit()

    amount =
      if Pricing.token_unit?(unit),
        do: Map.get(pm, :input_cost_per_million),
        else: Map.get(pm, :unit_cost)

    {unit, amount}
  end

  # Estado de las ofertas de la fila, derivado en memoria de las rutas ya
  # precargadas (`Model.pricing_status/1`): nada de consultas por fila. La
  # etiqueta vive en la columna de precio porque es la misma pregunta: ¿qué
  # cobra este modelo?
  defp pricing_status_label(%Model{} = model) do
    case Model.pricing_status(model) do
      :paid -> gettext("Paid")
      :free -> gettext("Free")
      :mixed -> gettext("Mixed")
      :unpriced -> gettext("Unpriced")
    end
  end

  # Sufijo del badge: de pago y gratis son estados buenos (verde/azul); sin
  # precio es la trampa ancestral (advertencia) y mixto también avisa, porque
  # el resumen de precio de la fila puede venir de una sola de sus ofertas.
  defp pricing_status_badge(%Model{} = model) do
    case Model.pricing_status(model) do
      :paid -> "badge-success"
      :free -> "badge-info"
      :mixed -> "badge-warning"
      :unpriced -> "badge-warning"
    end
  end

  defp format_market_summary(%Model{} = model) do
    in_str =
      if model.market_input_price_per_1m,
        do: "$#{fmt_price(model.market_input_price_per_1m)}",
        else: "—"

    out_str =
      if model.market_output_price_per_1m,
        do: "$#{fmt_price(model.market_output_price_per_1m)}",
        else: "—"

    "#{in_str} / #{out_str}"
  end

  ## Render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.dashboard
      flash={@flash}
      current_scope={@current_user}
      impersonator={@impersonator}
      current_path={@current_path}
    >
      <div class="space-y-6">
        <.header>
          {gettext("Models")}
          <:subtitle>{gettext("Configure models and the routes that serve them")}</:subtitle>
          <:actions>
            <div class="flex flex-wrap items-center gap-3">
              <.admin_search
                event="search_models"
                value={@search_query}
                placeholder={gettext("Search by name or lab…")}
                input_id="model-search"
              />
              <.button :if={@is_admin} phx-click="new_model" id="new-model-btn">
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("New model")}
              </.button>
            </div>
          </:actions>
        </.header>

        <div
          :if={@created_model_id}
          id="model-created-banner"
          class="flex flex-wrap items-center gap-3 rounded-lg border border-success/40 bg-success/10 px-4 py-3"
        >
          <.icon name="hero-check-circle" class="w-5 h-5 text-success shrink-0" />
          <p class="text-sm flex-1">
            {gettext("Model created. Its routes decide which upstream serves it.")}
          </p>
          <.link
            navigate={~p"/catalog/models/#{@created_model_id}"}
            class="btn btn-sm btn-primary"
            id="model-created-add-routes"
          >
            <.icon name="hero-arrow-right-circle" class="w-4 h-4" />
            {gettext("Add routes")}
          </.link>
        </div>

        <div
          :if={@active_model_types != []}
          class="flex flex-wrap items-center gap-1.5"
          id="model-filter-pills"
        >
          <button
            type="button"
            phx-click="filter_model_type"
            phx-value-type="all"
            id="filter-model-type-all"
            class={[
              "btn btn-xs",
              if(@filter_type == "all", do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {gettext("All")}
            <span class="badge badge-xs badge-ghost">{length(@all_models)}</span>
          </button>
          <button
            :for={{type, label, count} <- @active_model_types}
            type="button"
            phx-click="filter_model_type"
            phx-value-type={type}
            id={"filter-model-type-#{type}"}
            class={[
              "btn btn-xs",
              if(@filter_type == type, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {label}
            <span class="badge badge-xs badge-ghost">{count}</span>
          </button>
        </div>

        <%!-- Una fila por modelo. Las RUTAS que lo sirven viven en su propia
             página (/catalog/models/:id): aquí sólo se cuentan. El estado vacío
             lo pinta `.table` (`:empty`): con stream no puede inferirlo, así que
             llega en `empty?`. --%>
        <div class="card bg-base-100 border border-base-300 shadow-sm overflow-x-auto">
          <.table
            id="models"
            rows={@streams.models}
            row_item={fn {_id, model} -> model end}
            row_class="align-top"
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort_models"
            empty?={@models_empty?}
          >
            <:col :let={model} label={gettext("Model")} field={:name}>
              <p
                :if={group_label = Map.get(@lab_headers, model.id)}
                id={"model-lab-header-#{model.id}"}
                class="mb-1 text-[11px] font-semibold uppercase tracking-wider text-base-content/50"
              >
                {group_label}
              </p>
              <div class="flex items-center gap-2">
                <.mark_badge
                  mark={Model.mark(model, @labs_by_key)}
                  id={"model-mark-#{model.id}"}
                />
                <div class="min-w-0">
                  <.link
                    navigate={~p"/catalog/models/#{model.id}"}
                    class="font-medium link link-hover truncate block"
                    id={"model-link-#{model.id}"}
                  >
                    {model.name}
                  </.link>
                  <span
                    :if={Model.uses_context_window?(model)}
                    id={"model-ctx-#{model.id}"}
                    class="text-[11px] text-base-content/40"
                  >
                    {format_compact(model.context_window)} ctx
                  </span>
                </div>
                <span
                  :if={model.pinned}
                  class="text-warning shrink-0"
                  id={"model-pinned-#{model.id}"}
                  title={gettext("Pinned")}
                >
                  <.icon name="hero-star-solid" class="w-3 h-3" />
                </span>
              </div>
            </:col>
            <:col :let={model} label={gettext("Type")} field={:model_type}>
              <div class="flex flex-col gap-0.5">
                <span
                  id={"model-badge-#{model.id}"}
                  class="badge badge-sm badge-outline badge-info w-fit"
                  title={model.model_type}
                >
                  {model_type_label(model.model_type)}
                </span>
                <span
                  :if={endpoint = type_endpoint(model.model_type)}
                  id={"model-endpoint-#{model.id}"}
                  class="font-mono text-[10px] text-base-content/40 whitespace-nowrap"
                  title={gettext("Endpoint that serves this model type")}
                >
                  {endpoint}
                </span>
              </div>
            </:col>
            <:col
              :let={model}
              label={gettext("Routes")}
              field={:keys}
              align="right"
              tooltip={gettext("Manage the routes that serve this model")}
            >
              <div class="flex flex-col items-end gap-0.5">
                <.link
                  navigate={~p"/catalog/models/#{model.id}"}
                  class="link link-hover whitespace-nowrap inline-flex items-center gap-1"
                  id={"model-routes-#{model.id}"}
                  title={gettext("Manage the routes that serve this model")}
                >
                  <.icon name="hero-arrows-right-left" class="w-3 h-3" /> {lane_count(model)}
                </.link>
                <span
                  :if={lane_count(model) > 0}
                  id={"model-routes-active-#{model.id}"}
                  class={[
                    "text-[10px] whitespace-nowrap",
                    if(active_route_count(model) == 0,
                      do: "text-warning",
                      else: "text-base-content/40"
                    )
                  ]}
                >
                  {gettext("%{active} active", active: active_route_count(model))}
                </span>
              </div>
            </:col>
            <:col :let={model} label={gettext("Providers")} field={:providers} align="right">
              <span
                class="badge badge-ghost badge-sm"
                id={"model-providers-#{model.id}"}
              >
                {lane_provider_count(model)}
              </span>
            </:col>
            <:col :let={model} label={gettext("Price")} align="right">
              <div class="flex flex-col items-end gap-0.5" id={"model-price-#{model.id}"}>
                <span
                  id={"model-pricing-status-#{model.id}"}
                  class={["badge badge-sm badge-outline", pricing_status_badge(model)]}
                  title={
                    gettext(
                      "Whether this model charges, is free, or serves traffic without complete pricing"
                    )
                  }
                >
                  {pricing_status_label(model)}
                </span>
                <%= case price_summary(model) do %>
                  <% nil -> %>
                    <span class="text-base-content/30">—</span>
                  <% :mixed -> %>
                    <span class="text-[11px] text-base-content/40">
                      {gettext("mixed units")}
                    </span>
                  <% {unit, amount} -> %>
                    <span class="text-sm whitespace-nowrap tabular-nums" title={Pricing.label(unit)}>
                      ${fmt_price(amount)}
                      <span class="text-[10px] text-base-content/40">
                        /{Pricing.unit_short(unit)}
                      </span>
                    </span>
                <% end %>
                <span
                  :if={
                    Model.has_market_prices?(model) and Pricing.token_billed_type?(model.model_type)
                  }
                  id={"model-market-price-#{model.id}"}
                  class="text-[10px] text-base-content/50 whitespace-nowrap tabular-nums"
                  title={gettext("Informational market reference only (not used for billing)")}
                >
                  {gettext("Market ref")}: {format_market_summary(model)}
                </span>
              </div>
            </:col>
            <:action :let={model} :if={@is_admin}>
              <.link
                navigate={~p"/stats/models/#{model.id}"}
                class="btn btn-xs btn-ghost"
                id={"stats-model-#{model.id}"}
                title={gettext("View stats")}
                aria-label={gettext("View stats")}
              >
                <.icon name="hero-chart-bar" class="w-3.5 h-3.5" />
              </.link>
              <button
                phx-click="toggle_pin"
                phx-value-id={model.id}
                class="btn btn-xs btn-ghost"
                id={"pin-model-#{model.id}"}
                title={if model.pinned, do: gettext("Unpin"), else: gettext("Pin to top")}
                aria-label={if model.pinned, do: gettext("Unpin"), else: gettext("Pin to top")}
              >
                <.icon
                  name={if model.pinned, do: "hero-star-solid", else: "hero-star"}
                  class={["w-3.5 h-3.5", model.pinned && "text-warning"]}
                />
              </button>
              <button
                phx-click="edit_guard_rails"
                phx-value-id={model.id}
                class="btn btn-xs btn-ghost"
                id={"guard-rails-#{model.id}"}
                title={gettext("Guard Rails")}
                aria-label={gettext("Guard Rails")}
              >
                <.icon name="hero-shield-check" class="w-3.5 h-3.5" />
              </button>
              <button
                phx-click="edit_model"
                phx-value-id={model.id}
                class="btn btn-xs btn-ghost"
                id={"edit-model-#{model.id}"}
                title={gettext("Edit")}
                aria-label={gettext("Edit")}
              >
                <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
              </button>
              <button
                phx-click="confirm_delete"
                phx-value-id={model.id}
                class="btn btn-xs btn-ghost text-error"
                id={"delete-model-#{model.id}"}
                title={gettext("Delete")}
                aria-label={gettext("Delete")}
              >
                <.icon name="hero-trash" class="w-3.5 h-3.5" />
              </button>
            </:action>
            <:empty>
              <.icon name="hero-cpu-chip" class="w-10 h-10 mx-auto mb-2 opacity-40" />
              <p>{empty_state_message()}</p>
            </:empty>
          </.table>
        </div>

        <%!-- Alta/edición del ALIAS: sólo lo que el modelo ES. Las rutas
             (proveedor + oferta + prioridad) se administran en la página del
             modelo, un paso después de que el alias exista. --%>
        <.modal
          :if={@form}
          id="model-modal"
          title={if @editing_model_id == :new, do: gettext("New model"), else: gettext("Edit model")}
          on_close="cancel_form"
          max_w="max-w-4xl"
        >
          <.form for={@form} id="model-form" phx-change="validate_model" phx-submit="save_model">
            <div class="grid md:grid-cols-2 gap-x-8 gap-y-1">
              <div>
                <.input
                  field={@form[:name]}
                  type="text"
                  label={gettext("Name (identifier)")}
                  required
                  hint={gettext("This is what clients send in `model`. It must be unique.")}
                />
                <.input
                  field={@form[:model_type]}
                  type="select"
                  label={gettext("Model type")}
                  options={
                    model_type_choices()
                    |> Enum.map(fn {label, type, _icon} -> {label, type} end)
                  }
                  hint={gettext("Defines which endpoint serves it (chat, embeddings, audio, image).")}
                />
                <%!-- La ventana sólo se pide donde se lee: SmartRouter la compara
                     con los tokens del prompt en chat, embeddings y decisiones.
                     En audio/imagen no existe. --%>
                <.input
                  :if={context_window_applies?(@form)}
                  field={@form[:context_window]}
                  type="number"
                  label={gettext("Context window (tokens)")}
                  required
                  hint={gettext("Maximum context size of the model in tokens.")}
                />
                <.input
                  field={@form[:pinned]}
                  type="checkbox"
                  label={gettext("Pin to the top of the catalog")}
                  id="model-section-pinned"
                />
              </div>

              <div class="space-y-1">
                <div class="divider my-2 text-xs text-base-content/50">
                  {gettext("Brand (lab / icon)")}
                </div>
                <%!--
                  La marca sale del lab vinculado cuando lo hay; sin lab, del
                  icono propio del modelo, elegible de una paleta. Misma
                  precedencia que un lab (`Model.mark/2`), resuelta contra el
                  índice de labs cargado una vez.
                --%>
                <.input
                  field={@form[:lab_key]}
                  type="select"
                  label={gettext("Lab (who built the model)")}
                  options={lab_options(@form, @lab_choices)}
                  prompt={gettext("— No lab —")}
                  hint={
                    gettext("With a linked lab its brand wins; without one the icon below is used.")
                  }
                />

                <div class="fieldset mb-2">
                  <span class="label">{gettext("Preview")}</span>
                  <div
                    class="flex items-center gap-3 rounded-lg border border-base-300 bg-base-200/40 px-3 h-16"
                    id="model-mark-preview"
                  >
                    <.mark_badge
                      mark={Model.mark(preview_model(@form), @labs_by_key)}
                      id="model-mark-preview-inner"
                      size="md"
                    />
                    <span class="text-xs text-base-content/60" id="model-mark-origin">
                      {mark_origin(@form, @labs_by_key)}
                    </span>
                  </div>
                </div>

                <%= if linked_lab(@form, @labs_by_key) do %>
                  <p class="text-xs text-base-content/50">
                    {gettext("The model's own icon is queued: it is used if you unlink the lab.")}
                  </p>
                <% else %>
                  <details
                    class="group rounded-lg border border-base-300 mt-2"
                    id="model-icon-section"
                  >
                    <summary class="flex items-center justify-between cursor-pointer select-none px-3 py-2 text-sm font-medium text-base-content/70 hover:text-base-content list-none [&::-webkit-details-marker]:hidden">
                      <span class="flex items-center gap-2">
                        <.icon name="hero-swatch" class="w-4 h-4" />
                        {gettext("Icon palette")}
                      </span>
                      <.icon
                        name="hero-chevron-down"
                        class="w-4 h-4 transition-transform group-open:rotate-180"
                      />
                    </summary>
                    <div class="px-3 pb-3 pt-1 space-y-2">
                      <.input
                        field={@form[:icon]}
                        type="text"
                        label={gettext("Icon")}
                        placeholder={Model.default_icon()}
                        hint={gettext("Hero icon name, e.g. hero-fire. Optional.")}
                      />

                      <div class="fieldset">
                        <span class="label">{gettext("Pick from the palette")}</span>
                        <div class="grid grid-cols-8 gap-1" id="model-icon-picker">
                          <button
                            :for={icon <- @icon_choices}
                            type="button"
                            phx-click="pick_model_icon"
                            phx-value-icon={icon}
                            class={[
                              "flex items-center justify-center rounded-lg border p-1.5 transition-colors",
                              if(@form[:icon].value == icon,
                                do: "border-primary bg-primary/10 text-primary",
                                else: "border-base-300 hover:bg-base-200"
                              )
                            ]}
                            id={"model-icon-choice-#{icon}"}
                            title={icon}
                          >
                            <.icon name={icon} class="w-4 h-4" />
                          </button>
                        </div>
                      </div>
                    </div>
                  </details>
                <% end %>
              </div>
            </div>

            <%!-- Informational market reference prices (display-only) --%>
            <div
              class="rounded-lg border border-base-300 p-3 mt-4 space-y-2"
              id="model-market-section"
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <div>
                  <span class="text-sm font-medium text-base-content/80">
                    {gettext("Market reference prices (display-only)")}
                  </span>
                  <p class="text-[11px] text-base-content/50">
                    {gettext(
                      "USD per 1M tokens · Informational only, never used for billing or cost calculation."
                    )}
                  </p>
                </div>
                <button
                  type="button"
                  phx-click="fetch_market_price"
                  id="fetch-market-price-btn"
                  disabled={@market_lookup_loading}
                  class="btn btn-xs btn-outline gap-1.5"
                >
                  <span :if={@market_lookup_loading} class="loading loading-spinner loading-xs" />
                  <.icon
                    :if={!@market_lookup_loading}
                    name="hero-arrow-down-tray"
                    class="w-3.5 h-3.5"
                  />
                  {gettext("Fetch from models.dev")}
                </button>
              </div>

              <p
                :if={@market_lookup_status}
                id="market-lookup-status"
                class={[
                  "text-xs",
                  case @market_lookup_status do
                    {:found, _, _} -> "text-success"
                    _ -> "text-warning"
                  end
                ]}
              >
                <%= case @market_lookup_status do %>
                  <% {:found, pk, mid} -> %>
                    {gettext("Prefilled from models.dev (%{provider}: %{model}).",
                      provider: pk,
                      model: mid
                    )}
                  <% :not_found -> %>
                    {gettext("No matching entry found in models.dev for this model name.")}
                  <% :error -> %>
                    {gettext(
                      "Could not reach models.dev right now. You can still type prices manually."
                    )}
                <% end %>
              </p>

              <input
                type="hidden"
                name="model[market_price_source]"
                value={@form[:market_price_source].value || ""}
              />
              <input
                type="hidden"
                name="model[market_price_synced_at]"
                value={@form[:market_price_synced_at].value || ""}
              />

              <div class="grid grid-cols-1 sm:grid-cols-3 gap-3">
                <.input
                  field={@form[:market_input_price_per_1m]}
                  type="number"
                  step="0.000001"
                  min="0"
                  label={gettext("Market input ($/1M)")}
                  placeholder="e.g. 2.50"
                />
                <.input
                  field={@form[:market_output_price_per_1m]}
                  type="number"
                  step="0.000001"
                  min="0"
                  label={gettext("Market output ($/1M)")}
                  placeholder="e.g. 10.00"
                />
                <.input
                  field={@form[:market_cache_price_per_1m]}
                  type="number"
                  step="0.000001"
                  min="0"
                  label={gettext("Market cache read ($/1M)")}
                  placeholder="e.g. 1.25"
                />
              </div>
            </div>

            <%!-- Behavior: effort policy and the global switches. Collapsed by
                 default so the identity fields stay above the fold. --%>
            <details
              class="group rounded-lg border border-base-300 mt-4"
              id="model-reasoning-section"
            >
              <summary class="flex items-center justify-between cursor-pointer select-none px-3 py-2 text-sm font-medium text-base-content/70 hover:text-base-content list-none [&::-webkit-details-marker]:hidden">
                <span class="flex items-center gap-2">
                  <.icon name="hero-adjustments-horizontal" class="w-4 h-4" />
                  {gettext("Behavior (advanced)")}
                </span>
                <.icon
                  name="hero-chevron-down"
                  class="w-4 h-4 transition-transform group-open:rotate-180"
                />
              </summary>
              <div class="px-3 pb-3 pt-1 grid md:grid-cols-2 gap-x-8 gap-y-1">
                <.input
                  field={@form[:effort_default]}
                  type="select"
                  label={gettext("Reasoning effort default")}
                  options={effort_policy_options()}
                  prompt={gettext("— No default —")}
                  hint={
                    gettext(
                      "Replaces a client reasoning_effort of none/minimal with this value (upstreams that reject those values)."
                    )
                  }
                />

                <.input
                  field={@form[:effort_override]}
                  type="select"
                  label={gettext("Reasoning effort override")}
                  options={effort_policy_options()}
                  prompt={gettext("— No override —")}
                  hint={
                    gettext(
                      "Replaces the client reasoning_effort with this value, whatever the client sends."
                    )
                  }
                />

                <.input
                  field={@form[:prompt_cache_enabled]}
                  type="checkbox"
                  label={gettext("Prompt cache enabled")}
                />

                <.input
                  field={@form[:lazy_cleanup_enabled]}
                  type="checkbox"
                  label={gettext("Lazy cleanup enabled")}
                />
              </div>

              <div class="px-3 pb-3">
                <.input
                  field={@form[:guard_rails]}
                  type="textarea"
                  label={gettext("Guard rails")}
                  rows="4"
                  placeholder={
                    gettext("E.g. Always answer in English. Do not use markdown. Be concise…")
                  }
                  hint={
                    gettext("Prepended to the user system prompt. Leave it empty to inject nothing.")
                  }
                />
              </div>
            </details>

            <div class="flex gap-2 mt-4 justify-end">
              <button type="button" phx-click="cancel_form" class="btn btn-ghost btn-sm">
                {gettext("Cancel")}
              </button>
              <button type="submit" class="btn btn-primary btn-sm" id="save-model-btn">
                {gettext("Save")}
              </button>
            </div>
          </.form>
        </.modal>

        <%!-- Guard Rails: la primitiva <.modal> (✕ / Escape / click-away),
             no un overlay a mano — mismo cierre que el resto de los modales. --%>
        <.modal
          :if={@guard_rails_form}
          id="guard-rails-modal"
          title={gettext("Guard Rails")}
          on_close="cancel_guard_rails"
          max_w="max-w-2xl"
        >
          <p class="text-sm text-base-content/60 mb-4">
            {gettext("Text injected at the start of every system prompt sent to the provider.")}
            {gettext("Use it for behaviour instructions, content limits, or formatting rules.")}
          </p>

          <.form for={@guard_rails_form} id="guard-rails-form" phx-submit="save_guard_rails">
            <.input
              field={@guard_rails_form[:guard_rails]}
              type="textarea"
              label={gettext("System instructions (guard rails)")}
              rows="8"
              placeholder={gettext("E.g. Always answer in English. Do not use markdown. Be concise…")}
              hint={
                gettext(
                  "This text is prepended to the user system prompt. Leave it empty to inject nothing."
                )
              }
            />

            <div class="flex gap-2 mt-4 justify-end">
              <button type="button" phx-click="cancel_guard_rails" class="btn btn-ghost btn-sm">
                {gettext("Cancel")}
              </button>
              <button type="submit" class="btn btn-primary btn-sm" id="save-guard-rails-btn">
                {gettext("Save")}
              </button>
            </div>
          </.form>
        </.modal>

        <.admin_delete_modal
          :if={@delete_target}
          id="delete-model-modal"
          on_close="cancel_delete"
          title={gettext("Delete model")}
          target_label={@delete_target.name}
          target_span_id="delete-model-target"
          confirm_event="delete_model"
          confirm_value={@delete_target.id}
          confirm_button_id="confirm-delete-model"
          cancel_button_id="cancel-delete-model"
          warning_title={gettext("This action cannot be undone.")}
          warning_intro={gettext("The model and its configuration will be permanently deleted.")}
        />
      </div>
    </Layouts.dashboard>
    """
  end
end
