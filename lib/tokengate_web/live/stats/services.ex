defmodule TokengateWeb.StatsLive.Services do
  @moduledoc """
  Sección services de /stats. Template renderizado por
  `TokengateWeb.StatsLive` vía `<.live_component>`; helpers de formato
  vía `TokengateWeb.StatsHelpers`.

  La tarjeta del listado (cabecera, buscador, CSV, totales y "Ver más") vive
  en `Stats.ranked_list_card`; esta sección aporta el cálculo de filas y las
  columnas de la tabla (incluida la columna de presupuesto mensual).
  """
  use TokengateWeb, :html

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :breakdown_service, :any, required: true
  attr :service_budgets, :any, default: []
  attr :list_search, :any, default: ""
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true

  def services(assigns) do
    ~H"""
    <%!-- El buscador filtra las filas en el render: no toca la DB ni las
           claves del DashboardCache. --%>
    <%!-- El denominador del Share es el total del PERÍODO; el pie suma
         sólo las filas visibles (lo que el usuario está mirando). --%>
    <% period_total = Stats.breakdown_total(@breakdown_service) %>
    <% rows =
      Enum.filter(@breakdown_service, &Stats.matches?(@list_search, &1.service_name)) %>
    <% service_total = Stats.breakdown_total(rows) %>
    <% list_rows = Stats.shown_rows(rows, "service-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="service"
      icon="hero-wrench-screwdriver"
      title={gettext("Services")}
      csv_type="services"
      period={@period}
      search_placeholder={gettext("Filter by service…")}
      list_search={@list_search}
      has_data={Stats.has_data?(@breakdown_service)}
      no_data_text={gettext("No data for this period.")}
      table_id="service-table"
      rows={rows}
      list_rows={list_rows}
      totals_data={service_total}
      total_line={gettext("Total · %{count} services", count: length(rows))}
    >
      <:description>
        {gettext(
          "One row per service with its basic information in the period (%{period}). The name opens the detail: its metrics and the models it serves.",
          period: Stats.period_label(@period)
        )}
      </:description>
      <:totals>
        <span>
          <span class="text-base-content/40">{gettext("Requests")}</span>
          <span class="ml-1">{Stats.format_number(service_total.request_count)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cost")}</span>
          <span class="ml-1">{Stats.money(service_total.cost_usd)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens in")}</span>
          <span class="ml-1">{Stats.format_number(service_total.prompt_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens out")}</span>
          <span class="ml-1">{Stats.format_number(service_total.completion_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens total")}</span>
          <span class="ml-1">{Stats.format_number(Stats.total_tokens(service_total))}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cache %")}</span>
          <span class="ml-1">
            {Stats.cache_hit_pct(
              service_total.prompt_tokens,
              service_total.cache_read_tokens
            )}
          </span>
        </span>
      </:totals>
      <:table>
        <.table
          id="service-table"
          rows={list_rows}
          row_id={fn row -> "bd-service-#{row.service_id}" end}
          sort_field={Stats.sort_field_of(@sorts, "service-table", :cost_usd)}
          sort_direction={Stats.sort_direction_of(@sorts, "service-table", :desc)}
          sort_table_id="service-table"
          sort_event="sort"
        >
          <:col :let={row} label={gettext("Service")} field={:service_name}>
            <.link
              navigate={~p"/stats/services/#{row.service_id}?period=#{@period}"}
              class="link link-hover font-medium"
              id={"service-link-#{row.service_id}"}
              title={gettext("Open the service full stats page")}
            >
              {row.service_name}
            </.link>
          </:col>
          <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
            <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
          </:col>
          <:col :let={row} label={gettext("Cost")} field={:cost_usd} align="right">
            <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
          </:col>
          <:col :let={row} label={gettext("Share")} align="right">
            <span class="font-mono tabular-nums text-base-content/70">
              {Stats.cost_share_pct(row.cost_usd, period_total.cost_usd)}%
            </span>
          </:col>
          <:col :let={row} label={gettext("Cost / req")} align="right">
            <span class="font-mono tabular-nums text-base-content/70">
              {Stats.cost_per_request(row.cost_usd, row.request_count)}
            </span>
          </:col>
          <:col :let={row} label={gettext("Tokens in")} field={:prompt_tokens} align="right">
            <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
          </:col>
          <:col
            :let={row}
            label={gettext("Tokens out")}
            field={:completion_tokens}
            align="right"
          >
            <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
          </:col>
          <:col
            :let={row}
            label={gettext("Cache %")}
            align="right"
            tooltip={gettext("Percentage of prompt tokens with cache hit")}
          >
            <span class="font-mono tabular-nums">
              {Stats.cache_hit_pct(row.prompt_tokens, Map.get(row, :cache_read_tokens, 0))}
            </span>
          </:col>
          <:col
            :let={row}
            label={gettext("Tokens total")}
            field={:total_tokens}
            align="right"
            tooltip={Stats.total_tokens_hint()}
          >
            <span class="font-mono tabular-nums">{Stats.format_number(Stats.total_tokens(row))}</span>
          </:col>
          <:col :let={row} label={gettext("Errors")} field={:error_count} align="right">
            <% errs = Map.get(row, :error_count, 0) %>
            <span class={["font-mono tabular-nums", errs > 0 && "text-warning"]}>
              {Stats.format_number(errs)}
            </span>
          </:col>
          <:col :let={row} label={gettext("TPS")} field={:avg_tps} align="right">
            <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
          </:col>
          <:col
            :let={row}
            label={gettext("Budget · month")}
            tooltip={gettext("Calendar-month spend vs the service monthly cap")}
          >
            <%= if budget = service_budget_for(@service_budgets, row.service_id) do %>
              <div class="flex items-center gap-2 min-w-[150px]">
                <Stats.budget_bar
                  compact
                  spend={budget.monthly_spend_usd}
                  limit={budget.monthly_limit_usd}
                  pct={budget.monthly_pct}
                />
                <Stats.budget_badge pct={budget.monthly_pct} />
              </div>
            <% else %>
              <span class="text-base-content/30">—</span>
            <% end %>
          </:col>
          <:empty>
            <Stats.ranked_list_table_empty id="service-list-empty" />
          </:empty>
        </.table>
      </:table>
    </Stats.ranked_list_card>
    """
  end

  defp service_budget_for(rows, service_id) do
    Enum.find(rows, fn row -> row.service.id == service_id end)
  end
end
