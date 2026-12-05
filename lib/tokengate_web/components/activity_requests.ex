defmodule TokengateWeb.ActivityRequests do
  @moduledoc """
  The requests that cost the most or failed during the period, with a search
  box.

  Overview has no "live log" — a closed window does not have a newest request
  that matters — so it lists what deserves a look instead: the priciest rows
  and the ones that answered with an error. Both lists arrive already loaded
  from the existing `Tokengate.Logs` listing over the period (`:from`/`:to`,
  `:status_class` and `:limit`, newest first), so "most expensive" ranks the
  most expensive among the rows that listing returns; the card only sorts,
  switches and filters them.

  The search runs over the rows already in the socket: the form fires
  `filter_requests` and nothing is re-read. The sort state travels in the URL
  like every other table of `/stats`, and a patch that only carries it never
  reloads data.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  @limit 10

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"
  attr :rows, :list, required: true, doc: "the period's requests, most expensive first"
  attr :failed, :list, required: true, doc: "the period's failed requests"
  attr :mode, :atom, default: :cost, values: [:cost, :errors], doc: "active list"
  attr :search, :string, default: "", doc: "free text over the rows already loaded"
  attr :form, :any, required: true, doc: "`to_form/2` of the search box"
  attr :sort_field, :atom, default: :provider_cost_usd, doc: "sort field of the table"
  attr :sort_direction, :atom, default: :desc, doc: "sort direction of the table"
  attr :window_label, :string, default: nil, doc: "the period, for the hint"

  attr :cost_limit, :integer,
    default: 500,
    doc: "how many newest requests of the period the cost ranking looks at"

  attr :failed_limit, :integer,
    default: 20,
    doc: "how many newest failed requests of the period are listed"

  def activity_requests(assigns) do
    rows =
      assigns
      |> active_rows()
      |> Enum.filter(&matches?(&1, assigns.search))
      |> Stats.sort_rows(assigns.sort_field, assigns.sort_direction)
      |> Enum.take(@limit)

    window = assigns.window_label || gettext("the period")

    # The cost ranking only sees the newest `cost_limit` rows of the period:
    # the hint says so instead of promising the priciest request of the period.
    hint =
      if assigns.mode == :cost do
        gettext("the most expensive among the latest %{count} requests of the period · %{window}",
          count: Stats.format_number(assigns.cost_limit),
          window: window
        )
      else
        gettext("the latest %{count} requests with errors of the period · %{window}",
          count: Stats.format_number(assigns.failed_limit),
          window: window
        )
      end

    assigns = assign(assigns, rows: rows, hint: hint)

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-magnifying-glass" class="w-5 h-5 text-base-content/60" />
            {gettext("Most expensive or failed requests")}
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {@hint}
          </span>
        </div>

        <div class="flex flex-wrap items-center justify-between gap-2">
          <div class="join" id={"#{@id}-modes"} role="tablist">
            <button
              type="button"
              id={"#{@id}-mode-cost"}
              phx-click="requests_mode"
              phx-value-mode="cost"
              aria-pressed={to_string(@mode == :cost)}
              class={[
                "btn btn-xs join-item",
                if(@mode == :cost, do: "btn-primary", else: "btn-ghost")
              ]}
            >
              {gettext("Most expensive")}
            </button>
            <button
              type="button"
              id={"#{@id}-mode-errors"}
              phx-click="requests_mode"
              phx-value-mode="errors"
              aria-pressed={to_string(@mode == :errors)}
              class={[
                "btn btn-xs join-item",
                if(@mode == :errors, do: "btn-primary", else: "btn-ghost")
              ]}
            >
              {gettext("With errors")}
            </button>
          </div>

          <.form
            for={@form}
            id={"#{@id}-search-form"}
            phx-change="filter_requests"
            phx-debounce="200"
          >
            <.input
              field={@form[:q]}
              type="search"
              id={"#{@id}-search"}
              placeholder={gettext("Filter model, subject or provider")}
              autocomplete="off"
              class="input input-xs input-bordered w-56"
            />
          </.form>
        </div>

        <table class="w-full text-xs" id={"#{@id}-table"}>
          <thead>
            <tr class="text-[10px] uppercase tracking-wide text-base-content/40">
              <th class="text-left font-normal py-1">{gettext("When")}</th>
              <th class="text-left font-normal">{gettext("Model")}</th>
              <th class="text-left font-normal">{gettext("Subject")}</th>
              <th class="text-left font-normal">{gettext("Provider")}</th>
              <th class="text-right font-normal">{gettext("Status")}</th>
              <th class="text-right font-normal">
                <button
                  type="button"
                  id={"#{@id}-sort-latency"}
                  phx-click="sort"
                  phx-value-table={@id}
                  phx-value-field="latency_ms"
                  class="link link-hover"
                >
                  {gettext("Latency")}
                </button>
              </th>
              <th class="text-right font-normal">
                <button
                  type="button"
                  id={"#{@id}-sort-cost"}
                  phx-click="sort"
                  phx-value-table={@id}
                  phx-value-field="provider_cost_usd"
                  class="link link-hover"
                >
                  {gettext("Cost")}
                </button>
              </th>
            </tr>
          </thead>
          <tbody>
            <%= if @rows == [] do %>
              <tr>
                <td colspan="7" id={"#{@id}-empty"} class="py-4 text-center text-base-content/40">
                  {gettext("No requests match")}
                </td>
              </tr>
            <% end %>
            <%= for {log, index} <- Enum.with_index(@rows) do %>
              <tr id={"#{@id}-row-#{index}"} class="border-t border-base-200/60">
                <td class="py-1.5 whitespace-nowrap text-base-content/50">
                  {Stats.format_dt(log.inserted_at)}
                </td>
                <td class="truncate max-w-[160px]" title={log.model_requested}>
                  {log.model_requested || log.model_responded || "—"}
                </td>
                <td class="truncate max-w-[160px]" title={subject(log)}>{subject(log)}</td>
                <td class="truncate max-w-[120px]">{provider_name(log)}</td>
                <td
                  id={"#{@id}-row-#{index}-status"}
                  class={["text-right font-mono", status_class(log.status_code)]}
                >
                  {log.status_code}
                </td>
                <td class="text-right font-mono text-base-content/50 tabular-nums">
                  {Stats.format_ms(log.latency_ms)}
                </td>
                <td
                  id={"#{@id}-row-#{index}-cost"}
                  class="text-right font-mono tabular-nums text-warning"
                >
                  {Stats.money(log.provider_cost_usd)}
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  ## Rows --------------------------------------------------------------------

  defp active_rows(%{mode: :errors, failed: rows}), do: rows
  defp active_rows(%{rows: rows}), do: rows

  defp matches?(_log, search) when search in [nil, ""], do: true

  defp matches?(log, search) do
    needle = search |> String.trim() |> String.downcase()

    if needle == "" do
      true
    else
      [
        log.model_requested,
        log.model_responded,
        subject(log),
        provider_name(log),
        log.client_agent
      ]
      |> Enum.any?(fn value ->
        is_binary(value) and String.contains?(String.downcase(value), needle)
      end)
    end
  end

  defp subject(log) do
    case Map.get(log, :service) do
      %{name: name} when is_binary(name) ->
        gettext("svc · %{name}", name: name)

      _service ->
        case Map.get(log, :group_member) do
          %{user: %{email: email}} when is_binary(email) -> email
          _member -> "—"
        end
    end
  end

  defp provider_name(log) do
    case Map.get(log, :provider) do
      %{name: name} when is_binary(name) -> name
      _provider -> "—"
    end
  end

  defp status_class(code) when is_integer(code) and code >= 400, do: "text-warning"
  defp status_class(_code), do: "text-success"
end
