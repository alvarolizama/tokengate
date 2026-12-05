defmodule TokengateWeb.StatsLive.Provider do
  @moduledoc """
  Detalle de un proveedor (`/stats/providers/:provider_id`, action `:provider`).

  Es el "interior" del ranking de proveedores: las métricas del proveedor en el
  período, los modelos que sirve y los usuarios, servicios y perfiles de límites que lo usan.
  Todo respeta el período elegido en el selector del hub — el enlace de entrada
  arrastra `?period=` y el header lo mantiene a la vista.

  El tier/score/p95 salen de la misma clasificación que la tabla de proveedores
  (`Rollup.provider_ranking/2`), para que la fila de la tabla y el detalle no
  puedan decir cosas distintas.
  """
  use TokengateWeb, :html

  import TokengateWeb.KpiHelpers, only: [kpi_card: 1]

  alias TokengateWeb.StatsHelpers, as: Stats
  alias TokengateWeb.StatsLive.DailyStackedChart

  attr :provider, :any, required: true
  attr :provider_ranking, :any, required: true
  attr :provider_metrics, :any, required: true
  attr :drilldown_series, :any, default: []
  attr :chart_metric, :string, default: "requests"
  attr :breakdown_model, :any, required: true
  attr :breakdown_user, :any, required: true
  attr :breakdown_service, :any, required: true
  attr :show_services, :boolean, default: true
  attr :breakdown_group, :any, required: true
  attr :period, :any, required: true
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true
  attr :stats_loading, :boolean, default: false

  def provider(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-center justify-between flex-wrap gap-3">
        <.link
          patch={~p"/stats/providers?period=#{@period}"}
          class="btn btn-sm btn-ghost"
          id="provider-back"
        >
          <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("Providers")}
        </.link>
        <Stats.csv_link
          :if={@provider}
          id="csv-provider"
          href={~p"/stats/export?type=provider&provider_id=#{@provider.id}&period=#{@period}"}
        />
        <span class="text-xs text-base-content/60" id="provider-metrics-period">
          {gettext("Period: %{period}", period: Stats.period_label(@period))}
        </span>
      </div>

      <%= if @provider == nil and not @stats_loading do %>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <p class="text-sm text-base-content/40 py-6 text-center" id="provider-not-found">
              {gettext("Provider not found.")}
            </p>
          </div>
        </div>
      <% end %>

      <%!-- El encabezado se pinta siempre; el nombre es null-safe porque el
           render estático (pre-async) todavía no trae :provider. --%>
      <% row = @provider && Enum.find(@provider_ranking, &(&1.provider_id == @provider.id)) %>
      <div class="flex items-center gap-3 flex-wrap" id="provider-detail-header">
        <h2 class="text-lg font-semibold flex items-center gap-2">
          <Stats.provider_logo logo_url={@provider && @provider.logo_url} size="md" />
          {if @provider, do: @provider.name, else: "…"}
        </h2>
        <span :if={row} class={["badge badge-sm", Stats.tier_badge_class(row.tier)]}>
          {row.tier}
        </span>
        <%!-- Identidad del catálogo models.dev: sólo el logo; sin key ni enlace
             a docs en el encabezado. --%>
        <span :if={row && row.score} class="text-xs text-base-content/50">
          score {row.score}
        </span>
        <span :if={@provider && is_nil(row)} class="text-xs text-base-content/50">
          {gettext("no traffic in the period")}
        </span>
      </div>

      <%= if @provider do %>
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
          <.kpi_card
            id="provider-kpi-cost"
            label={gettext("Cost")}
            icon="hero-currency-dollar"
            accent="accent"
          >
            {Stats.money(@provider_metrics.total_cost_usd)}
            <:sub>
              <span :if={@provider_metrics.request_count > 0} class="tabular-nums">
                {Stats.cost_per_request(
                  @provider_metrics.total_cost_usd,
                  @provider_metrics.request_count
                )}/req · {Stats.effective_cost_per_1m(
                  @provider_metrics.total_cost_usd,
                  @provider_metrics.total_prompt_tokens,
                  @provider_metrics.total_completion_tokens
                )}/1M
              </span>
            </:sub>
          </.kpi_card>

          <.kpi_card
            id="provider-kpi-requests"
            label={gettext("Requests")}
            icon="hero-arrow-trending-up"
            accent="primary"
          >
            <:sub>
              {if row,
                do: gettext("%{percent} failures", percent: Stats.format_percent(row.error_rate)),
                else: gettext("no traffic")}
            </:sub>
            {Stats.format_number(@provider_metrics.request_count)}
          </.kpi_card>

          <.kpi_card
            id="provider-kpi-tokens"
            label={gettext("Tokens")}
            icon="hero-cpu-chip"
            accent="primary"
            title={
              "#{Stats.format_number(@provider_metrics.total_prompt_tokens)} in / #{Stats.format_number(@provider_metrics.total_completion_tokens)} out"
            }
          >
            <span class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
              {Stats.format_compact(@provider_metrics.total_prompt_tokens)}
              <span class="text-sm text-base-content/50">{gettext("in")}</span>
              <span class="text-base-content/30">/</span>
              {Stats.format_compact(@provider_metrics.total_completion_tokens)}
              <span class="text-sm text-base-content/50">{gettext("out")}</span>
            </span>
            <%!-- Misma línea de apoyo que los KPIs de Tokens de modelo, perfil
                 de límites y agente: el cache hit es un dato del proveedor, no
                 un detalle escondido en la tabla de abajo. --%>
            <:sub>
              cache · {Stats.cache_hit_pct(
                @provider_metrics.total_prompt_tokens,
                @provider_metrics.total_cache_read_tokens
              )} hit · out/in {Stats.out_in_ratio(
                @provider_metrics.total_completion_tokens,
                @provider_metrics.total_prompt_tokens
              )}
            </:sub>
          </.kpi_card>

          <.kpi_card
            id="provider-kpi-latency"
            label={gettext("Latency")}
            icon="hero-clock"
            accent="warning"
            title={
              if row,
                do:
                  gettext("avg %{avg} · p95 %{p95} · TTFT %{ttft}",
                    avg: Stats.format_ms(row.avg_latency_ms),
                    p95: Stats.format_ms(row.p95_latency_ms),
                    ttft: Stats.format_ms(row.avg_ttft_ms)
                  )
            }
          >
            <:sub>{if row, do: gettext("p95 %{p95}", p95: Stats.format_ms(row.p95_latency_ms))}</:sub>
            {Stats.format_ms(@provider_metrics.avg_latency_ms)}
          </.kpi_card>
        </div>

        <%!-- Tendencia diaria por modelo servido por este proveedor --%>
        <% provider_series_labels =
          @drilldown_series |> Enum.map(& &1.label) |> Enum.uniq() |> Enum.sort() %>
        <DailyStackedChart.daily_stacked_chart
          :if={@drilldown_series != []}
          id="provider-daily-chart"
          title={gettext("Daily usage per model")}
          period={@period}
          series={@drilldown_series}
          labels={provider_series_labels}
          metric={@chart_metric}
          toggle_event="set_chart_metric"
        />

        <%!-- Modelos que sirve este proveedor --%>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h3 class="card-title text-base">
              <.icon name="hero-rectangle-stack" class="w-5 h-5 text-base-content/60" />
              {gettext("Models it serves")}
            </h3>
            <%= if Stats.has_data?(@breakdown_model) do %>
              <% model_total = Stats.breakdown_total(@breakdown_model) %>
              <% model_rows =
                Stats.shown_rows(@breakdown_model, "provider-models", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="provider-models"
                  rows={model_rows}
                  row_id={fn row -> "provider-model-#{row.model_id || "unknown"}" end}
                >
                  <:col :let={row} label={gettext("Model")}>
                    <%= if row.model_id do %>
                      <.link
                        patch={~p"/stats/models?period=#{@period}&model_id=#{row.model_id}"}
                        class="link link-hover font-medium"
                      >
                        {row.model_name}
                      </.link>
                    <% else %>
                      <span class="font-medium">{row.model_name}</span>
                    <% end %>
                  </:col>
                  <:col :let={row} label={gettext("Requests")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens in")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens out")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("TPS")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Cost")} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="provider-models-totals"
                class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
              >
                <span class="font-semibold text-base-content/70">
                  {gettext("Total · %{count} models", count: length(@breakdown_model))}
                </span>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                  <span>
                    <span class="text-base-content/40">{gettext("Requests")}</span>
                    <span class="ml-1">{Stats.format_number(model_total.request_count)}</span>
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
                    <span class="text-base-content/40">{gettext("Cost")}</span>
                    <span class="ml-1">{Stats.money(model_total.cost_usd)}</span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="provider-models"
                id="provider-models-more"
                top={length(model_rows)}
                total={length(@breakdown_model)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data in this period.")}
              </p>
            <% end %>
          </div>
        </div>

        <%!-- Usuarios que lo usan --%>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h3 class="card-title text-base">
              <.icon name="hero-users" class="w-5 h-5 text-base-content/60" /> {gettext(
                "Users who use it"
              )}
            </h3>
            <%= if Stats.has_data?(@breakdown_user) do %>
              <% user_total = Stats.breakdown_total(@breakdown_user) %>
              <% user_rows =
                Stats.shown_rows(@breakdown_user, "provider-users", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="provider-users"
                  rows={user_rows}
                  row_id={fn row -> "provider-user-#{row.user_id}" end}
                >
                  <:col :let={row} label={gettext("User")}>
                    <.link
                      navigate={~p"/stats/users/#{row.user_id}"}
                      class="link link-hover font-medium"
                    >
                      {row.user_name || row.user_email}
                    </.link>
                    <div :if={row.user_name} class="text-xs text-base-content/50">
                      {row.user_email}
                    </div>
                  </:col>
                  <:col :let={row} label={gettext("Limit profiles")}>
                    <div class="flex flex-wrap gap-1 text-xs text-base-content/60">
                      <Stats.group_link
                        :for={group <- row.groups}
                        group_id={group.id}
                        name={group.name}
                        period={@period}
                        id={"provider-user-group-#{row.user_id}-#{group.id}"}
                      />
                      <span :if={row.groups == []} class="text-base-content/30">—</span>
                    </div>
                  </:col>
                  <:col :let={row} label={gettext("Requests")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens in")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens out")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("TPS")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Cost")} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="provider-users-totals"
                class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
              >
                <span class="font-semibold text-base-content/70">
                  {gettext("Total · %{count} users", count: length(@breakdown_user))}
                </span>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                  <span>
                    <span class="text-base-content/40">{gettext("Requests")}</span>
                    <span class="ml-1">{Stats.format_number(user_total.request_count)}</span>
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
                    <span class="text-base-content/40">{gettext("Cost")}</span>
                    <span class="ml-1">{Stats.money(user_total.cost_usd)}</span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="provider-users"
                id="provider-users-more"
                top={length(user_rows)}
                total={length(@breakdown_user)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data in this period.")}
              </p>
            <% end %>
          </div>
        </div>

        <%!-- Servicios que lo usan (sólo admin: la sección Servicios es admin-only) --%>
        <%= if @show_services do %>
          <div class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body">
              <h3 class="card-title text-base">
                <.icon name="hero-wrench-screwdriver" class="w-5 h-5 text-base-content/60" />
                {gettext("Services that use it")}
              </h3>
              <%= if Stats.has_data?(@breakdown_service) do %>
                <% service_total = Stats.breakdown_total(@breakdown_service) %>
                <% service_rows =
                  Stats.shown_rows(
                    @breakdown_service,
                    "provider-services",
                    @shown_counts,
                    @per_page
                  ) %>
                <div class="mt-3 overflow-x-auto">
                  <.table
                    id="provider-services"
                    rows={service_rows}
                    row_id={fn row -> "provider-service-#{row.service_id}" end}
                  >
                    <:col :let={row} label={gettext("Service")}>
                      <.link
                        navigate={~p"/stats/services/#{row.service_id}"}
                        class="link link-hover font-medium"
                      >
                        {row.service_name}
                      </.link>
                    </:col>
                    <:col :let={row} label={gettext("Requests")} align="right">
                      <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                    </:col>
                    <:col :let={row} label={gettext("Tokens in")} align="right">
                      <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
                    </:col>
                    <:col :let={row} label={gettext("Tokens out")} align="right">
                      <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
                    </:col>
                    <:col :let={row} label={gettext("TPS")} align="right">
                      <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                    </:col>
                    <:col :let={row} label={gettext("Cost")} align="right">
                      <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                    </:col>
                  </.table>
                </div>
                <div
                  id="provider-services-totals"
                  class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
                >
                  <span class="font-semibold text-base-content/70">
                    {gettext("Total · %{count} services", count: length(@breakdown_service))}
                  </span>
                  <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                    <span>
                      <span class="text-base-content/40">{gettext("Requests")}</span>
                      <span class="ml-1">{Stats.format_number(service_total.request_count)}</span>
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
                      <span class="text-base-content/40">{gettext("Cost")}</span>
                      <span class="ml-1">{Stats.money(service_total.cost_usd)}</span>
                    </span>
                  </div>
                </div>
                <Stats.show_more
                  key="provider-services"
                  id="provider-services-more"
                  top={length(service_rows)}
                  total={length(@breakdown_service)}
                />
              <% else %>
                <p class="text-sm text-base-content/40 py-6 text-center">
                  {gettext("No data in this period.")}
                </p>
              <% end %>
            </div>
          </div>
        <% end %>

        <%!-- Perfiles de límites que lo usan --%>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h3 class="card-title text-base">
              <.icon name="hero-user-group" class="w-5 h-5 text-base-content/60" />
              {gettext("Limit profiles that use it")}
            </h3>
            <%= if Stats.has_data?(@breakdown_group) do %>
              <% group_total = Stats.breakdown_total(@breakdown_group) %>
              <% group_rows =
                Stats.shown_rows(@breakdown_group, "provider-groups", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="provider-groups"
                  rows={group_rows}
                  row_id={fn row -> "provider-group-#{row.group_id}" end}
                >
                  <:col :let={row} label={gettext("Limit profile")}>
                    <.link
                      patch={~p"/stats/profiles/#{row.group_id}?period=#{@period}"}
                      class="link link-hover font-medium"
                    >
                      {row.group_name}
                    </.link>
                  </:col>
                  <:col :let={row} label={gettext("Requests")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens in")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Tokens out")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
                  </:col>
                  <:col :let={row} label={gettext("TPS")} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Cost")} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="provider-groups-totals"
                class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
              >
                <span class="font-semibold text-base-content/70">
                  {gettext("Total · %{count} limit profiles", count: length(@breakdown_group))}
                </span>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                  <span>
                    <span class="text-base-content/40">{gettext("Requests")}</span>
                    <span class="ml-1">{Stats.format_number(group_total.request_count)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Tokens in")}</span>
                    <span class="ml-1">{Stats.format_number(group_total.prompt_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Tokens out")}</span>
                    <span class="ml-1">{Stats.format_number(group_total.completion_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Cost")}</span>
                    <span class="ml-1">{Stats.money(group_total.cost_usd)}</span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="provider-groups"
                id="provider-groups-more"
                top={length(group_rows)}
                total={length(@breakdown_group)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data in this period.")}
              </p>
            <% end %>
          </div>
        </div>
      <% end %>
    </div>
    """
  end
end
