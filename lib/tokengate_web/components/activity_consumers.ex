defmodule TokengateWeb.ActivityConsumers do
  @moduledoc """
  Who is consuming, one tab per dimension: users, services, models and
  providers.

  All four lists arrive already loaded, so the tab is only an assign: switching
  it never runs a query. Every row shows its requests, its cost and the change
  of that cost against the window before; a consumer that had no traffic in
  that window renders `—`, never an invented zero.

  The same card serves both time scales: Live ranks a 15 minute window, and
  Overview the whole period (`mode: :period`), where each row carries the
  figure of the previous period and its change. Users, services and models are
  `Activity.Consumer` rows; providers are the package's `Activity.Provider`
  rows in now mode — no previous window there — and `Activity.Consumer` rows in
  period mode, where the previous period is known.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias Tokengate.Metrics.Activity.Consumer
  alias TokengateWeb.StatsHelpers, as: Stats

  @tabs [:users, :services, :models, :providers]

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"
  attr :tab, :atom, required: true, values: @tabs, doc: "active tab"
  attr :users, :list, required: true, doc: "`Activity.Consumer` rows"
  attr :services, :list, required: true, doc: "`Activity.Consumer` rows"
  attr :models, :list, required: true, doc: "`Activity.Consumer` rows"
  attr :providers, :list, required: true, doc: "`Activity.Provider` or Consumer rows"
  attr :window_minutes, :integer, default: 15, doc: "length of the window, for the labels"

  attr :mode, :atom,
    default: :now,
    values: [:now, :period],
    doc: ":now ranks the live window; :period compares against the previous period"

  attr :window_label, :string, default: nil, doc: "the period, for the labels"

  attr :show_tabs, :boolean,
    default: true,
    doc:
      "false renders the active tab only — the personal dashboard shows a single dimension " <>
        "and must not offer buttons it does not handle"

  attr :title, :string, default: nil, doc: "replaces the card heading for a single dimension"

  def activity_consumers(assigns) do
    assigns =
      assigns
      |> assign(:tabs, @tabs)
      |> assign(:rows, rows(assigns))

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-users" class="w-5 h-5 text-base-content/60" />
            <%= if @title do %>
              {@title}
            <% else %>
              {gettext("Who is consuming")}
            <% end %>
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            <%= if @mode == :period do %>
              {gettext("top 10 · %{window} · change vs the previous period",
                window: @window_label || gettext("the period")
              )}
            <% else %>
              {gettext("top 10 · last %{mins} min · change vs the %{mins} min before",
                mins: @window_minutes
              )}
            <% end %>
          </span>
        </div>

        <div :if={@show_tabs} class="join" id={"#{@id}-tabs"} role="tablist">
          <button
            :for={tab <- @tabs}
            type="button"
            role="tab"
            id={"#{@id}-tab-#{tab}"}
            phx-click="activity_consumers_tab"
            phx-value-tab={tab}
            aria-pressed={to_string(tab == @tab)}
            class={[
              "btn btn-xs join-item",
              if(tab == @tab, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {tab_label(tab)}
          </button>
        </div>

        <div id={"#{@id}-panel"} data-tab={@tab}>
          <%= if @rows == [] do %>
            <p id={"#{@id}-empty"} class="text-xs text-base-content/40 py-4 text-center">
              <%= if @mode == :period do %>
                {gettext("No consumption in this period")}
              <% else %>
                {gettext("No consumption in the last %{mins} min", mins: @window_minutes)}
              <% end %>
            </p>
          <% else %>
            <ul class="divide-y divide-base-200/60">
              <li
                :for={{row, index} <- Enum.with_index(@rows)}
                id={"#{@id}-row-#{index}"}
                class="py-1.5 flex items-center justify-between gap-2 text-xs"
              >
                <div class="min-w-0 flex-1">
                  <.subject row={row} />
                  <span
                    class="text-[10px] text-base-content/50 tabular-nums"
                    id={"#{@id}-row-#{index}-requests"}
                  >
                    {gettext("%{count} req", count: Stats.format_number(row.requests))}
                  </span>
                </div>
                <div class="text-right shrink-0 font-mono tabular-nums">
                  <div
                    class="font-semibold text-warning"
                    id={"#{@id}-row-#{index}-cost"}
                    title={row.previous_label}
                  >
                    {Stats.money(row.cost_usd)}
                  </div>
                  <div
                    id={"#{@id}-row-#{index}-trend"}
                    class={["text-[10px]", trend_class(row.delta)]}
                  >
                    {trend_label(row.delta)}
                  </div>
                </div>
              </li>
            </ul>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  ## One row's subject -------------------------------------------------------

  attr :row, :map, required: true

  defp subject(%{row: %{href: nil}} = assigns) do
    ~H"""
    <span class="font-medium truncate block" title={@row.label}>
      {@row.label}
    </span>
    <span :if={@row.sublabel} class="block text-[10px] text-base-content/40 truncate">
      {@row.sublabel}
    </span>
    """
  end

  defp subject(assigns) do
    ~H"""
    <.link
      navigate={@row.href}
      class="link link-hover font-medium truncate block"
      title={@row.label}
    >
      {@row.label}
    </.link>
    <span :if={@row.sublabel} class="block text-[10px] text-base-content/40 truncate">
      {@row.sublabel}
    </span>
    """
  end

  ## Rows --------------------------------------------------------------------

  defp rows(%{tab: :users, users: rows}),
    do: Enum.map(rows, &consumer_row(&1, "/stats/users/"))

  defp rows(%{tab: :services, services: rows}),
    do: Enum.map(rows, &consumer_row(&1, "/stats/services/"))

  defp rows(%{tab: :models, models: rows}), do: Enum.map(rows, &consumer_row(&1, nil))

  defp rows(%{tab: :providers, providers: rows}), do: Enum.map(rows, &provider_row/1)

  defp consumer_row(consumer, prefix) do
    %{
      id: consumer.id,
      label: consumer.label || "—",
      sublabel: consumer.sublabel,
      href: href(prefix, consumer.id),
      requests: consumer.requests || 0,
      cost_usd: consumer.cost_usd || Decimal.new(0),
      delta: get(consumer.deltas, :cost_usd),
      previous_label: previous_label(get(consumer.previous, :cost_usd))
    }
  end

  # Period mode ranks providers through `Activity.consumers/2`, so the row is a
  # `Consumer` and carries the previous period like every other dimension.
  defp provider_row(%Consumer{} = consumer), do: consumer_row(consumer, "/stats/providers/")

  # Provider rows of `now/1` carry the current window only: no previous
  # figures, so the trend renders `—` instead of a made-up comparison.
  defp provider_row(provider) do
    %{
      id: provider.id,
      label: provider.name || provider.key || "—",
      sublabel: provider.key,
      href: nil,
      requests: provider.requests || 0,
      cost_usd: provider.cost_usd || Decimal.new(0),
      delta: nil,
      previous_label: nil
    }
  end

  defp href(_prefix, nil), do: nil
  defp href(nil, _id), do: nil
  defp href(prefix, id), do: prefix <> id

  defp get(nil, _key), do: nil
  defp get(map, key) when is_map(map), do: Map.get(map, key)

  defp previous_label(%Decimal{} = cost), do: Stats.money(cost)
  defp previous_label(_cost), do: nil

  ## Labels ------------------------------------------------------------------

  defp tab_label(:users), do: gettext("Users")
  defp tab_label(:services), do: gettext("Services")
  defp tab_label(:models), do: gettext("Models")
  defp tab_label(:providers), do: gettext("Providers")

  defp trend_label(nil), do: "—"
  defp trend_label(delta) when delta > 0, do: "+" <> percent(delta)
  defp trend_label(delta), do: percent(delta)

  defp percent(value), do: :erlang.float_to_binary(value * 1.0, decimals: 1) <> "%"

  defp trend_class(nil), do: "text-base-content/30"
  defp trend_class(delta) when delta > 0, do: "text-warning"
  defp trend_class(delta) when delta < 0, do: "text-success"
  defp trend_class(_delta), do: "text-base-content/40"
end
