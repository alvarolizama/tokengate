defmodule TokengateWeb.ProviderDrawer do
  @moduledoc """
  Lateral drawer for one provider (Commons: configuration panel, not a page).

  A plain function component on purpose: the state (open/closed, active tab,
  the two forms) lives in `TokengateWeb.ProvidersLive` and arrives through
  `handle_params/3` from the URL (`?provider=<id>&tab=<general|keys|models>`).
  The drawer therefore never owns data of its own: every write is a LiveView
  event behind the admin hook, and the URL is shareable — opening the drawer
  again on the same tab is just a link.

  The header carries the identity (logo, name, catalog key, status) and the
  documentation link; the tabs hold the General configuration (identity +
  limits + per-service paths, reusing the existing changesets), the API keys
  (`TokengateWeb.ProviderKeysSection`) and the models
  (`TokengateWeb.ProviderModelsSection`).
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents
  alias TokengateWeb.ProviderKeysSection
  alias TokengateWeb.ProviderModelsSection

  @doc """
  Path of the catalog list, optionally with the drawer open on one tab.

  Public so the LiveView and the drawer build exactly the same URL — the drawer
  is opened, closed and tab-switched with `push_patch`, never with a navigate.
  """
  @spec drawer_path(map(), String.t() | nil, String.t() | nil) :: String.t()
  def drawer_path(base_params, provider_id \\ nil, tab \\ nil)

  def drawer_path(base_params, nil, _tab), do: query_path(base_params)

  def drawer_path(base_params, provider_id, tab) do
    base_params
    |> Map.merge(%{"provider" => provider_id, "tab" => normalize_tab(tab)})
    |> query_path()
  end

  defp query_path(params) do
    query =
      params
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.sort()

    case URI.encode_query(query) do
      "" -> "/catalog/providers"
      encoded -> "/catalog/providers?" <> encoded
    end
  end

  @doc "A tab key from the URL; anything unknown falls back to `general`."
  @spec normalize_tab(String.t() | nil) :: String.t()
  def normalize_tab(tab) when tab in ~w(general keys models), do: tab
  def normalize_tab(_tab), do: "general"

  @doc """
  The drawer for one provider.

  `form` and `paths_form` are the changesets of the General tab, built by the
  LiveView from the context (`Providers.change_provider/1` and the per-service
  path values) — the drawer only renders them.
  """
  attr :provider, :any, required: true
  attr :tab, :string, required: true
  attr :base_params, :map, default: %{}
  attr :form, :any, default: nil
  attr :builtin?, :boolean, default: false
  attr :paths_form, :any, default: nil
  attr :path_service_rows, :list, default: []
  attr :capability_choices, :list, default: []
  attr :stats, :map, default: %{keys: 0, active: 0, errored: 0}
  attr :model_count, :integer, default: 0
  attr :default_timeout_ms, :integer, required: true
  attr :path_override_count, :integer, default: 0
  # API Keys tab: the shared section's state, loaded by the LiveView.
  attr :keys, :list, default: []
  attr :keys_usage, :map, default: %{}
  attr :keys_breakers, :map, default: %{}
  attr :keys_inflight, :map, default: %{}
  attr :keys_form, :any, default: nil
  attr :keys_editing_id, :any, default: nil
  # Models tab: the shared section's state, loaded by the LiveView.
  attr :models, :list, default: []
  attr :models_api_keys, :list, default: []
  attr :models_form, :any, default: nil
  attr :models_editing_id, :any, default: nil
  attr :models_key_ids, :list, default: []
  attr :models_discovered, :list, default: nil
  attr :models_discovery_status, :any, default: nil
  attr :models_market_loading, :boolean, default: false
  attr :models_delete_target, :any, default: nil

  def provider_drawer(assigns) do
    ~H"""
    <div
      id="provider-drawer-overlay"
      class="fixed inset-0 z-40 bg-black/50"
      phx-click="close_drawer"
    >
    </div>
    <aside
      id="provider-drawer"
      class="fixed inset-y-0 right-0 z-50 flex w-full max-w-xl flex-col border-l border-base-300 bg-base-100 shadow-2xl"
      phx-window-keydown={if modal_open?(assigns), do: nil, else: "close_drawer"}
      phx-key="Escape"
      role="dialog"
      aria-modal="true"
      aria-label={gettext("Provider configuration")}
    >
      <.drawer_header provider={@provider} base_params={@base_params} />
      <.drawer_tabs provider={@provider} tab={@tab} base_params={@base_params} />

      <div id="provider-drawer-body" class="flex-1 overflow-y-auto p-6">
        <%= case @tab do %>
          <% "keys" -> %>
            <.keys_tab
              provider={@provider}
              stats={@stats}
              keys={@keys}
              keys_usage={@keys_usage}
              keys_breakers={@keys_breakers}
              keys_inflight={@keys_inflight}
              keys_form={@keys_form}
              keys_editing_id={@keys_editing_id}
            />
          <% "models" -> %>
            <.models_tab
              provider={@provider}
              model_count={@model_count}
              models={@models}
              models_api_keys={@models_api_keys}
              models_form={@models_form}
              models_editing_id={@models_editing_id}
              models_key_ids={@models_key_ids}
              models_discovered={@models_discovered}
              models_discovery_status={@models_discovery_status}
              models_market_loading={@models_market_loading}
              models_delete_target={@models_delete_target}
            />
          <% _ -> %>
            <.general_tab
              provider={@provider}
              form={@form}
              builtin?={@builtin?}
              paths_form={@paths_form}
              path_service_rows={@path_service_rows}
              capability_choices={@capability_choices}
              default_timeout_ms={@default_timeout_ms}
              path_override_count={@path_override_count}
            />
        <% end %>
      </div>
    </aside>
    """
  end

  # Escape closes the drawer — unless one of the sections has a modal open on
  # top of it, in which case Escape belongs to the modal.
  defp modal_open?(assigns),
    do: assigns[:keys_form] || assigns[:models_form] || assigns[:models_delete_target]

  ## Header ------------------------------------------------------------------

  defp drawer_header(assigns) do
    ~H"""
    <header class="flex items-start gap-3 border-b border-base-300 p-5">
      <%!-- Chip claro fijo: los logos del catálogo usan fill="currentColor" y
           dentro de un <img> eso resuelve a negro. --%>
      <span class="flex h-10 w-10 shrink-0 items-center justify-center overflow-hidden rounded-lg bg-white">
        <img
          :if={@provider.logo_url}
          src={@provider.logo_url}
          alt=""
          data-logo
          class="h-6 w-6 object-contain"
        />
        <.icon
          name="hero-server-stack"
          class={["h-5 w-5 text-neutral-600", @provider.logo_url && "hidden"]}
        />
      </span>

      <div class="min-w-0 flex-1">
        <div class="flex flex-wrap items-center gap-2">
          <h2 id="drawer-provider-name" class="truncate text-lg font-semibold">
            {@provider.name}
          </h2>
          <span
            id="drawer-provider-status"
            class={[
              "badge badge-sm",
              if(@provider.status == "active", do: "badge-success", else: "badge-ghost")
            ]}
          >
            {if @provider.status == "active", do: gettext("Active"), else: gettext("Disabled")}
          </span>
        </div>

        <div class="mt-1 flex min-w-0 items-center gap-2 text-xs text-base-content/50">
          <code :if={@provider.key} id="drawer-provider-key" class="truncate">
            {@provider.key}
          </code>
          <a
            :if={@provider.doc_url}
            href={@provider.doc_url}
            target="_blank"
            rel="noopener noreferrer"
            class="link link-hover inline-flex shrink-0 items-center gap-1"
            id="drawer-docs"
            title={gettext("Documentation")}
          >
            <.icon name="hero-arrow-top-right-on-square" class="h-3 w-3" /> {gettext("Docs")}
          </a>
        </div>

        <p :if={is_nil(@provider.key)} class="mt-1 text-xs text-base-content/40">
          {gettext("Custom provider")}
        </p>
      </div>

      <button
        type="button"
        phx-click="close_drawer"
        id="drawer-close"
        class="btn btn-circle btn-ghost btn-sm shrink-0"
        aria-label={gettext("Close")}
        title={gettext("Close")}
      >
        <.icon name="hero-x-mark" class="h-4 w-4" />
      </button>
    </header>
    """
  end

  ## Tabs --------------------------------------------------------------------

  defp drawer_tabs(assigns) do
    ~H"""
    <nav
      id="drawer-tabs"
      class="flex items-center gap-1 border-b border-base-300 px-4"
      aria-label={gettext("Provider sections")}
    >
      <.link
        :for={{key, label} <- tabs()}
        patch={drawer_path(@base_params, @provider.id, key)}
        id={"drawer-tab-#{key}"}
        aria-current={if @tab == key, do: "page"}
        class={[
          "-mb-px inline-flex items-center gap-1.5 border-b-2 px-3 py-2 text-sm transition-colors",
          if(@tab == key,
            do: "border-primary font-medium text-primary",
            else: "border-transparent text-base-content/60 hover:text-base-content"
          )
        ]}
      >
        <.icon name={tab_icon(key)} class="h-4 w-4" /> {label}
      </.link>
    </nav>
    """
  end

  defp tabs do
    [
      {"general", gettext("General")},
      {"keys", gettext("API Keys")},
      {"models", gettext("Models")}
    ]
  end

  defp tab_icon("general"), do: "hero-adjustments-horizontal"
  defp tab_icon("keys"), do: "hero-key"
  defp tab_icon("models"), do: "hero-cpu-chip"

  ## General ---------------------------------------------------------------

  defp general_tab(assigns) do
    ~H"""
    <div id="drawer-tab-panel-general" class="space-y-6">
      <%!-- Identidad + límites: un solo form, un solo submit. La identidad de
           un builtin es del catálogo (el changeset la descarta igual): se pinta
           deshabilitada, los límites siempre se pueden editar. --%>
      <.form :if={@form} for={@form} id="drawer-provider-form" phx-submit="save_drawer_provider">
        <section id="drawer-identity" class="space-y-3">
          <h3 class="text-sm font-semibold">{gettext("Identity")}</h3>

          <p :if={@builtin?} id="drawer-identity-readonly" class="text-xs text-base-content/50">
            {gettext("Catalog identity — not editable. Only the limits are edited here.")}
          </p>

          <.input
            field={@form[:name]}
            type="text"
            label={gettext("Name")}
            placeholder="mi-relay"
            disabled={@builtin?}
            hint={
              if @builtin?,
                do: gettext("Catalog identity — not editable."),
                else: gettext("Unique id of the custom provider.")
            }
          />
          <.input
            field={@form[:base_url]}
            type="text"
            label="Base URL"
            placeholder="https://relay.example.com/v1"
            disabled={@builtin?}
            hint={gettext("Base URL (OpenAI-compatible).")}
          />

          <%!-- Capabilities: what the upstream can serve. Identity is
               catalog-owned for builtins, so the group renders for customs only. --%>
          <div :if={!@builtin?} class="border-t border-base-200 pt-4">
            <h3 class="mb-1 text-sm font-semibold">{gettext("Capabilities")}</h3>
            <p class="mb-3 text-xs text-base-content/50">
              {gettext("What this provider can serve. Nothing checked = chat only.")}
            </p>
            <input type="hidden" name="provider[capabilities][]" value="" />
            <div
              id="drawer-provider-capabilities"
              class="grid grid-cols-2 gap-y-2 sm:grid-cols-3"
            >
              <label
                :for={{label, value, icon} <- @capability_choices}
                class="flex cursor-pointer items-center gap-2"
              >
                <input
                  type="checkbox"
                  name="provider[capabilities][]"
                  value={value}
                  checked={value in (@form[:capabilities].value || [])}
                  class="checkbox checkbox-sm"
                />
                <.icon name={icon} class="h-4 w-4 opacity-70" />
                <span class="text-sm">{label}</span>
              </label>
            </div>
          </div>
        </section>

        <%!-- Limites del provider: cada API key las hereda. --%>
        <section id="drawer-limits" class="mt-6 space-y-3 border-t border-base-200 pt-4">
          <h3 class="text-sm font-semibold">{gettext("Provider limits")}</h3>
          <p class="mb-3 text-xs text-base-content/50">
            {gettext(
              "They apply to every API key of this provider, which inherits them. Empty = no limit."
            )}
          </p>
          <div class="grid grid-cols-1 gap-x-4 gap-y-5 sm:grid-cols-2">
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
                  ms: @default_timeout_ms
                )
              }
            />
          </div>
        </section>

        <div class="mt-5 flex justify-end border-t border-base-200 pt-4">
          <button type="submit" id="drawer-save-provider" class="btn btn-primary btn-sm">
            {gettext("Save")}
          </button>
        </div>
      </.form>

      <%!-- Paths por servicio: base_url + path. Vacío = hereda (el path del
           catálogo si el builtin declara uno, si no el default del adapter). --%>
      <section
        :if={@paths_form}
        id="drawer-paths"
        class="space-y-3 border-t border-base-200 pt-4"
      >
        <h3 class="flex items-center gap-2 text-sm font-semibold">
          {gettext("Capabilities")}
          <span
            :if={@path_override_count > 0}
            id="drawer-path-overrides"
            class="badge badge-xs badge-primary"
            title={gettext("Capabilities")}
          >
            {@path_override_count}
          </span>
        </h3>
        <p class="text-xs text-base-content/60">
          {gettext("Path of each service. It resolves as")} <code>base_url</code>
          {gettext("+ path; empty = adapter default.")}
        </p>

        <.form for={@paths_form} id="drawer-paths-form" phx-submit="save_drawer_paths">
          <.input field={@paths_form[:provider_id]} type="hidden" />
          <div class="grid grid-cols-1 gap-x-4 gap-y-5 sm:grid-cols-2">
            <.input
              :for={service <- @path_service_rows}
              field={@paths_form[service.key]}
              type="text"
              label={service.label}
              placeholder={service.placeholder}
              hint={service.hint}
            />
          </div>
          <div class="mt-5 flex justify-end border-t border-base-200 pt-4">
            <button type="submit" id="drawer-save-paths" class="btn btn-primary btn-sm">
              {gettext("Save")}
            </button>
          </div>
        </.form>
      </section>
    </div>
    """
  end

  ## API keys / models -------------------------------------------------------

  # The keys tab IS the shared section (the same one the old page renders): the
  # drawer only adds the count line and the alta button. Provider limits are not
  # repeated here — they live in the General tab, where every key inherits them.
  # While the credential modal is open the panel drops its own Escape handler
  # (see `provider_drawer/1`), so Escape closes the modal, not the drawer.
  defp keys_tab(assigns) do
    ~H"""
    <div id="drawer-tab-panel-keys" class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="min-w-0">
          <p class="text-sm text-base-content/60">
            {gettext("This provider has %{count} API keys.", count: @stats.keys)}
          </p>
          <p
            :if={@stats.errored > 0}
            id="drawer-keys-errored"
            class="text-xs font-semibold text-error"
          >
            {gettext("%{count} in error", count: @stats.errored)}
          </p>
        </div>
        <button
          type="button"
          phx-click="keys_new"
          id={"drawer-new-credential-#{@provider.id}"}
          class="btn btn-primary btn-soft btn-sm"
        >
          <.icon name="hero-plus" class="w-4 h-4" /> {gettext("API key")}
        </button>
      </div>

      <ProviderKeysSection.keys_section
        provider={@provider}
        api_keys={@keys}
        usage={@keys_usage}
        breakers={@keys_breakers}
        inflight={@keys_inflight}
        form={@keys_form}
        editing_id={@keys_editing_id}
      />
    </div>
    """
  end

  # The models tab IS the shared section (the same one the old page renders):
  # the drawer only adds the count line and the alta button. The create/edit
  # form and the delete confirmation are modals on top of the panel — a
  # twelve-field offer form does not fit the narrow body — so the whole CRUD
  # happens without leaving `/catalog/providers`.
  defp models_tab(assigns) do
    ~H"""
    <div id="drawer-tab-panel-models" class="space-y-4">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <p class="text-sm text-base-content/60" id="drawer-models-count">
          {gettext("This provider offers %{count} models.", count: @model_count)}
        </p>
        <button
          type="button"
          phx-click="pm_new"
          id={"drawer-new-model-#{@provider.id}"}
          class="btn btn-primary btn-soft btn-sm"
        >
          <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Model")}
        </button>
      </div>

      <ProviderModelsSection.models_section
        provider={@provider}
        list={@models}
        api_keys={@models_api_keys}
        form={@models_form}
        editing_id={@models_editing_id}
        key_ids={@models_key_ids}
        discovered={@models_discovered}
        discovery_status={@models_discovery_status}
        market_loading={@models_market_loading}
        delete_target={@models_delete_target}
      />
    </div>
    """
  end
end
