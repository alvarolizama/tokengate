defmodule TokengateWeb.StatsLive.Providers do
  @moduledoc """
  Sección providers (Infra) de /stats. Template renderizado por
  `TokengateWeb.StatsLive` vía `<.live_component>`; helpers de formato
  vía `TokengateWeb.StatsHelpers`.

  El ranking de proveedores vivía en el Resumen (`:index`) y se movió acá
  para no recomputar el `percentile_cont` sobre todo el período en cada
  recarga del broadcast `logs:new`.

  Se renderiza como una TABLA ÚNICA: puesto (medalla oro/plata/bronce en el
  top 3) + nombre + la información básica de cada proveedor. El nombre es el
  enlace al detalle (`/stats/providers/:id?period=…`), donde viven sus
  métricas, sus modelos y quién lo usa. El buscador filtra por nombre en vivo
  y el período se elige en el selector del hub, que sigue visible acá.

  La tarjeta del listado (cabecera, buscador, CSV, totales y "Ver más") vive
  en `Stats.ranked_list_card`; esta sección aporta el cálculo de filas, la
  clasificación por score y las columnas de la tabla.
  """
  use TokengateWeb, :html

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :provider_ranking, :any, required: true
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :list_search, :any, required: true
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true

  def providers(assigns) do
    ~H"""
    <%!-- El puesto se toma de la clasificación completa por score, no del
         listado ordenado o filtrado: el puesto de cada proveedor no
         cambia porque el usuario ordene o escriba en el buscador. --%>
    <% ranks =
      @provider_ranking
      |> Enum.sort_by(&{if(&1.score, do: 0, else: 1), -(&1.score || 0), &1.provider_name})
      |> Enum.map(& &1.provider_id)
      |> Enum.with_index(1)
      |> Map.new() %>
    <%!-- El denominador del Share es el costo del PERÍODO (ranking
         completo), no el del filtro; el pie suma las filas visibles. --%>
    <% period_cost =
      Enum.reduce(@provider_ranking, Decimal.new(0), fn r, acc ->
        Decimal.add(acc, Map.get(r, :cost_usd, Decimal.new(0)))
      end) %>
    <% rows =
      Enum.filter(
        @provider_ranking,
        &Stats.matches?(@list_search, &1.provider_name)
      ) %>
    <% total_cost =
      Enum.reduce(rows, Decimal.new(0), fn r, acc ->
        Decimal.add(acc, Map.get(r, :cost_usd, Decimal.new(0)))
      end) %>
    <% total_requests = Enum.reduce(rows, 0, &(&1.request_count + &2)) %>
    <% total_errors = Enum.reduce(rows, 0, &(&1.error_count + &2)) %>
    <% total_prompt = Enum.reduce(rows, 0, &(Map.get(&1, :prompt_tokens, 0) + &2)) %>
    <% total_completion = Enum.reduce(rows, 0, &(Map.get(&1, :completion_tokens, 0) + &2)) %>
    <% total_tokens = Enum.reduce(rows, 0, &(Stats.total_tokens(&1) + &2)) %>
    <% list_rows = Stats.shown_rows(rows, "provider-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="provider"
      icon="hero-trophy"
      title={gettext("Providers")}
      csv_type="providers"
      period={@period}
      search_placeholder={gettext("Filter by provider…")}
      list_search={@list_search}
      has_data={Stats.has_data?(@provider_ranking)}
      no_data_text={gettext("No data in this period.")}
      table_id="provider-table"
      rows={rows}
      list_rows={list_rows}
      totals_data={
        if rows != [], do: %{requests: total_requests, errors: total_errors, cost: total_cost}
      }
      total_line={gettext("Total · %{count} providers", count: length(rows))}
    >
      <:description>
        {gettext(
          "One row per provider with its basic information in the period (%{period}). The podium is marked with a medal and the name opens the detail: its metrics, its models and the users, services and limit profiles that use it.",
          period: Stats.period_label(@period)
        )}
      </:description>
      <:totals>
        <span>
          <span class="text-base-content/40">{gettext("Requests")}</span>
          <span class="ml-1">{Stats.format_number(total_requests)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cost")}</span>
          <span class="ml-1">{Stats.money(total_cost)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens in")}</span>
          <span class="ml-1">{Stats.format_number(total_prompt)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens out")}</span>
          <span class="ml-1">{Stats.format_number(total_completion)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens total")}</span>
          <span class="ml-1">{Stats.format_number(total_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Failures")}</span>
          <span class="ml-1">
            {Stats.format_percent(
              if(total_requests > 0, do: total_errors / total_requests, else: 0.0)
            )}
          </span>
        </span>
      </:totals>
      <:table>
        <.table
          id="provider-table"
          rows={list_rows}
          row_id={fn row -> "provider-ranking-row-#{row.provider_id}" end}
          sort_field={Stats.sort_field_of(@sorts, "provider-table", :score)}
          sort_direction={Stats.sort_direction_of(@sorts, "provider-table", :desc)}
          sort_table_id="provider-table"
          sort_event="sort"
        >
          <:col :let={row} label={gettext("Rank")} align="center">
            <span class="inline-flex w-6 justify-center">
              <%= if rank = Map.get(ranks, row.provider_id) do %>
                <Stats.medal rank={rank} />
              <% end %>
            </span>
          </:col>
          <:col :let={row} label={gettext("Provider")} field={:provider_name}>
            <.link
              patch={~p"/stats/providers/#{row.provider_id}?period=#{@period}"}
              class="link link-hover font-medium inline-flex items-center gap-2"
              id={"provider-link-#{row.provider_id}"}
            >
              <Stats.provider_logo logo_url={row.provider_logo_url} />
              {Stats.provider_label(row.provider_name)}
              <.icon name="hero-chevron-right" class="w-3.5 h-3.5 text-base-content/40" />
            </.link>
          </:col>
          <:col :let={row} label={gettext("Tier")} align="right">
            <span class={["badge badge-sm", Stats.tier_badge_class(row.tier)]}>{row.tier}</span>
          </:col>
          <:col :let={row} label={gettext("Score")} field={:score} align="right">
            <span class="font-mono tabular-nums">{row.score || "—"}</span>
          </:col>
          <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
            <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
          </:col>
          <:col :let={row} label={gettext("Cost")} field={:cost_usd} align="right">
            <span class="font-mono tabular-nums">
              {Stats.money(Map.get(row, :cost_usd, Decimal.new(0)))}
            </span>
          </:col>
          <:col :let={row} label={gettext("Share")} align="right">
            <span class="font-mono tabular-nums text-base-content/70">
              {Stats.cost_share_pct(Map.get(row, :cost_usd, Decimal.new(0)), period_cost)}%
            </span>
          </:col>
          <:col :let={row} label={gettext("Cost / req")} align="right">
            <span class="font-mono tabular-nums text-base-content/70">
              {Stats.cost_per_request(
                Map.get(row, :cost_usd, Decimal.new(0)),
                row.request_count
              )}
            </span>
          </:col>
          <:col :let={row} label={gettext("Failures")} field={:error_rate} align="right">
            <span class={[
              "font-mono tabular-nums",
              row.error_rate >= 0.05 && "text-error",
              row.error_rate > 0 && row.error_rate < 0.05 && "text-warning"
            ]}>
              {Stats.format_percent(row.error_rate)}
            </span>
          </:col>
          <:col :let={row} label={gettext("Latency")} field={:avg_latency_ms} align="right">
            <span class="font-mono tabular-nums">{Stats.format_ms(row.avg_latency_ms)}</span>
          </:col>
          <:col :let={row} label={gettext("P95")} field={:p95_latency_ms} align="right">
            <span class="font-mono tabular-nums">{Stats.format_ms(row.p95_latency_ms)}</span>
          </:col>
          <:col :let={row} label={gettext("TTFT")} field={:avg_ttft_ms} align="right">
            <span class="font-mono tabular-nums">{Stats.format_ms(row.avg_ttft_ms)}</span>
          </:col>
          <:col :let={row} label={gettext("Tokens in")} field={:prompt_tokens} align="right">
            <span class="font-mono tabular-nums">
              {Stats.format_number(Map.get(row, :prompt_tokens, 0))}
            </span>
          </:col>
          <:col :let={row} label={gettext("Tokens out")} field={:completion_tokens} align="right">
            <span class="font-mono tabular-nums">
              {Stats.format_number(Map.get(row, :completion_tokens, 0))}
            </span>
          </:col>
          <:col
            :let={row}
            label={gettext("Cache %")}
            align="right"
            tooltip={gettext("Percentage of prompt tokens with cache hit")}
          >
            <span class="font-mono tabular-nums">
              {Stats.cache_hit_pct(
                Map.get(row, :prompt_tokens, 0),
                Map.get(row, :cache_read_tokens, 0)
              )}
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
          <:empty>
            <Stats.ranked_list_table_empty id="provider-list-empty" />
          </:empty>
        </.table>
      </:table>
    </Stats.ranked_list_card>
    """
  end
end
