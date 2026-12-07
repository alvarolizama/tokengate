defmodule TokengateWeb.StatsLive.Models do
  @moduledoc """
  Sección models (Modelos) de /stats. Template renderizado por
  `TokengateWeb.StatsLive`; helpers de formato vía `TokengateWeb.StatsHelpers`.

  Se renderiza como una TABLA ÚNICA: puesto (medalla oro/plata/bronce en el
  top 3) + nombre + el consumo de cada modelo en el período. El nombre es el
  enlace al detalle (`/stats/models/:id?period=…`), donde viven sus métricas,
  los proveedores que lo sirven y quién lo usa. El buscador filtra por nombre
  en vivo y el período se elige en el selector del hub, que sigue visible acá.

  Misma estructura que la tabla de proveedores. El puesto sale de la
  clasificación por consumo del período — no del listado ordenado o filtrado:
  ordenar por otra columna o escribir en el buscador no renumera las filas.

  La tarjeta del listado (cabecera, buscador, CSV, totales y "Ver más") vive
  en `Stats.ranked_list_card`; esta sección aporta el cálculo de filas, la
  clasificación por consumo del período y las columnas de la tabla.
  """
  use TokengateWeb, :html

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :breakdown_model, :any, required: true
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :list_search, :any, default: ""
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true
  # Filtro por estado de precio (`?price_status=…`): el vocabulario lo
  # define `Stats.price_statuses/0`; `nil` = sin filtro.
  attr :price_status, :any, default: nil

  def models(assigns) do
    ~H"""
    <%!-- Puesto = clasificación por consumo del período (completa), no la
         del listado ordenado o filtrado. --%>
    <% ranks =
      @breakdown_model
      |> Enum.sort_by(& &1.request_count, :desc)
      |> Enum.map(& &1.model_id)
      |> Enum.with_index(1)
      |> Map.new() %>
    <%!-- El denominador del Share es el total del PERÍODO (lista
         completa), no el del filtro; el pie suma lo visible. --%>
    <% period_total = Stats.breakdown_total(@breakdown_model) %>
    <%!-- Search text + estado de precio: sólo los dos filtran el listado;
         el share y el puesto miran el período completo. --%>
    <% rows =
      @breakdown_model
      |> Enum.filter(&Stats.matches?(@list_search, &1.model_name))
      |> Enum.filter(&Stats.price_status_matches?(@price_status, &1)) %>
    <% model_total = Stats.breakdown_total(rows) %>
    <% list_rows = Stats.shown_rows(rows, "model-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="model"
      icon="hero-rectangle-stack"
      title={gettext("Models")}
      csv_type="models"
      period={@period}
      search_placeholder={gettext("Filter by model…")}
      list_search={@list_search}
      has_data={Stats.has_data?(@breakdown_model)}
      no_data_text={gettext("No data for this period.")}
      table_id="model-table"
      rows={rows}
      list_rows={list_rows}
      totals_data={model_total}
      total_line={gettext("Total · %{count} models", count: length(rows))}
    >
      <:description>
        {gettext(
          "One row per model with its consumption in the period (%{period}). The podium is marked with a medal and the name opens the detail: its metrics, the providers that serve it and who uses it.",
          period: Stats.period_label(@period)
        )}
      </:description>
      <:filter>
        <div
          :if={Stats.has_data?(@breakdown_model)}
          class="flex flex-wrap items-center gap-1"
          id="model-price-filter"
        >
          <.price_filter_chip
            value={nil}
            label={gettext("All")}
            period={@period}
            active={is_nil(@price_status)}
          />
          <.price_filter_chip
            :for={status <- Stats.price_statuses()}
            value={status}
            label={Stats.price_status_label(status)}
            period={@period}
            active={@price_status == status}
          />
        </div>
      </:filter>
      <:totals>
        <span>
          <span class="text-base-content/40">{gettext("Requests")}</span>
          <span class="ml-1">{Stats.format_number(model_total.request_count)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cost")}</span>
          <span class="ml-1">{Stats.money(model_total.cost_usd)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens in")}</span>
          <span class="ml-1">{Stats.format_number(model_total.prompt_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens out")}</span>
          <span class="ml-1">{Stats.format_number(model_total.completion_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens total")}</span>
          <span class="ml-1">{Stats.format_number(Stats.total_tokens(model_total))}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cache %")}</span>
          <span class="ml-1">
            {Stats.cache_hit_pct(
              model_total.prompt_tokens,
              model_total.cache_read_tokens
            )}
          </span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Unpriced")}</span>
          <span class="ml-1">{Stats.format_number(model_total.unpriced_request_count)}</span>
        </span>
      </:totals>
      <:table>
        <.table
          id="model-table"
          rows={list_rows}
          row_id={fn row -> "model-ranking-row-#{row.model_id || "unknown"}" end}
          sort_field={Stats.sort_field_of(@sorts, "model-table", :cost_usd)}
          sort_direction={Stats.sort_direction_of(@sorts, "model-table", :desc)}
          sort_table_id="model-table"
          sort_event="sort"
        >
          <:col :let={row} label={gettext("Rank")} align="center">
            <span class="inline-flex w-6 justify-center">
              <%= if rank = Map.get(ranks, row.model_id) do %>
                <Stats.medal rank={rank} />
              <% end %>
            </span>
          </:col>
          <:col :let={row} label={gettext("Model")} field={:model_name}>
            <%= if row.model_id do %>
              <.link
                patch={~p"/stats/models/#{row.model_id}?period=#{@period}"}
                class="link link-hover font-medium inline-flex items-center gap-1"
                id={"model-link-#{row.model_id}"}
              >
                {row.model_name}
                <.icon name="hero-chevron-right" class="w-3.5 h-3.5 text-base-content/40" />
              </.link>
            <% else %>
              <span class="font-medium">{row.model_name}</span>
            <% end %>
          </:col>
          <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
            <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
          </:col>
          <:col :let={row} label={gettext("Price status")} align="right">
            <%= if status = Stats.price_status_of(row) do %>
              <span
                title={Stats.price_status_detail(row)}
                id={"model-price-status-#{row.model_id || "unknown"}"}
                class={["badge badge-sm font-normal", Stats.price_status_badge_class(status)]}
              >
                {Stats.price_status_label(status)}
              </span>
            <% end %>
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
          <:col
            :let={row}
            label={gettext("Market / 1M")}
            align="right"
            tooltip={gettext("Reference market price per 1M tokens (in / out)")}
          >
            <span class="font-mono tabular-nums text-xs text-base-content/60">
              {market_price_label(row)}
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
          <:empty>
            <Stats.ranked_list_table_empty id="model-list-empty" />
          </:empty>
        </.table>
      </:table>
    </Stats.ranked_list_card>
    """
  end

  # ── Chip del filtro por estado de precio ─────────────────────────────────

  attr :value, :any, required: true, doc: "Estado de la URL (o nil = todos)"
  attr :label, :string, required: true
  attr :period, :any, required: true
  attr :active, :boolean, default: false

  # Chip del filtro: un patch de URL (`?price_status=…`) como el buscador
  # (?q=) — comparte la vista sin recargar datos ni esconder el estado.
  defp price_filter_chip(assigns) do
    query =
      if assigns[:value] in [nil, ""],
        do: URI.encode_query(%{"period" => assigns.period}),
        else: URI.encode_query(%{"period" => assigns.period, "price_status" => assigns[:value]})

    assigns =
      assigns
      |> assign(:href, "/stats/models?" <> query)
      |> assign(
        :chip_id,
        "price-filter-" <> ((assigns[:value] && assigns[:value]) || "all")
      )

    ~H"""
    <.link
      patch={@href}
      id={@chip_id}
      class={[
        "badge badge-sm font-normal",
        if(@active, do: "!badge-primary cursor-default", else: "cursor-pointer hover:opacity-80")
      ]}
    >
      {@label}
    </.link>
    """
  end

  defp market_price_label(%{
         market_input_price_per_1m: %Decimal{} = inp,
         market_output_price_per_1m: %Decimal{} = out
       }) do
    "#{Stats.money(Decimal.round(inp, 2))} / #{Stats.money(Decimal.round(out, 2))}"
  end

  defp market_price_label(_), do: "—"
end
