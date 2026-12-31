defmodule TokengateWeb.ProviderDetailLive do
  @moduledoc """
  Full-page configuration of one provider, one route per tab.

  The catalog table is an index; this page is where a provider is actually
  configured. The URL decides the tab (`:general`, `:keys`, `:models`,
  `:salud`) through `live_action`, so a link is shareable and Back moves
  between tabs.

  The General tab mounts `TokengateWeb.ProviderGeneralForm` — identity
  (read-only for builtins), the limits every API key inherits and the
  per-service paths. The API Keys and Models tabs mount the shared
  `TokengateWeb.ProviderKeysSection` and `TokengateWeb.ProviderModelsSection` at
  full width: the events are the same namespaced (`keys_`/`pm_`) ones and a
  write that lands refreshes the nav counters and the provider struct. Every
  write goes through the `Tokengate.Providers` changesets.

  The Health tab reuses the batch the index already trusts (`key_stats`,
  `breaker_statuses`, `credential_inflight`) and the `Logs.Inflight` PubSub for
  live updates: one row per key with its lifecycle status, its in-flight
  requests and its circuit breaker.
  """

  use TokengateWeb, :live_view

  import Ecto.Query, only: [from: 2]

  alias Tokengate.Providers

  alias Tokengate.Providers.{
    Catalog,
    Provider,
    ProviderApiKey,
    ProviderLimits,
    ProviderModel,
    ProviderPaths
  }

  alias Tokengate.Repo
  alias TokengateWeb.ProviderGeneralForm
  alias TokengateWeb.ProviderKeysSection
  alias TokengateWeb.ProviderModelsSection
  alias TokengateWeb.ProvidersLive

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    # The Health tab ticks with the same in-memory table the index reads; the
    # subscription lives here (one per LiveView) and is coalesced below, so the
    # shared key section never subscribes twice.
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Tokengate.PubSub, Tokengate.Logs.Inflight.topic())
    end

    socket =
      socket
      |> assign(:page_title, gettext("Providers") <> " · Tokengate")
      |> assign(:provider, nil)
      |> assign(:builtin?, false)
      |> assign(:form, nil)
      |> assign(:path_values, %{})
      |> assign(:path_service_rows, [])
      |> assign(:path_override_count, 0)
      |> assign(:decisions_shape?, false)
      |> assign(:key_count, 0)
      |> assign(:model_count, 0)
      # Shared sections' state — the assigns the sections read, so a section
      # can be mounted without any adapter.
      |> assign(:keys_provider, nil)
      |> assign(:keys_list, [])
      |> assign(:keys_usage, %{})
      |> assign(:keys_breakers, %{})
      |> assign(:keys_inflight, %{})
      |> assign(:keys_form, nil)
      |> assign(:keys_editing_id, nil)
      |> assign(:keys_inflight_scheduled, false)
      |> assign(:pm_provider, nil)
      |> assign(:pm_list, [])
      |> assign(:pm_api_keys, [])
      |> assign(:pm_form, nil)
      |> assign(:pm_editing_id, nil)
      |> assign(:pm_key_ids, [])
      |> assign(:pm_discovered, nil)
      |> assign(:pm_discovery_status, nil)
      |> assign(:pm_market_loading, false)
      |> assign(:pm_delete_target, nil)
      |> assign(:credential_inflight, %{})
      |> assign(:health, empty_health())
      |> assign(:is_admin, user && user.global_role == "admin")
      |> require_admin_hook()

    {:ok, socket}
  end

  # The provider id lives in the path. An unknown or malformed id lands on the
  # index with a flash instead of a dead page. `?new=1` is the activation flow
  # of a catalog provider: the API Keys tab honours it by opening the alta
  # modal.
  @impl true
  def handle_params(params, _uri, socket) do
    case fetch_provider(params["id"]) do
      {:ok, provider} ->
        socket =
          socket
          |> load_provider(provider)
          |> load_tab(provider, socket.assigns.live_action, params["new"] == "1")

        {:noreply, socket}

      :error ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("The provider no longer exists."))
         |> redirect(to: ~p"/catalog/providers")}
    end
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

  ## Events ---------------------------------------------------------------

  # One submit for the whole General tab: identity + limits + capabilities +
  # paths travel together and the provider changeset validates them as one
  # unit, so a single Save persists everything atomically. A bad path or limit
  # rejects the whole submit (nothing is saved) and keeps what was typed.
  @impl true
  def handle_event("save_general", %{"provider" => provider_params} = params, socket) do
    with %Provider{} = current <- socket.assigns.provider,
         {:ok, provider} <- fetch_provider(current.id) do
      path_params = Map.get(params, "paths", %{}) |> Map.delete("provider_id")

      case ProviderPaths.normalize(path_params) do
        {:ok, overrides} ->
          attrs =
            provider_params
            |> normalize_capabilities()
            |> Map.put("path_overrides", overrides)

          case Providers.update_provider(provider, attrs) do
            {:ok, updated} ->
              audit(socket, "provider.update", "provider", updated.id, %{
                "name" => updated.name,
                "changes" =>
                  Map.take(provider_params, [
                    "name",
                    "base_url",
                    "dialect",
                    "capabilities",
                    "max_rpm",
                    "max_concurrent",
                    "max_concurrent_per_user",
                    "receive_timeout_ms",
                    "first_token_timeout_ms",
                    "decisions_shape"
                  ]),
                "path_overrides" => overrides
              })

              {:noreply,
               socket
               |> put_flash(:info, gettext("Provider updated."))
               |> load_provider(updated)}

            {:error, changeset} ->
              {:noreply,
               socket
               |> put_flash(:error, changeset_error_message(changeset))
               |> assign(:form, to_form(%{changeset | action: :validate}, as: :provider))
               |> assign_paths(provider, path_params)}
          end

        {:error, message} ->
          {:noreply,
           socket
           |> put_flash(:error, message)
           |> assign_paths(provider, path_params)}
      end
    else
      _ -> {:noreply, provider_gone(socket)}
    end
  end

  # The header toggle: disable/enable the provider without leaving the page.
  def handle_event("toggle_provider", %{"id" => provider_id}, socket) do
    case fetch_provider(provider_id) do
      :error ->
        {:noreply, provider_gone(socket)}

      {:ok, provider} ->
        new_status = if provider.status == "active", do: "disabled", else: "active"

        case Providers.update_provider(provider, %{status: new_status}) do
          {:ok, updated} ->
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
             |> load_provider(updated)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Could not update the provider."))}
        end
    end
  end

  ## Events — shared sections ----------------------------------------------
  #
  # The two namespaces are the sections' contract (`keys_`, `pm_`), so a keys
  # event never reaches the models section and vice versa. The provider of each
  # section is only loaded on its own tab; an event forged on another tab is a
  # no-op instead of a crash on a nil provider.

  def handle_event("keys_" <> _, _params, %{assigns: %{keys_provider: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("keys_" <> _ = event, params, socket) do
    case ProviderKeysSection.handle_event(socket, event, params) do
      {:ok, socket, changed?} -> {:noreply, after_section_change(socket, changed?)}
      :ignore -> {:noreply, socket}
    end
  end

  def handle_event("pm_" <> _, _params, %{assigns: %{pm_provider: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("pm_" <> _ = event, params, socket) do
    case ProviderModelsSection.handle_event(socket, event, params) do
      {:ok, socket, changed?} -> {:noreply, after_section_change(socket, changed?)}
      :ignore -> {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The market price lookup is the models section's async task.
  @impl true
  def handle_async(key, result, socket) do
    case ProviderModelsSection.handle_async(socket, key, result) do
      {:ok, socket} -> {:noreply, socket}
      :ignore -> {:noreply, socket}
    end
  end

  ## Live in-flight refresh -------------------------------------------------
  #
  # Same subscription and coalescing the index uses: bursts of
  # `:inflight_started`/`:inflight_done` become one recompute of the in-memory
  # table 250ms later, which feeds both the keys list and the Health tab.

  @impl true
  def handle_info({:inflight_started, _entry}, socket) do
    {:noreply, ProviderKeysSection.schedule_inflight_refresh(socket)}
  end

  def handle_info({:inflight_done, _id}, socket) do
    {:noreply, ProviderKeysSection.schedule_inflight_refresh(socket)}
  end

  def handle_info(:refresh_inflight, socket) do
    {:noreply, socket |> ProviderKeysSection.refresh_inflight() |> assign_health()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  ## Data loading ---------------------------------------------------------

  # Client ids are untrusted: `Ecto.UUID.cast/1` turns a malformed id into
  # `:error` instead of a CastError, and a missing row is a plain `:error`.
  defp fetch_provider(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Provider{} = provider <- Providers.get_provider(uuid) do
      {:ok, provider}
    else
      _ -> :error
    end
  end

  defp load_provider(socket, provider) do
    counts = provider_counts(provider.id)

    socket
    |> assign(:provider, provider)
    |> assign(:builtin?, provider.source == "builtin")
    |> assign(:form, to_form(Providers.change_provider(provider), as: :provider))
    |> assign_paths(provider, ProviderPaths.overrides(provider))
    |> assign(:key_count, counts.keys)
    |> assign(:model_count, counts.models)
    |> assign(:page_title, provider.name <> " · Tokengate")
    |> assign(:decisions_shape?, decisions_shape_editable?(provider))
  end

  # Nav counters come from COUNT(*) with the same scope as
  # `Providers.list_api_keys_for_provider/1` and `list_provider_models/1`
  # (`provider_id` only): no rows, no preloads, no structs in memory.
  defp provider_counts(provider_id) do
    keys =
      Repo.one(
        from k in ProviderApiKey,
          where: k.provider_id == ^provider_id,
          select: count(k.id)
      )

    models =
      Repo.one(
        from pm in ProviderModel,
          where: pm.provider_id == ^provider_id,
          select: count(pm.id)
      )

    %{keys: keys, models: models}
  end

  # The explicit decisions wire is only shown where it is MEANINGFUL: a row the
  # catalog code does not describe (`Catalog.customization/1 == nil`) — a
  # CUSTOM host, or a lab models.dev publishes with no customization entry.
  # Everything else has its decisions wire in code (`Catalog.decisions_shape/1`),
  # and a selector there would promise a choice the changeset refuses to honour.
  defp decisions_shape_editable?(provider),
    do: Catalog.customization(provider.key) == nil

  # One section loaded per tab: switching tabs never mounts a section whose
  # provider is nil, and leaving one drops its half-typed modal.
  defp load_tab(socket, provider, :keys, new?) do
    socket
    |> ProviderKeysSection.load(provider)
    |> ProviderKeysSection.open_new_form(new?)
    |> assign_health()
  end

  defp load_tab(socket, provider, :models, _new?),
    do: ProviderModelsSection.load(socket, provider)

  # Health is computed from the keys the section already loaded: the same
  # per-key breakers and in-flight map, so the tab and the keys list never
  # disagree.
  defp load_tab(socket, provider, :salud, _new?) do
    socket
    |> ProviderKeysSection.load(provider)
    |> assign_health()
  end

  defp load_tab(socket, _provider, _action, _new?) do
    socket
    |> ProviderKeysSection.close_form()
    |> ProviderModelsSection.reset()
  end

  # A write landed in one of the shared sections: the nav counters, the header
  # struct and (on the Health tab) the summary read from the same fresh data the
  # section just reloaded. A no-op response keeps the socket untouched.
  defp after_section_change(socket, false), do: socket

  defp after_section_change(socket, true) do
    socket
    |> refresh_provider()
    |> refresh_counts()
    |> sync_section_providers()
    |> assign_health()
  end

  defp refresh_counts(socket) do
    provider = socket.assigns.provider
    counts = provider_counts(provider.id)

    socket
    |> assign(:key_count, counts.keys)
    |> assign(:model_count, counts.models)
  end

  # The provider struct travels with the page: a new default key (or a delete
  # that cleared the pointer) must be visible in the header and in the sections
  # without dropping the operator's open modal.
  defp refresh_provider(%{assigns: %{provider: %Provider{id: id}}} = socket) do
    case fetch_provider(id) do
      {:ok, provider} ->
        socket
        |> assign(:provider, provider)
        |> assign(:builtin?, provider.source == "builtin")

      :error ->
        socket
    end
  end

  defp refresh_provider(socket), do: socket

  defp sync_section_providers(%{assigns: %{keys_provider: %Provider{}}} = socket),
    do: assign(socket, :keys_provider, socket.assigns.provider)

  defp sync_section_providers(%{assigns: %{pm_provider: %Provider{}}} = socket),
    do: assign(socket, :pm_provider, socket.assigns.provider)

  defp sync_section_providers(socket), do: socket

  # The Health summary is the index's own math over this provider's keys: the
  # counters come from `ProvidersLive.key_stats/2` and the live open/in-flight
  # pair from `ProvidersLive.provider_health/4`. No new context function.
  defp assign_health(socket) do
    case socket.assigns[:provider] do
      %Provider{} = provider ->
        keys = socket.assigns[:keys_list] || []
        stats = key_stats_map(provider, keys)
        counters = ProvidersLive.key_stats(provider.id, stats)

        health =
          ProvidersLive.provider_health(
            provider.id,
            stats,
            socket.assigns[:keys_breakers] || %{},
            socket.assigns[:keys_inflight] || %{}
          )

        socket
        |> assign(:credential_inflight, socket.assigns[:keys_inflight] || %{})
        |> assign(:health, %{
          keys: counters.keys,
          active: counters.active,
          errored: counters.errored,
          open: health.open,
          inflight: health.inflight
        })

      _ ->
        assign(socket, :health, empty_health())
    end
  end

  # Same shape `load_providers/1` builds on the index, but for one provider and
  # from the rows the section already loaded (no extra query).
  defp key_stats_map(provider, keys) do
    entry =
      Enum.reduce(keys, %{ids: [], keys: 0, active: 0, errored: 0}, fn key, acc ->
        %{
          ids: [key.id | acc.ids],
          keys: acc.keys + 1,
          active: acc.active + if(key.status == "active", do: 1, else: 0),
          errored: acc.errored + if(key.status == "error", do: 1, else: 0)
        }
      end)

    %{provider.id => entry}
  end

  defp empty_health, do: %{keys: 0, active: 0, errored: 0, open: 0, inflight: 0}

  # One path input per service, pre-filled with the provider's own overrides —
  # an empty input means "inherit", which is the normal state.
  defp assign_paths(socket, provider, values) do
    path_values =
      Enum.reduce(ProviderPaths.services(), %{}, fn service, acc ->
        Map.put(acc, service.key, path_value(values, service.key))
      end)

    socket
    |> assign(:path_values, path_values)
    |> assign(:path_service_rows, path_service_rows(provider))
    |> assign(:path_override_count, map_size(ProviderPaths.overrides(provider)))
  end

  defp path_value(values, key) do
    case Map.get(values, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp path_service_rows(provider) do
    Enum.map(ProviderPaths.describe_all(provider), fn description ->
      %{
        key: description.key,
        label: description.label,
        placeholder: description.catalog || description.default,
        hint: path_hint(description, provider)
      }
    end)
  end

  # Says where the path in effect comes from, so an override that is not the
  # one being edited is still visible from inside the form.
  defp path_hint(%{source: :provider, catalog: catalog, default: default}),
    do: gettext("Own override · default: %{default}", default: catalog || default)

  defp path_hint(%{source: :catalog, default: default}),
    do: gettext("Catalog path · default: %{default}", default: default)

  defp path_hint(_description), do: gettext("Adapter default")

  # A catalog provider's decisions wire is code; a CUSTOM row declares it
  # with this path, so the operator needs to know what /systemone means.
  defp path_hint(%{key: "decisions"} = description, provider) do
    if Catalog.customization(provider.key) == nil do
      gettext(
        "Ends in /systemone when the server speaks TypeSafe System One (an oMLX host): the gateway translates the request · %{hint}",
        hint: path_hint(description)
      )
    else
      path_hint(description)
    end
  end

  defp path_hint(description, _provider), do: path_hint(description)

  defp changeset_error_message(changeset) do
    details =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, _opts} -> message end)
      |> Enum.map_join(" · ", fn {field, messages} ->
        "#{field}: #{Enum.join(messages, ", ")}"
      end)

    gettext("Could not save the provider — %{details}", details: details)
  end

  # The capabilities group submits a hidden empty sentinel so "uncheck
  # everything" reaches the server as an explicit empty list — the changeset
  # only understands capability names, so the sentinel is dropped here.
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

  # The row disappeared (another admin deleted it while this page was open):
  # go back to the index and say why, instead of raising StaleEntryError.
  defp provider_gone(socket) do
    socket
    |> put_flash(:error, gettext("The provider no longer exists."))
    |> push_navigate(to: ~p"/catalog/providers")
  end

  defp capability_choices, do: TokengateWeb.ProvidersLive.capability_choices()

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
      <div :if={@provider} id="provider-detail" class="space-y-5">
        <nav class="text-sm text-base-content/60">
          <.link navigate={~p"/catalog/providers"} id="detail-back" class="link link-hover">
            ← {gettext("Providers")}
          </.link>
          <span class="mx-1">/</span>
          <span class="text-base-content">{@provider.name}</span>
        </nav>

        <header
          id="provider-detail-header"
          class="card bg-base-100 border border-base-300 shadow-sm"
        >
          <div class="card-body flex flex-col gap-4 p-5 sm:flex-row sm:items-start">
            <%!-- Chip de identidad compartido (CoreComponents.logo_chip). --%>
            <.logo_chip logo_url={@provider.logo_url} size="xl" />

            <div class="min-w-0 flex-1">
              <div class="flex flex-wrap items-center gap-2">
                <h1 id="detail-provider-name" class="truncate text-xl font-semibold">
                  {@provider.name}
                </h1>
                <span
                  id="detail-provider-status"
                  class={[
                    "badge badge-sm",
                    if(@provider.status == "active", do: "badge-success", else: "badge-ghost")
                  ]}
                >
                  {if @provider.status == "active",
                    do: gettext("Active"),
                    else: gettext("Disabled")}
                </span>
              </div>

              <div class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/50">
                <code :if={@provider.key} id="detail-provider-key" class="truncate">
                  {@provider.key}
                </code>
                <span id="detail-provider-base-url" class="truncate">{@provider.base_url}</span>
                <a
                  :if={@provider.doc_url}
                  href={@provider.doc_url}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="link link-hover inline-flex shrink-0 items-center gap-1"
                  id="detail-docs"
                  title={gettext("Documentation")}
                >
                  <.icon name="hero-arrow-top-right-on-square" class="h-3 w-3" />
                  {gettext("Docs")}
                </a>
              </div>

              <p :if={is_nil(@provider.key)} class="mt-1 text-xs text-base-content/40">
                {gettext("Custom provider")}
              </p>
            </div>

            <button
              type="button"
              phx-click="toggle_provider"
              phx-value-id={@provider.id}
              id="detail-toggle-provider"
              class="btn btn-sm shrink-0"
              title={
                if @provider.status == "active",
                  do: gettext("Disable"),
                  else: gettext("Enable")
              }
            >
              <.icon
                name={if @provider.status == "active", do: "hero-pause", else: "hero-play"}
                class="h-4 w-4"
              />
              {if @provider.status == "active",
                do: gettext("Disable"),
                else: gettext("Enable")}
            </button>
          </div>
        </header>

        <div class="flex flex-col gap-6 lg:flex-row lg:items-start">
          <nav
            id="provider-detail-nav"
            class="w-full shrink-0 lg:w-56"
            aria-label={gettext("Provider sections")}
          >
            <ul class="space-y-1">
              <li>
                <.link
                  navigate={~p"/catalog/providers/#{@provider.id}"}
                  id="detail-nav-general"
                  aria-current={if @live_action == :general, do: "page"}
                  class={nav_class(@live_action == :general)}
                >
                  <.icon name="hero-adjustments-horizontal" class="h-4 w-4" />
                  <span class="flex-1">{gettext("General")}</span>
                </.link>
              </li>
              <li>
                <.link
                  navigate={~p"/catalog/providers/#{@provider.id}/keys"}
                  id="detail-nav-keys"
                  aria-current={if @live_action == :keys, do: "page"}
                  class={nav_class(@live_action == :keys)}
                  title={gettext("API keys of this provider")}
                >
                  <.icon name="hero-key" class="h-4 w-4" />
                  <span class="flex-1">{gettext("API Keys")}</span>
                  <span class="badge badge-sm badge-ghost">{@key_count}</span>
                </.link>
              </li>
              <li>
                <.link
                  navigate={~p"/catalog/providers/#{@provider.id}/models"}
                  id="detail-nav-models"
                  aria-current={if @live_action == :models, do: "page"}
                  class={nav_class(@live_action == :models)}
                >
                  <.icon name="hero-cpu-chip" class="h-4 w-4" />
                  <span class="flex-1">{gettext("Models")}</span>
                  <span class="badge badge-sm badge-ghost">{@model_count}</span>
                </.link>
              </li>
              <li>
                <.link
                  navigate={~p"/catalog/providers/#{@provider.id}/salud"}
                  id="detail-nav-salud"
                  aria-current={if @live_action == :salud, do: "page"}
                  class={nav_class(@live_action == :salud)}
                >
                  <.icon name="hero-heart" class="h-4 w-4" />
                  <span class="flex-1">{gettext("Health")}</span>
                </.link>
              </li>
            </ul>
          </nav>

          <section class="min-w-0 flex-1">
            <%= case @live_action do %>
              <% :keys -> %>
                <div id="detail-tab-panel-keys" class="space-y-4">
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <div class="min-w-0">
                      <h2 class="text-sm font-semibold">{gettext("API Keys")}</h2>
                      <p class="text-sm text-base-content/60" id="detail-keys-count">
                        {gettext("This provider has %{count} API keys.", count: @key_count)}
                      </p>
                    </div>
                    <button
                      type="button"
                      phx-click="keys_new"
                      id="detail-new-credential"
                      class="btn btn-primary btn-soft btn-sm"
                    >
                      <.icon name="hero-plus" class="w-4 h-4" /> {gettext("API key")}
                    </button>
                  </div>

                  <ProviderKeysSection.keys_section
                    provider={@provider}
                    api_keys={@keys_list}
                    usage={@keys_usage}
                    breakers={@keys_breakers}
                    inflight={@keys_inflight}
                    form={@keys_form}
                    editing_id={@keys_editing_id}
                  />
                </div>
              <% :models -> %>
                <div id="detail-tab-panel-models" class="space-y-4">
                  <div class="flex flex-wrap items-center justify-between gap-2">
                    <div class="min-w-0">
                      <h2 class="text-sm font-semibold">{gettext("Models")}</h2>
                      <p class="text-sm text-base-content/60" id="detail-models-count">
                        {gettext("This provider offers %{count} models.", count: @model_count)}
                      </p>
                    </div>
                    <button
                      type="button"
                      phx-click="pm_new"
                      id="detail-new-model"
                      class="btn btn-primary btn-soft btn-sm"
                    >
                      <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Model")}
                    </button>
                  </div>

                  <ProviderModelsSection.models_section
                    provider={@provider}
                    list={@pm_list}
                    api_keys={@pm_api_keys}
                    form={@pm_form}
                    editing_id={@pm_editing_id}
                    key_ids={@pm_key_ids}
                    discovered={@pm_discovered}
                    discovery_status={@pm_discovery_status}
                    market_loading={@pm_market_loading}
                    delete_target={@pm_delete_target}
                    pm_tab={@pm_tab}
                    daily_usage={@pm_daily_usage}
                  />
                </div>
              <% :salud -> %>
                <div id="detail-tab-salud" class="space-y-4">
                  <div class="card bg-base-100 border border-base-300 shadow-sm">
                    <div class="card-body p-6">
                      <h2 class="text-sm font-semibold">{gettext("Health")}</h2>
                      <p class="mt-1 text-sm text-base-content/60">
                        {gettext("Live key health: breakers and in-flight requests.")}
                      </p>

                      <dl class="mt-5 grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-5">
                        <div class="rounded-lg bg-base-200/60 px-3 py-2">
                          <dt class="text-[11px] uppercase tracking-wide text-base-content/50">
                            {gettext("Keys")}
                          </dt>
                          <dd id="health-summary-keys" class="text-lg font-semibold">
                            {@health.keys}
                          </dd>
                        </div>
                        <div class="rounded-lg bg-base-200/60 px-3 py-2">
                          <dt class="text-[11px] uppercase tracking-wide text-base-content/50">
                            {gettext("Active")}
                          </dt>
                          <dd id="health-summary-active" class="text-lg font-semibold">
                            {@health.active}
                          </dd>
                        </div>
                        <div class="rounded-lg bg-base-200/60 px-3 py-2">
                          <dt class="text-[11px] uppercase tracking-wide text-base-content/50">
                            {gettext("Error")}
                          </dt>
                          <dd
                            id="health-summary-errored"
                            class={[
                              "text-lg font-semibold",
                              @health.errored > 0 && "text-error"
                            ]}
                          >
                            {@health.errored}
                          </dd>
                        </div>
                        <div class="rounded-lg bg-base-200/60 px-3 py-2">
                          <dt class="text-[11px] uppercase tracking-wide text-base-content/50">
                            {gettext("Breakers")}
                          </dt>
                          <dd
                            id="health-summary-open"
                            class={["text-lg font-semibold", @health.open > 0 && "text-error"]}
                          >
                            {@health.open}
                          </dd>
                        </div>
                        <div class="rounded-lg bg-base-200/60 px-3 py-2">
                          <dt class="text-[11px] uppercase tracking-wide text-base-content/50">
                            {gettext("In flight")}
                          </dt>
                          <dd id="health-summary-inflight" class="text-lg font-semibold">
                            {@health.inflight}
                          </dd>
                        </div>
                      </dl>
                    </div>
                  </div>

                  <div class="overflow-x-auto card bg-base-100 border border-base-300 shadow-sm">
                    <.empty_state
                      :if={@keys_list == []}
                      id="health-empty"
                      icon="hero-heart"
                      title={gettext("This provider has no API keys yet.")}
                    />

                    <table :if={@keys_list != []} id="health-table" class="table table-sm">
                      <thead>
                        <tr class="text-[11px] uppercase tracking-wide text-base-content/50">
                          <th>{gettext("API key")}</th>
                          <th>{gettext("Status")}</th>
                          <th class="text-right">{gettext("In flight")}</th>
                          <th>{gettext("Circuit breaker")}</th>
                          <th></th>
                        </tr>
                      </thead>
                      <tbody>
                        <tr :for={key <- @keys_list} id={"health-key-#{key.id}"}>
                          <td class="font-medium">
                            {key.name || "—"}
                          </td>
                          <td>
                            <span
                              id={"health-key-status-#{key.id}"}
                              class={[
                                "badge badge-sm",
                                ProviderKeysSection.credential_status_class(key.status)
                              ]}
                            >
                              {ProviderKeysSection.credential_status_label(key.status)}
                            </span>
                          </td>
                          <td class="text-right">
                            <span
                              :if={Map.get(@keys_inflight, key.id, 0) > 0}
                              id={"health-key-inflight-#{key.id}"}
                              class="badge badge-sm badge-primary gap-1"
                            >
                              <.icon name="hero-bolt" class="w-3 h-3" />
                              {Map.get(@keys_inflight, key.id, 0)}
                            </span>
                            <span
                              :if={Map.get(@keys_inflight, key.id, 0) == 0}
                              id={"health-key-inflight-#{key.id}"}
                              class="text-sm text-base-content/40"
                            >
                              0
                            </span>
                          </td>
                          <td>
                            <% breaker = Map.get(@keys_breakers, key.id, :closed) %>
                            <span
                              id={"health-key-breaker-#{key.id}"}
                              class={[
                                "badge badge-sm",
                                breaker == :closed && "badge-success",
                                breaker == :open && "badge-error",
                                breaker == :half_open && "badge-warning"
                              ]}
                            >
                              {ProviderKeysSection.breaker_label(breaker)}
                            </span>
                          </td>
                          <td class="text-right">
                            <button
                              :if={breaker != :closed}
                              type="button"
                              phx-click="keys_reset_breaker"
                              phx-value-id={key.id}
                              id={"health-reset-breaker-#{key.id}"}
                              class="btn btn-ghost btn-xs"
                              title={gettext("Reset circuit breaker")}
                            >
                              <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
                              {gettext("Reset")}
                            </button>
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>
              <% _ -> %>
                <ProviderGeneralForm.provider_general_form
                  id_prefix="detail"
                  form={@form}
                  builtin?={@builtin?}
                  provider_id={@provider.id}
                  path_values={@path_values}
                  path_service_rows={@path_service_rows}
                  capability_choices={capability_choices()}
                  decisions_shape?={@decisions_shape?}
                  default_timeout_ms={ProviderLimits.default_receive_timeout_ms()}
                  default_first_token_ms={ProviderLimits.default_first_token_timeout_ms()}
                  path_override_count={@path_override_count}
                  provider_event="save_general"
                />
            <% end %>
          </section>
        </div>
      </div>
    </Layouts.dashboard>
    """
  end

  defp nav_class(true),
    do:
      "flex items-center gap-2 rounded-lg bg-primary/10 px-3 py-2 text-sm font-medium text-primary"

  defp nav_class(false),
    do:
      "flex items-center gap-2 rounded-lg px-3 py-2 text-sm text-base-content/70 transition-colors hover:bg-base-200 hover:text-base-content"
end
