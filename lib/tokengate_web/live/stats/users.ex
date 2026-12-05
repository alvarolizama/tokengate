defmodule TokengateWeb.StatsLive.Users do
  @moduledoc """
  Sección users de /stats — consumo consolidado por USUARIO (una fila por
  usuario, agregando todas sus membresías de perfil de límites), no por membresía.

  Template renderizado por `TokengateWeb.StatsLive` vía import; helpers de
  formato vía `TokengateWeb.StatsHelpers`.

  La tarjeta del listado (cabecera, buscador, CSV, totales y "Ver más") vive
  en `Stats.ranked_list_card`; esta sección aporta el cálculo de filas y las
  columnas de la tabla (incluida la columna de crédito del ciclo).
  """
  use TokengateWeb, :html

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :breakdown_user, :any, required: true
  attr :budgets_by_user, :any, default: %{}
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :list_search, :any, required: true
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true

  def users(assigns) do
    ~H"""
    <%!-- El buscador filtra las filas en el render (correo o nombre): no
         toca la DB ni las claves del DashboardCache. --%>
    <%!-- El denominador del Share es el total del PERÍODO (la lista
         completa), no el del filtro: escribir en el buscador no puede
         inflar el reparto de cada fila al 100%. El pie de la tabla sí
         suma lo visible, que es lo que el usuario está mirando. --%>
    <% period_total = Stats.breakdown_total(@breakdown_user) %>
    <% rows =
      Enum.filter(
        @breakdown_user,
        &Stats.matches?(@list_search, [&1.user_email, &1.user_name])
      ) %>
    <% user_total = Stats.breakdown_total(rows) %>
    <% list_rows = Stats.shown_rows(rows, "user-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="user"
      icon="hero-users"
      title={gettext("Users")}
      csv_type="users"
      period={@period}
      search_placeholder={gettext("Filter by email or name…")}
      list_search={@list_search}
      has_data={Stats.has_data?(@breakdown_user)}
      no_data_text={gettext("No data for this period.")}
      table_id="user-table"
      rows={rows}
      list_rows={list_rows}
      totals_data={user_total}
      total_line={gettext("Total · %{count} users", count: length(rows))}
    >
      <:description>
        {gettext(
          "One row per user with its basic information in the period (%{period}). It consolidates their limit profile and the name opens the detail: their metrics and their last requests.",
          period: Stats.period_label(@period)
        )}
      </:description>
      <:totals>
        <span>
          <span class="text-base-content/40">{gettext("Requests")}</span>
          <span class="ml-1">{Stats.format_number(user_total.request_count)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cost")}</span>
          <span class="ml-1">{Stats.money(user_total.cost_usd)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens in")}</span>
          <span class="ml-1">{Stats.format_number(user_total.prompt_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens out")}</span>
          <span class="ml-1">{Stats.format_number(user_total.completion_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens total")}</span>
          <span class="ml-1">{Stats.format_number(Stats.total_tokens(user_total))}</span>
        </span>
      </:totals>
      <:table>
        <.table
          id="user-table"
          rows={list_rows}
          row_id={fn row -> "bd-user-#{row.user_id}" end}
          sort_field={Stats.sort_field_of(@sorts, "user-table", :cost_usd)}
          sort_direction={Stats.sort_direction_of(@sorts, "user-table", :desc)}
          sort_table_id="user-table"
          sort_event="sort"
        >
          <:col :let={row} label={gettext("User")} field={:user_email}>
            <.link
              navigate={~p"/stats/users/#{row.user_id}?period=#{@period}"}
              class="link link-hover font-medium"
              id={"user-link-#{row.user_id}"}
            >
              {row.user_email}
            </.link>
          </:col>
          <:col :let={row} label={gettext("Limit profiles")}>
            <div class="flex flex-wrap gap-1">
              <Stats.group_link
                :for={group <- row.groups}
                group_id={group.id}
                name={group.name}
                period={@period}
                id={"user-group-#{row.user_id}-#{group.id}"}
              />
            </div>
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
          <:col :let={row} label={gettext("Cache %")} align="right">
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
          <:col :let={row} label={gettext("Cost / req")} align="right">
            <span class="font-mono tabular-nums text-base-content/70">
              {Stats.cost_per_request(row.cost_usd, row.request_count)}
            </span>
          </:col>
          <:col
            :let={row}
            label={gettext("Credit · cycle")}
            tooltip={
              gettext(
                "The user spend against their effective monthly cap (their own or inherited from their monthly budget) in the current cycle. With no applicable budget: top-ups only."
              )
            }
          >
            <%= if budget = @budgets_by_user[row.user_id] do %>
              <div class="flex items-center gap-2 min-w-[150px]">
                <Stats.budget_bar
                  compact
                  spend={budget.monthly_usd}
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
            <Stats.ranked_list_table_empty id="user-list-empty" />
          </:empty>
        </.table>
      </:table>
    </Stats.ranked_list_card>
    """
  end
end
