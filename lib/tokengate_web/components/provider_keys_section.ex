defmodule TokengateWeb.ProviderKeysSection do
  @moduledoc """
  API keys (upstream credentials) of ONE provider — list, create/edit modal and
  every lifecycle action, rendered inside the provider detail page.

  The host is the API Keys tab of the provider detail page
  (`TokengateWeb.ProviderDetailLive`, `/catalog/providers/:id/keys`). The
  LiveView keeps owning the socket; this module owns the keys state, the event
  handlers and the markup.

  A key is deliberately thin — an alias plus a secret. The operational limits
  (RPM, concurrency, per-user concurrency, receive timeout) belong to the
  provider and every one of its keys inherits them; the General tab of the
  detail page owns them.

  ## State

  Everything lives in `:keys_*` assigns so the section never collides with the
  host's own assigns (`ProvidersLive` already has a global `:breaker_statuses`
  and an `:credential_inflight` for its table):

    * `:keys_provider` — the provider of the section
    * `:keys_list` — its keys, in the context's order
    * `:keys_usage` — `%{key_id => [upstream_model]}`
    * `:keys_breakers` — `%{key_id => :closed | :open | :half_open}`
    * `:keys_inflight` — `%{key_id => count}` of open upstream connections
    * `:keys_form` / `:keys_editing_id` — the create/edit modal

  ## Events

  Namespaced with the `keys_` prefix (`keys_new`, `keys_save`, `keys_toggle`,
  `keys_set_default`, `keys_move`, `keys_reactivate`, `keys_reset_breaker`,
  `keys_delete`, `keys_cancel`, `keys_edit`): `ProvidersLive` already fires its
  own `confirm_delete`, `toggle_provider`, … and the two must not meet.

  `handle_event/3` answers `{:ok, socket, changed?}` when the event is ours and
  `:ignore` otherwise, so the host can refresh whatever it shows next to the
  keys (the provider counters and the section counts) only after a write
  actually landed.

  ## Default key vs the ordered pool

  The list is the provider's fallback chain: the router walks it in order and
  the head (position 1) is the default, so `keys_move` rewrites the chain in
  the context and the default follows the new head.

  `providers.default_api_key_id` is the key a model inherits when its
  `use_default_api_key` is true. A model can instead mount an ORDERED pool of
  keys (`provider_model_api_keys`), which is why every row lists the models it
  serves: deleting a key leaves those models without a lane, and the context
  disables them — the flash says how many.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import Phoenix.Component
  import Phoenix.LiveView, only: [put_flash: 3]
  import TokengateWeb.CoreComponents
  import TokengateWeb.Audit, only: [audit: 5]

  alias Tokengate.Providers
  alias Tokengate.Providers.ProviderApiKey

  @inflight_refresh_ms 250

  ## Data loading ---------------------------------------------------------

  @doc """
  Loads the keys of `provider` into the section's assigns.

  One call per load point: the detail page's `handle_params/3`. The data still
  comes from the `Providers` context — the section only shapes it for the view.
  """
  @spec load(Phoenix.LiveView.Socket.t(), struct()) :: Phoenix.LiveView.Socket.t()
  def load(socket, provider) do
    api_keys = Providers.list_api_keys_for_provider(provider.id)
    provider_models = Providers.list_provider_models(provider.id)

    # One Registry sweep for every breaker state instead of a call per key;
    # unknown keys default to :closed.
    breaker_statuses =
      Tokengate.Routing.CircuitBreakerManager.status_all()
      |> then(fn all -> Map.new(api_keys, &{&1.id, Map.get(all, &1.id, :closed)}) end)

    socket
    |> assign(:keys_provider, provider)
    |> assign(:keys_list, api_keys)
    |> assign(:keys_usage, key_usage(provider_models))
    |> assign(:keys_breakers, breaker_statuses)
    |> assign_new(:keys_form, fn -> nil end)
    |> assign_new(:keys_editing_id, fn -> nil end)
    |> assign_inflight()
  end

  @doc """
  Opens the alta modal when the URL asks for it (`?new=1`).

  Activating a catalog provider lands the operator one keystroke away from
  typing the secret instead of having to find the button; the detail page
  honours the query param.
  """
  def open_new_form(socket, true) do
    changeset =
      Providers.change_api_key(%ProviderApiKey{
        provider_id: socket.assigns.keys_provider.id,
        status: "active"
      })

    socket
    |> assign(:keys_form, to_form(changeset, as: :credential))
    |> assign(:keys_editing_id, nil)
  end

  def open_new_form(socket, _flag), do: socket

  @doc "Drops the create/edit modal state (Cancel, and leaving the tab)."
  def close_form(socket) do
    socket
    |> assign(:keys_form, nil)
    |> assign(:keys_editing_id, nil)
  end

  # Which models each key serves: an explicit pool mount
  # (`provider_model_api_keys`, preloaded in order) or the provider's default
  # key inherited by a `use_default_api_key: true` model. Built in one pass over
  # the offers, never a query per row.
  defp key_usage(provider_models) do
    Enum.reduce(provider_models, %{}, fn provider_model, acc ->
      keys =
        if provider_model.use_default_api_key do
          case provider_model.provider && provider_model.provider.default_api_key do
            %ProviderApiKey{} = key -> [key]
            _ -> []
          end
        else
          provider_model.api_key_links
          |> Enum.sort_by(& &1.position)
          |> Enum.map(& &1.api_key)
          |> Enum.reject(&is_nil/1)
        end

      Enum.reduce(keys, acc, fn key, inner ->
        Map.update(inner, key.id, [provider_model.upstream_model], fn models ->
          [provider_model.upstream_model | models]
        end)
      end)
    end)
    |> Map.new(fn {key_id, models} -> {key_id, Enum.reverse(Enum.uniq(models))} end)
  end

  ## Live in-flight refresh -------------------------------------------------

  @doc "Recomputes the per-key in-flight counts from the in-memory table."
  def assign_inflight(socket) do
    credential_counts =
      Tokengate.Logs.Inflight.count_by_credential()
      |> Map.new(fn %{credential_id: id, count: n} -> {id, n} end)

    assign(socket, :keys_inflight, credential_counts)
  end

  @doc """
  Coalesces rapid `:inflight_started`/`:inflight_done` bursts into one refresh.

  The host LiveView already owns the PubSub subscription; it forwards the
  messages here so the section never subscribes twice.
  """
  def schedule_inflight_refresh(socket) do
    if socket.assigns[:keys_inflight_scheduled] do
      socket
    else
      Process.send_after(self(), :refresh_inflight, @inflight_refresh_ms)
      assign(socket, :keys_inflight_scheduled, true)
    end
  end

  @doc "Refresh tick for the scheduled in-flight recompute."
  def refresh_inflight(socket) do
    socket
    |> assign(:keys_inflight_scheduled, false)
    |> assign_inflight()
  end

  ## Events ---------------------------------------------------------------

  @doc """
  Handles one keys event on behalf of the host LiveView.

  `{:ok, socket, changed?}` when the event is ours (`changed?` is true when the
  write landed and the host should refresh its own counters), `:ignore`
  otherwise.
  """
  @spec handle_event(Phoenix.LiveView.Socket.t(), String.t(), map()) ::
          {:ok, Phoenix.LiveView.Socket.t(), boolean()} | :ignore
  def handle_event(socket, "keys_new", _params) do
    {:ok, open_new_form(socket, true), false}
  end

  # Every handler that names a key goes through `with_api_key/3`: the id is
  # cast (a hand-typed or non-UUID id is an ordinary miss, not a CastError that
  # kills the LiveView) and the row must belong to THIS provider — an id from
  # another provider is not a key the operator can see, let alone toggle or
  # delete. A miss answers with a flash and the socket survives.
  def handle_event(socket, "keys_edit", %{"id" => key_id}) do
    case fetch_api_key(socket, key_id) do
      {:ok, key} -> {:ok, open_edit_form(socket, key), false}
      :error -> {:ok, key_missing(socket), false}
    end
  end

  def handle_event(socket, "keys_cancel", _params) do
    {:ok, close_form(socket), false}
  end

  def handle_event(socket, "keys_save", %{"credential" => params}) do
    # Only the two operator fields survive. `provider_id`, `status` and the
    # error bookkeeping are server-set, so a forged submit cannot re-parent the
    # key or flip its lifecycle state.
    attrs = Map.take(params, ["name", "api_key_encrypted"])

    case socket.assigns[:keys_editing_id] do
      nil ->
        create(socket, attrs)

      key_id ->
        with_api_key(socket, key_id, fn socket, key -> update_credential(socket, key, attrs) end)
    end
  end

  def handle_event(socket, "keys_save", _params) do
    {:ok, put_flash(socket, :error, gettext("The credential form is missing.")), false}
  end

  # The provider's default key is what every `use_default_api_key: true` model
  # inherits: pointing it at another key is a provider-level change, not a key
  # edit, so it has its own event.
  def handle_event(socket, "keys_set_default", %{"id" => key_id}) do
    with_api_key(socket, key_id, &set_default_key/2)
  end

  # The list is the provider's fallback chain: position 1 is the default and
  # the router walks the rest in order, so moving a key is a context write
  # (serialized under the provider lock, and repointing the default when the
  # head changes). Only the two directions the UI renders are accepted.
  def handle_event(socket, "keys_move", %{"id" => key_id, "direction" => direction})
      when direction in ["up", "down"] do
    with_api_key(socket, key_id, fn socket, key ->
      move_credential(socket, key, if(direction == "up", do: :up, else: :down))
    end)
  end

  def handle_event(socket, "keys_toggle", %{"id" => key_id}) do
    with_api_key(socket, key_id, &toggle_credential/2)
  end

  def handle_event(socket, "keys_reactivate", %{"id" => key_id}) do
    with_api_key(socket, key_id, &reactivate_credential/2)
  end

  def handle_event(socket, "keys_reset_breaker", %{"id" => key_id}) do
    with_api_key(socket, key_id, &reset_breaker/2)
  end

  def handle_event(socket, "keys_delete", %{"id" => key_id}) do
    with_api_key(socket, key_id, &delete_credential/2)
  end

  def handle_event(_socket, _event, _params), do: :ignore

  ## Key actions -----------------------------------------------------------

  defp with_api_key(socket, key_id, fun) do
    case fetch_api_key(socket, key_id) do
      {:ok, key} -> fun.(socket, key)
      :error -> {:ok, key_missing(socket), false}
    end
  end

  defp open_edit_form(socket, key) do
    socket
    |> assign(:keys_form, to_form(edit_changeset(key), as: :credential))
    |> assign(:keys_editing_id, key.id)
  end

  defp create(socket, attrs) do
    # The provider is the section's, never the hidden form field: creating a key
    # under another provider would hand it the operator's secret.
    attrs = Map.put(attrs, "provider_id", provider(socket).id)

    case Providers.create_api_key(attrs) do
      {:ok, key} ->
        audit(socket, "credential.create", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name
        })

        socket =
          socket
          |> put_flash(:info, "Credencial creada.")
          |> close_form()
          |> reload()

        {:ok, socket, true}

      {:error, changeset} ->
        {:ok, assign(socket, :keys_form, to_form(changeset, as: :credential)), false}
    end
  end

  defp update_credential(socket, key, attrs) do
    # A blank secret on edit means "keep the current one": the field is dropped
    # instead of cast, so an empty submit never overwrites the stored key.
    rotated? = present?(attrs["api_key_encrypted"])
    attrs = if rotated?, do: attrs, else: Map.drop(attrs, ["api_key_encrypted"])

    case Providers.update_api_key(key, attrs) do
      {:ok, updated} ->
        audit(socket, "credential.update", "credential", updated.id, %{
          "provider_id" => updated.provider_id,
          "name" => updated.name,
          "key_rotated" => rotated?
        })

        socket =
          socket
          |> put_flash(:info, "Credencial actualizada.")
          |> close_form()
          |> reload()

        {:ok, socket, true}

      {:error, changeset} ->
        {:ok, assign(socket, :keys_form, to_form(changeset, as: :credential)), false}
    end
  end

  defp set_default_key(socket, key) do
    case Providers.set_default_api_key(provider(socket), key) do
      {:ok, provider} ->
        audit(socket, "credential.set_default", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name
        })

        socket =
          socket
          |> assign(:keys_provider, provider)
          |> put_flash(:info, "API key marcada como default.")
          |> reload()

        {:ok, socket, true}

      {:error, _reason} ->
        {:ok, put_flash(socket, :error, gettext("Could not set the default API key.")), false}
    end
  end

  # Moves a key one slot along the chain. The context rewrites positions 1..N
  # and repoints the default at the new head, so the section reloads from it —
  # provider struct included: `default_api_key_id` mirrors position 1.
  defp move_credential(socket, key, direction) do
    case Providers.move_api_key(provider(socket), key.id, direction) do
      {:ok, _keys} ->
        audit(socket, "credential.move", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name,
          "direction" => Atom.to_string(direction)
        })

        {:ok, reload_provider(socket), true}

      # Already at that edge: the UI disables those buttons, and a forged
      # event changes nothing.
      {:error, :noop} ->
        {:ok, socket, false}

      {:error, _reason} ->
        {:ok, put_flash(socket, :error, gettext("Could not move the credential.")), false}
    end
  end

  # Keys in "error" state cannot be toggled — they must be reactivated.
  defp toggle_credential(socket, %ProviderApiKey{status: "error"}) do
    {:ok, put_flash(socket, :error, gettext("This credential is in error. Use Reactivate.")),
     false}
  end

  defp toggle_credential(socket, key) do
    new_status = if key.status == "active", do: "disabled", else: "active"

    case Providers.update_api_key(key, %{status: new_status}) do
      {:ok, _} ->
        audit(socket, "credential.toggle_status", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name,
          "status" => new_status
        })

        socket =
          socket
          |> put_flash(
            :info,
            "Credencial #{if(new_status == "active", do: "activada", else: "desactivada")}."
          )
          |> reload()

        {:ok, socket, true}

      {:error, _} ->
        {:ok, put_flash(socket, :error, gettext("Could not update the credential.")), false}
    end
  end

  defp reactivate_credential(socket, %ProviderApiKey{status: "error"} = key) do
    case Providers.reactivate_api_key(key) do
      {:ok, _} ->
        audit(socket, "credential.reactivate", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name
        })

        socket =
          socket
          |> put_flash(:info, "Credencial reactivada.")
          |> reload()

        {:ok, socket, true}

      {:error, _} ->
        {:ok, put_flash(socket, :error, gettext("Could not reactivate the credential.")), false}
    end
  end

  defp reactivate_credential(socket, _key) do
    {:ok, put_flash(socket, :error, gettext("Only credentials in error can be reactivated.")),
     false}
  end

  defp reset_breaker(socket, key) do
    Tokengate.Routing.CircuitBreakerManager.reset(key.id)

    audit(socket, "credential.breaker_reset", "credential", key.id, %{
      "provider_id" => key.provider_id,
      "name" => key.name
    })

    socket =
      socket
      |> put_flash(:info, "Circuit breaker reseteado.")
      |> reload()

    {:ok, socket, true}
  end

  # `delete_api_key/1` clears the links and the provider's default pointer in
  # one transaction and then disables every offer left without keys. That
  # silent side effect is the one thing the operator must know: the flash says
  # how many offers were disabled.
  defp delete_credential(socket, key) do
    case Providers.delete_api_key(key) do
      {:ok, _} ->
        audit(socket, "credential.delete", "credential", key.id, %{
          "provider_id" => key.provider_id,
          "name" => key.name
        })

        socket =
          socket
          |> put_flash(:info, delete_flash(provider(socket).id))
          |> reload()

        {:ok, socket, true}

      {:error, _} ->
        {:ok, put_flash(socket, :error, gettext("Could not delete the credential.")), false}
    end
  end

  defp delete_flash(provider_id) do
    disabled =
      provider_id
      |> Providers.list_provider_models()
      |> Enum.count(&(not &1.enabled and Providers.effective_api_keys(&1) == []))

    case disabled do
      0 ->
        "Credencial eliminada."

      n ->
        ngettext(
          "Credencial eliminada. %{count} modelo quedó sin keys y fue desactivado.",
          "Credencial eliminada. %{count} modelos quedaron sin keys y fueron desactivados.",
          n,
          count: n
        )
    end
  end

  ## Private helpers -------------------------------------------------------

  defp provider(socket), do: socket.assigns.keys_provider

  # A write landed: the list (and the provider's default pointer) may have
  # moved, so the section reloads from the context.
  defp reload(socket), do: load(socket, provider(socket))

  # A move can repoint the default key (`providers.default_api_key_id` mirrors
  # position 1), so both the chain and the provider struct come back fresh;
  # a provider deleted meanwhile falls back to the plain reload.
  defp reload_provider(socket) do
    case Providers.get_provider(provider(socket).id) do
      nil -> reload(socket)
      provider -> load(socket, provider)
    end
  end

  # Resolves a key id against THIS section's provider. The cast happens first
  # because `Repo.get/2` raises `Ecto.Query.CastError` on a non-UUID id;
  # ownership is checked here so no handler can be pointed at another
  # provider's key. Missing and foreign ids answer the same way on purpose: the
  # client learns nothing about keys it cannot see.
  defp fetch_api_key(socket, key_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(key_id),
         %ProviderApiKey{provider_id: provider_id} = key <- Providers.get_api_key(uuid),
         true <- provider_id == provider(socket).id do
      {:ok, key}
    else
      _ -> :error
    end
  end

  defp key_missing(socket) do
    put_flash(socket, :error, gettext("This API key does not belong to this provider."))
  end

  # The edit form is built from the row with the secret field cleared: the
  # stored key never reaches the DOM. `update/3` drops a blank secret, so
  # clearing it here cannot erase the stored one (and the password input drops
  # `value` on top of this, see `CoreComponents.input/1`).
  defp edit_changeset(key) do
    key
    |> Providers.change_api_key()
    |> Ecto.Changeset.force_change(:api_key_encrypted, nil)
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  @doc "Mask an api key for display: show only the last 4 chars."
  def mask_key(nil), do: "—"
  def mask_key(""), do: "—"
  def mask_key(key) when byte_size(key) <= 4, do: "****"

  def mask_key(key) do
    len = String.length(key)

    String.slice(key, len - 4, 4)
    |> then(&"••••••#{&1}")
  end

  @doc "Human-readable label for circuit breaker state."
  def breaker_label(:closed), do: gettext("Closed")
  def breaker_label(:open), do: gettext("Open")
  def breaker_label(:half_open), do: "Half-Open"
  def breaker_label(_), do: "—"

  @doc "Human-readable label for the lifecycle status of a key."
  def credential_status_label("active"), do: gettext("Active")
  def credential_status_label("disabled"), do: gettext("Disabled")
  def credential_status_label("error"), do: gettext("Error")
  def credential_status_label(_), do: "—"

  @doc """
  Badge class for the lifecycle status of a key: error is red (the key was
  rejected upstream and needs Reactivate), disabled is muted, active green.
  """
  def credential_status_class("error"), do: "badge-error"
  def credential_status_class("disabled"), do: "badge-warning"
  def credential_status_class(_), do: "badge-success"

  @doc "True when this key is the provider's default (inherited by its models)."
  def default_key?(provider, key), do: provider.default_api_key_id == key.id

  @doc "The models a key serves, as a human list ([] when it serves none)."
  def usage_for(usage_map, key_id), do: Map.get(usage_map, key_id, [])

  ## Render ----------------------------------------------------------------

  @doc """
  The keys of one provider: the create/edit modal and the compact list.

  It renders inside the API Keys tab of the detail page: the models each key
  serves and its in-flight count sit under the alias, the actions stay inline.
  The ids and the events are the section contract (`ProviderDetailLive`
  dispatches them here).
  """
  attr :provider, :any, required: true
  attr :api_keys, :list, required: true
  attr :usage, :map, required: true
  attr :breakers, :map, required: true
  attr :inflight, :map, required: true
  attr :form, :any, default: nil
  attr :editing_id, :any, default: nil

  def keys_section(assigns) do
    ~H"""
    <div class="space-y-4" id={"keys-section-#{@provider.id}"}>
      <%!-- Credential form (create / edit) — modal --%>
      <.modal
        :if={@form}
        id="credential-form-modal"
        title={
          if @editing_id,
            do: gettext("Edit credential"),
            else: gettext("New credential")
        }
        on_close="keys_cancel"
        max_w="max-w-2xl"
      >
        <.form for={@form} id="credential-form" phx-submit="keys_save">
          <.input field={@form[:provider_id]} type="hidden" />
          <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-5">
            <.input
              field={@form[:name]}
              type="text"
              label="Alias"
              placeholder={gettext("Production")}
              hint={gettext("Name to identify this credential.")}
            />
            <.input
              field={@form[:api_key_encrypted]}
              type="password"
              label={"#{gettext("API key")}#{if @editing_id, do: gettext(" (leave empty = unchanged)"), else: ""}"}
              placeholder={
                if @editing_id,
                  do: gettext("sk-... (leave empty to keep)"),
                  else: "sk-..."
              }
              hint={
                if @editing_id,
                  do: gettext("Only if you want to change it."),
                  else: gettext("The token the provider gives you (sk-...).")
              }
            />
          </div>
          <div class="flex gap-2 pt-4 mt-5 border-t border-base-200 justify-end">
            <button type="button" phx-click="keys_cancel" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button type="submit" class="btn btn-primary btn-sm" id="save-credential-btn">
              {(@editing_id && gettext("Update")) || gettext("Save")}
            </button>
          </div>
        </.form>
      </.modal>

      <%!-- The keys of THIS provider. The secret is NEVER rendered whole:
           `mask_key/1` leaves only the last 4 characters. --%>
      <div
        class="card bg-base-100 border border-base-300 shadow-sm overflow-x-auto"
        id={"keys-panel-#{@provider.id}"}
      >
        <div
          :if={@api_keys == []}
          class="text-center py-10 text-base-content/40"
          id="keys-table-empty"
        >
          <div id="keys-empty">
            <.icon name="hero-key" class="w-10 h-10 mx-auto mb-2 opacity-40" />
            <p>{gettext("This provider has no API keys yet.")}</p>
          </div>
        </div>
        <ul :if={@api_keys != []} id="keys-table" class="divide-y divide-base-200">
          <li
            :for={{key, index} <- Enum.with_index(@api_keys)}
            id={"credential-#{key.id}"}
            class="flex flex-wrap items-start gap-2 px-3 py-2.5"
          >
            <div class="min-w-0 flex-1 space-y-1">
              <div class="flex flex-wrap items-center gap-1.5">
                <p class="truncate text-sm font-medium">{key.name || "—"}</p>
                <span
                  :if={default_key?(@provider, key)}
                  id={"default-badge-#{key.id}"}
                  class="badge badge-xs badge-primary"
                  title={gettext("Models that inherit the default key use this one")}
                >
                  {gettext("Default")}
                </span>
                <span class={["badge badge-xs", credential_status_class(key.status)]}>
                  {credential_status_label(key.status)}
                </span>
              </div>

              <code class="block text-xs font-mono text-base-content/60">
                {mask_key(key.api_key_encrypted)}
              </code>

              <div class="flex flex-wrap items-center gap-2">
                <% breaker = Map.get(@breakers, key.id, :closed) %>
                <span
                  class={[
                    "badge badge-xs",
                    breaker == :closed && "badge-success",
                    breaker == :open && "badge-error",
                    breaker == :half_open && "badge-warning"
                  ]}
                  id={"credential-breaker-#{key.id}"}
                >
                  {breaker_label(breaker)}
                </span>
                <button
                  :if={breaker != :closed}
                  phx-click="keys_reset_breaker"
                  phx-value-id={key.id}
                  class="btn btn-xs btn-ghost"
                  id={"reset-breaker-#{key.id}"}
                  title={gettext("Reset circuit breaker")}
                  aria-label={gettext("Reset circuit breaker")}
                >
                  <.icon name="hero-arrow-path" class="w-3.5 h-3.5" /> {gettext("Reset")}
                </button>

                <% models = usage_for(@usage, key.id) %>
                <span
                  :if={models != []}
                  id={"credential-usage-#{key.id}"}
                  class="truncate text-[11px] text-base-content/50"
                  title={Enum.join(models, ", ")}
                >
                  {Enum.join(models, ", ")}
                </span>

                <% inflight = Map.get(@inflight, key.id, 0) %>
                <span
                  :if={inflight > 0}
                  class="badge badge-xs badge-primary gap-1"
                  title={gettext("In flight")}
                  id={"credential-inflight-#{key.id}"}
                >
                  <.icon name="hero-bolt" class="w-3 h-3" /> {inflight}
                </span>
              </div>
            </div>

            <div class="flex shrink-0 items-center gap-1">
              <.move_key_buttons
                key={key}
                first?={index == 0}
                last?={index == length(@api_keys) - 1}
              />
              <.key_actions provider={@provider} key={key} />
            </div>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  attr :key, :any, required: true
  attr :first?, :boolean, required: true
  attr :last?, :boolean, required: true

  # The list is the provider's fallback chain, so a row can move one slot up or
  # down. The edges are disabled: the head already is the first attempt and the
  # tail the last one, so there is nowhere to move.
  defp move_key_buttons(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="keys_move"
      phx-value-id={@key.id}
      phx-value-direction="up"
      disabled={@first?}
      class="btn btn-xs btn-ghost disabled:opacity-25"
      id={"keys-move-up-#{@key.id}"}
      title={gettext("Move up")}
      aria-label={gettext("Move up")}
    >
      <.icon name="hero-chevron-up" class="w-3.5 h-3.5" />
    </button>
    <button
      type="button"
      phx-click="keys_move"
      phx-value-id={@key.id}
      phx-value-direction="down"
      disabled={@last?}
      class="btn btn-xs btn-ghost disabled:opacity-25"
      id={"keys-move-down-#{@key.id}"}
      title={gettext("Move down")}
      aria-label={gettext("Move down")}
    >
      <.icon name="hero-chevron-down" class="w-3.5 h-3.5" />
    </button>
    """
  end

  attr :provider, :any, required: true
  attr :key, :any, required: true

  # Row actions of one key.
  defp key_actions(assigns) do
    ~H"""
    <button
      :if={!default_key?(@provider, @key)}
      phx-click="keys_set_default"
      phx-value-id={@key.id}
      class="btn btn-xs btn-ghost"
      id={"set-default-#{@key.id}"}
      title={gettext("Set as default")}
      aria-label={gettext("Set as default")}
    >
      <.icon name="hero-star" class="w-3.5 h-3.5" />
    </button>
    <%= if @key.status == "error" do %>
      <button
        phx-click="keys_reactivate"
        phx-value-id={@key.id}
        class="btn btn-xs btn-ghost text-warning"
        id={"reactivate-credential-#{@key.id}"}
        title={gettext("Reactivate")}
        aria-label={gettext("Reactivate")}
      >
        <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
      </button>
    <% else %>
      <button
        phx-click="keys_toggle"
        phx-value-id={@key.id}
        class="btn btn-xs btn-ghost"
        id={"toggle-credential-btn-#{@key.id}"}
        title={
          if @key.status == "active",
            do: gettext("Disable"),
            else: gettext("Enable")
        }
        aria-label={
          if @key.status == "active",
            do: gettext("Disable"),
            else: gettext("Enable")
        }
      >
        <.icon
          name={if @key.status == "active", do: "hero-pause", else: "hero-play"}
          class="w-3.5 h-3.5"
        />
      </button>
    <% end %>
    <button
      phx-click="keys_edit"
      phx-value-id={@key.id}
      class="btn btn-xs btn-ghost"
      id={"edit-credential-#{@key.id}"}
      title={gettext("Edit")}
      aria-label={gettext("Edit")}
    >
      <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
    </button>
    <button
      phx-click="keys_delete"
      phx-value-id={@key.id}
      data-confirm={gettext("Delete this credential?")}
      class="btn btn-xs btn-ghost text-error"
      id={"delete-credential-#{@key.id}"}
      title={gettext("Delete")}
      aria-label={gettext("Delete")}
    >
      <.icon name="hero-trash" class="w-3.5 h-3.5" />
    </button>
    """
  end
end
