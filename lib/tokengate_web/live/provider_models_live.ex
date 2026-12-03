defmodule TokengateWeb.ProviderModelsLive do
  @moduledoc """
  The offers (Upstream models) of ONE provider — `/catalog/providers/:id/models`.

  A `provider_model` is the OFFER (`upstream_model` + type + pricing + payload
  overrides), not the routing: an alias (`models`) mounts one or more offers
  through `model_routes`, and that lives in `/catalog/router`. This page owns
  the offer itself, its ordered pool of API keys and its own overrides of the
  provider's limits.

  ## Keys

  An offer either inherits the provider's default API key
  (`use_default_api_key: true`) or mounts an ORDERED pool of the provider's
  keys (`provider_model_api_keys`, `position` 1..N) — the order is the rotation
  order the router follows. An offer with no effective keys cannot serve
  traffic: the context stores it `enabled: false` and this page refuses to
  re-enable it until a key is added.

  ## Limits

  The provider's limits are the defaults; each offer may override any of the
  four (`max_rpm`, `max_concurrent`, `max_concurrent_per_user`,
  `receive_timeout_ms`). Empty means "inherit".
  """

  use TokengateWeb, :live_view

  import TokengateWeb.AdminComponents

  alias Tokengate.Providers
  alias Tokengate.Providers.{Model, Pricing, ProviderLimits}
  alias TokengateWeb.ModelPicker

  # The subset of the changeset the operator owns from this form. `provider_id`
  # is the page's, never the payload: an offer cannot be re-parented.
  @form_fields ~w(
    upstream_model display_name model_type enabled use_default_api_key
    extra_body_json service_tier_priority omit_body_fields_csv omit_headers_csv
    input_cost_per_million output_cost_per_million cache_cost_per_million
    cache_write_cost_per_million pricing_unit unit_cost
    max_rpm max_concurrent max_concurrent_per_user receive_timeout_ms
  )

  @impl true
  def mount(%{"id" => provider_id}, _session, socket) do
    case fetch_provider(provider_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("Provider not found."))
         |> redirect(to: ~p"/catalog/providers")}

      provider ->
        user = socket.assigns[:current_user]

        socket =
          socket
          |> assign(:page_title, gettext("Provider models") <> " · " <> provider.name)
          |> assign(:provider, provider)
          |> assign(:form, nil)
          |> assign(:editing_provider_model_id, nil)
          |> assign(:pm_key_ids, [])
          |> assign(:discovered_models, nil)
          |> assign(:discovery_status, nil)
          |> assign(:market_lookup_loading, false)
          |> assign(:delete_target, nil)
          |> assign(:is_admin, user && user.global_role == "admin")
          |> require_admin_hook()

        {:ok, socket}
    end
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{provider: _}} = socket) do
    {:noreply, load_models(socket)}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp fetch_provider(provider_id) do
    Providers.get_provider(provider_id)
  rescue
    Ecto.Query.CastError -> nil
  end

  # Defense-in-depth: the router already gates this LiveView behind
  # live_session :admin, but a malicious client could fire events directly over
  # the WebSocket. Halt every event for non-admins.
  defp require_admin_hook(socket) do
    attach_hook(socket, :require_admin, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:is_admin] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, "No autorizado.")}
      end
    end)
  end

  ## Data loading -----------------------------------------------------------

  defp load_models(socket) do
    provider = socket.assigns.provider

    socket
    |> assign(:provider_models, Providers.list_provider_models(provider.id))
    |> assign(:api_keys, Providers.list_api_keys_for_provider(provider.id))
  end

  ## Events — form ----------------------------------------------------------

  @impl true
  def handle_event("new_provider_model", _params, socket) do
    {:noreply, open_new_form(socket)}
  end

  def handle_event("edit_provider_model", %{"id" => pm_id}, socket) do
    with_provider_model(socket, pm_id, &open_edit_form/2)
  end

  def handle_event("cancel_provider_model", _params, socket) do
    {:noreply, close_form(socket)}
  end

  # Every keystroke is tracked in the changeset: the key-pool buttons and the
  # model-type select re-render from assigns, and a re-render that only knew the
  # persisted row would silently wipe what the operator typed.
  def handle_event("provider_model_changed", %{"provider_model" => params}, socket) do
    case socket.assigns.form do
      nil ->
        {:noreply, socket}

      form ->
        changeset =
          form.source.data
          |> Providers.change_provider_model(form_attrs(params))
          |> normalize_pricing_unit()
          |> keep_action(form.source.action)

        {:noreply, assign(socket, :form, to_form(changeset, as: :provider_model))}
    end
  end

  def handle_event("provider_model_changed", _params, socket), do: {:noreply, socket}

  def handle_event("save_provider_model", %{"provider_model" => params}, socket) do
    save_provider_model(socket, socket.assigns.editing_provider_model_id, params)
  end

  def handle_event("save_provider_model", _params, socket), do: {:noreply, socket}

  # Discovery: ask the provider what it publishes for this offer's type and
  # offer the ids as chips. The key is the provider's default (or its first
  # active one) — discovery is an authenticated call upstream.
  def handle_event("discover_provider_models", _params, socket) do
    case {socket.assigns.form, discovery_key(socket.assigns.provider)} do
      {nil, _key} ->
        {:noreply, socket}

      {_form, nil} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Add an API key to this provider first: discovery calls the upstream.")
         )}

      {form, key} ->
        type = Ecto.Changeset.get_field(form.source, :model_type) || "llm"

        case ModelPicker.list_provider_models(socket.assigns.provider, key, type) do
          {:ok, models} ->
            {:noreply,
             socket
             |> assign(:discovered_models, models)
             |> assign(:discovery_status, {:ok, length(models)})}

          {:error, _reason} ->
            {:noreply,
             socket
             |> assign(:discovered_models, [])
             |> assign(:discovery_status, :error)
             |> put_flash(:error, gettext("Could not list the models of this provider."))}
        end
    end
  end

  # A chip only fills the upstream_model field; the operator can still type any
  # id the upstream accepts but does not advertise.
  def handle_event("pick_discovered_model", %{"model" => upstream_model}, socket) do
    case socket.assigns.form do
      nil ->
        {:noreply, socket}

      form ->
        changeset = Ecto.Changeset.put_change(form.source, :upstream_model, upstream_model)
        {:noreply, assign(socket, :form, to_form(changeset, as: :provider_model))}
    end
  end

  def handle_event("add_pm_key", %{"id" => key_id}, socket) do
    key_ids = socket.assigns.pm_key_ids

    if key_id in key_ids do
      {:noreply, socket}
    else
      {:noreply, assign(socket, :pm_key_ids, key_ids ++ [key_id])}
    end
  end

  def handle_event("remove_pm_key", %{"id" => key_id}, socket) do
    {:noreply, assign(socket, :pm_key_ids, List.delete(socket.assigns.pm_key_ids, key_id))}
  end

  # The pool is ordered: the router rotates keys in this order, so moving one up
  # or down is the whole point of the list.
  def handle_event("move_pm_key", %{"id" => key_id, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    key_ids = socket.assigns.pm_key_ids

    case Enum.find_index(key_ids, &(&1 == key_id)) do
      nil ->
        {:noreply, socket}

      index ->
        target = if direction == "up", do: index - 1, else: index + 1

        if target < 0 or target >= length(key_ids) do
          {:noreply, socket}
        else
          {:noreply, assign(socket, :pm_key_ids, swap(key_ids, index, target))}
        end
    end
  end

  def handle_event("move_pm_key", _params, socket), do: {:noreply, socket}

  def handle_event("lookup_pm_market_price", _params, socket) do
    case socket.assigns.form do
      nil ->
        {:noreply, socket}

      form ->
        name = Ecto.Changeset.get_field(form.source, :upstream_model)

        if is_binary(name) and String.trim(name) != "" do
          socket =
            socket
            |> assign(:market_lookup_loading, true)
            |> start_async(:pm_market_price, fn ->
              Tokengate.Providers.MarketPrices.fetch_and_lookup(name: name)
            end)

          {:noreply, socket}
        else
          {:noreply,
           put_flash(socket, :error, gettext("Type the upstream model first, then look it up."))}
        end
    end
  end

  ## Events — row actions ---------------------------------------------------

  def handle_event("toggle_provider_model", %{"id" => pm_id}, socket) do
    with_provider_model(socket, pm_id, &toggle_provider_model/2)
  end

  def handle_event("confirm_delete", %{"id" => pm_id}, socket) do
    with_provider_model(socket, pm_id, fn socket, provider_model ->
      assign(socket, :delete_target, provider_model)
    end)
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :delete_target, nil)}
  end

  def handle_event("delete_provider_model", %{"id" => pm_id}, socket) do
    socket = assign(socket, :delete_target, nil)

    with_provider_model(socket, pm_id, fn socket, provider_model ->
      case Providers.delete_provider_model(provider_model) do
        {:ok, deleted} ->
          audit(socket, "provider_model.delete", "provider_model", deleted.id, %{
            "provider_id" => deleted.provider_id,
            "upstream_model" => deleted.upstream_model
          })

          socket
          |> put_flash(:info, "Modelo eliminado.")
          |> load_models()

        {:error, :in_use} ->
          put_flash(
            socket,
            :error,
            gettext("Cannot delete: a model route still mounts this offer.")
          )

        {:error, _} ->
          put_flash(socket, :error, gettext("Could not delete the model."))
      end
    end)
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## Async — market price ---------------------------------------------------

  @impl true
  def handle_async(:pm_market_price, {:ok, {:ok, entry}}, socket) do
    socket = assign(socket, :market_lookup_loading, false)

    case socket.assigns.form do
      nil ->
        {:noreply, socket}

      form ->
        changeset =
          form.source
          |> maybe_put_price(:input_cost_per_million, entry.input)
          |> maybe_put_price(:output_cost_per_million, entry.output)
          |> maybe_put_price(:cache_cost_per_million, entry.cache)

        {:noreply,
         socket
         |> assign(:form, to_form(changeset, as: :provider_model))
         |> put_flash(:info, gettext("Market price loaded for %{model}.", model: entry.model_id))}
    end
  end

  def handle_async(:pm_market_price, {:ok, :not_found}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> put_flash(:error, gettext("No market price found for this model."))}
  end

  def handle_async(:pm_market_price, {:ok, {:error, _reason}}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> put_flash(:error, gettext("Could not load the market price."))}
  end

  def handle_async(:pm_market_price, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:market_lookup_loading, false)
     |> put_flash(:error, gettext("Could not load the market price."))}
  end

  ## Form -------------------------------------------------------------------

  defp open_new_form(socket) do
    type = socket.assigns.provider |> Providers.effective_capabilities() |> List.first() || "llm"

    provider_model = %Providers.ProviderModel{
      provider_id: socket.assigns.provider.id,
      model_type: type,
      enabled: true,
      use_default_api_key: true,
      pricing_unit: Pricing.default_unit_for_type(type),
      service_tier_priority: true
    }

    socket
    |> assign(
      :form,
      to_form(Providers.change_provider_model(provider_model), as: :provider_model)
    )
    |> assign(:editing_provider_model_id, :new)
    |> assign(:pm_key_ids, [])
    |> assign(:discovered_models, nil)
    |> assign(:discovery_status, nil)
    |> assign(:market_lookup_loading, false)
  end

  defp open_edit_form(socket, provider_model) do
    key_ids =
      provider_model.api_key_links
      |> Enum.sort_by(& &1.position)
      |> Enum.map(& &1.api_key_id)

    socket
    |> assign(
      :form,
      to_form(edit_changeset(provider_model), as: :provider_model)
    )
    |> assign(:editing_provider_model_id, provider_model.id)
    |> assign(:pm_key_ids, key_ids)
    |> assign(:discovered_models, nil)
    |> assign(:discovery_status, nil)
    |> assign(:market_lookup_loading, false)
  end

  # The stored overrides are edited through their form mirrors, so the form is
  # built from the row and the mirrors are filled by hand: `change/2` does not
  # run `sync_override_fields/1`, so this cannot rewrite `extra_body` on open.
  defp edit_changeset(provider_model) do
    provider_model
    |> Providers.change_provider_model()
    |> Ecto.Changeset.put_change(:extra_body_json, extra_body_json(provider_model.extra_body))
    |> Ecto.Changeset.put_change(
      :omit_body_fields_csv,
      Enum.join(provider_model.omit_body_fields || [], ", ")
    )
    |> Ecto.Changeset.put_change(
      :omit_headers_csv,
      Enum.join(provider_model.omit_headers || [], ", ")
    )
    |> Ecto.Changeset.put_change(
      :service_tier_priority,
      get_in(provider_model.extra_body || %{}, ["service_tier"]) == "priority"
    )
  end

  defp close_form(socket) do
    socket
    |> assign(:form, nil)
    |> assign(:editing_provider_model_id, nil)
    |> assign(:pm_key_ids, [])
    |> assign(:discovered_models, nil)
    |> assign(:discovery_status, nil)
    |> assign(:market_lookup_loading, false)
  end

  defp save_provider_model(socket, nil, _params), do: {:noreply, socket}

  defp save_provider_model(socket, editing, params) do
    attrs = form_attrs(params)
    key_ids = if checked?(params["use_default_api_key"]), do: [], else: socket.assigns.pm_key_ids

    result =
      case editing do
        :new ->
          attrs
          |> Map.put("provider_id", socket.assigns.provider.id)
          |> Providers.create_provider_model(key_ids)

        pm_id when is_binary(pm_id) ->
          with_provider_model_result(socket, pm_id, fn provider_model ->
            Providers.update_provider_model_with_keys(provider_model, attrs, key_ids)
          end)
      end

    case result do
      {:ok, provider_model} ->
        audit(socket, "provider_model.save", "provider_model", provider_model.id, %{
          "provider_id" => provider_model.provider_id,
          "upstream_model" => provider_model.upstream_model,
          "enabled" => provider_model.enabled,
          "use_default_api_key" => provider_model.use_default_api_key
        })

        {:noreply,
         socket
         |> put_flash(:info, "Modelo guardado.")
         |> close_form()
         |> load_models()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:form, to_form(%{changeset | action: :validate}, as: :provider_model))
         |> put_flash(:error, validation_flash(changeset))}

      {:error, :not_found} ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("The model no longer exists."))
         |> close_form()
         |> load_models()}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not save the model."))}
    end
  end

  defp with_provider_model_result(socket, pm_id, fun) do
    case fetch_provider_model(socket, pm_id) do
      {:ok, provider_model} -> fun.(provider_model)
      :error -> {:error, :not_found}
    end
  end

  ## Row actions ------------------------------------------------------------

  # Enabling a lane that cannot authenticate would only move the failure to
  # request time: it is refused here with the reason.
  defp toggle_provider_model(socket, provider_model) do
    no_keys? = Providers.effective_api_keys(provider_model) == []

    cond do
      provider_model.enabled ->
        persist_toggle(socket, provider_model, false)

      no_keys? ->
        put_flash(
          socket,
          :error,
          gettext("0 keys: this model would be disabled again. Add a key first.")
        )

      true ->
        persist_toggle(socket, provider_model, true)
    end
  end

  defp persist_toggle(socket, provider_model, enabled) do
    case Providers.update_provider_model(provider_model, %{enabled: enabled}) do
      {:ok, updated} ->
        audit(socket, "provider_model.toggle", "provider_model", updated.id, %{
          "provider_id" => updated.provider_id,
          "upstream_model" => updated.upstream_model,
          "enabled" => updated.enabled
        })

        socket
        |> put_flash(
          :info,
          if(enabled, do: "Modelo activado.", else: "Modelo desactivado.")
        )
        |> load_models()

      {:error, _} ->
        put_flash(socket, :error, gettext("Could not update the model."))
    end
  end

  ## Helpers ----------------------------------------------------------------

  defp with_provider_model(socket, pm_id, fun) do
    case fetch_provider_model(socket, pm_id) do
      {:ok, provider_model} -> {:noreply, fun.(socket, provider_model)}
      :error -> {:noreply, model_missing(socket)}
    end
  end

  # The id comes from the client: cast it (a non-UUID is a miss, not a
  # CastError) and check it belongs to THIS provider's page. The key links and
  # the provider's default key travel with it — the form renders the pool from
  # them and `effective_api_keys/1` reads them.
  defp fetch_provider_model(socket, pm_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(pm_id),
         %Providers.ProviderModel{provider_id: provider_id} = provider_model <-
           Providers.get_provider_model(uuid),
         true <- provider_id == socket.assigns.provider.id do
      {:ok,
       Tokengate.Repo.preload(provider_model, api_key_links: :api_key, provider: :default_api_key)}
    else
      _ -> :error
    end
  end

  defp model_missing(socket) do
    put_flash(socket, :error, gettext("This model does not belong to this provider."))
  end

  defp discovery_key(provider) do
    case provider.default_api_key_id && Providers.get_api_key(provider.default_api_key_id) do
      %Providers.ProviderApiKey{} = key -> key
      _ -> Providers.active_api_key(provider.id)
    end
  end

  # Booleans arrive as "false" (the hidden input `CoreComponents.input/1`
  # renders) or as `["false", "true"]` when the browser sends both: both are
  # normalized here so the changeset always gets a real boolean.
  defp form_attrs(params) do
    params
    |> Map.take(@form_fields)
    |> Map.put("enabled", checked?(params["enabled"]))
    |> Map.put("use_default_api_key", checked?(params["use_default_api_key"]))
    |> Map.put("service_tier_priority", checked?(params["service_tier_priority"]))
  end

  defp checked?(nil), do: false
  defp checked?(values) when is_list(values), do: Enum.any?(values, &checked?/1)
  defp checked?(value), do: value in [true, "true", "on", "1"]

  # The unit vocabulary depends on the type: switching to `image` must not keep
  # a token unit the changeset would reject, so an incompatible unit falls back
  # to the type's default.
  defp normalize_pricing_unit(changeset) do
    type = Ecto.Changeset.get_field(changeset, :model_type)
    unit = Ecto.Changeset.get_field(changeset, :pricing_unit)

    if unit in Pricing.units_for_type(type) do
      changeset
    else
      Ecto.Changeset.put_change(changeset, :pricing_unit, Pricing.default_unit_for_type(type))
    end
  end

  defp keep_action(changeset, nil), do: changeset
  defp keep_action(changeset, action), do: %{changeset | action: action}

  defp extra_body_json(nil), do: ""
  defp extra_body_json(map) when map == %{}, do: ""
  defp extra_body_json(map) when is_map(map), do: Jason.encode!(map, pretty: true)
  defp extra_body_json(_other), do: ""

  defp maybe_put_price(changeset, _field, nil), do: changeset

  defp maybe_put_price(changeset, field, %Decimal{} = value),
    do: Ecto.Changeset.put_change(changeset, field, value)

  defp maybe_put_price(changeset, field, value) when is_number(value),
    do: Ecto.Changeset.put_change(changeset, field, Decimal.from_float(value / 1))

  defp maybe_put_price(changeset, _field, _value), do: changeset

  defp swap(list, a, b) do
    list
    |> List.replace_at(a, Enum.at(list, b))
    |> List.replace_at(b, Enum.at(list, a))
  end

  defp validation_flash(changeset) do
    details =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
        Enum.reduce(opts, message, fn {key, value}, acc ->
          String.replace(acc, "%{#{key}}", to_string(value))
        end)
      end)
      |> Enum.map_join(" · ", fn {field, messages} ->
        "#{field}: #{Enum.join(messages, ", ")}"
      end)

    gettext("Could not save the model — %{details}", details: details)
  end

  ## Render -----------------------------------------------------------------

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
          <:subtitle>
            <span class="flex items-center gap-2">
              <span class="flex items-center justify-center w-6 h-6 shrink-0 rounded-md bg-white overflow-hidden">
                <img
                  :if={@provider.logo_url}
                  src={@provider.logo_url}
                  alt=""
                  data-logo
                  class="w-4 h-4 object-contain"
                  loading="lazy"
                />
                <.icon
                  name="hero-server-stack"
                  class={["w-4 h-4 text-neutral-600", @provider.logo_url && "hidden"]}
                />
              </span>
              <span class="font-medium text-base-content">{@provider.name}</span>
              · <code class="font-mono">{@provider.base_url}</code>
            </span>
          </:subtitle>
          <:actions>
            <div class="flex flex-wrap items-center gap-2">
              <.link
                navigate={~p"/catalog/providers"}
                class="btn btn-ghost btn-sm"
                id="back-to-providers"
              >
                <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("Providers")}
              </.link>
              <.link
                navigate={~p"/catalog/providers/#{@provider.id}/keys"}
                class="btn btn-ghost btn-sm"
                id="provider-keys-link"
              >
                <.icon name="hero-key" class="w-4 h-4" /> {gettext("API keys")}
              </.link>
              <.button
                phx-click="new_provider_model"
                id="new-provider-model-btn"
                class="btn btn-primary btn-soft btn-sm"
              >
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add model")}
              </.button>
            </div>
          </:actions>
        </.header>

        <p class="text-xs text-base-content/50">
          {gettext(
            "An offer is the real upstream model this provider serves. Routing an alias to it lives in Router."
          )}
        </p>

        <div class="card bg-base-100 border border-base-300 shadow-sm overflow-x-auto">
          <.table id="provider-models" rows={@provider_models} row_class="align-top">
            <:col :let={pm} label={gettext("Model")}>
              <div id={"provider-model-#{pm.id}"}>
                <p class="font-medium text-sm font-mono">{pm.upstream_model}</p>
                <p :if={pm.display_name} class="text-xs text-base-content/50">{pm.display_name}</p>
              </div>
            </:col>
            <:col :let={pm} label={gettext("Type")}>
              <span class="badge badge-ghost badge-sm">{model_type_label(pm.model_type)}</span>
            </:col>
            <:col :let={pm} label={gettext("Status")}>
              <span
                class={["badge badge-sm", status_class(pm)]}
                id={"provider-model-status-#{pm.id}"}
              >
                {status_label(pm)}
              </span>
            </:col>
            <:col :let={pm} label={gettext("Keys")}>
              <span
                class="text-[11px] leading-snug text-base-content/60 font-mono"
                id={"provider-model-keys-#{pm.id}"}
              >
                {key_pool_label(pm)}
              </span>
            </:col>
            <:col :let={pm} label={gettext("Pricing")}>
              <span
                class="text-[11px] leading-snug text-base-content/60"
                id={"provider-model-pricing-#{pm.id}"}
              >
                {pricing_label(pm)}
              </span>
            </:col>
            <:col :let={pm} label={gettext("Limits")}>
              <span
                class="text-[11px] leading-snug text-base-content/60"
                id={"provider-model-limits-#{pm.id}"}
              >
                {limits_label(@provider, pm)}
              </span>
            </:col>
            <:action :let={pm}>
              <button
                phx-click="toggle_provider_model"
                phx-value-id={pm.id}
                class="btn btn-xs btn-ghost"
                id={"toggle-pm-#{pm.id}"}
                title={if pm.enabled, do: gettext("Disable"), else: gettext("Enable")}
                aria-label={if pm.enabled, do: gettext("Disable"), else: gettext("Enable")}
              >
                <.icon
                  name={if pm.enabled, do: "hero-pause", else: "hero-play"}
                  class="w-3.5 h-3.5"
                />
              </button>
              <button
                phx-click="edit_provider_model"
                phx-value-id={pm.id}
                class="btn btn-xs btn-ghost"
                id={"edit-pm-#{pm.id}"}
                title={gettext("Edit")}
                aria-label={gettext("Edit")}
              >
                <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
              </button>
              <button
                phx-click="confirm_delete"
                phx-value-id={pm.id}
                class="btn btn-xs btn-ghost text-error"
                id={"delete-pm-#{pm.id}"}
                title={gettext("Delete")}
                aria-label={gettext("Delete")}
              >
                <.icon name="hero-trash" class="w-3.5 h-3.5" />
              </button>
            </:action>
            <:empty>
              <div>
                <.icon name="hero-cpu-chip" class="w-10 h-10 mx-auto mb-2 opacity-40" />
                <p>{gettext("This provider offers no models yet.")}</p>
              </div>
            </:empty>
          </.table>
        </div>
      </div>

      <%!-- Create / edit offer --%>
      <.modal
        :if={@form}
        id="provider-model-modal"
        title={
          if @editing_provider_model_id == :new, do: gettext("New model"), else: gettext("Edit model")
        }
        on_close="cancel_provider_model"
        max_w="max-w-3xl"
      >
        <.form
          for={@form}
          id="provider-model-form"
          phx-change="provider_model_changed"
          phx-submit="save_provider_model"
        >
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
            <div>
              <.input
                field={@form[:model_type]}
                type="select"
                label={gettext("Type")}
                options={model_type_options(@provider)}
                id="pm-model-type"
              />
              <.input
                field={@form[:upstream_model]}
                type="text"
                label={gettext("Upstream model")}
                placeholder="openai/gpt-5-mini"
                hint={gettext("The exact id this provider expects in the request body.")}
              />
              <div class="flex flex-wrap items-center gap-2 -mt-2 mb-2">
                <button
                  type="button"
                  phx-click="discover_provider_models"
                  class="btn btn-ghost btn-xs"
                  id="discover-provider-models-btn"
                >
                  <.icon name="hero-magnifying-glass" class="w-3.5 h-3.5" />
                  {gettext("Discover models")}
                </button>
                <span :if={@discovery_status == :error} class="text-[11px] text-error">
                  {gettext("Discovery failed.")}
                </span>
                <span
                  :if={match?({:ok, _}, @discovery_status)}
                  class="text-[11px] text-base-content/50"
                >
                  {elem(@discovery_status, 1)} {gettext("found")}
                </span>
              </div>
              <div :if={@discovered_models not in [nil, []]} class="flex flex-wrap gap-1 mb-3">
                <button
                  :for={model <- @discovered_models}
                  type="button"
                  phx-click="pick_discovered_model"
                  phx-value-model={model}
                  class={[
                    "badge badge-sm cursor-pointer",
                    if(@form[:upstream_model].value == model,
                      do: "badge-primary",
                      else: "badge-ghost hover:badge-primary"
                    )
                  ]}
                  id={"pick-model-#{ModelPicker.dom_key(model)}"}
                >
                  {model}
                </button>
              </div>
              <.input
                field={@form[:display_name]}
                type="text"
                label={gettext("Display name (optional)")}
                placeholder={gettext("How the dashboard shows it")}
              />
            </div>

            <div>
              <.input
                field={@form[:use_default_api_key]}
                type="checkbox"
                label={gettext("Use the provider's default API key")}
                id="pm-use-default-key"
                hint={gettext("Unchecked: mount an ordered pool of this provider's keys.")}
              />
              <span :if={@form[:use_default_api_key].value} class="text-[11px] text-base-content/50">
                {gettext("Default")}: {default_key_name(@provider)}
              </span>

              <div :if={!@form[:use_default_api_key].value} class="mt-2">
                <span class="label">{gettext("Key pool (rotation order)")}</span>
                <div
                  :if={@pm_key_ids == []}
                  id="pm-zero-keys-alert"
                  class="alert alert-warning py-2 text-xs mb-2"
                >
                  <.icon name="hero-exclamation-triangle" class="w-4 h-4" />
                  <span>{gettext("0 keys: this model will be saved disabled.")}</span>
                </div>
                <ol id="pm-key-pool" class="space-y-1 mb-2">
                  <li
                    :for={{key_id, index} <- Enum.with_index(@pm_key_ids)}
                    id={"pm-key-row-#{key_id}"}
                    class="flex items-center gap-2 text-sm"
                  >
                    <span class="badge badge-ghost badge-sm w-6 justify-center">{index + 1}</span>
                    <span class="flex-1 truncate">{key_name(@api_keys, key_id)}</span>
                    <button
                      type="button"
                      phx-click="move_pm_key"
                      phx-value-id={key_id}
                      phx-value-direction="up"
                      class="btn btn-xs btn-ghost"
                      id={"pm-key-up-#{key_id}"}
                      title={gettext("Move up")}
                    >
                      <.icon name="hero-arrow-up" class="w-3 h-3" />
                    </button>
                    <button
                      type="button"
                      phx-click="move_pm_key"
                      phx-value-id={key_id}
                      phx-value-direction="down"
                      class="btn btn-xs btn-ghost"
                      id={"pm-key-down-#{key_id}"}
                      title={gettext("Move down")}
                    >
                      <.icon name="hero-arrow-down" class="w-3 h-3" />
                    </button>
                    <button
                      type="button"
                      phx-click="remove_pm_key"
                      phx-value-id={key_id}
                      class="btn btn-xs btn-ghost text-error"
                      id={"pm-key-remove-#{key_id}"}
                      title={gettext("Remove")}
                    >
                      <.icon name="hero-x-mark" class="w-3 h-3" />
                    </button>
                  </li>
                </ol>
                <div class="flex flex-wrap gap-1" id="pm-key-choices">
                  <button
                    :for={key <- addable_keys(@api_keys, @pm_key_ids)}
                    type="button"
                    phx-click="add_pm_key"
                    phx-value-id={key.id}
                    class="btn btn-ghost btn-xs"
                    id={"pm-add-key-#{key.id}"}
                  >
                    <.icon name="hero-plus" class="w-3 h-3" /> {gettext("Add key")} {key.name ||
                      "—"}
                  </button>
                </div>
                <p :if={@api_keys == []} class="text-[11px] text-base-content/50 mt-1">
                  {gettext("This provider has no API keys yet.")}
                  <.link
                    navigate={~p"/catalog/providers/#{@provider.id}/keys?new=1"}
                    class="link link-hover"
                    id="pm-create-key-link"
                  >
                    {gettext("Add one")}
                  </.link>
                </p>
              </div>

              <.input field={@form[:enabled]} type="checkbox" label={gettext("Enabled")} />
            </div>
          </div>

          <div class="pt-4 mt-4 border-t border-base-200">
            <h3 class="text-sm font-semibold mb-1">{gettext("Pricing")}</h3>
            <p class="text-xs text-base-content/50 mb-3">
              {gettext("Empty = the cost the upstream reports, if any.")}
            </p>
            <div class="grid grid-cols-1 sm:grid-cols-3 gap-x-4 gap-y-5">
              <.input
                field={@form[:pricing_unit]}
                type="select"
                label={gettext("Unit")}
                options={pricing_unit_options(@form[:model_type].value)}
                id="pm-pricing-unit"
              />
              <%= if ModelPicker.token_priced?(@form[:pricing_unit].value) do %>
                <.input
                  field={@form[:input_cost_per_million]}
                  type="number"
                  step="any"
                  label={gettext("Input / 1M")}
                  placeholder="0.15"
                />
                <.input
                  field={@form[:output_cost_per_million]}
                  type="number"
                  step="any"
                  label={gettext("Output / 1M")}
                  placeholder="0.60"
                />
                <.input
                  field={@form[:cache_cost_per_million]}
                  type="number"
                  step="any"
                  label={gettext("Cache read / 1M")}
                  placeholder="0.03"
                />
                <.input
                  :if={ModelPicker.cache_write_priced?(@provider.key)}
                  field={@form[:cache_write_cost_per_million]}
                  type="number"
                  step="any"
                  label={gettext("Cache write / 1M")}
                  placeholder="0.15"
                />
              <% else %>
                <.input
                  field={@form[:unit_cost]}
                  type="number"
                  step="any"
                  label={gettext("Cost per unit")}
                  placeholder="0.02"
                />
              <% end %>
            </div>
            <button
              type="button"
              phx-click="lookup_pm_market_price"
              class="btn btn-ghost btn-xs mt-2"
              id="lookup-pm-market-price"
              disabled={@market_lookup_loading}
            >
              <.icon name="hero-arrow-trending-up" class="w-3.5 h-3.5" />
              {if @market_lookup_loading,
                do: gettext("Looking up…"),
                else: gettext("Lookup market price")}
            </button>
          </div>

          <div class="pt-4 mt-4 border-t border-base-200">
            <h3 class="text-sm font-semibold mb-1">{gettext("Limits override")}</h3>
            <p class="text-xs text-base-content/50 mb-3">
              {gettext("Empty inherits the provider's value (shown as the placeholder).")}
            </p>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
              <.input
                field={@form[:max_rpm]}
                type="number"
                label="Max RPM"
                placeholder={inherited_placeholder(@provider.max_rpm)}
              />
              <.input
                field={@form[:max_concurrent]}
                type="number"
                label={gettext("Max concurrency")}
                placeholder={inherited_placeholder(@provider.max_concurrent)}
              />
              <.input
                field={@form[:max_concurrent_per_user]}
                type="number"
                label={gettext("Max concurrency per user")}
                placeholder={inherited_placeholder(@provider.max_concurrent_per_user)}
              />
              <.input
                field={@form[:receive_timeout_ms]}
                type="number"
                label="Timeout (ms)"
                placeholder={
                  inherited_placeholder(
                    @provider.receive_timeout_ms || ProviderLimits.default_receive_timeout_ms()
                  )
                }
              />
            </div>
          </div>

          <div class="pt-4 mt-4 border-t border-base-200">
            <h3 class="text-sm font-semibold mb-1">{gettext("Payload overrides")}</h3>
            <p class="text-xs text-base-content/50 mb-3">
              {gettext("Sent on every request to this upstream. Empty = none.")}
            </p>
            <div class="space-y-4">
              <.input
                field={@form[:extra_body_json]}
                type="textarea"
                rows="3"
                label={gettext("Extra body (JSON)")}
                placeholder="{}"
                class="w-full textarea textarea-sm font-mono"
              />
              <.input
                :if={fireworks?(@provider)}
                field={@form[:service_tier_priority]}
                type="checkbox"
                label={gettext("Service tier: priority")}
              />
              <.input
                field={@form[:omit_body_fields_csv]}
                type="text"
                label={gettext("Omit body fields (comma separated)")}
                placeholder="temperature, top_p"
              />
              <.input
                field={@form[:omit_headers_csv]}
                type="text"
                label={gettext("Omit headers (comma separated)")}
                placeholder="x-upstream-trace"
              />
            </div>
          </div>

          <div class="flex gap-2 pt-4 mt-5 border-t border-base-200 justify-end">
            <button type="button" phx-click="cancel_provider_model" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button type="submit" class="btn btn-primary btn-sm" id="save-provider-model-btn">
              {gettext("Save")}
            </button>
          </div>
        </.form>
      </.modal>

      <.admin_delete_modal
        :if={@delete_target}
        id="delete-provider-model-modal"
        on_close="cancel_delete"
        title={gettext("Delete model")}
        target_label={@delete_target.upstream_model}
        target_span_id="delete-provider-model-target"
        confirm_event="delete_provider_model"
        confirm_value={@delete_target.id}
        confirm_button_id="confirm-delete-provider-model"
        cancel_button_id="cancel-delete-provider-model"
        warning_title={gettext("This action cannot be undone.")}
        warning_intro={gettext("The offer and its key links are deleted.")}
      />
    </Layouts.dashboard>
    """
  end

  @doc "Label of a model type (the vocabulary is `Model.model_types/0`)."
  def model_type_label("llm"), do: gettext("LLM")
  def model_type_label("embedding"), do: gettext("Embedding")
  def model_type_label("decision"), do: gettext("Decisions")
  def model_type_label("stt"), do: gettext("Transcription")
  def model_type_label("tts"), do: gettext("Speech")
  def model_type_label("image"), do: gettext("Images")
  def model_type_label(other), do: other || "—"

  @doc """
  Type options limited to what the provider can serve
  (`Providers.effective_capabilities/1`), so the form never offers a type the
  upstream cannot answer.
  """
  def model_type_options(provider) do
    caps = Providers.effective_capabilities(provider)

    for type <- Model.model_types(), type in caps, do: {model_type_label(type), type}
  end

  defp pricing_unit_options(type) do
    type
    |> Pricing.options_for_type()
    |> Enum.map(&{&1.label, &1.key})
  end

  defp status_label(provider_model) do
    cond do
      Providers.effective_api_keys(provider_model) == [] -> gettext("0 keys (disabled)")
      provider_model.enabled -> gettext("Active")
      true -> gettext("Disabled")
    end
  end

  defp status_class(provider_model) do
    cond do
      Providers.effective_api_keys(provider_model) == [] -> "badge-error"
      provider_model.enabled -> "badge-success"
      true -> "badge-ghost"
    end
  end

  # The effective pool, in rotation order: the inherited default key or the
  # ordered pool, exactly what the router will use.
  defp key_pool_label(provider_model) do
    case Providers.effective_api_keys(provider_model) do
      [] ->
        "—"

      [key] ->
        if provider_model.use_default_api_key do
          "#{gettext("Default")}: #{key.name || mask(key)}"
        else
          "1. #{key.name || mask(key)}"
        end

      keys ->
        keys
        |> Enum.with_index(1)
        |> Enum.map_join(" · ", fn {key, index} -> "#{index}. #{key.name || mask(key)}" end)
    end
  end

  defp pricing_label(provider_model) do
    unit = provider_model.pricing_unit || Pricing.default_unit_for_type(provider_model.model_type)

    if Pricing.token_unit?(unit) do
      [
        "#{Pricing.unit_short(unit)} in #{ModelPicker.fmt_price(provider_model.input_cost_per_million)}",
        "out #{ModelPicker.fmt_price(provider_model.output_cost_per_million)}",
        provider_model.cache_cost_per_million &&
          "cache #{ModelPicker.fmt_price(provider_model.cache_cost_per_million)}",
        provider_model.cache_write_cost_per_million &&
          "cache w #{ModelPicker.fmt_price(provider_model.cache_write_cost_per_million)}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")
    else
      "#{ModelPicker.fmt_price(provider_model.unit_cost)} / #{Pricing.unit_short(unit)}"
    end
  end

  # Says, field by field, whether the value is an override or inherited — that
  # is the whole question this column answers.
  defp limits_label(provider, provider_model) do
    effective = ProviderLimits.effective_limits(provider, provider_model)

    [
      {"RPM", provider_model.max_rpm, effective.max_rpm},
      {"Conc.", provider_model.max_concurrent, effective.max_concurrent},
      {"Conc./user", provider_model.max_concurrent_per_user, effective.max_concurrent_per_user},
      {"Timeout", provider_model.receive_timeout_ms, "#{effective.receive_timeout_ms} ms"}
    ]
    |> Enum.map_join(" · ", fn {label, override, inherited} ->
      "#{label} #{limit_text(inherited)}#{if override, do: " (" <> gettext("own") <> ")", else: ""}"
    end)
  end

  defp limit_text(nil), do: gettext("unlimited")
  defp limit_text(value), do: value

  defp default_key_name(provider) do
    case provider.default_api_key_id && Providers.get_api_key(provider.default_api_key_id) do
      %Providers.ProviderApiKey{} = key -> key.name || mask(key)
      _ -> gettext("no default key")
    end
  end

  defp key_name(api_keys, key_id) do
    case Enum.find(api_keys, &(&1.id == key_id)) do
      %Providers.ProviderApiKey{} = key -> key.name || mask(key)
      _ -> "—"
    end
  end

  defp addable_keys(api_keys, selected_ids),
    do: Enum.reject(api_keys, &(&1.id in selected_ids))

  defp inherited_placeholder(nil), do: gettext("unlimited")
  defp inherited_placeholder(value), do: to_string(value)

  defp fireworks?(provider), do: provider.key == "fireworks-ai"

  defp mask(key) do
    key.api_key_encrypted
    |> TokengateWeb.ProviderKeysLive.mask_key()
  end
end
