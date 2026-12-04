defmodule TokengateWeb.ProvidersLive do
  @moduledoc """
  Admin CRUD for providers — the operator's catalog table.

  The table is an index, not a control panel: one row per provider with its
  identity (logo, name, catalog key), status, key counters, model count and the
  live health of its keys (in-flight + open breakers). Everything that
  configures the provider lives in its detail page (`/catalog/providers/:id`),
  which the name opens: General (identity, limits and per-service paths), API
  Keys, Models and Health are tabs there, served by
  `TokengateWeb.ProviderDetailLive`.

  The list carries no configuration state of its own. A legacy link to
  `?provider=<id>&tab=<general|keys|models>` is redirected to the matching
  detail tab, so old bookmarks land on real tabs instead of a dead panel.
  Activating a catalog provider navigates to its keys tab with the alta modal
  already open (`?new=1`).

  Deleting a provider that still serves routes is blocked with a friendly
  Spanish flash message; the "is it in use" check runs in the context, inside
  the delete transaction and under the provider's row lock.
  """

  use TokengateWeb, :live_view

  require Logger

  import Ecto.Query, only: [from: 2]
  import TokengateWeb.AdminComponents
  alias Tokengate.Providers
  alias Tokengate.Providers.{Catalog, Provider, ProviderApiKey, ProviderLimits, ProviderModel}

  alias Tokengate.Repo

  # Providers pinned to the TOP of the add-provider picker, in this order.
  # Pure UI curation — routing, pricing and capabilities don't read this.
  # Everything else stays alphabetical by name.
  @recommended_provider_keys ~w(openrouter rightnow fireworks-ai nan)

  # Baseline counters for a provider with no API keys yet: the batched
  # aggregation starts from this shape, so the template never sees a missing key.
  @no_keys %{ids: [], keys: 0, active: 0, errored: 0}

  # The fields the wizard's last step owns — what `save_error_step/2` uses to
  # decide whether a rejected Save sends the operator back to identity.
  @provider_limit_fields ~w(max_rpm max_concurrent max_concurrent_per_user receive_timeout_ms)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Tokengate.PubSub, Tokengate.Logs.Inflight.topic())
    end

    socket =
      socket
      |> assign(:page_title, gettext("Providers") <> " · Tokengate")
      |> assign(:form, nil)
      |> assign(:editing_provider_id, nil)
      |> assign(:catalog_modal_open, false)
      |> assign(:catalog_query, "")
      |> assign(:provider_step, "pick")
      |> assign(:provider_steps, provider_steps(:new))
      |> assign(:provider_step_error, nil)
      |> assign(:editing_provider_builtin?, false)
      |> assign(:is_admin, user && user.global_role == "admin")
      |> assign(:credential_inflight, %{})
      |> assign(:search_query, "")
      |> assign(:filter_status, "all")
      |> assign(:sort_field, nil)
      |> assign(:sort_direction, :asc)
      |> assign(:delete_target, nil)
      |> assign(:all_providers, [])
      |> stream_configure(:providers, dom_id: &"providers-#{&1.id}")
      |> require_admin_hook()
      |> load_providers()

    {:ok, socket}
  end

  # Defense-in-depth: the router already gates this LiveView behind
  # live_session :admin, but a malicious client could fire events directly
  # over the WebSocket. Halt every event for non-admins.
  defp require_admin_hook(socket) do
    attach_hook(socket, :require_admin, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:is_admin] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("Not authorized."))}
      end
    end)
  end

  ## Legacy URLs ------------------------------------------------------------

  # The drawer used to be a view of the URL (`?provider=<id>&tab=<...>`). Those
  # links survive in bookmarks and in old alerts, so they land on the matching
  # detail tab instead of silently showing the list. `new=1` is the catalog
  # activation flow and belongs to the keys tab. An id that is not even a UUID
  # simply goes back to the list.
  @impl true
  def handle_params(%{"provider" => provider_id} = params, _uri, socket) do
    case Ecto.UUID.cast(provider_id) do
      {:ok, uuid} ->
        tab = legacy_tab(params["tab"])
        query = if tab == "/keys" and params["new"] == "1", do: "?new=1", else: ""

        {:noreply, push_navigate(socket, to: "/catalog/providers/#{uuid}#{tab}#{query}")}

      :error ->
        {:noreply, push_navigate(socket, to: "/catalog/providers")}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp legacy_tab("keys"), do: "/keys"
  defp legacy_tab("models"), do: "/models"
  defp legacy_tab("salud"), do: "/salud"
  defp legacy_tab(_tab), do: ""

  ## Data loading ---------------------------------------------------------

  # El motivo de "no soportado" es un msgid de datos que sale del contexto
  # (`Catalog`): `nil` cuando el proveedor sí se puede usar, así que no puede
  # pasar directo a `translate/1`.
  defp translate_reason(nil), do: nil
  defp translate_reason(reason), do: TokengateWeb.Gettext.translate(reason)

  defp load_providers(socket) do
    # Every provider in one query. The per-row numbers (keys, models, breaker,
    # in-flight) come from the batched lookups below — never from a query
    # inside the template loop. Builtin primero, custom al final (`false`
    # ordena antes que `true` en Postgres) y, dentro de cada grupo, por nombre.
    providers =
      from(p in Provider,
        order_by: [asc: p.source == "custom", asc: p.name]
      )
      |> Repo.all()

    # One sweep over every API key: the per-provider counters and the live
    # breaker/in-flight lookups all read from this map. Keyed by the key id,
    # which is what the breaker registry and the in-flight table know.
    key_stats =
      from(k in ProviderApiKey, select: {k.provider_id, k.id, k.status})
      |> Repo.all()
      |> Enum.reduce(%{}, fn {provider_id, key_id, status}, acc ->
        entry = Map.get(acc, provider_id, @no_keys)

        entry = %{
          ids: [key_id | entry.ids],
          keys: entry.keys + 1,
          active: entry.active + if(status == "active", do: 1, else: 0),
          errored: entry.errored + if(status == "error", do: 1, else: 0)
        }

        Map.put(acc, provider_id, entry)
      end)

    # Only providers in use: those with at least one API key. Seeded builtins
    # without keys stay invisible until a key attaches to them — the "Add
    # provider" picker is the way in.
    providers =
      Enum.filter(providers, fn provider ->
        key_stats(provider.id, key_stats).keys > 0 or provider.source == "custom"
      end)

    # One offer row per provider model, so a single grouped query answers the
    # count for every provider at once.
    provider_model_counts =
      from(pm in ProviderModel,
        group_by: pm.provider_id,
        select: {pm.provider_id, count(pm.id)}
      )
      |> Repo.all()
      |> Map.new()

    # Circuit breaker state for every API key in one Registry sweep
    # (instead of one lookup + GenServer call per key). Unknown keys simply
    # don't appear — the template must default to :closed.
    breaker_statuses =
      Tokengate.Routing.CircuitBreakerManager.status_all()
      |> then(fn all ->
        for {_provider_id, stats} <- key_stats,
            id <- stats.ids,
            into: %{},
            do: {id, Map.get(all, id, :closed)}
      end)

    socket
    |> assign(:all_providers, providers)
    |> assign(:key_stats, key_stats)
    |> assign(:provider_model_counts, provider_model_counts)
    |> assign(:breaker_statuses, breaker_statuses)
    |> assign_inflight()
    |> stream_providers()
    |> load_catalog()
  end

  @provider_sort_fields %{
    "name" => :name,
    "status" => :status,
    "keys" => :keys,
    "models" => :models
  }

  defp stream_providers(socket) do
    providers =
      socket.assigns.all_providers
      |> filter_providers_by_status(socket.assigns.filter_status, socket.assigns)
      |> filter_providers_by_query(socket.assigns.search_query)
      |> sort_providers(socket.assigns.sort_field, socket.assigns.sort_direction, socket.assigns)

    socket
    |> stream(:providers, providers, reset: true)
    |> assign(:providers_empty?, providers == [])
  end

  defp filter_providers_by_status(providers, "all", _assigns), do: providers

  defp filter_providers_by_status(providers, "active", _assigns) do
    Enum.filter(providers, &(&1.status == "active"))
  end

  defp filter_providers_by_status(providers, "disabled", _assigns) do
    Enum.filter(providers, &(&1.status != "active"))
  end

  defp filter_providers_by_status(providers, "alerts", assigns) do
    Enum.filter(providers, &provider_has_alert?(&1, assigns))
  end

  defp filter_providers_by_status(providers, _other, _assigns), do: providers

  defp provider_has_alert?(provider, assigns) do
    stats = key_stats(provider.id, assigns.key_stats)

    health =
      provider_health(
        provider.id,
        assigns.key_stats,
        assigns.breaker_statuses,
        assigns.credential_inflight
      )

    stats.errored > 0 or health.open > 0
  end

  defp filter_providers_by_query(providers, query) do
    needle = query |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      providers
    else
      Enum.filter(providers, fn p ->
        String.contains?(String.downcase(p.name || ""), needle) or
          String.contains?(String.downcase(p.key || ""), needle) or
          String.contains?(String.downcase(p.base_url || ""), needle)
      end)
    end
  end

  defp sort_providers(providers, nil, _direction, _assigns), do: providers

  defp sort_providers(providers, field, direction, assigns) do
    Enum.sort_by(
      providers,
      fn p -> {provider_sort_value(p, field, assigns), String.downcase(p.name || "")} end,
      fn {val_a, name_a}, {val_b, name_b} ->
        cond do
          val_a == val_b -> name_a <= name_b
          direction == :asc -> val_a < val_b
          true -> val_a > val_b
        end
      end
    )
  end

  defp provider_sort_value(p, :name, _assigns), do: String.downcase(p.name || "")
  defp provider_sort_value(p, :status, _assigns), do: p.status || ""

  defp provider_sort_value(p, :keys, assigns),
    do: key_stats(p.id, assigns.key_stats).keys

  defp provider_sort_value(p, :models, assigns),
    do: model_count(p.id, assigns.provider_model_counts)

  # Catalog rows for the add-provider modal: the models.dev mirror decorated
  # with the live state (already activated = has an API key). Rows the
  # gateway cannot serve (no base URL, templated URL, no OpenAI-compatible
  # dialect) never enter the picker — they could not be activated anyway.
  # Capabilities stay OUT of the picker and of the cards: they are code
  # configuration, not something the operator sets here.
  defp load_catalog(socket) do
    activated_keys =
      from(p in Provider,
        join: k in assoc(p, :api_keys),
        where: not is_nil(p.key),
        distinct: true,
        select: p.key
      )
      |> Repo.all()
      |> MapSet.new()

    entries =
      Providers.list_catalog_providers()
      |> Enum.filter(&Catalog.supported?/1)
      |> Enum.map(fn row ->
        %{
          key: row.key,
          name: row.name,
          base_url: Catalog.base_url(row),
          doc_url: row.doc_url,
          logo_url: row.logo_url,
          status: row.status,
          reason: translate_reason(Catalog.unsupported_reason(row)),
          activated?: MapSet.member?(activated_keys, row.key),
          recommended?: row.key in @recommended_provider_keys
        }
      end)
      |> Enum.sort_by(fn entry ->
        {recommended_rank(entry.key), entry.name || entry.key}
      end)

    socket
    |> assign(:catalog_entries, entries)
    |> assign(:catalog_total, length(entries))
    |> assign(:catalog_results, entries)
  end

  # Sort rank: recommended keys keep their pinned order (0, 1, 2…); everything
  # else ranks after them and falls back to the name ordering.
  defp recommended_rank(key) do
    case Enum.find_index(@recommended_provider_keys, &(&1 == key)) do
      nil -> length(@recommended_provider_keys)
      index -> index
    end
  end

  @inflight_refresh_ms 250

  # Live in-flight counts per credential (open upstream connections), coalesced
  # across rapid `:inflight_started`/`:inflight_done` bursts without a DB hit.
  defp assign_inflight(socket) do
    credential_counts =
      Tokengate.Logs.Inflight.count_by_credential()
      |> Map.new(fn %{credential_id: id, count: n} -> {id, n} end)

    assign(socket, :credential_inflight, credential_counts)
  end

  defp schedule_inflight_refresh(socket) do
    if socket.assigns[:inflight_scheduled] do
      socket
    else
      Process.send_after(self(), :refresh_inflight, @inflight_refresh_ms)
      assign(socket, :inflight_scheduled, true)
    end
  end

  ## Live in-flight refresh -------------------------------------------------

  @impl true
  def handle_info({:inflight_started, _entry}, socket) do
    {:noreply, schedule_inflight_refresh(socket)}
  end

  def handle_info({:inflight_done, _id}, socket) do
    {:noreply, schedule_inflight_refresh(socket)}
  end

  def handle_info(:refresh_inflight, socket) do
    {:noreply,
     socket
     |> assign(:inflight_scheduled, false)
     |> assign_inflight()
     |> stream_providers()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  ## Events — provider CRUD ------------------------------------------------

  @impl true
  # Adds a custom provider: no catalog entry exists for it, so the wizard asks
  # for the base URL, its capabilities and its limits. Dialect and paths stay
  # code: dialect defaults to openai, paths are the per-capability overrides
  # (the "capacidades" modal on the card).
  #
  # "Custom provider" is step 1 → 2 of the same modal: the wizard stays open and
  # keeps what was typed if the operator walks back to the picker and returns.
  def handle_event("new_custom_provider", _params, socket) do
    {:noreply,
     socket
     |> ensure_provider_draft()
     |> assign(:catalog_modal_open, true)
     |> assign(:provider_steps, provider_steps(:new))
     |> assign(:provider_step, "identity")
     |> assign(:provider_step_error, nil)}
  end

  # Opens the add-provider wizard on its pick step — the "Agregar proveedor"
  # entry point (the old dropdown could not scale to a few hundred providers).
  # Abre en limpio: el wizard no arrastra el formulario de la vez anterior.
  def handle_event("open_catalog_modal", _params, socket) do
    {:noreply,
     socket
     |> close_provider_wizard()
     |> assign(:catalog_modal_open, true)
     |> filter_catalog("")}
  end

  # Escape / click-away / ✕ of the wizard's pick step and its own close button
  # land here; they close the whole wizard, not just one step.
  def handle_event("close_catalog_modal", _params, socket) do
    {:noreply, close_provider_wizard(socket)}
  end

  # Search over name and models.dev id. In memory: the mirror is a few hundred
  # rows, so every keystroke is instant and costs no query.
  def handle_event("search_catalog", params, socket) do
    {:noreply, filter_catalog(socket, params["query"] || "")}
  end

  # Attaching an API key IS what activates a catalog provider, and keys live in
  # the detail page's API Keys tab: navigate there with the alta modal already
  # open. A navigate (not a patch) because the configuration is a page of its
  # own now. Builtin rows are materialized at boot, so the row exists before its
  # first key.
  def handle_event("activate_catalog_provider", %{"key" => key}, socket) do
    entry = Enum.find(socket.assigns.catalog_entries, &(&1.key == key))

    cond do
      is_nil(entry) ->
        {:noreply, put_flash(socket, :error, gettext("Unknown provider."))}

      true ->
        case Repo.get_by(Provider, key: key) do
          nil ->
            {:noreply,
             put_flash(
               socket,
               :error,
               gettext("%{name} is not materialized yet. Try again.", name: entry.name)
             )}

          provider ->
            {:noreply, push_navigate(socket, to: "/catalog/providers/#{provider.id}/keys?new=1")}
        end
    end
  end

  def handle_event("cancel_form", _params, socket) do
    {:noreply, close_provider_wizard(socket)}
  end

  ## Events — provider row ---------------------------------------------------

  # The name of a provider in the table opens its detail page.
  def handle_event("open_provider", %{"id" => provider_id}, socket) do
    case fetch_provider(provider_id) do
      {:ok, provider} ->
        {:noreply, push_navigate(socket, to: ~p"/catalog/providers/#{provider.id}")}

      :error ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("The provider no longer exists."))
         |> load_providers()}
    end
  end

  def handle_event("save_provider", %{"provider" => provider_params}, socket) do
    save_provider(
      socket,
      socket.assigns.editing_provider_id,
      normalize_capabilities(provider_params)
    )
  end

  # Wizard navigation. The buttons live in the modal footer (outside the form),
  # so "Next" carries no payload: the draft changeset kept by `provider_draft`
  # is what gets validated. Nothing is persisted until Save on the last step.
  def handle_event("provider_next", _params, socket) do
    case socket.assigns.provider_step do
      "identity" -> {:noreply, provider_next_identity(socket)}
      _step -> {:noreply, socket}
    end
  end

  # Back never resets the form: the steps share one changeset, so the values
  # typed on a later step are still there when the operator returns.
  def handle_event("provider_back", _params, socket) do
    {:noreply,
     socket
     |> assign(:provider_step, previous_provider_step(socket.assigns))
     |> assign(:provider_step_error, nil)}
  end

  # Clicking a step crumb jumps to that step (tab-style). Save validates the whole
  # changeset, so navigating freely between steps is safe. A crumb that lands on a
  # form step before any changeset exists (the pick step) starts the custom draft:
  # without it the step renders an empty modal with a dead Next.
  def handle_event("goto_provider_step", %{"step" => step}, socket) do
    if step in Enum.map(socket.assigns.provider_steps, fn {key, _} -> key end) do
      {:noreply,
       socket
       |> ensure_provider_draft()
       |> assign(:provider_step, step)
       |> assign(:provider_step_error, nil)}
    else
      {:noreply, socket}
    end
  end

  # Keeps the typed values on the server between steps. Every step of the form
  # is rendered (the inactive one hidden), so the payload carries the whole
  # provider, not just the visible inputs.
  def handle_event("provider_draft", %{"provider" => params}, socket) do
    case socket.assigns.form do
      %Phoenix.HTML.Form{source: %Ecto.Changeset{} = current} ->
        changeset =
          current.data
          |> Providers.change_provider(normalize_capabilities(params))
          |> keep_action(current.action)

        {:noreply, assign(socket, :form, to_form(changeset, as: :provider))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("provider_draft", _params, socket), do: {:noreply, socket}

  def handle_event("search_providers", %{"q" => query}, socket) do
    {:noreply,
     socket
     |> assign(:search_query, query)
     |> stream_providers()}
  end

  def handle_event("search_providers", %{"value" => query}, socket) do
    {:noreply,
     socket
     |> assign(:search_query, query)
     |> stream_providers()}
  end

  def handle_event("filter_provider_status", %{"status" => status}, socket)
      when status in ~w(all active disabled alerts) do
    {:noreply,
     socket
     |> assign(:filter_status, status)
     |> stream_providers()}
  end

  def handle_event("sort_providers", %{"field" => field}, socket) do
    case Map.fetch(@provider_sort_fields, field) do
      {:ok, sort_atom} ->
        {sort_field, sort_direction} =
          if socket.assigns.sort_field == sort_atom do
            {sort_atom, if(socket.assigns.sort_direction == :asc, do: :desc, else: :asc)}
          else
            default_dir = if sort_atom in [:keys, :models], do: :desc, else: :asc
            {sort_atom, default_dir}
          end

        {:noreply,
         socket
         |> assign(:sort_field, sort_field)
         |> assign(:sort_direction, sort_direction)
         |> stream_providers()}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("confirm_delete", %{"id" => provider_id}, socket) do
    case fetch_provider(provider_id) do
      :error ->
        {:noreply, provider_gone(socket)}

      {:ok, %Provider{source: "builtin"}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "Catalog providers cannot be deleted — deactivate it to take it out of the routing (it is recreated on boot)."
           )
         )}

      {:ok, provider} ->
        {:noreply, assign(socket, :delete_target, provider)}
    end
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, assign(socket, :delete_target, nil)}
  end

  def handle_event("delete_provider", %{"id" => provider_id}, socket) do
    socket = assign(socket, :delete_target, nil)

    case fetch_provider(provider_id) do
      :error ->
        {:noreply, provider_gone(socket)}

      {:ok, %Provider{source: "builtin"}} ->
        # Builtins come from the compile-time catalog: deleting them would
        # lose their API keys, and the boot sync would re-insert the row
        # anyway. Disable instead.
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "Catalog providers cannot be deleted — deactivate it to take it out of the routing (it is recreated on boot)."
           )
         )}

      {:ok, provider} ->
        delete_provider(socket, provider)
    end
  end

  def handle_event("toggle_provider", %{"id" => provider_id}, socket) do
    case fetch_provider(provider_id) do
      :error ->
        {:noreply, provider_gone(socket)}

      {:ok, provider} ->
        new_status = if provider.status == "active", do: "disabled", else: "active"

        case Providers.update_provider(provider, %{status: new_status}) do
          {:ok, _} ->
            audit(socket, "provider.toggle_status", "provider", provider.id, %{
              "name" => provider.name,
              "status" => new_status
            })

            {:noreply,
             socket
             |> put_flash(
               :info,
               if(new_status == "active",
                 do: gettext("Provider activated."),
                 else: gettext("Provider deactivated.")
               )
             )
             |> load_providers()}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Could not update the provider."))}
        end
    end
  end

  # Any other event is not ours: the page stays alive instead of raising
  # FunctionClauseError on a forged or stale push.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## Private helpers — provider save --------------------------------------

  # The capabilities group submits a hidden empty sentinel so "uncheck
  # everything" reaches the server as an explicit empty list — the changeset
  # only understands capability names, so the sentinel is dropped here. An
  # empty set is legal: routing falls back to chat (effective_capabilities/1).
  # The binary clauses cover a client posting the field without the [] suffix
  # ("" normalizes to [], a bare value wraps into a one-element list).
  defp normalize_capabilities(%{"capabilities" => caps} = params) when is_list(caps) do
    Map.put(params, "capabilities", Enum.reject(caps, &(&1 == "")))
  end

  defp normalize_capabilities(%{"capabilities" => ""} = params) do
    normalize_capabilities(Map.put(params, "capabilities", []))
  end

  defp normalize_capabilities(%{"capabilities" => caps} = params) when is_binary(caps) do
    normalize_capabilities(Map.put(params, "capabilities", [caps]))
  end

  defp normalize_capabilities(params), do: params

  # Client-supplied ids are untrusted. A malformed one raises
  # `Ecto.Query.CastError` inside `Repo.get` and a well-formed-but-gone one
  # raises `Ecto.NoResultsError` inside `get_provider!/1`; either kills the
  # LiveView mid-request. Every handler that takes an id from the socket casts
  # first and treats "no row" as a flash, not an exception.
  defp fetch_provider(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Provider{} = provider <- Repo.get(Provider, uuid) do
      {:ok, provider}
    else
      _ -> :error
    end
  end

  # Drops the row from the table (it is gone) and says why the click did
  # nothing.
  defp provider_gone(socket) do
    socket
    |> put_flash(:error, gettext("The provider no longer exists."))
    |> load_providers()
  end

  # The "is it in use" answer is decided by the context INSIDE the delete
  # transaction and under the provider's row lock: the check cannot go stale
  # between the two statements, and a lane served by one of the provider's
  # credential pools counts too.
  defp delete_provider(socket, provider) do
    # Slow deletes surface as exceptions, not {:error, _}: a client-side
    # timeout raises DBConnection.ConnectionError; a server-side
    # statement_timeout or deadlock raises Postgrex.Error (query_canceled /
    # 40P01). Without this the LiveView crashes and the user sees nothing.
    try do
      case Providers.delete_provider_if_unused(provider) do
        {:ok, _} ->
          audit(socket, "provider.delete", "provider", provider.id, %{"name" => provider.name})

          {:noreply,
           socket
           |> put_flash(:info, gettext("Provider deleted."))
           |> load_providers()}

        {:error, :in_use} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Cannot delete: the provider is in use by one or more models.")
           )}

        {:error, :not_found} ->
          {:noreply,
           socket
           |> put_flash(:error, gettext("The provider no longer exists."))
           |> load_providers()}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Could not delete the provider."))}
      end
    rescue
      e in [DBConnection.ConnectionError, Postgrex.Error] ->
        Logger.warning("delete_provider/1 DB error for #{provider.id}: #{Exception.message(e)}")

        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "The delete failed in the database (timeout or lock). Try again; if it persists, contact an administrator."
           )
         )}
    end
  end

  # Capabilities for a custom come straight from the form (there is no catalog
  # entry to derive them from); builtins get them from `Catalog`.
  # A submit already in flight lands right after Cancel cleared the editing
  # id: no-op instead of a FunctionClauseError that would lose the form.
  defp save_provider(socket, nil, _provider_params), do: {:noreply, socket}

  defp save_provider(socket, :new, provider_params) do
    case Providers.create_provider(provider_params) do
      {:ok, provider} ->
        audit(socket, "provider.create", "provider", provider.id, %{
          "name" => provider.name,
          "key" => provider.key
        })

        {:noreply,
         socket
         |> put_flash(:info, gettext("Provider created."))
         |> assign(:form, nil)
         |> assign(:editing_provider_id, nil)
         |> load_providers()}

      {:error, changeset} ->
        {:noreply, reject_save(socket, changeset)}
    end
  end

  defp save_provider(socket, provider_id, _provider_params) when is_binary(provider_id) do
    # Editing lives in the detail page ("save_general"); this branch only
    # survives for a stale socket that still carries an edit id and is a
    # no-op — never a crash.
    {:noreply, socket}
  end

  # Catalog search: filters the in-memory mirror by name or models.dev id.
  defp filter_catalog(socket, query) do
    needle = query |> to_string() |> String.trim() |> String.downcase()

    results =
      if needle == "" do
        socket.assigns.catalog_entries
      else
        Enum.filter(socket.assigns.catalog_entries, fn entry ->
          String.contains?(String.downcase(entry.name), needle) or
            String.contains?(String.downcase(entry.key), needle)
        end)
      end

    socket
    |> assign(:catalog_query, query)
    |> assign(:catalog_results, results)
  end

  ## Private helpers — provider wizard -------------------------------------

  # Steps of the provider modal. The wizard is the alta only: editing happens in
  # the detail page, so there is no identity/limits edit entry here anymore.
  defp provider_steps(:new) do
    [
      {"pick", gettext("Provider")},
      {"identity", gettext("Identity")},
      {"limits", gettext("Limits")}
    ]
  end

  defp provider_modal_title(:new), do: gettext("New provider")
  defp provider_modal_title(nil), do: gettext("Add provider")

  defp first_step([{key, _label} | _rest]), do: key

  # Closing the modal drops every piece of wizard state: a half-typed provider
  # must not come back when the modal is reopened.
  defp close_provider_wizard(socket) do
    socket
    |> assign(:catalog_modal_open, false)
    |> assign(:form, nil)
    |> assign(:editing_provider_id, nil)
    |> assign(:editing_provider_builtin?, false)
    |> assign(:provider_steps, provider_steps(:new))
    |> assign(:provider_step, "pick")
    |> assign(:provider_step_error, nil)
  end

  # A form step without a changeset has nothing to render: jumping to Identity or
  # Limits from the pick step (or pressing "Custom provider") starts the custom
  # draft, which is the only provider that is typed by hand. An open draft is
  # never replaced — walking back to the picker and returning keeps what was typed.
  defp ensure_provider_draft(%{assigns: %{form: %Phoenix.HTML.Form{}}} = socket), do: socket

  defp ensure_provider_draft(socket) do
    changeset = Providers.change_provider(%Provider{source: "custom", dialect: "openai"})

    socket
    |> assign(:form, to_form(changeset, as: :provider))
    |> assign(:editing_provider_id, :new)
    |> assign(:editing_provider_builtin?, false)
  end

  # Step validation for identity: the provider must be nameable (name + a real
  # http(s) base URL) and serve at least one capability before the operator
  # moves on to the limits. A rejected Next shows the reason and stays put.
  defp provider_next_identity(%{assigns: %{form: nil}} = socket), do: socket

  defp provider_next_identity(socket) do
    changeset = socket.assigns.form.source
    name = blank_to_nil(Ecto.Changeset.get_field(changeset, :name))
    base_url = blank_to_nil(Ecto.Changeset.get_field(changeset, :base_url))
    capabilities = Ecto.Changeset.get_field(changeset, :capabilities) || []

    cond do
      is_nil(name) or is_nil(base_url) ->
        reject_identity_step(socket, changeset, gettext("Name and Base URL are required."))

      not valid_base_url?(base_url) ->
        reject_identity_step(
          socket,
          changeset,
          gettext("Base URL must be a valid http(s) URL.")
        )

      capabilities == [] ->
        reject_identity_step(
          socket,
          changeset,
          gettext("Pick at least one capability to continue.")
        )

      true ->
        socket
        |> assign(:provider_step_error, nil)
        |> assign(:provider_step, "limits")
    end
  end

  # `action: :validate` is what makes the per-field messages render under the
  # inputs; without it the changeset already has the errors but hides them.
  defp reject_identity_step(socket, changeset, message) do
    socket
    |> assign(:form, to_form(%{changeset | action: :validate}, as: :provider))
    |> assign(:provider_step_error, message)
  end

  # A rejected Save never leaves the operator on a step with nothing to fix: the
  # limits fields live on the last step and the rest (name, base URL,
  # capabilities) on identity, so the modal moves to the step that owns the first
  # failing field and shows the messages there.
  defp reject_save(socket, changeset) do
    socket
    |> assign(:form, to_form(%{changeset | action: :validate}, as: :provider))
    |> assign(:provider_step, save_error_step(socket.assigns.provider_steps, changeset))
    |> assign(:provider_step_error, nil)
  end

  defp save_error_step(steps, changeset) do
    keys = Enum.map(steps, &elem(&1, 0))

    identity? =
      Enum.any?(changeset.errors, fn {field, _opts} ->
        Atom.to_string(field) not in @provider_limit_fields
      end)

    cond do
      identity? and "identity" in keys -> "identity"
      "limits" in keys -> "limits"
      true -> List.first(keys)
    end
  end

  defp previous_provider_step(%{provider_steps: steps, provider_step: current}) do
    keys = Enum.map(steps, &elem(&1, 0))
    index = Enum.find_index(keys, &(&1 == current)) || 0

    Enum.at(keys, max(index - 1, 0))
  end

  defp keep_action(changeset, nil), do: changeset
  defp keep_action(changeset, action), do: %{changeset | action: action}

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  # Base URL is the only place a custom declares where it answers: a typo here
  # fails every request later, so the wizard refuses it before the limits step.
  defp valid_base_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] ->
        is_binary(host) and host != ""

      _ ->
        false
    end
  end

  defp valid_base_url?(_url), do: false

  ## Helpers ---------------------------------------------------------------

  @doc "Key counters of one provider (from the batched stats map)."
  def key_stats(provider_id, stats), do: Map.get(stats, provider_id, @no_keys)

  @doc """
  Health of one provider, aggregated over its API keys: how many of its circuit
  breakers are open (or half-open) and how many upstream requests are in flight
  right now. Both come from live in-memory state, not from a query.
  """
  def provider_health(provider_id, stats, breaker_statuses, inflight) do
    ids = key_stats(provider_id, stats).ids

    %{
      open: Enum.count(ids, &(Map.get(breaker_statuses, &1, :closed) in [:open, :half_open])),
      inflight: Enum.reduce(ids, 0, fn id, acc -> Map.get(inflight, id, 0) + acc end)
    }
  end

  # UI labels for the capabilities a custom can declare — the same picker
  # labels the model wizard uses (ModelsLive.model_type_choices/0):
  # capabilities and model types are one vocabulary. The VALUES come from
  # `Catalog.capabilities/0`, so the form can never offer a value the
  # changeset would reject; a capability without a label is not offered yet
  # (the vocabulary guard test in ProvidersLiveTest fails loudly on drift).
  @doc "The capabilities a custom can declare, in Catalog order: `{label, value, icon}`."
  @spec capability_choices() :: [{String.t(), String.t(), String.t()}]
  def capability_choices do
    Enum.flat_map(Catalog.capabilities(), fn value ->
      case value do
        "llm" -> [{gettext("LLM (chat)"), value, "hero-chat-bubble-left-right"}]
        "embedding" -> [{gettext("Embedding"), value, "hero-squares-2x2"}]
        "decision" -> [{gettext("Decisions"), value, "hero-scale"}]
        "stt" -> [{gettext("Transcription"), value, "hero-microphone"}]
        "tts" -> [{gettext("Speech"), value, "hero-speaker-wave"}]
        "image" -> [{gettext("Images"), value, "hero-photo"}]
        _ -> []
      end
    end)
  end

  @doc "Model count for a provider (from the counts map)."
  def model_count(provider_id, counts), do: Map.get(counts, provider_id, 0)

  @doc "Format a decimal for display."
  def fmt_dec(nil), do: "—"
  def fmt_dec(%Decimal{} = d), do: Decimal.to_string(d)
  def fmt_dec(n), do: to_string(n)

  @doc "Format a datetime for display."
  def fmt_dt(nil, _timezone), do: "—"

  def fmt_dt(%DateTime{} = dt, timezone) do
    TokengateWeb.TimezoneHelper.format_datetime_iso(dt, timezone)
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
          {gettext("Providers")}
          <:subtitle>{gettext("LLM providers and credentials")}</:subtitle>
          <:actions>
            <div class="flex flex-wrap items-center gap-3">
              <.admin_search
                event="search_providers"
                value={@search_query}
                placeholder={gettext("Search by name, key or URL…")}
                input_id="provider-search"
              />
              <.button phx-click="open_catalog_modal" id="add-provider-btn">
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add provider")}
              </.button>
            </div>
          </:actions>
        </.header>

        <div class="flex flex-wrap items-center gap-1.5" id="provider-filter-pills">
          <button
            :for={
              {status, label} <- [
                {"all", gettext("All")},
                {"active", gettext("Active")},
                {"disabled", gettext("Disabled")},
                {"alerts", gettext("Alerts")}
              ]
            }
            type="button"
            phx-click="filter_provider_status"
            phx-value-status={status}
            id={"filter-provider-status-#{status}"}
            class={[
              "btn btn-xs",
              if(@filter_status == status, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {label}
          </button>
        </div>

        <%!-- Add/edit provider: one modal, a 2–3 step wizard. Step 1 (pick) is
             the searchable models.dev mirror — a row activates its provider on
             its own keys page, "Custom provider" continues here. Step 2
             (identity) is name + base URL + capabilities; step 3 (limits) the
             caps every key inherits. Both form steps stay rendered (hidden when
             inactive) so Back/Next never lose what was typed and Save submits
             the whole form. Editing a custom enters at identity; a builtin only
             has limits to edit, so it enters there with no step indicator.
             Rows without base URL, with a templated URL or without an
             OpenAI-compatible dialect are filtered out of the picker; rows
             already carrying a credential render as activated. --%>
        <.modal
          :if={@catalog_modal_open || @form}
          id="provider-wizard-modal"
          title={provider_modal_title(@editing_provider_id)}
          on_close="cancel_form"
          max_w="max-w-3xl"
          steps={if length(@provider_steps) > 1, do: @provider_steps, else: nil}
          current_step={@provider_step}
          step_click="goto_provider_step"
        >
          <div class="pr-1">
            <%= if @provider_step == "pick" do %>
              <p class="text-xs text-base-content/60 mb-3" id="catalog-subtitle">
                {gettext(
                  "models.dev catalog (%{count} providers). Picking one opens its credential.",
                  count: @catalog_total
                )}
              </p>

              <form
                id="catalog-search-form"
                phx-change="search_catalog"
                phx-submit="search_catalog"
              >
                <input
                  type="text"
                  name="query"
                  id="catalog-search"
                  value={@catalog_query}
                  placeholder={gettext("Search provider or id (openrouter, fireworks, qwen…)")}
                  class="input input-sm w-full"
                  autocomplete="off"
                  phx-debounce="200"
                />
              </form>

              <button
                type="button"
                phx-click="new_custom_provider"
                class="text-left px-3 py-2 mt-2 w-full rounded-lg border border-dashed border-base-300 hover:bg-base-200 flex justify-between items-center"
                id="new-custom-provider-btn"
              >
                <span class="flex items-center gap-2">
                  <.icon name="hero-wrench-screwdriver" class="w-4 h-4" />
                  <span class="font-medium">{gettext("Custom provider")}</span>
                </span>
                <span class="text-xs opacity-50">OPENAI-COMPATIBLE</span>
              </button>

              <div class="divider my-1"></div>

              <div
                class="overflow-y-auto max-h-[45vh] -mx-1 px-1"
                id="catalog-results"
                phx-update="replace"
              >
                <div
                  :for={entry <- @catalog_results}
                  id={"catalog-row-#{entry.key}"}
                  class="rounded-lg hover:bg-base-200"
                >
                  <div class="flex items-center gap-3 p-2">
                    <div
                      tabindex="0"
                      role="button"
                      id={"activate-catalog-#{entry.key}"}
                      phx-click={
                        if(not entry.activated?,
                          do: "activate_catalog_provider",
                          else: nil
                        )
                      }
                      phx-value-key={entry.key}
                      class={[
                        "flex items-center gap-3 flex-1 min-w-0 rounded-lg text-left",
                        if(not entry.activated?,
                          do: "cursor-pointer",
                          else: "cursor-default"
                        )
                      ]}
                    >
                      <%!-- Mismo chip claro que las cards: el logo del catálogo
                           es fill="currentColor" (negro dentro de un <img>). --%>
                      <span class="flex items-center justify-center w-8 h-8 shrink-0 rounded-lg bg-white overflow-hidden">
                        <img
                          :if={entry.logo_url}
                          src={entry.logo_url}
                          alt=""
                          data-logo
                          class="w-5 h-5 object-contain"
                          loading="lazy"
                        />
                        <.icon
                          name="hero-server-stack"
                          class={["w-4 h-4 text-neutral-600", entry.logo_url && "hidden"]}
                        />
                      </span>

                      <span class="flex-1 min-w-0">
                        <span class="flex items-center gap-2">
                          <span class="font-medium truncate">{entry.name}</span>
                          <code class="text-[10px] text-base-content/40 truncate">
                            {entry.key}
                          </code>
                        </span>
                        <span class="block text-[11px] text-base-content/50 truncate">
                          {entry.base_url || "—"}
                        </span>
                      </span>

                      <span class="flex gap-1 shrink-0 items-center">
                        <%!-- Mismo lenguaje de marcador que "activo": texto chico +
                             icono, no un badge — la fila del picker no lleva
                             badges (las capabilities no son chrome del picker). --%>
                        <span
                          :if={entry.recommended?}
                          class="text-[10px] text-primary inline-flex items-center gap-0.5"
                        >
                          <.icon name="hero-star" class="w-3 h-3" /> {gettext("recommended")}
                        </span>

                        <span
                          :if={entry.activated?}
                          class="text-[10px] text-success inline-flex items-center gap-0.5"
                        >
                          <.icon name="hero-check-circle" class="w-3 h-3" /> {gettext("active")}
                        </span>
                      </span>
                    </div>

                    <a
                      :if={entry.doc_url}
                      href={entry.doc_url}
                      target="_blank"
                      rel="noopener noreferrer"
                      class="btn btn-ghost btn-xs shrink-0"
                      id={"docs-#{entry.key}"}
                      title={gettext("Documentation for %{name}", name: entry.name)}
                    >
                      <.icon name="hero-arrow-top-right-on-square" class="w-3 h-3" />
                    </a>
                  </div>
                </div>

                <div
                  :if={@catalog_results == []}
                  class="text-center py-8 text-base-content/40 text-sm"
                  id="catalog-empty"
                >
                  {gettext("No provider matches the search.")}
                </div>
              </div>

              <p class="text-[11px] text-base-content/40 mt-2" id="catalog-count">
                {gettext("%{shown} of %{total}",
                  shown: length(@catalog_results),
                  total: @catalog_total
                )}
              </p>
            <% end %>

            <%!-- Identity + limits: one form, one submit. The inactive step is
                 hidden, not dropped, so Save carries every field regardless of
                 the step the operator is standing on. --%>
            <.form
              :if={@form}
              for={@form}
              id="provider-form"
              phx-change="provider_draft"
              phx-submit="save_provider"
            >
              <div
                class={if(@provider_step == "identity", do: "space-y-3", else: "hidden")}
                id="provider-step-identity"
              >
                <p :if={@provider_step_error} id="provider-step-error" class="text-sm text-error">
                  {@provider_step_error}
                </p>
                <div class="space-y-3">
                  <.input
                    field={@form[:name]}
                    type="text"
                    label={gettext("Name")}
                    placeholder="mi-relay"
                    phx-mounted={JS.focus()}
                    disabled={@editing_provider_builtin?}
                    hint={
                      if @editing_provider_builtin?,
                        do:
                          gettext("Catalog identity — not editable. Only the limits are edited here."),
                        else: gettext("Unique id of the custom provider.")
                    }
                  />
                  <.input
                    field={@form[:base_url]}
                    type="text"
                    label="Base URL"
                    placeholder="https://relay.example.com/v1"
                    disabled={@editing_provider_builtin?}
                    hint={gettext("URL base (OpenAI-compatible).")}
                  />
                </div>

                <%!-- Capabilities: what the upstream can serve. Identity is
                     catalog-owned for builtins (the changeset discards the
                     change anyway), so the group renders for customs only. --%>
                <div :if={!@editing_provider_builtin?} class="pt-4 mt-4 border-t border-base-200">
                  <h3 class="text-sm font-semibold mb-1">{gettext("Capabilities")}</h3>
                  <p class="text-xs text-base-content/50 mb-3">
                    {gettext("What this provider can serve. Nothing checked = chat only.")}
                  </p>
                  <input type="hidden" name="provider[capabilities][]" value="" />
                  <div id="provider-capabilities" class="grid grid-cols-2 sm:grid-cols-3 gap-y-2">
                    <label
                      :for={{label, value, icon} <- capability_choices()}
                      class="flex items-center gap-2 cursor-pointer"
                    >
                      <input
                        type="checkbox"
                        name="provider[capabilities][]"
                        value={value}
                        checked={value in (@form[:capabilities].value || [])}
                        class="checkbox checkbox-sm"
                      />
                      <.icon name={icon} class="w-4 h-4 opacity-70" />
                      <span class="text-sm">{label}</span>
                    </label>
                  </div>
                </div>
              </div>

              <div
                class={if(@provider_step == "limits", do: "space-y-3", else: "hidden")}
                id="provider-step-limits"
              >
                <%!-- Limits live on the provider: every API key of this provider
                     inherits them (a credential is just an alias + secret). --%>
                <h3 class="text-sm font-semibold mb-1">{gettext("Provider limits")}</h3>
                <p class="text-xs text-base-content/50 mb-3">
                  {gettext(
                    "They apply to every API key of this provider, which inherits them. Empty = no limit."
                  )}
                </p>
                <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
                  <.input
                    field={@form[:max_rpm]}
                    type="number"
                    label="Max RPM"
                    hint={gettext("Requests per minute across the provider. Empty = no limit.")}
                  />
                  <.input
                    field={@form[:max_concurrent]}
                    type="number"
                    label={gettext("Max concurrency")}
                    hint={gettext("Concurrent requests across the provider. Empty = no limit.")}
                  />
                  <.input
                    field={@form[:max_concurrent_per_user]}
                    type="number"
                    label={gettext("Max concurrency per user")}
                    hint={gettext("Concurrent cap per user. Empty = no limit.")}
                  />
                  <.input
                    field={@form[:receive_timeout_ms]}
                    type="number"
                    label="Timeout (ms)"
                    hint={
                      gettext("Max wait per response. Empty = global default (%{ms} ms).",
                        ms: ProviderLimits.default_receive_timeout_ms()
                      )
                    }
                  />
                </div>
              </div>
            </.form>
          </div>

          <:footer>
            <div class="mr-auto">
              <button
                type="button"
                phx-click="cancel_form"
                id="provider-cancel-btn"
                class="btn btn-ghost btn-sm"
              >
                {gettext("Cancel")}
              </button>
            </div>
            <button
              :if={@provider_step != first_step(@provider_steps)}
              type="button"
              phx-click="provider_back"
              id="provider-back-btn"
              class="btn btn-ghost btn-sm"
            >
              {gettext("Back")}
            </button>
            <button
              :if={@provider_step == "identity"}
              type="button"
              phx-click="provider_next"
              id="provider-next-btn"
              class="btn btn-primary btn-sm"
            >
              {gettext("Next")}
            </button>
            <button
              :if={@provider_step == "limits" and @form}
              type="submit"
              form="provider-form"
              id="save-provider-btn"
              class="btn btn-primary btn-sm"
            >
              {gettext("Save")}
            </button>
          </:footer>
        </.modal>

        <%!-- Una sola lista en TABLA, sin tabs: builtin primero y custom al
             final (lo fija el `order_by` de `load_providers/1`). Las API keys
             y los modelos viven en la página de detalle de cada fila. --%>
        <div class="card bg-base-100 border border-base-300 shadow-sm overflow-x-auto">
          <.table
            id="providers"
            rows={@streams.providers}
            row_item={fn {_id, provider} -> provider end}
            row_class="align-top"
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort_providers"
            empty?={@providers_empty?}
          >
            <:col :let={provider} label={gettext("Provider")} field={:name}>
              <div class="flex items-center gap-2">
                <%!-- Chip claro fijo: los logos del catálogo usan
                     fill="currentColor" y dentro de un <img> eso resuelve a
                     negro — sobre el tema oscuro (dim) quedaban
                     invisibles. El icono genérico (proveedor sin logo del
                     catálogo, o sea los customs) se pinta oscuro para el
                     mismo chip. --%>
                <span class="flex items-center justify-center w-7 h-7 shrink-0 rounded-lg bg-white overflow-hidden">
                  <img
                    :if={provider.logo_url}
                    src={provider.logo_url}
                    alt=""
                    data-logo
                    class="w-4 h-4 object-contain"
                    loading="lazy"
                  />
                  <.icon
                    name="hero-server-stack"
                    class={["w-4 h-4 text-neutral-600", provider.logo_url && "hidden"]}
                  />
                </span>
                <div class="flex min-w-0 items-center gap-2">
                  <%!-- El nombre abre la página de detalle del provider. --%>
                  <button
                    type="button"
                    phx-click="open_provider"
                    phx-value-id={provider.id}
                    id={"provider-open-#{provider.id}"}
                    class="link link-hover min-w-0 truncate text-left font-medium"
                    title={gettext("Configure this provider")}
                  >
                    {provider.name}
                  </button>
                  <code :if={provider.key} class="text-[10px] text-base-content/40 truncate">
                    {provider.key}
                  </code>
                </div>
              </div>
            </:col>
            <:col :let={provider} label={gettext("Status")} field={:status}>
              <span class={[
                "badge badge-sm",
                if(provider.status == "active", do: "badge-success", else: "badge-ghost")
              ]}>
                {if provider.status == "active",
                  do: gettext("Active"),
                  else: gettext("Disabled")}
              </span>
            </:col>
            <:col
              :let={provider}
              label={gettext("Keys")}
              field={:keys}
              align="right"
              tooltip={gettext("API keys of this provider")}
            >
              <% stats = key_stats(provider.id, @key_stats) %>
              <span
                class="whitespace-nowrap inline-flex items-center gap-1"
                id={"provider-keys-#{provider.id}"}
              >
                <.icon name="hero-key" class="w-3 h-3" /> {stats.keys}
              </span>
              <%!-- Only the exception gets a line of its own: a healthy
                   provider reads as a single number. --%>
              <p :if={stats.errored > 0} class="text-[11px] text-error font-semibold">
                {gettext("%{count} in error", count: stats.errored)}
              </p>
            </:col>
            <:col :let={provider} label={gettext("Models")} field={:models} align="right">
              <span
                class="whitespace-nowrap inline-flex items-center gap-1"
                id={"provider-models-#{provider.id}"}
              >
                <.icon name="hero-cpu-chip" class="w-3 h-3" />
                {model_count(provider.id, @provider_model_counts)}
              </span>
            </:col>
            <:col
              :let={provider}
              label={gettext("Health")}
              tooltip={gettext("Requests in flight across this provider's keys")}
            >
              <% health =
                provider_health(
                  provider.id,
                  @key_stats,
                  @breaker_statuses,
                  @credential_inflight
                ) %>
              <div class="flex items-center gap-1.5">
                <span
                  class={[
                    "badge badge-sm gap-1",
                    if(health.inflight > 0, do: "badge-primary", else: "badge-ghost")
                  ]}
                  title={gettext("Requests in flight across this provider's keys")}
                  id={"provider-inflight-#{provider.id}"}
                >
                  <.icon name="hero-bolt" class="w-3 h-3" /> {health.inflight}
                </span>
                <span
                  :if={health.open > 0}
                  class="badge badge-sm badge-error gap-1"
                  title={gettext("Keys whose circuit breaker is open")}
                  id={"provider-breaker-#{provider.id}"}
                >
                  <.icon name="hero-exclamation-triangle" class="w-3 h-3" /> {health.open}
                </span>
              </div>
            </:col>
            <:action :let={provider}>
              <button
                phx-click="toggle_provider"
                phx-value-id={provider.id}
                class="btn btn-xs btn-ghost"
                id={"toggle-provider-#{provider.id}"}
                title={
                  if provider.status == "active",
                    do: gettext("Disable"),
                    else: gettext("Enable")
                }
                aria-label={
                  if provider.status == "active",
                    do: gettext("Disable"),
                    else: gettext("Enable")
                }
              >
                <.icon
                  name={if provider.status == "active", do: "hero-pause", else: "hero-play"}
                  class="w-3.5 h-3.5"
                />
              </button>
              <%!-- Paths and identity live in the provider detail page (the
                   name opens it): the row keeps only the two operational
                   actions. --%>
              <button
                phx-click="confirm_delete"
                phx-value-id={provider.id}
                class="btn btn-xs btn-ghost text-error"
                id={"delete-#{provider.id}"}
                title={gettext("Delete")}
                aria-label={gettext("Delete")}
              >
                <.icon name="hero-trash" class="w-3.5 h-3.5" />
              </button>
            </:action>
            <:empty>
              <.icon name="hero-server-stack" class="w-10 h-10 mx-auto mb-2 opacity-40" />
              <p>{gettext("No providers yet.")}</p>
            </:empty>
          </.table>
        </div>

        <.admin_delete_modal
          :if={@delete_target}
          id="delete-provider-modal"
          on_close="cancel_delete"
          title={gettext("Delete provider")}
          target_label={@delete_target.name}
          target_span_id="delete-provider-target"
          confirm_event="delete_provider"
          confirm_value={@delete_target.id}
          confirm_button_id="confirm-delete-provider"
          cancel_button_id="cancel-delete-provider"
          warning_title={gettext("This action cannot be undone.")}
          warning_intro={
            gettext("The provider, its API keys and its models will be permanently deleted.")
          }
        />
      </div>
    </Layouts.dashboard>
    """
  end
end
