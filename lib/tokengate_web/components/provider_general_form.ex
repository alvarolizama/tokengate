defmodule TokengateWeb.ProviderGeneralForm do
  @moduledoc """
  The General configuration of one provider: identity (read-only for builtins),
  operational limits and the per-service paths.

  A plain function component used by `TokengateWeb.ProviderDetailLive`: the
  detail page passes the DOM id prefix (so the fields keep their stable ids)
  and the event names its LiveView handles; the component owns no data and
  performs no writes.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  attr :id_prefix, :string, required: true
  attr :form, :any, default: nil
  attr :builtin?, :boolean, default: false
  attr :paths_form, :any, default: nil
  attr :path_service_rows, :list, default: []
  attr :capability_choices, :list, default: []
  attr :default_timeout_ms, :integer, required: true
  attr :path_override_count, :integer, default: 0
  attr :provider_event, :string, required: true
  attr :paths_event, :string, required: true

  def provider_general_form(assigns) do
    ~H"""
    <div id={"#{@id_prefix}-tab-panel-general"} class="space-y-6">
      <%!-- Identidad + límites: un solo form, un solo submit. La identidad de
           un builtin es del catálogo (el changeset la descarta igual): se pinta
           deshabilitada, los límites siempre se pueden editar. --%>
      <.form
        :if={@form}
        for={@form}
        id={"#{@id_prefix}-provider-form"}
        phx-submit={@provider_event}
      >
        <section id={"#{@id_prefix}-identity"} class="space-y-3">
          <h3 class="text-sm font-semibold">{gettext("Identity")}</h3>

          <p
            :if={@builtin?}
            id={"#{@id_prefix}-identity-readonly"}
            class="text-xs text-base-content/50"
          >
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
              id={"#{@id_prefix}-provider-capabilities"}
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
        <section
          id={"#{@id_prefix}-limits"}
          class="mt-6 space-y-3 border-t border-base-200 pt-4"
        >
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
          <button
            type="submit"
            id={"#{@id_prefix}-save-provider"}
            class="btn btn-primary btn-sm"
          >
            {gettext("Save")}
          </button>
        </div>
      </.form>

      <%!-- Paths por servicio: base_url + path. Vacío = hereda (el path del
           catálogo si el builtin declara uno, si no el default del adapter). --%>
      <section
        :if={@paths_form}
        id={"#{@id_prefix}-paths"}
        class="space-y-3 border-t border-base-200 pt-4"
      >
        <h3 class="flex items-center gap-2 text-sm font-semibold">
          {gettext("Capabilities")}
          <span
            :if={@path_override_count > 0}
            id={"#{@id_prefix}-path-overrides"}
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

        <.form
          for={@paths_form}
          id={"#{@id_prefix}-paths-form"}
          phx-submit={@paths_event}
        >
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
            <button type="submit" id={"#{@id_prefix}-save-paths"} class="btn btn-primary btn-sm">
              {gettext("Save")}
            </button>
          </div>
        </.form>
      </section>
    </div>
    """
  end
end
