defmodule TokengateWeb.StatsLive.Model do
  @moduledoc """
  Detalle de un modelo (`/stats/models/:model_id`, action `:model`).

  Es el "interior" del ranking de modelos: las métricas del modelo en el
  período, los proveedores que lo sirven y los perfiles de límites y miembros que lo usan.
  Todo respeta el período elegido en el selector del hub.

  Gemelo de `TokengateWeb.StatsLive.Provider`: el tier/score/p95 salen de la
  misma clasificación que la tabla de modelos (`Rollup.model_ranking/2`), para
  que la fila de la tabla y el detalle no puedan decir cosas distintas.
  """
  use TokengateWeb, :html

  import TokengateWeb.KpiHelpers, only: [kpi_card: 1]
  alias TokengateWeb.StatsHelpers, as: Stats
  alias TokengateWeb.StatsLive.DailyStackedChart

  attr :model, :any, required: true
  attr :model_ranking, :any, required: true
  attr :metrics, :any, required: true
  attr :breakdown_provider, :any, required: true
  attr :breakdown_group, :any, required: true
  attr :breakdown_member, :any, required: true
  attr :breakdown_service, :any, default: []
  attr :breakdown_agent, :any, default: []
  attr :drilldown_series, :any, required: true
  attr :drilldown_series_labels, :any, required: true
  attr :chart_metric, :string, default: "requests"
  attr :period, :any, required: true
  attr :sorts, :map, required: true
  attr :per_page, :integer, default: 10
  attr :shown_counts, :map, required: true
  attr :stats_loading, :boolean, default: false

  def model(assigns) do
    ~H"""
    <div class="space-y-6">
      <div class="flex items-center justify-between flex-wrap gap-3">
        <.link
          patch={~p"/stats/models?period=#{@period}"}
          class="btn btn-sm btn-ghost"
          id="model-back"
        >
          <.icon name="hero-arrow-left" class="w-4 h-4" /> {gettext("Models")}
        </.link>
        <Stats.csv_link
          :if={@model}
          id="csv-model"
          href={~p"/stats/export?type=model&model_id=#{@model.id}&period=#{@period}"}
        />
        <span class="text-xs text-base-content/60" id="model-metrics-period">
          {gettext("Period: %{period}", period: Stats.period_label(@period))}
        </span>
      </div>

      <%= if @model == nil and not @stats_loading do %>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <p class="text-sm text-base-content/40 py-6 text-center" id="model-not-found">
              {gettext("Model not found.")}
            </p>
          </div>
        </div>
      <% end %>

      <%!-- El encabezado se pinta siempre; el nombre es null-safe porque el
           render estático (pre-async) todavía no trae :model. --%>
      <% row = @model && Enum.find(@model_ranking, &(&1.model_id == @model.id)) %>
      <div class="flex items-center gap-3 flex-wrap" id="model-detail-header">
        <h2 class="text-lg font-semibold flex items-center gap-2">
          <.icon name="hero-rectangle-stack" class="w-5 h-5 text-base-content/60" />
          {if @model, do: @model.name, else: "…"}
        </h2>
        <span :if={row} class={["badge badge-sm", Stats.tier_badge_class(row.tier)]}>
          {row.tier}
        </span>
        <span :if={row && row.score} class="text-xs text-base-content/50">
          score {row.score}
        </span>
        <span :if={@model && is_nil(row)} class="text-xs text-base-content/50">
          {gettext("no traffic in the period")}
        </span>
      </div>

      <%= if @model do %>
        <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
          <.kpi_card
            id="model-kpi-requests"
            label={gettext("Requests")}
            icon="hero-server-stack"
            accent="primary"
          >
            {Stats.format_number(@metrics.requests_total)}
          </.kpi_card>

          <.kpi_card
            id="model-kpi-cost"
            label={gettext("Cost")}
            icon="hero-currency-dollar"
            accent="accent"
          >
            {Stats.money(@metrics.cost_usd)}
            <:sub>
              <span :if={@metrics.requests_total > 0} class="tabular-nums">
                {Stats.cost_per_request(@metrics.cost_usd, @metrics.requests_total)}/req · {Stats.effective_cost_per_1m(
                  @metrics.cost_usd,
                  @metrics.prompt_tokens,
                  @metrics.completion_tokens
                )}/1M
              </span>
              <span
                :if={@model.market_input_price_per_1m && @model.market_output_price_per_1m}
                class="block text-[10px] text-base-content/50 tabular-nums"
              >
                {gettext("market")}: {Stats.money(Decimal.round(@model.market_input_price_per_1m, 2))}/{Stats.money(
                  Decimal.round(@model.market_output_price_per_1m, 2)
                )}/1M
              </span>
            </:sub>
          </.kpi_card>

          <.kpi_card
            id="model-kpi-tokens"
            label={gettext("Tokens")}
            icon="hero-cpu-chip"
            accent="primary"
            title={
                      "#{Stats.format_number(@metrics.prompt_tokens)} in / #{Stats.format_number(@metrics.completion_tokens)} out"
                    }
          >
            <span class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
              {Stats.format_compact(@metrics.prompt_tokens)}
              <span class="text-sm text-base-content/50">{gettext("in")}</span>
              <span class="text-base-content/30">/</span>
              {Stats.format_compact(@metrics.completion_tokens)}
              <span class="text-sm text-base-content/50">{gettext("out")}</span>
            </span>
            <:sub>
              cache · {Stats.cache_hit_pct(@metrics.prompt_tokens, @metrics.cache_read_tokens)} hit
            </:sub>
          </.kpi_card>

          <.kpi_card id="model-kpi-tps" label={gettext("TPS")} icon="hero-bolt" accent="accent">
            {Stats.format_tps(@metrics.avg_tps)}
          </.kpi_card>
        </div>

        <%!-- Daily usage sparkline: providers over time --%>
        <DailyStackedChart.daily_stacked_chart
          id="model-daily-chart"
          title={gettext("Daily usage per provider")}
          period={@period}
          series={@drilldown_series}
          labels={@drilldown_series_labels}
          show_logos={true}
          metric={@chart_metric}
          toggle_event="set_chart_metric"
        />

        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h2 class="card-title text-base">
              <.icon name="hero-server-stack" class="w-5 h-5 text-base-content/60" />
              {gettext("Providers serving it")}
            </h2>
            <%= if Stats.has_data?(@breakdown_provider) do %>
              <% provider_total = Stats.breakdown_total(@breakdown_provider) %>
              <% provider_rows =
                Stats.shown_rows(@breakdown_provider, "model-providers", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="model-providers"
                  rows={Enum.with_index(provider_rows, 1)}
                  row_id={
                    fn {row, idx} ->
                      "bd-provider-#{row.model_provider_id || "provider-#{row.provider_id || idx}"}"
                    end
                  }
                  sort_field={Stats.sort_field_of(@sorts, "model-providers", :cost_usd)}
                  sort_direction={Stats.sort_direction_of(@sorts, "model-providers", :desc)}
                  sort_table_id="model-providers"
                  sort_event="sort"
                >
                  <:col :let={{_row, idx}} label="#" align="center">
                    <span class="text-base-content/60">{idx}</span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Provider / Model")} field={:provider_name}>
                    <div class="flex items-center gap-2">
                      <Stats.provider_logo logo_url={row.provider_logo_url} />
                      <div class="font-medium">
                        {Stats.provider_label(row.provider_name)}{if row.provider_model,
                          do: " · #{row.provider_model}"}
                      </div>
                    </div>
                    <div :if={row.credential_name} class="text-xs text-base-content/60">
                      {row.credential_name}
                    </div>
                  </:col>
                  <:col
                    :let={{row, _idx}}
                    label={gettext("Requests")}
                    field={:request_count}
                    align="right"
                  >
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={{row, idx}} label={gettext("Price status")} align="right">
                    <%= if status = Stats.price_status_of(row) do %>
                      <span
                        title={Stats.price_status_detail(row)}
                        id={
                          "model-price-status-#{row.model_provider_id || "provider-#{row.provider_id || idx}"}"
                        }
                        class={["badge badge-sm font-normal", Stats.price_status_badge_class(status)]}
                      >
                        {Stats.price_status_label(status)}
                      </span>
                    <% else %>
                      <span class="text-base-content/40">—</span>
                    <% end %>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Cost")} field={:cost_usd} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Cost / req")} align="right">
                    <span class="font-mono tabular-nums text-base-content/70">
                      {Stats.cost_per_request(row.cost_usd, row.request_count)}
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Latency")} align="right">
                    <span class="font-mono tabular-nums text-base-content/70">
                      {Stats.format_ms(Map.get(row, :avg_latency_ms))}
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Errors")} align="right">
                    <% err_rate = Map.get(row, :error_rate, 0.0) %>
                    <span class={["font-mono tabular-nums", err_rate > 0 && "text-warning"]}>
                      {Stats.format_percent(err_rate)}
                    </span>
                  </:col>
                  <:col
                    :let={{row, _idx}}
                    label={gettext("Tokens in")}
                    field={:prompt_tokens}
                    align="right"
                  >
                    <span class="font-mono tabular-nums">{Stats.format_number(row.prompt_tokens)}</span>
                  </:col>
                  <:col
                    :let={{row, _idx}}
                    label={gettext("Tokens out")}
                    field={:completion_tokens}
                    align="right"
                  >
                    <span class="font-mono tabular-nums">{Stats.format_number(row.completion_tokens)}</span>
                  </:col>
                  <:col
                    :let={{row, _idx}}
                    label={gettext("Total tokens")}
                    align="right"
                    tooltip={Stats.total_tokens_hint()}
                  >
                    <% total_tokens = Stats.model_token_breakdown(row).total %>
                    <span class="font-mono tabular-nums">
                      {Stats.format_number(total_tokens)}
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Paid tokens")} align="right">
                    <% paid_tokens_breakdown = Stats.model_token_breakdown(row) %>
                    <span class="font-mono tabular-nums">
                      {Stats.format_number(paid_tokens_breakdown.paid)}
                      <span class="text-base-content/50">
                        ({Stats.token_pct(paid_tokens_breakdown.paid, paid_tokens_breakdown.total)})
                      </span>
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Free tokens")} align="right">
                    <% free = Stats.model_token_breakdown(row).free %>
                    <span class="font-mono tabular-nums">
                      {Stats.format_number(free)}
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("Unpriced tokens")} align="right">
                    <% unpriced = Stats.model_token_breakdown(row).unpriced %>
                    <span class="font-mono tabular-nums">
                      {Stats.format_number(unpriced)}
                    </span>
                  </:col>
                  <:col
                    :let={{row, _idx}}
                    label={gettext("Cache %")}
                    align="right"
                    tooltip={gettext("Percentage of prompt tokens with cache hit")}
                  >
                    <span class="font-mono tabular-nums">
                      {Stats.cache_hit_pct(row.prompt_tokens, Map.get(row, :cache_read_tokens, 0))}
                    </span>
                  </:col>
                  <:col :let={{row, _idx}} label={gettext("TPS")} field={:avg_tps} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="model-providers-totals"
                class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
              >
                <span class="font-semibold text-base-content/70">
                  {gettext("Total · %{count} providers",
                    count: Stats.distinct_providers(@breakdown_provider)
                  )}
                </span>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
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
                    <span class="text-base-content/40">{gettext("Total tokens")}</span>
                    <span class="ml-1">{Stats.format_number(provider_total.total_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Paid tokens")}</span>
                    <span class="ml-1">{Stats.format_number(provider_total.paid_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Free tokens")}</span>
                    <span class="ml-1">{Stats.format_number(provider_total.free_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Unpriced tokens")}</span>
                    <span class="ml-1">{Stats.format_number(provider_total.unpriced_tokens)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Cache %")}</span>
                    <span class="ml-1">
                      {Stats.cache_hit_pct(
                        provider_total.prompt_tokens,
                        provider_total.cache_read_tokens
                      )}
                    </span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="model-providers"
                id="model-providers-more"
                top={length(provider_rows)}
                total={length(@breakdown_provider)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data for this period.")}
              </p>
            <% end %>
          </div>
        </div>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h2 class="card-title text-base">
              <.icon name="hero-user-group" class="w-5 h-5 text-base-content/60" />
              {gettext("Limit profiles that use it")}
            </h2>
            <%= if Stats.has_data?(@breakdown_group) do %>
              <% group_total = Stats.breakdown_total(@breakdown_group) %>
              <% group_rows =
                Stats.shown_rows(@breakdown_group, "model-groups", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="model-groups"
                  rows={group_rows}
                  row_id={fn row -> "bd-model-group-#{row.group_id}" end}
                  sort_field={Stats.sort_field_of(@sorts, "model-groups", :cost_usd)}
                  sort_direction={Stats.sort_direction_of(@sorts, "model-groups", :desc)}
                  sort_table_id="model-groups"
                  sort_event="sort"
                >
                  <:col :let={row} label={gettext("Limit profile")} field={:group_name}>
                    <Stats.group_link
                      group_id={row.group_id}
                      name={row.group_name}
                      period={@period}
                      id={"bd-model-group-link-#{row.group_id}"}
                    />
                  </:col>
                  <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Cost")} field={:cost_usd} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                  <:col :let={row} label={gettext("TPS")} field={:avg_tps} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="model-groups-totals"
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
                    <span class="text-base-content/40">{gettext("Cost")}</span>
                    <span class="ml-1">{Stats.money(group_total.cost_usd)}</span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="model-groups"
                id="model-groups-more"
                top={length(group_rows)}
                total={length(@breakdown_group)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data for this period.")}
              </p>
            <% end %>
          </div>
        </div>
        <div class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body">
            <h2 class="card-title text-base">
              <.icon name="hero-user" class="w-5 h-5 text-base-content/60" /> {gettext(
                "Members who use it"
              )}
            </h2>
            <%= if Stats.has_data?(@breakdown_member) do %>
              <% member_total = Stats.breakdown_total(@breakdown_member) %>
              <% member_rows =
                Stats.shown_rows(@breakdown_member, "model-members", @shown_counts, @per_page) %>
              <div class="mt-3 overflow-x-auto">
                <.table
                  id="model-members"
                  rows={member_rows}
                  row_id={fn row -> "bd-model-member-#{row.group_member_id}" end}
                  sort_field={Stats.sort_field_of(@sorts, "model-members", :cost_usd)}
                  sort_direction={Stats.sort_direction_of(@sorts, "model-members", :desc)}
                  sort_table_id="model-members"
                  sort_event="sort"
                >
                  <:col :let={row} label={gettext("Limit profile")} field={:group_name}>
                    <Stats.group_link
                      group_id={row.group_id}
                      name={row.group_name}
                      period={@period}
                      id={"bd-model-member-group-#{row.group_member_id}"}
                    />
                  </:col>
                  <:col :let={row} label={gettext("User")} field={:user_email}>
                    <.link
                      navigate={~p"/stats/users/#{row.user_id}?period=#{@period}"}
                      class="link link-hover font-mono text-sm"
                    >
                      {row.user_email}
                    </.link>
                  </:col>
                  <:col :let={row} label={gettext("Requests")} field={:request_count} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                  </:col>
                  <:col :let={row} label={gettext("Cost")} field={:cost_usd} align="right">
                    <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                  </:col>
                  <:col :let={row} label={gettext("TPS")} field={:avg_tps} align="right">
                    <span class="font-mono tabular-nums">{Stats.format_tps(row.avg_tps)}</span>
                  </:col>
                </.table>
              </div>
              <div
                id="model-members-totals"
                class="mt-3 flex flex-wrap items-baseline justify-between gap-x-6 gap-y-1 text-xs"
              >
                <span class="font-semibold text-base-content/70">
                  {gettext("Total · %{count} users", count: Stats.distinct_users(@breakdown_member))}
                </span>
                <div class="flex flex-wrap items-baseline gap-x-5 gap-y-1 font-mono tabular-nums text-base-content/80">
                  <span>
                    <span class="text-base-content/40">{gettext("Requests")}</span>
                    <span class="ml-1">{Stats.format_number(member_total.request_count)}</span>
                  </span>
                  <span>
                    <span class="text-base-content/40">{gettext("Cost")}</span>
                    <span class="ml-1">{Stats.money(member_total.cost_usd)}</span>
                  </span>
                </div>
              </div>
              <Stats.show_more
                key="model-members"
                id="model-members-more"
                top={length(member_rows)}
                total={length(@breakdown_member)}
              />
            <% else %>
              <p class="text-sm text-base-content/40 py-6 text-center">
                {gettext("No data for this period.")}
              </p>
            <% end %>
          </div>
        </div>

        <%!-- Services & Agents that use this model --%>
        <div
          :if={@breakdown_service != []}
          class="card bg-base-100 border border-base-300 shadow-sm"
          id="model-services-card"
        >
          <div class="card-body">
            <h2 class="card-title text-base">
              <.icon name="hero-wrench-screwdriver" class="w-5 h-5 text-base-content/60" />
              {gettext("Services that use it")}
            </h2>
            <% svc_rows =
              Stats.shown_rows(@breakdown_service, "model-services", @shown_counts, @per_page) %>
            <div class="mt-3 overflow-x-auto">
              <.table
                id="model-services"
                rows={svc_rows}
                row_id={fn row -> "bd-model-service-#{row.service_id}" end}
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
                <:col :let={row} label={gettext("Cost")} align="right">
                  <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                </:col>
                <:col :let={row} label={gettext("Share")} align="right">
                  <span class="font-mono tabular-nums">
                    {Stats.cost_share_pct(row.cost_usd, @metrics.cost_usd)}%
                  </span>
                </:col>
                <:col :let={row} label={gettext("Cache %")} align="right">
                  <span class="font-mono tabular-nums">
                    {Stats.cache_hit_pct(row.prompt_tokens, row.cache_read_tokens)}
                  </span>
                </:col>
              </.table>
            </div>
            <Stats.show_more
              key="model-services"
              id="model-services-more"
              top={length(svc_rows)}
              total={length(@breakdown_service)}
            />
          </div>
        </div>

        <div
          :if={@breakdown_agent != []}
          class="card bg-base-100 border border-base-300 shadow-sm"
          id="model-agents-card"
        >
          <div class="card-body">
            <h2 class="card-title text-base">
              <.icon name="hero-command-line" class="w-5 h-5 text-base-content/60" />
              {gettext("Agents that use it")}
            </h2>
            <% agent_rows =
              Stats.shown_rows(@breakdown_agent, "model-agents", @shown_counts, @per_page) %>
            <div class="mt-3 overflow-x-auto">
              <.table
                id="model-agents"
                rows={agent_rows}
                row_id={fn row -> "bd-model-agent-#{row.key}" end}
              >
                <:col :let={row} label={gettext("Agent")}>
                  <div class="flex items-center gap-2">
                    <.agent_logo logo={row.logo} icon={row.icon} />
                    <.link
                      patch={~p"/stats/agents/#{row.key}?period=#{@period}"}
                      class="link link-hover font-medium"
                    >
                      {row.label}
                    </.link>
                  </div>
                </:col>
                <:col :let={row} label={gettext("Requests")} align="right">
                  <span class="font-mono tabular-nums">{Stats.format_number(row.request_count)}</span>
                </:col>
                <:col :let={row} label={gettext("Cost")} align="right">
                  <span class="font-mono tabular-nums">{Stats.money(row.cost_usd)}</span>
                </:col>
                <:col :let={row} label={gettext("Share")} align="right">
                  <span class="font-mono tabular-nums">
                    {Stats.cost_share_pct(row.cost_usd, @metrics.cost_usd)}%
                  </span>
                </:col>
                <:col :let={row} label={gettext("Cache %")} align="right">
                  <span class="font-mono tabular-nums">
                    {Stats.cache_hit_pct(row.prompt_tokens, row.cache_read_tokens)}
                  </span>
                </:col>
              </.table>
            </div>
            <Stats.show_more
              key="model-agents"
              id="model-agents-more"
              top={length(agent_rows)}
              total={length(@breakdown_agent)}
            />
          </div>
        </div>
      <% end %>
    </div>
    """
  end
end
