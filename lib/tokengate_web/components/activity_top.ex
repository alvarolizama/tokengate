defmodule TokengateWeb.ActivityTop do
  @moduledoc """
  What the others consumed: the ranking of the peers of the same kind, one row
  per subject with its position, its requests and its cost.

  The rows arrive already loaded (`top` of
  `Tokengate.Metrics.Activity.for_subject/2`); the small toggle only re-sorts
  them in the component — switching between cost and requests never runs a
  query, and the cost order is the bundle's own order.

  The current user's row is highlighted (`subject?`), and a row with no label
  (the subject had no traffic in the window, so its own row was appended
  without a name) reads "You" instead of an empty cell.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"
  attr :rows, :list, required: true, doc: "`Activity.Consumer` rows of the `top` ranking"

  attr :sort, :atom,
    default: :cost,
    values: [:cost, :requests],
    doc: "the measure the table is ordered by"

  attr :window_label, :string, default: nil, doc: "the period, for the hint"

  def activity_top(assigns) do
    assigns = assign(assigns, :rows, ranked(assigns.rows, assigns.sort))

    ~H"""
    <section id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-users" class="w-5 h-5 text-base-content/60" />
            {gettext("What the others consumed")}
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {gettext("top 10 · %{window} · your row is highlighted",
              window: @window_label || gettext("the period")
            )}
          </span>
        </div>

        <div class="join" id={"#{@id}-sort"} role="group">
          <button
            type="button"
            id={"#{@id}-sort-cost"}
            phx-click="sort_top"
            phx-value-sort="cost"
            aria-pressed={to_string(@sort == :cost)}
            class={["btn btn-xs join-item", if(@sort == :cost, do: "btn-primary", else: "btn-ghost")]}
          >
            {gettext("By cost")}
          </button>
          <button
            type="button"
            id={"#{@id}-sort-requests"}
            phx-click="sort_top"
            phx-value-sort="requests"
            aria-pressed={to_string(@sort == :requests)}
            class={[
              "btn btn-xs join-item",
              if(@sort == :requests, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {gettext("By requests")}
          </button>
        </div>

        <div
          :if={@rows == []}
          id={"#{@id}-empty"}
          class="text-xs text-base-content/40 py-4 text-center"
        >
          {gettext("No consumption in this period")}
        </div>

        <table :if={@rows != []} class="table table-sm">
          <thead>
            <tr>
              <th class="w-16">{gettext("#")}</th>
              <th>{gettext("User")}</th>
              <th class="text-right">{gettext("Requests")}</th>
              <th class="text-right">{gettext("Cost")}</th>
            </tr>
          </thead>
          <tbody id={"#{@id}-rows"}>
            <tr
              :for={{row, position} <- @rows}
              id={"#{@id}-row-#{row.id || "unknown"}"}
              data-subject={to_string(row.subject?)}
              class={row.subject? && "bg-primary/10 font-semibold"}
            >
              <td class="font-mono tabular-nums text-base-content/60">{position}</td>
              <td>
                <div class="flex items-center gap-2 min-w-0">
                  <span class="truncate">{row.label || gettext("You")}</span>
                  <span
                    :if={row.subject?}
                    id={"#{@id}-row-#{row.id || "unknown"}-you"}
                    class="badge badge-xs badge-primary shrink-0"
                  >
                    {gettext("You")}
                  </span>
                </div>
              </td>
              <td class="text-right font-mono tabular-nums">
                <span id={"#{@id}-row-#{row.id || "unknown"}-requests"}>
                  {Stats.format_number(row.requests || 0)}
                </span>
              </td>
              <td class="text-right font-mono tabular-nums">
                <span id={"#{@id}-row-#{row.id || "unknown"}-cost"}>
                  {Stats.money(row.cost_usd || Decimal.new(0))}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>
    """
  end

  ## Order -------------------------------------------------------------------

  # The rows are sorted here, in memory: one bundle per period, no query per
  # toggle. The cost order ties on requests (the same rule the bundle's own
  # ranking uses), and the requests order ties on cost, so the list never
  # flickers between two equivalent rows on re-sort.
  defp ranked(rows, :requests) do
    rows
    |> Enum.sort(fn a, b ->
      case {a.requests || 0, b.requests || 0} do
        {left, right} when left > right -> true
        {left, right} when left < right -> false
        _equal -> compare_cost(a, b) != :lt
      end
    end)
    |> Enum.with_index(1)
  end

  defp ranked(rows, _cost) do
    rows
    |> Enum.sort(fn a, b ->
      case compare_cost(a, b) do
        :gt -> true
        :lt -> false
        :eq -> (a.requests || 0) >= (b.requests || 0)
      end
    end)
    |> Enum.with_index(1)
  end

  defp compare_cost(a, b) do
    Decimal.compare(a.cost_usd || Decimal.new(0), b.cost_usd || Decimal.new(0))
  end
end
