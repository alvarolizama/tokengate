defmodule TokengateWeb.ActivityKeys do
  @moduledoc """
  The compact API keys card of the personal dashboard: always visible, no modal
  needed to find the keys.

  One row per key — its label, its masked prefix (the token itself is never in
  the DOM after issuance, so there is nothing to copy here), when it was
  created, what it spent in the selected period and a row of icon actions
  (rename, revoke, delete). The creation row sits at the top of the card and
  the token of a new or rotated key is shown once, in the slot above the table.

  The card renders and emits events only: the LiveView owns the security
  decisions (ownership checks, soft-hide vs revoke, the one-time token). The
  full panel — sticky routing and the long form of the same lifecycle — stays
  behind the "Manage keys" button, which the card keeps visible.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents
  import TokengateWeb.TimezoneHelper, only: [format_date: 2]

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"
  attr :keys, :list, required: true, doc: "the user's visible API keys"
  attr :spend, :map, default: %{}, doc: "`%{key_id => figures}` of the selected period"
  attr :new_token, :string, default: nil, doc: "the token of the last creation/rotation, once"
  attr :timezone, :string, default: "Etc/UTC"

  attr :editing_key_id, :string,
    default: nil,
    doc: "the key whose label is being edited inline"

  attr :create_event, :string, default: "create_key"
  attr :revoke_event, :string, default: "revoke_user_key"
  attr :hide_event, :string, default: "hide_user_key"
  attr :rename_event, :string, default: "rename_user_key"
  attr :cancel_rename_event, :string, default: "cancel_rename_key"
  attr :dismiss_event, :string, default: "dismiss_new_key_token"
  attr :manage_event, :string, default: "manage_keys"

  def activity_keys(assigns) do
    ~H"""
    <section id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-key" class="w-5 h-5 text-base-content/60" />
            {gettext("API keys")}
            <span class="badge badge-sm badge-ghost" id={"#{@id}-count"}>
              {length(@keys)}
            </span>
          </h2>
          <button
            type="button"
            phx-click={@manage_event}
            class="btn btn-soft btn-primary btn-xs gap-1.5"
            id={"#{@id}-manage"}
            title={gettext("Sticky routing and the full key panel")}
          >
            <.icon name="hero-adjustments-horizontal" class="w-3.5 h-3.5" />
            <span>{gettext("Manage keys")}</span>
          </button>
        </div>

        <div :if={@new_token} class="alert alert-success py-2" id={"#{@id}-new-token"}>
          <div class="w-full flex flex-col gap-1">
            <p class="text-xs font-semibold">
              {gettext("Copy this key now. It will not be shown again.")}
            </p>
            <div class="flex items-center gap-2">
              <code
                class="flex-1 text-xs font-mono break-all select-all"
                id={"#{@id}-token-value"}
              >
                {@new_token}
              </code>
              <button
                type="button"
                id={"#{@id}-copy-token"}
                aria-label={gettext("Copy the key to the clipboard")}
                title={gettext("Copy the key to the clipboard")}
                phx-hook=".CopyToken"
                data-source={"#{@id}-token-value"}
                data-copied-label={gettext("Copied!")}
                class="btn btn-xs btn-ghost shrink-0"
              >
                <.icon name="hero-clipboard-document" class="w-3.5 h-3.5" />
                <span data-copy-label>{gettext("Copy")}</span>
              </button>
              <button
                type="button"
                phx-click={@dismiss_event}
                class="btn btn-xs btn-ghost shrink-0"
                id={"#{@id}-dismiss-token"}
                aria-label={gettext("Close")}
              >
                <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
              </button>
            </div>
          </div>
        </div>

        <.form
          for={%{}}
          id={"#{@id}-new-form"}
          phx-submit={@create_event}
          class="border-b border-base-200 pb-3"
        >
          <div class="flex items-end gap-2">
            <div class="flex-1">
              <label class="label py-1" for={"#{@id}-new-label"}>
                <span class="label-text text-xs">{gettext("New key")}</span>
              </label>
              <input
                type="text"
                name="key[label]"
                id={"#{@id}-new-label"}
                maxlength="64"
                class="input input-sm input-bordered w-full"
                placeholder={gettext("ci, laptop, server...")}
              />
            </div>
            <button
              type="submit"
              class="btn btn-primary btn-sm"
              id={"#{@id}-create"}
            >
              {gettext("Create key")}
            </button>
          </div>
        </.form>

        <p :if={@keys == []} id={"#{@id}-empty"} class="text-sm text-base-content/40 py-2">
          {gettext("You have no active keys yet.")}
        </p>

        <table :if={@keys != []} class="table table-sm">
          <thead>
            <tr>
              <th>{gettext("Name")}</th>
              <th>{gettext("Prefix")}</th>
              <th>{gettext("Created")}</th>
              <th class="text-right">{gettext("Spend in the period")}</th>
              <th class="text-right">
                <span class="sr-only">{gettext("Actions")}</span>
              </th>
            </tr>
          </thead>
          <tbody id={"#{@id}-rows"}>
            <tr :for={key <- @keys} id={"#{@id}-row-#{key.id}"}>
              <td class="min-w-0">
                <div
                  :if={@editing_key_id == key.id}
                  class="flex items-center gap-1"
                  id={"#{@id}-rename-form-#{key.id}"}
                >
                  <.form
                    for={%{}}
                    as={nil}
                    id={"#{@id}-rename-#{key.id}"}
                    phx-submit={@rename_event}
                    class="flex items-center gap-1"
                  >
                    <input type="hidden" name="key-id" value={key.id} />
                    <input
                      type="text"
                      name="key[label]"
                      value={key.label || ""}
                      maxlength="64"
                      placeholder={gettext("ci, laptop, server...")}
                      class="input input-xs input-bordered w-40 font-mono"
                    />
                    <button type="submit" class="btn btn-xs btn-primary" title={gettext("Save")}>
                      <.icon name="hero-check" class="w-3.5 h-3.5" />
                    </button>
                  </.form>
                  <button
                    type="button"
                    phx-click={@cancel_rename_event}
                    class="btn btn-xs btn-ghost"
                    id={"#{@id}-cancel-rename-#{key.id}"}
                    title={gettext("Cancel")}
                  >
                    <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
                  </button>
                </div>
                <span :if={@editing_key_id != key.id} class="text-sm font-medium truncate">
                  {key.label || gettext("no label")}
                </span>
              </td>
              <td>
                <code class="text-xs font-mono text-base-content/60" id={"#{@id}-key-text-#{key.id}"}>
                  {masked(key)}
                </code>
              </td>
              <td class="text-xs text-base-content/50 whitespace-nowrap">
                {format_date(key.inserted_at, @timezone)}
              </td>
              <td class="text-right font-mono tabular-nums text-xs">
                <span id={"#{@id}-key-spend-#{key.id}"}>{spend(@spend, key.id)}</span>
              </td>
              <td class="text-right w-0">
                <div class="flex items-center justify-end gap-1">
                  <button
                    :if={@rename_event && @editing_key_id != key.id}
                    type="button"
                    phx-click={@rename_event}
                    phx-value-key-id={key.id}
                    class="btn btn-xs btn-ghost"
                    id={"#{@id}-rename-key-#{key.id}"}
                    title={gettext("Rename this key")}
                    aria-label={gettext("Rename this key")}
                  >
                    <.icon name="hero-pencil-square" class="w-3.5 h-3.5" />
                  </button>
                  <button
                    type="button"
                    phx-click={@revoke_event}
                    phx-value-key-id={key.id}
                    class="btn btn-xs btn-ghost text-warning"
                    id={"#{@id}-revoke-key-#{key.id}"}
                    title={gettext("Revoke this key")}
                    aria-label={gettext("Revoke this key")}
                    data-confirm={
                      gettext("Revoke this key? A new one is issued and this token stops working.")
                    }
                  >
                    <.icon name="hero-arrow-path" class="w-3.5 h-3.5" />
                  </button>
                  <button
                    type="button"
                    phx-click={@hide_event}
                    phx-value-key-id={key.id}
                    class="btn btn-xs btn-ghost text-error"
                    id={"#{@id}-hide-key-#{key.id}"}
                    title={gettext("Delete this key")}
                    aria-label={gettext("Delete this key")}
                    data-confirm={
                      gettext(
                        "Delete this key? It disappears from the listings and its token stops working; historical consumption is preserved."
                      )
                    }
                  >
                    <.icon name="hero-trash" class="w-3.5 h-3.5" />
                  </button>
                </div>
              </td>
            </tr>
          </tbody>
        </table>

        <p class="text-[11px] text-base-content/40" id={"#{@id}-help"}>
          {gettext(
            "Revoke issues a new key and voids the previous one · Delete hides the key from the listings and preserves historical consumption."
          )}
        </p>
      </div>
    </section>
    """
  end

  ## Figures -----------------------------------------------------------------

  # Only the prefix is known to the page: the token stops being readable the
  # moment it is issued, so the mask is the honest thing to render.
  defp masked(%{key_prefix: prefix}) when is_binary(prefix) and prefix != "",
    do: prefix <> "••••"

  defp masked(_key), do: "—"

  defp spend(spend, key_id) do
    case Map.get(spend, key_id) do
      %{cost_usd: cost} = row ->
        "#{Stats.money(cost)} · #{Stats.format_number(Map.get(row, :requests, 0))} req"

      _no_traffic ->
        "—"
    end
  end
end
