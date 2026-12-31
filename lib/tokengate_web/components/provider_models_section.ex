defmodule TokengateWeb.ProviderModelsSection do
  @moduledoc """
  The offers (upstream models) of ONE provider — list, create/edit modal, key
  pool, pricing and every lifecycle action, rendered inside the provider detail
  page.

  The host is the Models tab of the provider detail page
  (`TokengateWeb.ProviderDetailLive`, `/catalog/providers/:id/models`). The
  LiveView keeps owning the socket; this module owns the offers state, the
  event handlers and the markup.

  A `provider_model` is the OFFER (`upstream_model` + type + pricing + payload
  overrides), not the routing: an alias (`models`) mounts one or more offers
  through `model_routes`, and that lives in `/catalog/router`.

  ## Keys

  An offer either inherits the provider's default API key
  (`use_default_api_key: true`) or mounts an ORDERED pool of the provider's
  keys (`provider_model_api_keys`, `position` 1..N) — the order is the rotation
  order the router follows. An offer with no effective keys cannot serve
  traffic: the context stores it `enabled: false` and the section refuses to
  re-enable it until a key is added.

  ## Limits

  The provider's limits are the defaults; each offer may override any of the
  five (`max_rpm`, `max_concurrent`, `max_concurrent_per_user`,
  `receive_timeout_ms`, `first_token_timeout_ms`). Empty means "inherit".

  ## State

  Everything lives in `pm_*` assigns so the section never collides with the
  host's own assigns (`ProvidersLive` already owns `:provider_models`,
  `:delete_target` and the keys section's `:keys_*`):

    * `:pm_provider` — the provider of the section
    * `:pm_list` — its offers, in the context's order
    * `:pm_api_keys` — the provider's keys (the pool picker)
    * `:pm_form` / `:pm_editing_id` — the create/edit modal (`:new` or an id)
    * `:pm_key_ids` — the ordered pool being edited
    * `:pm_discovered` / `:pm_discovery_status` — the upstream discovery result
    * `:pm_market_loading` — the async market price lookup is in flight
    * `:pm_delete_target` — the offer awaiting delete confirmation

  ## Events

  Namespaced with the `pm_` prefix (`pm_new`, `pm_edit`, `pm_cancel`,
  `pm_changed`, `pm_save`, `pm_discover`, `pm_pick_discovered`, `pm_add_key`,
  `pm_remove_key`, `pm_move_key`, `pm_market_price`, `pm_toggle`,
  `pm_confirm_delete`, `pm_cancel_delete`, `pm_delete`): `ProvidersLive`
  already fires its own `confirm_delete`, `cancel_delete` and
  `delete_provider`, and the two must not meet.

  `handle_event/3` answers `{:ok, socket, changed?}` when the event is ours and
  `:ignore` otherwise, so the host can refresh what it shows next to the offers
  (the provider's model counter and the nav counts) only after a write actually
  landed. `handle_async/3` does the same for the market price lookup.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import Phoenix.Component
  import Phoenix.LiveView, only: [put_flash: 3, start_async: 3]
  import TokengateWeb.CoreComponents

  import TokengateWeb.AdminComponents,
    only: [admin_delete_modal: 1, daily_capped?: 1, daily_cap_label: 1]

  import TokengateWeb.Audit, only: [audit: 5]

  alias Tokengate.Providers
  alias Tokengate.Providers.{Model, Pricing, ProviderLimits, ProviderModel, ServiceTiers}
  alias TokengateWeb.ModelPicker
  alias TokengateWeb.ProviderKeysSection

  # The subset of the changeset the operator owns from this form. `provider_id`
  # is the section's, never the payload: an offer cannot be re-parented.
  @form_fields ~w(
    upstream_model display_name model_type enabled use_default_api_key
    extra_body_json service_tier omit_body_fields_csv omit_headers_csv
    input_cost_per_million output_cost_per_million cache_cost_per_million
    cache_write_cost_per_million pricing_unit unit_cost
    max_rpm max_concurrent max_concurrent_per_user receive_timeout_ms
    first_token_timeout_ms best_effort_tier
    daily_limit_unit daily_limit_amount daily_limit_millions
  )

  ## Data loading ---------------------------------------------------------

  @doc """
  Loads the offers of `provider` and the provider's keys into the section.

  One call per load point: the detail page's `handle_params/3`. The data still
  comes from the `Providers` context — the section only shapes it for the view.
  The modal state survives the reload (`assign_new`), so a write never wipes a
  half-typed form.
  """
  @spec load(Phoenix.LiveView.Socket.t(), struct()) :: Phoenix.LiveView.Socket.t()
  def load(socket, provider) do
    socket
    |> assign(:pm_provider, provider)
    |> assign(:pm_list, Providers.list_provider_models(provider.id))
    |> assign(:pm_api_keys, Providers.list_api_keys_for_provider(provider.id))
    |> assign_new(:pm_form, fn -> nil end)
    |> assign_new(:pm_editing_id, fn -> nil end)
    |> assign_new(:pm_key_ids, fn -> [] end)
    |> assign_new(:pm_discovered, fn -> nil end)
    |> assign_new(:pm_discovery_status, fn -> nil end)
    |> assign_new(:pm_discovery_source, fn -> nil end)
    |> assign_new(:pm_tab, fn -> "model" end)
    |> assign_new(:pm_market_loading, fn -> false end)
    |> assign_new(:pm_delete_target, fn -> nil end)
    |> assign_new(:pm_daily_usage, fn -> nil end)
  end

  @doc "Drops the create/edit modal state (Cancel, and leaving the tab)."
  def close_form(socket) do
    socket
    |> assign(:pm_form, nil)
    |> assign(:pm_editing_id, nil)
    |> assign(:pm_key_ids, [])
    |> assign(:pm_discovered, nil)
    |> assign(:pm_discovery_status, nil)
    |> assign(:pm_discovery_source, nil)
    |> assign(:pm_market_loading, false)
  end

  @doc "Drops the modal state AND the delete confirmation (leaving the tab)."
  def reset(socket) do
    socket
    |> close_form()
    |> assign(:pm_delete_target, nil)
  end

  ## Events ---------------------------------------------------------------

  @doc """
  Handles one models event on behalf of the host LiveView.

  `{:ok, socket, changed?}` when the event is ours (`changed?` is true when the
  write landed and the host should refresh its own counters), `:ignore`
  otherwise.
  """
  @spec handle_event(Phoenix.LiveView.Socket.t(), String.t(), map()) ::
          {:ok, Phoenix.LiveView.Socket.t(), boolean()} | :ignore
  def handle_event(socket, "pm_reset_daily_counter", _params) do
    with id when is_binary(id) <- socket.assigns[:pm_editing_id],
         {:ok, %Providers.ProviderModel{} = provider_model} <- fetch_provider_model(socket, id) do
      case Tokengate.Providers.reset_daily_limit_counter(provider_model) do
        {:ok, updated} ->
          {:ok,
           socket
           |> assign(
             :pm_form,
             to_form(edit_changeset(updated, socket.assigns[:pm_provider]), as: :provider_model)
           )
           |> assign(:pm_daily_usage, daily_usage_label(updated)), true}

        {:error, _changeset} ->
          {:ok, socket, false}
      end
    else
      _no_open_form -> {:ok, socket, false}
    end
  end

  def handle_event(socket, "pm_new", _params) do
    {:ok, open_new_form(socket), false}
  end

  # Every handler that names an offer goes through `fetch_provider_model/2`: the
  # id is cast (a hand-typed or non-UUID id is an ordinary miss, not a
  # CastError that kills the LiveView) and the row must belong to THIS
  # provider's section.
  def handle_event(socket, "pm_edit", %{"id" => pm_id}) do
    with_provider_model(socket, pm_id, fn socket, provider_model ->
      {:ok, open_edit_form(socket, provider_model), false}
    end)
  end

  def handle_event(socket, "pm_cancel", _params) do
    {:ok, close_form(socket), false}
  end

  # Tab navigation inside the offer modal. The panes stay mounted (CSS-hidden),
  # so switching tabs never drops a field value from the form.
  def handle_event(socket, "pm_tab", %{"step" => tab}) do
    if tab in ~w(model keys pricing limits payload) do
      {:ok, assign(socket, :pm_tab, tab), false}
    else
      {:ok, socket, false}
    end
  end

  # Every keystroke is tracked in the changeset: the key-pool buttons and the
  # model-type select re-render from assigns, and a re-render that only knew the
  # persisted row would silently wipe what the operator typed.
  def handle_event(socket, "pm_changed", %{"provider_model" => params}) do
    case socket.assigns[:pm_form] do
      nil ->
        {:ok, socket, false}

      form ->
        old_type = Ecto.Changeset.get_field(form.source, :model_type)

        changeset =
          form.source.data
          |> Providers.change_provider_model(form_attrs(params))
          |> normalize_pricing_unit()
          |> keep_action(form.source.action)

        socket = assign(socket, :pm_form, to_form(changeset, as: :provider_model))

        # A different type publishes a different catalogue: refetch the picker
        # (start_async cancels the previous task of the same name).
        socket =
          if Ecto.Changeset.get_field(changeset, :model_type) != old_type do
            socket |> assign(:pm_discovered, nil) |> auto_discover()
          else
            socket
          end

        {:ok, socket, false}
    end
  end

  def handle_event(socket, "pm_changed", _params), do: {:ok, socket, false}

  def handle_event(socket, "pm_save", %{"provider_model" => params}) do
    save_provider_model(socket, socket.assigns[:pm_editing_id], params)
  end

  def handle_event(socket, "pm_save", _params), do: {:ok, socket, false}

  # Discovery: ask the provider what it publishes for this offer's type and
  # offer the ids as chips. The key is the provider's default (or its first
  # active one) — discovery is an authenticated call upstream, so it runs in
  # an async task (the socket never waits on the upstream) and the status row
  # shows the loading state. A second click while this explicit request is in
  # flight is ignored (the button is disabled too).
  def handle_event(socket, "pm_discover", _params) do
    provider = provider(socket)

    case {socket.assigns[:pm_form], discovery_key(provider)} do
      {nil, _key} ->
        {:ok, socket, false}

      {_form, nil} ->
        {:ok,
         put_flash(
           socket,
           :error,
           gettext("Add an API key to this provider first: discovery calls the upstream.")
         ), false}

      {form, key} ->
        if socket.assigns[:pm_discovery_source] == :explicit and
             socket.assigns[:pm_discovery_status] == :loading do
          {:ok, socket, false}
        else
          type = Ecto.Changeset.get_field(form.source, :model_type) || "llm"

          socket =
            socket
            |> assign(:pm_discovery_source, :explicit)
            |> assign(:pm_discovery_status, :loading)
            |> start_async(:pm_discover_models, fn ->
              ModelPicker.list_provider_models(provider, key, type)
            end)

          {:ok, socket, false}
        end
    end
  end

  # A chip only fills the upstream_model field; the operator can still type any
  # id the upstream accepts but does not advertise.
  def handle_event(socket, "pm_pick_discovered", %{"model" => upstream_model}) do
    case socket.assigns[:pm_form] do
      nil ->
        {:ok, socket, false}

      form ->
        changeset = Ecto.Changeset.put_change(form.source, :upstream_model, upstream_model)
        {:ok, assign(socket, :pm_form, to_form(changeset, as: :provider_model)), false}
    end
  end

  def handle_event(socket, "pm_add_key", %{"id" => key_id}) do
    key_ids = socket.assigns[:pm_key_ids] || []

    if key_id in key_ids do
      {:ok, socket, false}
    else
      {:ok, assign(socket, :pm_key_ids, key_ids ++ [key_id]), false}
    end
  end

  def handle_event(socket, "pm_remove_key", %{"id" => key_id}) do
    {:ok, assign(socket, :pm_key_ids, List.delete(socket.assigns[:pm_key_ids] || [], key_id)),
     false}
  end

  # The pool is ordered: the router rotates keys in this order, so moving one up
  # or down is the whole point of the list.
  def handle_event(socket, "pm_move_key", %{"id" => key_id, "direction" => direction})
      when direction in ["up", "down"] do
    key_ids = socket.assigns[:pm_key_ids] || []

    case Enum.find_index(key_ids, &(&1 == key_id)) do
      nil ->
        {:ok, socket, false}

      index ->
        target = if direction == "up", do: index - 1, else: index + 1

        if target < 0 or target >= length(key_ids) do
          {:ok, socket, false}
        else
          {:ok, assign(socket, :pm_key_ids, swap(key_ids, index, target)), false}
        end
    end
  end

  def handle_event(socket, "pm_move_key", _params), do: {:ok, socket, false}

  def handle_event(socket, "pm_market_price", _params) do
    case socket.assigns[:pm_form] do
      nil ->
        {:ok, socket, false}

      form ->
        name = Ecto.Changeset.get_field(form.source, :upstream_model)

        if is_binary(name) and String.trim(name) != "" do
          socket =
            socket
            |> assign(:pm_market_loading, true)
            |> start_async(:pm_market_price, fn ->
              Tokengate.Providers.MarketPrices.fetch_and_lookup(name: name)
            end)

          {:ok, socket, false}
        else
          {:ok,
           put_flash(socket, :error, gettext("Type the upstream model first, then look it up.")),
           false}
        end
    end
  end

  def handle_event(socket, "pm_toggle", %{"id" => pm_id}) do
    with_provider_model(socket, pm_id, &toggle_provider_model/2)
  end

  def handle_event(socket, "pm_confirm_delete", %{"id" => pm_id}) do
    with_provider_model(socket, pm_id, fn socket, provider_model ->
      {:ok, assign(socket, :pm_delete_target, provider_model), false}
    end)
  end

  def handle_event(socket, "pm_cancel_delete", _params) do
    {:ok, assign(socket, :pm_delete_target, nil), false}
  end

  def handle_event(socket, "pm_delete", %{"id" => pm_id}) do
    socket = assign(socket, :pm_delete_target, nil)
    with_provider_model(socket, pm_id, &delete_provider_model/2)
  end

  def handle_event(_socket, _event, _params), do: :ignore

  ## Async — market price ---------------------------------------------------

  @doc """
  Handles the section's `:pm_market_price` async task.

  `{:ok, socket}` when the key is ours, `:ignore` otherwise, so the host can
  keep its own async tasks.
  """
  @spec handle_async(Phoenix.LiveView.Socket.t(), term(), term()) ::
          {:ok, Phoenix.LiveView.Socket.t()} | :ignore
  def handle_async(socket, :pm_market_price, {:ok, {:ok, entry}}) do
    socket = assign(socket, :pm_market_loading, false)

    case socket.assigns[:pm_form] do
      nil ->
        {:ok, socket}

      form ->
        changeset =
          form.source
          |> maybe_put_price(:input_cost_per_million, entry.input)
          |> maybe_put_price(:output_cost_per_million, entry.output)
          |> maybe_put_price(:cache_cost_per_million, entry.cache)

        {:ok,
         socket
         |> assign(:pm_form, to_form(changeset, as: :provider_model))
         |> put_flash(:info, gettext("Market price loaded for %{model}.", model: entry.model_id))}
    end
  end

  def handle_async(socket, :pm_market_price, {:ok, :not_found}) do
    {:ok,
     socket
     |> assign(:pm_market_loading, false)
     |> put_flash(:error, gettext("No market price found for this model."))}
  end

  def handle_async(socket, :pm_market_price, {:ok, {:error, _reason}}) do
    {:ok,
     socket
     |> assign(:pm_market_loading, false)
     |> put_flash(:error, gettext("Could not load the market price."))}
  end

  def handle_async(socket, :pm_market_price, {:exit, _reason}) do
    {:ok,
     socket
     |> assign(:pm_market_loading, false)
     |> put_flash(:error, gettext("Could not load the market price."))}
  end

  # Auto-discovery (form open / type change): silent on failure — the status row
  # reports it and Refresh retries; only the explicit button flashes.
  def handle_async(socket, :pm_discover_models, {:ok, {:ok, models}}) do
    {:ok,
     socket
     |> assign(:pm_discovery_source, nil)
     |> assign(:pm_discovered, models)
     |> assign(:pm_discovery_status, {:ok, length(models)})}
  end

  def handle_async(socket, :pm_discover_models, {:ok, {:error, _reason}}) do
    explicit? = socket.assigns[:pm_discovery_source] == :explicit

    socket =
      socket
      |> assign(:pm_discovery_source, nil)
      |> assign(:pm_discovered, [])
      |> assign(:pm_discovery_status, :error)

    socket =
      if explicit? do
        put_flash(socket, :error, gettext("Could not list the models of this provider."))
      else
        socket
      end

    {:ok, socket}
  end

  def handle_async(socket, :pm_discover_models, {:exit, _reason}) do
    explicit? = socket.assigns[:pm_discovery_source] == :explicit

    socket =
      socket
      |> assign(:pm_discovery_source, nil)
      |> assign(:pm_discovered, [])
      |> assign(:pm_discovery_status, :error)

    socket =
      if explicit? do
        put_flash(socket, :error, gettext("Could not list the models of this provider."))
      else
        socket
      end

    {:ok, socket}
  end

  def handle_async(_socket, _key, _result), do: :ignore

  ## Form -------------------------------------------------------------------

  defp open_new_form(socket) do
    type = Providers.effective_capabilities(socket.assigns[:pm_provider]) |> List.first() || "llm"

    provider_model = %Providers.ProviderModel{
      provider_id: socket.assigns[:pm_provider].id,
      model_type: type,
      enabled: true,
      use_default_api_key: true,
      pricing_unit: Pricing.default_unit_for_type(type),
      service_tier: new_offer_tier(socket.assigns[:pm_provider])
    }

    socket
    |> assign(
      :pm_form,
      to_form(Providers.change_provider_model(provider_model), as: :provider_model)
    )
    |> assign(:pm_editing_id, :new)
    |> reset_transient()
    |> auto_discover()
  end

  defp open_edit_form(socket, provider_model) do
    key_ids =
      provider_model.api_key_links
      |> Enum.sort_by(& &1.position)
      |> Enum.map(& &1.api_key_id)

    socket
    |> assign(
      :pm_form,
      to_form(edit_changeset(provider_model, socket.assigns[:pm_provider]), as: :provider_model)
    )
    |> assign(:pm_editing_id, provider_model.id)
    |> reset_transient()
    |> assign(:pm_key_ids, key_ids)
    |> assign(:pm_daily_usage, daily_usage_label(provider_model))
    |> auto_discover()
  end

  # Discovery list, the market lookup spinner and the pending delete belong to
  # ONE open of the form: reopening it starts clean, on the first tab.
  defp reset_transient(socket) do
    socket
    |> assign(:pm_discovered, nil)
    |> assign(:pm_discovery_status, nil)
    |> assign(:pm_market_loading, false)
    |> assign(:pm_key_ids, [])
    |> assign(:pm_tab, "model")
    |> assign(:pm_daily_usage, nil)
  end

  # The picker fills itself on open: the provider's DEFAULT key (or its first
  # active one — `discovery_key/1`) authorizes the live listing, so the operator
  # chooses from a dropdown instead of typing ids from memory. No key: nothing
  # to call; the status row explains and the Refresh button retries on demand.
  defp auto_discover(socket) do
    provider = provider(socket)
    type = Ecto.Changeset.get_field(socket.assigns.pm_form.source, :model_type) || "llm"

    case discovery_key(provider) do
      nil ->
        assign(socket, :pm_discovery_status, :no_key)

      key ->
        socket
        |> assign(:pm_discovery_source, :auto)
        |> assign(:pm_discovery_status, :loading)
        |> start_async(:pm_discover_models, fn ->
          ModelPicker.list_provider_models(provider, key, type)
        end)
    end
  end

  # Tab labels of the offer form (the modal renders them as clickable crumbs).
  defp pm_tabs do
    [
      {"model", gettext("Model")},
      {"keys", gettext("API keys")},
      {"pricing", gettext("Pricing")},
      {"limits", gettext("Limits")},
      {"payload", gettext("Payload")}
    ]
  end

  # The stored overrides are edited through their form mirrors, so the form is
  # built from the row and the mirrors are filled by hand: `change/2` does not
  # run `sync_override_fields/1`, so this cannot rewrite `extra_body` on open.
  defp edit_changeset(provider_model, provider) do
    provider_model
    |> Providers.change_provider_model()
    |> Ecto.Changeset.put_change(
      :extra_body_json,
      extra_body_json(edited_extra_body(provider_model, provider))
    )
    |> Ecto.Changeset.put_change(
      :omit_body_fields_csv,
      Enum.join(provider_model.omit_body_fields || [], ", ")
    )
    |> Ecto.Changeset.put_change(
      :omit_headers_csv,
      Enum.join(provider_model.omit_headers || [], ", ")
    )
    |> Ecto.Changeset.put_change(:service_tier, ProviderModel.service_tier(provider_model) || "")
    |> Ecto.Changeset.put_change(
      :daily_limit_millions,
      daily_limit_millions(provider_model.daily_limit_unit, provider_model.daily_limit_amount)
    )
  end

  # El espejo del form sólo aplica a tokens: es lo que el operador escribe en
  # millones. Un tope en dólares se edita tal cual, y sin tope el campo va vacío.
  # `normalize` y no `round`: desde que el campo acepta decimales, redondear a
  # entero al reabrir el form convertía un tope de 280 000 tokens en `0`, y
  # guardar ese 0 habría borrado el tope.
  defp daily_limit_millions("tokens", %Decimal{} = amount),
    do: amount |> Decimal.div(1_000_000) |> Decimal.normalize()

  defp daily_limit_millions(_unit, _amount), do: nil

  defp save_provider_model(socket, nil, _params), do: {:ok, socket, false}

  defp save_provider_model(socket, editing, params) do
    attrs = form_attrs(params)

    key_ids =
      if checked?(params["use_default_api_key"]), do: [], else: socket.assigns[:pm_key_ids] || []

    result =
      case editing do
        :new ->
          attrs
          |> Map.put("provider_id", provider(socket).id)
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

        {:ok,
         socket
         |> maybe_warn_unpriced(provider_model)
         |> put_flash(:info, gettext("Model saved."))
         |> close_form()
         |> reload(), true}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:ok,
         socket
         |> assign(:pm_form, to_form(%{changeset | action: :validate}, as: :provider_model))
         |> put_flash(:error, validation_flash(changeset)), false}

      {:error, :not_found} ->
        {:ok,
         socket
         |> put_flash(:error, gettext("The model no longer exists."))
         |> close_form()
         |> reload(), true}

      {:error, _reason} ->
        {:ok, put_flash(socket, :error, gettext("Could not save the model.")), false}
    end
  end

  defp with_provider_model_result(socket, pm_id, fun) do
    case fetch_provider_model(socket, pm_id) do
      {:ok, provider_model} -> fun.(provider_model)
      :error -> {:error, :not_found}
    end
  end

  # Aviso sin bloqueo: la oferta YA quedó guardada y el guardado sigue en pie;
  # el aviso sólo dice lo que el cobrador va a hacer con ella. Aplica cuando la
  # oferta quedó HABILITADA sin tarifa completa (`ProviderModel.pricing_state/1
  # == :unpriced`): el tráfico que sirva se cobraría $0 con procedencia
  # `:unpriced` (`Tokengate.Proxy.CostCalculator`) porque no hay tarifa que
  # aplicar — una oferta deshabilitada no sirve tráfico, así que no avisa. Lo
  # que bloquea el ciclo es la omisión, no la recomendación: bloquear impide
  # dar de alta las ofertas free-tier, que viven de tarifas en cero.
  defp maybe_warn_unpriced(socket, %ProviderModel{enabled: true} = provider_model) do
    if ProviderModel.pricing_state(provider_model) == :unpriced do
      put_flash(
        socket,
        :warning,
        gettext(
          "Saved, but this offer is enabled without complete pricing: the traffic it serves will be recorded as unpriced."
        )
      )
    else
      socket
    end
  end

  defp maybe_warn_unpriced(socket, _provider_model), do: socket

  ## Row actions ------------------------------------------------------------

  # Enabling a lane that cannot authenticate would only move the failure to
  # request time: it is refused here with the reason (and nothing is written, so
  # the host has no counters to refresh).
  defp toggle_provider_model(socket, provider_model) do
    cond do
      provider_model.enabled ->
        persist_toggle(socket, provider_model, false)

      Providers.effective_api_keys(provider_model) == [] ->
        {:ok,
         put_flash(
           socket,
           :error,
           gettext("0 keys: this model would be disabled again. Add a key first.")
         ), false}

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

        {:ok,
         socket
         |> put_flash(
           :info,
           if(enabled, do: gettext("Model activated."), else: gettext("Model deactivated."))
         )
         |> reload(), true}

      {:error, _} ->
        {:ok, put_flash(socket, :error, gettext("Could not update the model.")), false}
    end
  end

  # A route still mounting the offer blocks the delete: the context says so and
  # nothing is written, so the row and the counters stay as they were.
  defp delete_provider_model(socket, provider_model) do
    case Providers.delete_provider_model(provider_model) do
      {:ok, deleted} ->
        audit(socket, "provider_model.delete", "provider_model", deleted.id, %{
          "provider_id" => deleted.provider_id,
          "upstream_model" => deleted.upstream_model
        })

        {:ok, socket |> put_flash(:info, gettext("Model deleted.")) |> reload(), true}

      {:error, :in_use} ->
        {:ok,
         put_flash(
           socket,
           :error,
           gettext("Cannot delete: a model route still mounts this offer.")
         ), false}

      {:error, _} ->
        {:ok, put_flash(socket, :error, gettext("Could not delete the model.")), false}
    end
  end

  ## Helpers ----------------------------------------------------------------

  # The action decides whether anything was written: `{:ok, socket, changed?}`
  # is the section's answer, and `changed?` is what tells the host to refresh
  # the counters it shows next to the offers.
  defp with_provider_model(socket, pm_id, fun) do
    case fetch_provider_model(socket, pm_id) do
      {:ok, provider_model} -> fun.(socket, provider_model)
      :error -> {:ok, model_missing(socket), false}
    end
  end

  # The id comes from the client: cast it (a non-UUID is a miss, not a
  # CastError) and check it belongs to THIS provider's section. The key links
  # and the provider's default key travel with it — the form renders the pool
  # from them and `effective_api_keys/1` reads them.
  defp fetch_provider_model(socket, pm_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(pm_id),
         %Providers.ProviderModel{provider_id: provider_id} = provider_model <-
           Providers.get_provider_model(uuid),
         true <- provider_id == provider(socket).id do
      {:ok,
       Tokengate.Repo.preload(provider_model,
         api_key_links: :api_key,
         provider: :default_api_key
       )}
    else
      _ -> :error
    end
  end

  defp model_missing(socket) do
    put_flash(socket, :error, gettext("This model does not belong to this provider."))
  end

  defp provider(socket), do: socket.assigns.pm_provider

  # A write landed: the list (and the provider's default pointer) may have
  # moved, so the section reloads from the context.
  defp reload(socket), do: load(socket, provider(socket))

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
    |> Map.put("best_effort_tier", checked?(params["best_effort_tier"]))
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

  defp extra_body_json(map) when map == %{}, do: ""
  defp extra_body_json(map) when is_map(map), do: Jason.encode!(map, pretty: true)
  defp extra_body_json(_other), do: ""

  # When the provider has a tier select, that select owns the `service_tier`
  # key: the JSON field shows every OTHER override so the two never fight over
  # the same key (the select is applied last and would win on save anyway).
  defp edited_extra_body(provider_model, provider) do
    extra_body = provider_model.extra_body || %{}

    if ServiceTiers.tiered?(provider.key) do
      Map.delete(extra_body, "service_tier")
    else
      extra_body
    end
  end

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

  ## Labels ----------------------------------------------------------------

  @doc "Label of a model type (the vocabulary is `Model.model_types/0`)."
  defdelegate model_type_label(type), to: ModelPicker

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

    rate_limits =
      [
        {"RPM", provider_model.max_rpm, effective.max_rpm},
        {"Conc.", provider_model.max_concurrent, effective.max_concurrent},
        {"Conc./user", provider_model.max_concurrent_per_user, effective.max_concurrent_per_user},
        {"Timeout", provider_model.receive_timeout_ms, "#{effective.receive_timeout_ms} ms"}
      ]
      |> Enum.map_join(" · ", fn {label, override, inherited} ->
        "#{label} #{limit_text(inherited)}#{if override, do: " (" <> gettext("own") <> ")", else: ""}"
      end)

    # El tope diario se pinta con su consumo del día, porque es el único límite
    # que el operador necesita ver "en vivo". Sin tope no se agrega nada.
    if daily_capped?(provider_model) do
      rate_limits <> " · " <> gettext("Daily") <> " " <> daily_cap_label(provider_model)
    else
      rate_limits
    end
  end

  # Unidad del tope en el form abierto: decide qué input se pinta (millones de
  # tokens o dólares). Se lee del changeset para que el select reaccione antes
  # de guardar.
  defp daily_unit(form), do: Ecto.Changeset.get_field(form.source, :daily_limit_unit)

  # Consumo de hoy de la oferta que se está editando: una lectura por apertura
  # del form, y sólo si la oferta tiene tope.
  defp daily_usage_label(provider_model) do
    if daily_capped?(provider_model), do: daily_cap_label(provider_model), else: nil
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

  ## Service tier -----------------------------------------------------------

  # A new Fireworks offer asks for `priority` out of the box: its per-model
  # premium is usually cheaper than a failed request. Every other provider
  # starts on Standard — nothing is sent until the operator picks a tier.
  # A paid tier is never the default of a new offer: `ServiceTiers.default_for/1`
  # returns Standard ("") for every provider, so `priority` on Fireworks has to
  # be picked on purpose.
  defp new_offer_tier(%{key: key}), do: ServiceTiers.default_for(key)
  defp new_offer_tier(_provider), do: ""

  # Standard first, then the provider's tiers. A stored value this provider no
  # longer offers stays selectable, so saving the form never drops it silently.
  defp service_tier_options(provider, current) do
    offered = ServiceTiers.values_for(provider.key)

    extra = if current in [nil, ""] or current in offered, do: [], else: [current]

    [{gettext("Standard (default)"), ""}] ++ Enum.map(offered ++ extra, &{tier_label(&1), &1})
  end

  defp tier_label("default"), do: gettext("Default (pinned)")
  defp tier_label("priority"), do: "Priority"
  defp tier_label("spot"), do: "Spot"
  defp tier_label("flex"), do: "Flex"
  defp tier_label("ultrafast"), do: "Ultra-fast"

  defp tier_label(other),
    do: gettext("%{tier} (not offered by this provider)", tier: other)

  # What each choice promises, shown under the select. It tracks the chosen
  # value on every change, before saving.
  defp service_tier_hint(""),
    do: gettext("The provider's regular capacity and pricing: no service tier is sent.")

  defp service_tier_hint("default"),
    do:
      gettext(
        "Pins the standard tier: for open-weight models this keeps the pricier priority endpoints out of the pool."
      )

  defp service_tier_hint("flex"),
    do:
      gettext(
        "Lower price, lower processing priority: responses are slower and a busy tier fails the request instead of moving to a pricier one."
      )

  defp service_tier_hint("priority"),
    do:
      gettext(
        "Served ahead of Standard traffic and less likely to be shed under load. Costs more."
      )

  defp service_tier_hint("spot"),
    do:
      gettext(
        "Half the Standard price, best effort: under load the request can fail (429/503) and nothing falls back to Standard on its own. Requires a Tier 3+ or Enterprise Fireworks account."
      )

  defp service_tier_hint("ultrafast"),
    do:
      gettext(
        "The fastest and most expensive tier: falls back to priority, then default endpoints."
      )

  defp service_tier_hint(_other), do: nil

  # The cheaper paths that are NOT a service tier, so nobody looks for them in
  # the select.
  defp service_tier_note(%{key: "fireworks-ai"}),
    do:
      gettext(
        "Fireworks Flex is not a service tier: choose a Flex model ID (accounts/fireworks/routers/glm-5p3-flex) in the upstream model field instead."
      )

  defp service_tier_note(%{key: "openrouter"}),
    do:
      gettext(
        "The :floor and :nitro model variants also opt into flex and priority endpoints; they belong in the upstream model ID."
      )

  defp service_tier_note(_provider), do: nil

  defp mask(key), do: ProviderKeysSection.mask_key(key.api_key_encrypted)

  ## Render ----------------------------------------------------------------

  @doc """
  The offers of one provider: the create/edit modal, the delete confirmation
  and the list.

  It renders inside the Models tab of the detail page: the same data under the
  alias, with the type, status, key pool, pricing and limits on one row. The
  ids and the events are the section contract (`ProviderDetailLive` dispatches
  them here).
  """
  attr :provider, :any, required: true
  attr :list, :list, required: true
  attr :api_keys, :list, required: true
  attr :form, :any, default: nil
  attr :editing_id, :any, default: nil
  attr :key_ids, :list, default: []
  attr :discovered, :list, default: nil
  attr :discovery_status, :any, default: nil
  attr :market_loading, :boolean, default: false
  attr :delete_target, :any, default: nil
  attr :pm_tab, :string, default: "model"
  attr :daily_usage, :string, default: nil

  def models_section(assigns) do
    ~H"""
    <div class="space-y-4" id={"provider-models-section-#{@provider.id}"}>
      <%!-- Create / edit offer. It floats in a modal above the tab: the form
           is far too tall to sit inline. --%>
      <.modal
        :if={@form}
        id="provider-model-modal"
        title={if @editing_id == :new, do: gettext("New model"), else: gettext("Edit model")}
        on_close="pm_cancel"
        max_w="max-w-3xl"
        steps={pm_tabs()}
        current_step={@pm_tab}
        step_click="pm_tab"
      >
        <.form
          for={@form}
          id="provider-model-form"
          phx-change="pm_changed"
          phx-submit="pm_save"
        >
          <%!-- Tab panes stay MOUNTED (hidden with CSS, never :if): the form's
               phx-change serializes every field on each keystroke, and a pane
               that unmounted would drop its values from the next changeset. --%>
          <div id="pm-pane-model" class={["space-y-4", @pm_tab != "model" && "hidden"]}>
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
                  :if={@discovered not in [nil, []]}
                  name="model"
                  value={@form[:upstream_model].value}
                  type="select"
                  label={gettext("Provider models")}
                  options={@discovered}
                  prompt={gettext("— Select a model —")}
                  id="pm-model-picker"
                  hint={gettext("Listed live with the default API key.")}
                  phx-change="pm_pick_discovered"
                />
                <div class="flex flex-wrap items-center gap-2 -mt-1 mb-2">
                  <button
                    type="button"
                    phx-click="pm_discover"
                    disabled={@discovery_status == :loading}
                    class="btn btn-ghost btn-xs"
                    id="discover-provider-models-btn"
                  >
                    <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
                    {gettext("Refresh")}
                  </button>
                  <span :if={@discovery_status == :loading} class="text-[11px] text-base-content/50">
                    {gettext("Listing…")}
                  </span>
                  <span :if={@discovery_status == :error} class="text-[11px] text-error">
                    {gettext("Discovery failed.")}
                  </span>
                  <span
                    :if={match?({:ok, _}, @discovery_status)}
                    class="text-[11px] text-base-content/50"
                  >
                    {elem(@discovery_status, 1)} {gettext("found")}
                  </span>
                  <span :if={@discovery_status == :no_key} class="text-[11px] text-base-content/50">
                    {gettext("This provider has no API keys yet.")}
                  </span>
                </div>
                <.input
                  field={@form[:upstream_model]}
                  type="text"
                  label={gettext("Upstream model")}
                  placeholder="openai/gpt-5-mini"
                  hint={gettext("The exact id this provider expects in the request body.")}
                />
                <.input
                  field={@form[:display_name]}
                  type="text"
                  label={gettext("Display name (optional)")}
                  placeholder={gettext("How the dashboard shows it")}
                />
                <.input field={@form[:enabled]} type="checkbox" label={gettext("Enabled")} />
              </div>
            </div>
          </div>

          <div id="pm-pane-keys" class={["space-y-4", @pm_tab != "keys" && "hidden"]}>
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
                :if={@key_ids == []}
                id="pm-zero-keys-alert"
                class="alert alert-warning py-2 text-xs mb-2"
              >
                <.icon name="hero-exclamation-triangle" class="w-4 h-4" />
                <span>{gettext("0 keys: this model will be saved disabled.")}</span>
              </div>
              <ol id="pm-key-pool" class="space-y-1 mb-2">
                <li
                  :for={{key_id, index} <- Enum.with_index(@key_ids)}
                  id={"pm-key-row-#{key_id}"}
                  class="flex items-center gap-2 text-sm"
                >
                  <span class="badge badge-ghost badge-sm w-6 justify-center">{index + 1}</span>
                  <span class="flex-1 truncate">{key_name(@api_keys, key_id)}</span>
                  <button
                    type="button"
                    phx-click="pm_move_key"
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
                    phx-click="pm_move_key"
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
                    phx-click="pm_remove_key"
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
                  :for={key <- addable_keys(@api_keys, @key_ids)}
                  type="button"
                  phx-click="pm_add_key"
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
              </p>
            </div>
          </div>

          <div id="pm-pane-pricing" class={[@pm_tab != "pricing" && "hidden"]}>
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
                  :if={@form[:model_type].value != "rerank"}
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
              phx-click="pm_market_price"
              class="btn btn-ghost btn-xs mt-2"
              id="lookup-pm-market-price"
              disabled={@market_loading}
            >
              <.icon name="hero-arrow-trending-up" class="w-3.5 h-3.5" />
              {if @market_loading,
                do: gettext("Looking up…"),
                else: gettext("Lookup market price")}
            </button>
          </div>

          <div id="pm-pane-limits" class={[@pm_tab != "limits" && "hidden"]}>
            <p class="text-xs text-base-content/50 mb-3">
              {gettext("Empty inherits the provider's value (shown as the placeholder).")}
            </p>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
              <.input
                field={@form[:max_rpm]}
                type="number"
                label={gettext("Max RPM")}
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
                label={gettext("Timeout (ms)")}
                placeholder={
                  inherited_placeholder(
                    @provider.receive_timeout_ms || ProviderLimits.default_receive_timeout_ms()
                  )
                }
              />
              <.input
                field={@form[:first_token_timeout_ms]}
                type="number"
                label={gettext("First token timeout (ms)")}
                placeholder={
                  inherited_placeholder(
                    @provider.first_token_timeout_ms ||
                      ProviderLimits.default_first_token_timeout_ms()
                  )
                }
              />
            </div>

            <div class="mt-5 rounded-box border border-base-300/70 p-3">
              <.input
                field={@form[:best_effort_tier]}
                type="checkbox"
                label={gettext("Best-effort tier (flex/spot)")}
                id="pm-best-effort-tier"
                hint={
                  gettext(
                    "A 429/5xx from this offer skips only this offer for a cooldown; it never counts against the key's breaker."
                  )
                }
              />
            </div>

            <div class="mt-5 rounded-box border border-base-300/70 p-3">
              <p class="text-xs font-semibold uppercase tracking-wide text-base-content/50">
                {gettext("Daily cap of this offer")}
              </p>
              <p class="text-xs text-base-content/50 mt-1 mb-3">
                {gettext(
                  "Every route mounting this offer shares this budget (tokens or dollars, UTC day). It reopens by itself at 00:00 UTC — nothing gets disabled."
                )}
              </p>

              <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
                <.input
                  field={@form[:daily_limit_unit]}
                  type="select"
                  label={gettext("Daily cap")}
                  id="pm-daily-limit-unit"
                  options={[
                    {gettext("No cap"), ""},
                    {gettext("Tokens"), "tokens"},
                    {gettext("USD"), "usd"}
                  ]}
                />

                <.input
                  :if={daily_unit(@form) == "tokens"}
                  field={@form[:daily_limit_millions]}
                  type="number"
                  step="any"
                  min="0.000001"
                  label={gettext("Tokens per day (millions)")}
                  id="pm-daily-limit-millions"
                  placeholder="5"
                  hint={gettext("5 = 5 000 000 tokens · 0.28 = 280 000")}
                />

                <.input
                  :if={daily_unit(@form) == "usd"}
                  field={@form[:daily_limit_amount]}
                  type="number"
                  step="0.01"
                  min="0"
                  label={gettext("USD per day")}
                  id="pm-daily-limit-usd"
                  placeholder="3.50"
                />
              </div>

              <p
                :if={@daily_usage}
                id="pm-daily-usage"
                class="mt-3 text-xs tabular-nums text-base-content/60"
              >
                {gettext("Today:")} {@daily_usage}
              </p>

              <%!-- Reinicia la ventana que mide el tope, NO el histórico: los
                   logs quedan y se siguen pudiendo auditar. Sirve cuando el
                   operador quiere dar aire a la oferta sin subirle el cap. --%>
              <button
                :if={daily_capped?(@form.data)}
                type="button"
                id="pm-reset-daily-counter"
                phx-click="pm_reset_daily_counter"
                data-confirm={
                  gettext(
                    "Start counting from now? The logs stay; only the counter that the cap measures restarts."
                  )
                }
                class="btn btn-xs btn-ghost mt-3"
              >
                {gettext("Reset counter")}
              </button>
            </div>
          </div>

          <div id="pm-pane-payload" class={[@pm_tab != "payload" && "hidden"]}>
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
              <%!-- Only providers that sell more than one tier (see
                   `ServiceTiers`). The select owns `extra_body["service_tier"]`
                   and the JSON field above shows every other override. --%>
              <div :if={ServiceTiers.tiered?(@provider.key)} id="pm-service-tier">
                <.input
                  field={@form[:service_tier]}
                  type="select"
                  label={gettext("Service tier")}
                  options={service_tier_options(@provider, @form[:service_tier].value)}
                  hint={service_tier_hint(@form[:service_tier].value)}
                />
                <p :if={note = service_tier_note(@provider)} class="text-xs text-base-content/50 mt-1">
                  {note}
                </p>
              </div>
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
            <button type="button" phx-click="pm_cancel" class="btn btn-ghost btn-sm">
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
        on_close="pm_cancel_delete"
        title={gettext("Delete model")}
        target_label={@delete_target.upstream_model}
        target_span_id="delete-provider-model-target"
        confirm_event="pm_delete"
        confirm_value={@delete_target.id}
        confirm_button_id="confirm-delete-provider-model"
        cancel_button_id="cancel-delete-provider-model"
        warning_title={gettext("This action cannot be undone.")}
        warning_intro={gettext("The offer and its key links are deleted.")}
      />

      <div
        class="card bg-base-100 border border-base-300 shadow-sm overflow-x-auto"
        id={"provider-models-panel-#{@provider.id}"}
      >
        <.empty_state
          :if={@list == []}
          id="provider-models-empty"
          icon="hero-cpu-chip"
          title={gettext("This provider offers no models yet.")}
        />
        <ul :if={@list != []} id="provider-models" class="divide-y divide-base-200">
          <li
            :for={pm <- @list}
            id={"provider-model-#{pm.id}"}
            class="flex flex-wrap items-start gap-2 px-3 py-2.5"
          >
            <div class="min-w-0 flex-1 space-y-1">
              <div class="flex flex-wrap items-center gap-1.5">
                <p class="truncate font-mono text-sm font-medium">{pm.upstream_model}</p>
                <span class="badge badge-sm badge-ghost">{model_type_label(pm.model_type)}</span>
                <span
                  class={["badge badge-sm", status_class(pm)]}
                  id={"provider-model-status-#{pm.id}"}
                >
                  {status_label(pm)}
                </span>
              </div>
              <p :if={pm.display_name} class="text-xs text-base-content/50">{pm.display_name}</p>
              <p
                class="text-[11px] leading-snug text-base-content/60 font-mono"
                id={"provider-model-keys-#{pm.id}"}
              >
                {key_pool_label(pm)}
              </p>
              <p class="text-[11px] leading-snug text-base-content/60">
                <span id={"provider-model-pricing-#{pm.id}"}>{pricing_label(pm)}</span>
                · <span id={"provider-model-limits-#{pm.id}"}>{limits_label(@provider, pm)}</span>
              </p>
            </div>

            <div class="flex shrink-0 items-center gap-1">
              <.model_actions pm={pm} />
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :pm, :any, required: true

  # Row actions of one offer.
  defp model_actions(assigns) do
    ~H"""
    <button
      phx-click="pm_toggle"
      phx-value-id={@pm.id}
      class="btn btn-xs btn-ghost"
      id={"toggle-pm-#{@pm.id}"}
      title={if @pm.enabled, do: gettext("Disable"), else: gettext("Enable")}
      aria-label={if @pm.enabled, do: gettext("Disable"), else: gettext("Enable")}
    >
      <.icon
        name={if @pm.enabled, do: "hero-pause", else: "hero-play"}
        class="w-3.5 h-3.5"
      />
    </button>
    <button
      phx-click="pm_edit"
      phx-value-id={@pm.id}
      class="btn btn-xs btn-ghost"
      id={"edit-pm-#{@pm.id}"}
      title={gettext("Edit")}
      aria-label={gettext("Edit")}
    >
      <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
    </button>
    <button
      phx-click="pm_confirm_delete"
      phx-value-id={@pm.id}
      class="btn btn-xs btn-ghost text-error"
      id={"delete-pm-#{@pm.id}"}
      title={gettext("Delete")}
      aria-label={gettext("Delete")}
    >
      <.icon name="hero-trash" class="w-3.5 h-3.5" />
    </button>
    """
  end
end
