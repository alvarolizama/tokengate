defmodule TokengateWeb.StatsLive.Models do
  @moduledoc """
  Sección models (Modelos) de /stats. Template renderizado por
  `TokengateWeb.StatsLive`; helpers de formato vía `TokengateWeb.StatsHelpers`.

  La pestaña muestra el MISMO período en dos lecturas, elegibles con un
  toggle sobre la tarjeta:

    * `model` — una fila por modelo (medalla oro/plata/bronce en el top 3 +
      nombre + sus proveedores + consumo). El nombre es el enlace al detalle
      (`/stats/models/:id?period=…`), donde viven sus métricas, los
      proveedores que lo sirven y quién lo usa.
    * `model_provider` — una fila por pareja modelo × proveedor: los dos
      nombres abren su detalle (modelo / proveedor) y el resto de métricas es
      el consumo de ESA pareja en el período.

  Ambas lecturas comparten el buscador (`?q=`), el filtro de estado de
  precio (`?price_status=…`) y un filtro de proveedor (`#models-provider-select`,
  evento `filter_models_provider`). Filtrar por proveedor reconstruye la
  lista de modelos EN MEMORIA desde el agregado modelo × proveedor
  (`StatsQueries.aggregate_models_from_provider_rows/1`) — ninguna query extra.
  El puesto y el Share salen de la clasificación por consumo del período —
  no del listado ordenado o filtrado: ordenar por otra columna o escribir en
  el buscador no renumera las filas.

  La tarjeta del listado (cabecera, buscador, CSV, totales y "Ver más") vive
  en `Stats.ranked_list_card`; esta sección aporta el cálculo de filas, la
  clasificación por consumo del período y las columnas de la tabla.
  """
  use TokengateWeb, :html

  alias Tokengate.Metrics.StatsQueries
  alias TokengateWeb.StatsHelpers, as: Stats
  alias TokengateWeb.StatsLive

  # ── Atributos del tab (la vista activa llega del LiveView: ?view=…) ─────

  attr :breakdown_model, :any, required: true
  attr :breakdown_model_by_provider, :list, default: []
  attr :models_view, :string, default: "model"
  attr :provider_id, :string, default: nil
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
    <%!-- El toggle cambia de vista con `set_models_view` y el filtro de
         proveedor con `filter_models_provider`: en ambos casos el LiveView
         re-parchea la URL conservando período, ?q= y el orden por tabla. --%>
    <div id="models-section" class="space-y-3">
      <div
        :if={Stats.has_data?(@breakdown_model) or not is_nil(@provider_id)}
        id="models-view-toggle"
        class="flex flex-wrap items-center gap-3"
      >
        <div class="join">
          <button
            id="models-view-btn-model"
            type="button"
            phx-click="set_models_view"
            phx-value-view="model"
            class={[
              "btn btn-sm join-item",
              if(@models_view != "model_provider", do: "btn-primary", else: "btn-ghost")
            ]}
          >
            <.icon name="hero-rectangle-stack" class="w-4 h-4" />
            {gettext("Model")}
          </button>
          <button
            id="models-view-btn-model-provider"
            type="button"
            phx-click="set_models_view"
            phx-value-view="model_provider"
            class={[
              "btn btn-sm join-item",
              if(@models_view == "model_provider", do: "btn-primary", else: "btn-ghost")
            ]}
          >
            <.icon name="hero-squares-2x2" class="w-4 h-4" />
            {gettext("Model × Provider")}
          </button>
        </div>
        <form phx-change="filter_models_provider" id="models-provider-filter-form">
          <select
            name="provider_id"
            id="models-provider-select"
            aria-label={gettext("Filter by provider")}
            class="select select-sm select-bordered w-auto max-w-64"
          >
            <option value="" selected={is_nil(@provider_id)}>
              {gettext("All providers")}
            </option>
            <option
              :for={{provider_id, provider_name} <- models_provider_options(assigns)}
              value={provider_id}
              selected={provider_id == @provider_id}
            >
              {Stats.provider_label(provider_name)}
            </option>
          </select>
        </form>
      </div>
      <%!-- Query extra de la sección (la MISMA que el selector de período):
           vista, filtro de proveedor, buscador y orden por tabla viajan
           juntos en los enlaces del filtro de precio. --%>
      <% extra_query =
        StatsLive.stats_extra_query(%{
          live_action: :models,
          model_filter: nil,
          models_view: @models_view,
          provider_id: @provider_id,
          price_status: nil,
          finops_user_id: nil,
          finops_service_id: nil,
          list_search: @list_search,
          sorts: @sorts
        }) %>
      <% csv_period =
        csv_export_period(assigns, @period) %>
      <%!-- Ambas lecturas comparten id_key/tabla-búsqueda/clave de "Ver más":
           al alternar la vista no cambia ningún id de la tarjeta. --%>
      <%= if @models_view == "model_provider" do %>
        <.model_provider_listing
          breakdown_model_by_provider={@breakdown_model_by_provider}
          provider_id={@provider_id}
          period={@period}
          sorts={@sorts}
          list_search={@list_search}
          price_status={@price_status}
          per_page={@per_page}
          shown_counts={@shown_counts}
          extra_query={extra_query}
          csv_period={csv_period}
        />
      <% else %>
        <.model_ranking_listing
          breakdown_model={@breakdown_model}
          breakdown_model_by_provider={@breakdown_model_by_provider}
          provider_id={@provider_id}
          period={@period}
          sorts={@sorts}
          list_search={@list_search}
          price_status={@price_status}
          per_page={@per_page}
          shown_counts={@shown_counts}
          extra_query={extra_query}
          csv_period={csv_period}
        />
      <% end %>
    </div>
    """
  end

  # ── Vista Modelos: una fila por modelo ──────────────────────────────────

  attr :breakdown_model, :any, required: true
  attr :breakdown_model_by_provider, :list, default: []
  attr :provider_id, :string, default: nil
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :list_search, :any, default: ""
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true
  attr :price_status, :any, default: nil
  attr :extra_query, :string, default: ""
  attr :csv_period, :string, default: ""

  defp model_ranking_listing(assigns) do
    ~H"""
    <%!-- Filtro de proveedor activo: la lista de modelos se reconstruye EN
         MEMORIA desde el agregado modelo × proveedor (ya cargado en el
         LiveView). Sin proveedor — o cuando el agregado plano no llegó —
         el desglose por modelo tal cual. --%>
    <% base_rows =
      cond do
        @provider_id in [nil, ""] ->
          @breakdown_model

        @breakdown_model_by_provider == [] ->
          @breakdown_model |> Stats.filter_models_by_provider(@provider_id)

        true ->
          @breakdown_model_by_provider
          |> Stats.filter_models_by_provider(@provider_id)
          |> StatsQueries.aggregate_models_from_provider_rows()
          |> Stats.with_total_tokens()
      end %>
    <%!-- El agregado repone su propio orden (coste desc); con un proveedor
         filtrado el LiveView re-ordenó el agregado PLANO, no esta lista
         derivada — así que se aplica el estado de orden de ESTA tabla. --%>
    <% sort_field = Stats.sort_field_of(@sorts, "model-table", :cost_usd)
    sort_direction = Stats.sort_direction_of(@sorts, "model-table")

    base_rows =
      if @provider_id in [nil, ""] or @breakdown_model_by_provider == [],
        do: base_rows,
        else: Stats.sort_rows(base_rows, sort_field, sort_direction) %>
    <%!-- Puesto = clasificación por consumo del período (completa), no la
         del listado ordenado o filtrado. Con proveedor filtrado, la
         clasificación camina sobre la MISMA población filtrada. --%>
    <% ranks =
      base_rows
      |> Enum.sort_by(& &1.request_count, :desc)
      |> Enum.map(& &1.model_id)
      |> Enum.with_index(1)
      |> Map.new() %>
    <%!-- El denominador del Share es el total del PERÍODO (lista completa
         de la vista), no el del filtro; el pie suma lo visible. --%>
    <% period_total = Stats.breakdown_total(base_rows) %>
    <%!-- Search text + estado de precio: sólo los dos filtran el listado;
         el share y el puesto miran el período completo. --%>
    <% rows =
      base_rows
      |> Enum.filter(&Stats.matches?(@list_search, &1.model_name))
      |> Enum.filter(&Stats.price_status_matches?(@price_status, &1)) %>
    <% model_total = Stats.breakdown_total(rows) %>
    <% list_rows = Stats.shown_rows(rows, "model-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="model"
      icon="hero-rectangle-stack"
      title={gettext("Models")}
      csv_type="models"
      period={@csv_period}
      search_placeholder={gettext("Filter by model…")}
      list_search={@list_search}
      has_data={Stats.has_data?(base_rows)}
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
          :if={Stats.has_data?(base_rows)}
          class="flex flex-wrap items-center gap-1"
          id="model-price-filter"
        >
          <.price_filter_chip
            value={nil}
            label={gettext("All")}
            period={@period}
            extra_query={@extra_query}
            active={is_nil(@price_status)}
          />
          <.price_filter_chip
            :for={status <- Stats.price_statuses()}
            value={status}
            label={Stats.price_status_label(status)}
            period={@period}
            extra_query={@extra_query}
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
          <span class="text-base-content/40">{gettext("Tokens paid")}</span>
          <span class="ml-1">{Stats.format_number(model_total.paid_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens free")}</span>
          <span class="ml-1">{Stats.format_number(model_total.free_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens unpriced")}</span>
          <span class="ml-1">{Stats.format_number(model_total.unpriced_tokens)}</span>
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
          <:col :let={row} label={gettext("Providers")} align="left">
            <.model_providers_cell row={row} />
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
          <:col :let={row} label={gettext("Paid tokens")} field={:paid_tokens} align="right">
            <.token_coverage_cell row={row} part={:paid} />
          </:col>
          <:col :let={row} label={gettext("Free tokens")} field={:free_tokens} align="right">
            <.token_coverage_cell row={row} part={:free} />
          </:col>
          <:col :let={row} label={gettext("Unpriced tokens")} field={:unpriced_tokens} align="right">
            <.token_coverage_cell row={row} part={:unpriced} />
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

  # ── Vista Modelo × Proveedor: una fila por pareja ───────────────────────

  attr :breakdown_model_by_provider, :list, default: []
  attr :provider_id, :string, default: nil
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :list_search, :any, default: ""
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true
  attr :price_status, :any, default: nil
  attr :extra_query, :string, default: ""
  attr :csv_period, :string, default: ""

  defp model_provider_listing(assigns) do
    ~H"""
    <%!-- Filas planas (modelo × proveedor): provider → buscador → estado de
         precio. El total_tokens y la cobertura por token van en la fila
         misma (`with_total_tokens`) para que la tabla, el orden y el pie
         lean la MISMA llave. --%>
    <% base_rows =
      @breakdown_model_by_provider
      |> Stats.filter_models_by_provider(@provider_id)
      |> Stats.with_total_tokens() %>
    <% rows =
      base_rows
      |> Enum.filter(&Stats.matches?(@list_search, [&1.model_name, &1.provider_name]))
      |> Enum.filter(&Stats.price_status_matches?(@price_status, &1)) %>
    <% provider_total = Stats.breakdown_total(rows) %>
    <% list_rows = Stats.shown_rows(rows, "model-list", @shown_counts, @per_page) %>
    <Stats.ranked_list_card
      id_key="model"
      icon="hero-squares-2x2"
      title={gettext("Models × Providers")}
      csv_type="models"
      period={@csv_period}
      search_placeholder={gettext("Filter by model or provider…")}
      list_search={@list_search}
      has_data={Stats.has_data?(base_rows)}
      no_data_text={gettext("No data for this period.")}
      table_id="model-provider-table"
      rows={rows}
      list_rows={list_rows}
      totals_data={provider_total}
      total_line={gettext("Total · %{count} models × providers", count: length(rows))}
    >
      <:description>
        {gettext(
          "One row per model and provider pair with its consumption in the period (%{period}). The model and the provider open each side's detail. The provider filter narrows both views.",
          period: Stats.period_label(@period)
        )}
      </:description>
      <:filter>
        <div
          :if={Stats.has_data?(base_rows)}
          class="flex flex-wrap items-center gap-1"
          id="model-price-filter"
        >
          <.price_filter_chip
            value={nil}
            label={gettext("All")}
            period={@period}
            extra_query={@extra_query}
            active={is_nil(@price_status)}
          />
          <.price_filter_chip
            :for={status <- Stats.price_statuses()}
            value={status}
            label={Stats.price_status_label(status)}
            period={@period}
            extra_query={@extra_query}
            active={@price_status == status}
          />
        </div>
      </:filter>
      <:totals>
        <span>
          <span class="text-base-content/40">{gettext("Requests")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.request_count)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Cost")}</span>
          <span class="ml-1">{Stats.money(provider_total.cost_usd)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens in")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.prompt_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens out")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.completion_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens total")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.total_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens paid")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.paid_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens free")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.free_tokens)}</span>
        </span>
        <span>
          <span class="text-base-content/40">{gettext("Tokens unpriced")}</span>
          <span class="ml-1">{Stats.format_number(provider_total.unpriced_tokens)}</span>
        </span>
      </:totals>
      <:table>
        <.table
          id="model-provider-table"
          rows={list_rows}
          row_id={fn row -> "model-provider-row-#{row.model_id}-#{row.provider_id || "none"}" end}
          sort_field={Stats.sort_field_of(@sorts, "model-provider-table", :cost_usd)}
          sort_direction={Stats.sort_direction_of(@sorts, "model-provider-table", :desc)}
          sort_table_id="model-provider-table"
          sort_event="sort"
        >
          <:col :let={row} label={gettext("Model")} field={:model_name}>
            <%= if row.model_id do %>
              <.link
                patch={~p"/stats/models/#{row.model_id}?period=#{@period}"}
                class="link link-hover font-medium"
              >
                {row.model_name}
              </.link>
            <% else %>
              <span class="font-medium">{row.model_name}</span>
            <% end %>
          </:col>
          <:col :let={row} label={gettext("Provider")} field={:provider_name}>
            <div class="flex items-center gap-1.5 min-w-0">
              <Stats.provider_logo logo_url={Map.get(row, :provider_logo_url)} />
              <%= if row.provider_id do %>
                <.link
                  patch={~p"/stats/providers/#{row.provider_id}?period=#{@period}"}
                  class="link link-hover font-medium truncate max-w-40"
                  title={Stats.provider_label(row.provider_name)}
                >
                  {Stats.provider_label(row.provider_name)}
                </.link>
              <% else %>
                <span
                  class="font-medium truncate"
                  title={Stats.provider_label(row.provider_name)}
                >
                  {Stats.provider_label(row.provider_name)}
                </span>
              <% end %>
            </div>
          </:col>
          <:col :let={row} label={gettext("Price status")} align="right">
            <%= if status = Stats.price_status_of(row) do %>
              <span
                title={Stats.price_status_detail(row)}
                id={"model-provider-price-status-#{row.model_id}-#{row.provider_id || "none"}"}
                class={["badge badge-sm font-normal", Stats.price_status_badge_class(status)]}
              >
                {Stats.price_status_label(status)}
              </span>
            <% end %>
          </:col>
          <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
            <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
          </:col>
          <:col :let={row} label={gettext("Cost")} field={:cost_usd} align="right">
            <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
          </:col>
          <:col
            :let={row}
            label={gettext("Tokens total")}
            field={:total_tokens}
            align="right"
            tooltip={Stats.total_tokens_hint()}
          >
            <span class="font-mono tabular-nums">{Stats.format_number(row.total_tokens)}</span>
          </:col>
          <:col :let={row} label={gettext("Paid tokens")} field={:paid_tokens} align="right">
            <.token_coverage_cell row={row} part={:paid} />
          </:col>
          <:col :let={row} label={gettext("Free tokens")} field={:free_tokens} align="right">
            <.token_coverage_cell row={row} part={:free} />
          </:col>
          <:col :let={row} label={gettext("Unpriced tokens")} field={:unpriced_tokens} align="right">
            <.token_coverage_cell row={row} part={:unpriced} />
          </:col>
          <:col :let={row} label={gettext("Tokens / s")} field={:avg_tps} align="right">
            <span class="font-mono tabular-nums">{Stats.format_tps(Map.get(row, :avg_tps))}</span>
          </:col>
          <:empty>
            <Stats.ranked_list_table_empty id="model-provider-list-empty" />
          </:empty>
        </.table>
      </:table>
    </Stats.ranked_list_card>
    """
  end

  # ── Celdas compartidas por las dos tablas ───────────────────────────────

  attr :row, :any, required: true
  # `:paid`, `:free` o `:unpriced`: la cubeta de `model_token_breakdown`.
  attr :part, :atom, required: true

  # Cobertura por token de una fila: cifra + % sobre el total de tokens de
  # la MISMA fila. La lectura va por `Stats.model_token_breakdown/1` (la
  # misma que el pie usa vía `Stats.breakdown_total/1`), así que celda y pie
  # nunca pueden decir cosas distintas de una misma población.
  defp token_coverage_cell(assigns) do
    ~H"""
    <% breakdown = Stats.model_token_breakdown(@row) %>
    <% tokens = Map.fetch!(breakdown, @part) %>
    <span class="font-mono tabular-nums">{Stats.format_number(tokens)}</span>
    <span class="text-xs text-base-content/40 ml-1">
      {Stats.token_pct(tokens, breakdown.total)}
    </span>
    """
  end

  attr :row, :any, required: true

  # Proveedores que sirven al modelo en el período (hasta 2 badges; el resto
  # colapsa en `+N`, con el nombre completo de cada uno en el title).
  defp model_providers_cell(assigns) do
    ~H"""
    <% providers = Map.get(@row, :providers, []) %>
    <%= if providers == [] do %>
      <span class="text-base-content/30">—</span>
    <% else %>
      <div class="flex flex-wrap items-center gap-1 max-w-56">
        <span
          :for={provider <- Enum.take(providers, 2)}
          class="badge badge-sm badge-ghost font-normal max-w-28 truncate"
          title={Stats.provider_label(provider.provider_name)}
        >
          {Stats.provider_label(provider.provider_name)}
        </span>
        <span
          :if={length(providers) > 2}
          class="badge badge-sm badge-ghost text-base-content/50"
          title={
            providers
            |> Enum.drop(2)
            |> Enum.map_join(", ", &Stats.provider_label(&1.provider_name))
          }
        >
          +{length(providers) - 2}
        </span>
      </div>
    <% end %>
    """
  end

  # ── Chip del filtro por estado de precio ─────────────────────────────────

  attr :value, :any, required: true, doc: "Estado de la URL (o nil = todos)"
  attr :label, :string, required: true
  attr :period, :any, required: true

  attr :extra_query, :string,
    default: "",
    doc: "query extra de la sección (`&view=…&provider_id=…&q=…&sort…`)"

  attr :active, :boolean, default: false

  # Chip del filtro: un patch de URL (`?price_status=…`) como el buscador
  # (?q=) — comparte la vista sin recargar datos ni esconder el estado.
  # La query extra de la sección (vista, proveedor, buscador y orden por
  # tabla) viaja pegada, así que tocar el chip no tira ninguna elección.
  defp price_filter_chip(assigns) do
    query =
      if assigns[:value] in [nil, ""],
        do: URI.encode_query(%{"period" => assigns.period}),
        else: URI.encode_query(%{"period" => assigns.period, "price_status" => assigns[:value]})

    assigns =
      assigns
      |> assign(:href, "/stats/models?" <> query <> assigns[:extra_query])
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

  # ── Opciones del filtro de proveedor ────────────────────────────────────

  # El agregado PLANO (modelo × proveedor) ya trae cada pareja; si no llegó,
  # los `:providers` de las filas por modelo dan las mismas parejas. Única
  # fuente de la lista, mismo orden (nombre) en las dos vistas.
  defp models_provider_options(assigns) do
    Stats.model_provider_options(
      if(assigns.breakdown_model_by_provider != [],
        do: assigns.breakdown_model_by_provider,
        else: assigns.breakdown_model
      )
    )
  end

  # ── CSV de la selección ─────────────────────────────────────────────────

  # El enlace CSV vive DENTRO de `Stats.ranked_list_card` con un href fijo
  # `/stats/export?type=<csv_type>&period=<period>` y el componente no
  # acepta query propia. La selección de la tabla (vista y filtro de
  # proveedor) debe viajar al export, así que se pega tras el `period`: en
  # la querystring `period=week&view=…&provider_id=…` el período sigue
  # siendo un valor bien formado (el parser corta en el primer `&`) y los
  # demás params de la selección entran normal. La tarjeta recibe ese
  # `period` extendido como texto; si `ranked_list_card` un día toma una
  # query de export propia, esto se simplifica.
  defp csv_export_period(assigns, period) do
    params =
      %{}
      |> maybe_put_param(
        "view",
        if(assigns.models_view == "model_provider", do: "model_provider")
      )
      |> maybe_put_param("provider_id", assigns.provider_id)

    case params do
      p when map_size(p) == 0 -> period
      p -> "#{period}&" <> URI.encode_query(p)
    end
  end

  defp maybe_put_param(map, _key, nil), do: map
  defp maybe_put_param(map, _key, ""), do: map
  defp maybe_put_param(map, key, value), do: Map.put(map, key, value)

  defp market_price_label(%{
         market_input_price_per_1m: %Decimal{} = inp,
         market_output_price_per_1m: %Decimal{} = out
       }) do
    "#{Stats.money(Decimal.round(inp, 2))} / #{Stats.money(Decimal.round(out, 2))}"
  end

  defp market_price_label(_), do: "—"
end
