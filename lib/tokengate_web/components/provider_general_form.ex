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
  attr :provider_id, :string, required: true
  attr :path_values, :map, default: %{}
  attr :path_service_rows, :list, default: []
  attr :capability_choices, :list, default: []
  attr :decisions_shape?, :boolean, default: false
  attr :default_timeout_ms, :integer, required: true
  attr :default_first_token_ms, :integer, required: true
  attr :path_override_count, :integer, default: 0
  attr :provider_event, :string, required: true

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
            label={gettext("Base URL")}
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
              label={gettext("Max RPM")}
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
              label={gettext("Timeout (ms)")}
              hint={
                gettext("Max wait per response. Empty = global default (%{ms} ms).",
                  ms: @default_timeout_ms
                )
              }
            />
            <.input
              field={@form[:first_token_timeout_ms]}
              type="number"
              label={gettext("First token timeout (ms)")}
              hint={
                gettext(
                  "Max wait for the first stream chunk. Empty = global default (%{ms} ms).",
                  ms: @default_first_token_ms
                )
              }
            />
          </div>
        </section>

        <%!-- Paths por servicio: base_url + path. Vacío = hereda (el path del
             catálogo si el builtin declara uno, si no el default del adapter).
             Viven dentro del mismo form: un solo Save guarda identidad,
             límites, capabilities y paths como una unidad atómica. --%>
        <section
          :if={@path_service_rows != []}
          id={"#{@id_prefix}-paths"}
          class="mt-6 space-y-3 border-t border-base-200 pt-4"
        >
          <h3 class="flex items-center gap-2 text-sm font-semibold">
            {gettext("Service paths")}
            <span
              :if={@path_override_count > 0}
              id={"#{@id_prefix}-path-overrides"}
              class="badge badge-sm badge-primary"
              title={gettext("Service paths")}
            >
              {@path_override_count}
            </span>
          </h3>
          <p class="text-xs text-base-content/60">
            {gettext("Path of each service. It resolves as")} <code>base_url</code>
            {gettext("+ path; empty = adapter default.")}
          </p>

          <input type="hidden" name="paths[provider_id]" value={@provider_id} />

          <%!-- The explicit decisions wire. Only for a row the catalog code
               does not describe (Catalog.customization/1 == nil): a CUSTOM
               host, or a lab models.dev publishes with no customization.
               For the rest the wire is code and the selector would lie.
               "" = inherit: the catalog first, then the decisions path. --%>
          <div :if={@decisions_shape?} id={"#{@id_prefix}-decisions-shape"} class="sm:max-w-xs">
            <.input
              field={@form[:decisions_shape]}
              type="select"
              label={gettext("Decisions wire")}
              hint={
                gettext(
                  "How this server serves decisions. Inherit = the catalog decides, or the decisions path for a custom host."
                )
              }
              options={[
                {gettext("Inherit (automatic)"), ""},
                {"OpenAI Decisions", "openai"},
                {"TypeSafe System One", "systemone"}
              ]}
            />
          </div>

          <div class="grid grid-cols-1 gap-x-4 gap-y-5 sm:grid-cols-2">
            <.input
              :for={service <- @path_service_rows}
              name={"paths[#{service.key}]"}
              value={Map.get(@path_values, service.key, "")}
              type="text"
              label={service.label}
              placeholder={service.placeholder}
              hint={service.hint}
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
    </div>
    """
  end
end
