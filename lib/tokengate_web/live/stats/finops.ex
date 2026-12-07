defmodule TokengateWeb.StatsLive.Finops do
  @moduledoc """
  Pestaña FinOps (`/stats/finops`): la economía del gasto del período.

  Compara Usuarios contra Servicios (cuánto ponen y cuánto consumen), enseña
  a dónde fue cada dólar (útil, impuesto de pensamiento, desperdicio por
  error, overhead del router), qué capacidad lo consumió y quién lo gastó.

  Todas las cifras salen de los agregados de `Tokengate.Metrics.Rollup`
  cargados por `TokengateWeb.StatsLive`:

    * `finops_overview`       — `Rollup.finops_overview/1`
    * `finops_series`         — `Rollup.finops_subject_series/1`
    * `finops_request_types`  — `Rollup.finops_request_type_breakdown/1`
    * `finops_scatter`        — `Rollup.finops_subject_scatter/1`
    * `finops_models`         — `Rollup.finops_entity_scatter(:model, ...)`
    * `finops_providers`      — `Rollup.finops_entity_scatter(:provider, ...)`

  Orden de la página: quién paga (proporción + marcadores), a dónde fue cada
  dólar (anatomía), cuándo (tendencia), qué tan eficiente es cada quien
  (mapas de sujetos y de modelos/proveedores), quién gastó más (tops), qué
  capacidad lo consumió (barras), glosario y leyenda global al pie.

  Las gráficas viven en `TokengateWeb.StatsLive.FinopsCharts`.
  """

  use TokengateWeb, :html

  alias TokengateWeb.StatsHelpers, as: Stats
  alias TokengateWeb.StatsLive.FinopsCharts

  attr :overview, :any, default: nil
  # Cubos de cobertura de coste del período (`Rollup.cost_coverage/1`,
  # cargado por `StatsLive` en la pestaña FinOps): la exposición sin precio.
  attr :cost_coverage, :any, default: %{}
  attr :series, :list, default: []
  attr :request_types, :list, default: []
  attr :scatter, :list, default: []
  attr :models, :list, default: []
  attr :providers, :list, default: []
  attr :entity, :string, default: "models"
  attr :entity_metric, :string, default: "cpr"
  attr :metric, :string, default: "cost"
  attr :scatter_y, :string, default: "cpr"
  # Filtros activos (llegan de la URL) + sus opciones para los selects.
  attr :model_filter, :any, default: nil
  attr :provider_filter, :any, default: nil
  attr :user_filter, :any, default: nil
  attr :service_filter, :any, default: nil
  attr :period, :any, required: true
  # El periodo anterior bajo los mismos filtros (alimenta los deltas) y el
  # gasto del servicio seleccionado repartido por sus API keys.
  attr :prev_overview, :any, default: nil
  attr :service_keys, :list, default: []
  # El periodo anterior por modelo, proveedor y sujeto: el cambio de cada barra.
  attr :prev_models, :list, default: []
  attr :prev_providers, :list, default: []
  attr :prev_scatter, :list, default: []

  def finops(assigns) do
    overview = assigns.overview || empty_overview()
    overall = overview.overall
    users = overview.users
    services = overview.services

    total_cost = overall.cost_usd
    total_requests = overall.requests

    users_cost_share = Stats.cost_share_pct(users.cost_usd, total_cost)
    services_cost_share = Stats.cost_share_pct(services.cost_usd, total_cost)
    users_req_share = Stats.share_pct(users.requests, total_requests)
    services_req_share = Stats.share_pct(services.requests, total_requests)

    top_users =
      assigns.scatter
      |> Enum.filter(&(&1.subject_type == "user"))
      |> Enum.take(5)

    top_services =
      assigns.scatter
      |> Enum.filter(&(&1.subject_type == "service"))
      |> Enum.take(5)

    hourly? = assigns.period in ["today", "yesterday"]

    model_options = Enum.map(assigns.models, &{&1.entity_id, &1.label})
    provider_options = Enum.map(assigns.providers, &{&1.entity_id, &1.label})

    user_options =
      assigns.scatter
      |> Enum.filter(&(&1.subject_type == "user"))
      |> Enum.map(&{&1.subject_id, &1.label})

    service_options =
      assigns.scatter
      |> Enum.filter(&(&1.subject_type == "service"))
      |> Enum.map(&{&1.subject_id, &1.label})

    active_filters =
      [
        {"model", assigns.model_filter, model_options},
        {"provider", assigns.provider_filter, provider_options},
        {"user", assigns.user_filter, user_options},
        {"service", assigns.service_filter, service_options}
      ]
      |> Enum.filter(fn {_kind, value, _options} -> not is_nil(value) end)
      |> Enum.map(fn {kind, value, options} ->
        label =
          case List.keyfind(options, value, 0) do
            {_, label} -> label
            nil -> value
          end

        {kind, label}
      end)

    router_cost = Map.get(overall, :router_decision_cost_usd) || Decimal.new(0)

    gap_sentences =
      [cost_gap_sentence(users, services), cpr_gap_sentence(users, services)]
      |> Enum.reject(&is_nil/1)

    prev_overview = assigns.prev_overview || empty_overview()

    by_model =
      spend_rows(
        assigns.models || [],
        total_cost,
        :model,
        assigns.period,
        assigns.prev_models || []
      )

    by_provider =
      spend_rows(
        assigns.providers || [],
        total_cost,
        :provider,
        assigns.period,
        assigns.prev_providers || []
      )

    movers = mover_rows(by_model)

    assigns =
      assigns
      |> assign(:router_cost, router_cost)
      |> assign(:comparison, compare_blocks(users, services))
      |> assign(:gap_sentences, gap_sentences)
      |> assign(:hero, hero_tiles(overall, users, prev_overview))
      |> assign(
        :takeaways,
        takeaways(overall, users, services, prev_overview, by_model, movers)
      )
      |> assign(:by_model, by_model)
      |> assign(:by_provider, by_provider)
      |> assign(:movers, movers)
      |> assign(:model_options, model_options)
      |> assign(:provider_options, provider_options)
      |> assign(:user_options, user_options)
      |> assign(:service_options, service_options)
      |> assign(:active_filters, active_filters)

    entity_rows = if assigns.entity == "models", do: assigns.models, else: assigns.providers

    assigns =
      assigns
      |> assign(:overall, overall)
      |> assign(:users, users)
      |> assign(:services, services)
      |> assign(:total_cost, total_cost)
      |> assign(:total_requests, total_requests)
      |> assign(:users_cost_share, users_cost_share)
      |> assign(:services_cost_share, services_cost_share)
      |> assign(:users_req_share, users_req_share)
      |> assign(:services_req_share, services_req_share)
      |> assign(:top_users, top_users)
      |> assign(:top_services, top_services)
      |> assign(:hourly?, hourly?)
      |> assign(:entity_rows, entity_rows)
      |> assign(:subjects_legend, FinopsCharts.legend_data(assigns.scatter, assigns.scatter_y))
      |> assign(
        :entities_legend,
        FinopsCharts.legend_data(entity_rows, assigns.entity_metric)
      )

    ~H"""
    <div id="finops-stats" class="space-y-6">
      <div class="flex items-center justify-between flex-wrap gap-2">
        <div>
          <h2 class="text-sm font-semibold text-base-content/70 uppercase tracking-wide">
            {gettext("FinOps")}
          </h2>
          <p class="text-xs text-base-content/50">
            {gettext("Where the spend goes, who generates it and what it buys · %{period}",
              period: Stats.period_label(@period)
            )}
          </p>
        </div>
        <a
          href={csv_href(assigns)}
          id="csv-finops"
          class="btn btn-xs btn-ghost"
          download
        >
          <.icon name="hero-arrow-down-tray" class="w-4 h-4" /> {gettext("CSV")}
        </a>
      </div>

      <%!-- Filtros: bajar de una burbuja (o de un select) a "quién gastó en
           esto". Viven en la URL para compartir la vista y sobrevivir al
           selector de período. --%>
      <form
        id="finops-filter-form"
        phx-change="finops_filter"
        class="flex flex-wrap items-end gap-2"
      >
        <.filter_select
          id="finops-filter-model"
          name="model_id"
          label={gettext("Model")}
          value={@model_filter}
          options={@model_options}
          empty_label={gettext("All models")}
        />
        <.filter_select
          id="finops-filter-provider"
          name="provider_id"
          label={gettext("Provider")}
          value={@provider_filter}
          options={@provider_options}
          empty_label={gettext("All providers")}
        />
        <.filter_select
          id="finops-filter-user"
          name="user_id"
          label={gettext("User")}
          value={@user_filter}
          options={@user_options}
          empty_label={gettext("All users")}
        />
        <.filter_select
          id="finops-filter-service"
          name="service_id"
          label={gettext("Service")}
          value={@service_filter}
          options={@service_options}
          empty_label={gettext("All services")}
        />
      </form>

      <div
        :if={@active_filters != []}
        id="finops-filter-active"
        class="flex flex-wrap items-center gap-2"
      >
        <span class="text-[10px] uppercase tracking-wide text-base-content/40">
          {gettext("Filtered by")}
        </span>
        <span
          :for={{kind, label} <- @active_filters}
          id={"finops-chip-#{kind}"}
          class="badge badge-sm badge-primary badge-outline"
        >
          {label}
        </span>
        <.link
          patch={~p"/stats/finops?period=#{@period}"}
          id="finops-filter-clear"
          class="text-xs link link-hover"
        >
          {gettext("Clear")}
        </.link>
      </div>

      <%!-- El periodo en una vista: lo que un CEO pregunta primero, cada cifra
           con su cambio contra el periodo anterior, y la respuesta corta. --%>
      <section id="finops-hero" class="space-y-3">
        <div class="grid grid-cols-2 lg:grid-cols-4 gap-3">
          <.kpi_tile :for={tile <- @hero} tile={tile} />
        </div>

        <div id="finops-takeaways" class="card bg-base-100 border border-base-300 shadow-sm">
          <div class="card-body p-4 gap-2">
            <h2 class="card-title text-sm">
              <.icon name="hero-light-bulb" class="w-4 h-4 text-base-content/60" />
              {gettext("The short answer")}
            </h2>
            <ul class="flex flex-col gap-1.5">
              <li
                :for={line <- @takeaways}
                id={"finops-takeaway-#{line.id}"}
                class="flex items-start gap-2 text-sm leading-snug"
              >
                <.icon name={line.icon} class="w-4 h-4 mt-0.5 text-base-content/50 shrink-0" />
                <span>{line.text}</span>
              </li>
            </ul>
          </div>
        </div>
      </section>

      <%!-- Exposición sin precio: la MISMA lectura híbrida del hub
           (`Rollup.cost_coverage/1`). Los porcentajes salen contra el total
           del período completo, no contra el listado con filtros. --%>
      <.cost_exposure_block id="finops-cost-exposure" coverage={@cost_coverage} />

      <.question
        title={gettext("Who moves the spend?")}
        subtitle={gettext("Users and services, side by side")}
      />

      <%!-- Proporción Usuarios vs Servicios: quién paga el período --%>
      <div
        class="card bg-base-100 border border-base-300 shadow-sm"
        id="finops-proportion"
      >
        <div class="card-body p-4 gap-3">
          <div class="flex items-center justify-between flex-wrap gap-2">
            <h2 class="card-title text-base">
              <.icon name="hero-scale" class="w-5 h-5 text-base-content/60" />
              {gettext("Users vs services")}
            </h2>
            <span class="text-xs text-base-content/50 tabular-nums">
              {Stats.money(@total_cost)} · {Stats.format_number(@total_requests)} req
              <%!-- Reconciliación con En vivo y la tendencia del Resumen, que sí
                   incluyen al clasificador: aquí el costo es SERVIDO y el
                   overhead del SmartRouter va aparte. Sin esta línea los tres
                   números del mismo día no cuadran a la vista. --%>
              <span id="finops-real-spend" class="block text-[10px] text-base-content/40">
                {gettext("served %{served} · router %{router} · real %{real}",
                  served: Stats.money(@total_cost),
                  router: Stats.money(@router_cost),
                  real: Stats.money(Decimal.add(@total_cost, @router_cost))
                )}
              </span>
            </span>
          </div>

          <div class="space-y-2">
            <div>
              <div class="flex items-center justify-between text-[11px] text-base-content/60">
                <span>{gettext("Share of spend")}</span>
                <span class="tabular-nums">
                  {gettext("Users %{users}% · Services %{services}%",
                    users: @users_cost_share,
                    services: @services_cost_share
                  )}
                </span>
              </div>
              <div
                class="flex h-2.5 w-full overflow-hidden rounded-full bg-base-300/30 mt-1"
                id="finops-proportion-spend"
              >
                <div class="h-full bg-primary" style={"width: #{@users_cost_share}%"} />
                <div class="h-full bg-warning" style={"width: #{@services_cost_share}%"} />
              </div>
            </div>

            <div>
              <div class="flex items-center justify-between text-[11px] text-base-content/60">
                <span>{gettext("Share of requests")}</span>
                <span class="tabular-nums">
                  {gettext("Users %{users}% · Services %{services}%",
                    users: @users_req_share,
                    services: @services_req_share
                  )}
                </span>
              </div>
              <div
                class="flex h-2.5 w-full overflow-hidden rounded-full bg-base-300/30 mt-1"
                id="finops-proportion-requests"
              >
                <div class="h-full bg-primary" style={"width: #{@users_req_share}%"} />
                <div class="h-full bg-warning" style={"width: #{@services_req_share}%"} />
              </div>
            </div>
          </div>

          <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-[10px] text-base-content/50">
            <span class="flex items-center gap-1.5">
              <span class="w-2 h-2 rounded-sm bg-primary" /> {gettext("Users")}
            </span>
            <span class="flex items-center gap-1.5">
              <span class="w-2 h-2 rounded-sm bg-warning" /> {gettext("Services")}
            </span>
          </div>
        </div>
      </div>

      <%!-- Las métricas numéricas de cada lado van plegadas: la página
           responde primero con lo visual y el detalle queda a un click. --%>
      <details class="card bg-base-100 border border-base-300 shadow-sm" id="finops-metrics">
        <summary class="px-4 py-3 cursor-pointer list-none flex items-center gap-2 text-sm font-medium">
          <.icon
            name="hero-chevron-right"
            class="w-4 h-4 text-base-content/50 transition-transform"
          />
          {gettext("The metrics behind each side")}
        </summary>
        <div class="px-4 pb-4 space-y-4">
          <%!-- Doble marcador: la misma economía, lado a lado --%>
          <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="finops-scorecards">
            <.scorecard
              id="finops-users-card"
              icon="hero-users"
              label={gettext("Users")}
              block={@users}
              total_cost={@total_cost}
              total_requests={@total_requests}
              per_subject_label={gettext("$/active user")}
            />
            <.scorecard
              id="finops-services-card"
              icon="hero-wrench-screwdriver"
              label={gettext("Services")}
              block={@services}
              total_cost={@total_cost}
              total_requests={@total_requests}
              per_subject_label={gettext("$/active service")}
            />
          </div>

          <%!-- La misma economía, lado a lado: cada métrica de los dos marcadores
           con su diferencia (usuarios − servicios), para no comparar de memoria. --%>
          <div class="card bg-base-100 border border-base-300 shadow-sm" id="finops-compare">
            <div class="card-body p-4 gap-3">
              <div class="flex items-start justify-between flex-wrap gap-2">
                <h2 class="card-title text-base">
                  <.icon name="hero-arrows-right-left" class="w-5 h-5 text-base-content/60" />
                  {gettext("Users vs services, side by side")}
                </h2>
                <div
                  :if={@gap_sentences != []}
                  id="finops-compare-gap"
                  class="text-xs text-base-content/60 space-y-0.5 text-right"
                >
                  <p :for={sentence <- @gap_sentences}>{sentence}</p>
                </div>
              </div>

              <div class="overflow-x-auto">
                <table class="table table-xs" id="finops-compare-table">
                  <thead>
                    <tr>
                      <th>{gettext("Metric")}</th>
                      <th class="text-right">{gettext("Users")}</th>
                      <th class="text-right">{gettext("Services")}</th>
                      <th class="text-right">{gettext("Users − services")}</th>
                    </tr>
                  </thead>
                  <tbody>
                    <tr :for={row <- @comparison} id={"finops-compare-#{row.id}"}>
                      <td class="max-w-[180px] truncate text-base-content/60">{row.label}</td>
                      <td class="text-right tabular-nums">{row.users}</td>
                      <td class="text-right tabular-nums">{row.services}</td>
                      <td class="text-right tabular-nums font-medium">{row.gap}</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </div>
          </div>
        </div>
      </details>

      <.question
        title={gettext("What is it spent on?")}
        subtitle={gettext("Where the money goes, from models to providers")}
      />

      <FinopsCharts.spend_anatomy_bar
        id="finops-anatomy"
        overview={@overview}
        title={gettext("Where every dollar went")}
      />

      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="finops-spend-by">
        <.spend_bars id="finops-by-model" title={gettext("Spend by model")} rows={@by_model} />
        <.spend_bars id="finops-by-provider" title={gettext("Spend by provider")} rows={@by_provider} />
      </div>

      <%!-- Lo que más creció: los modelos que más dinero agregaron contra el
           periodo anterior. --%>
      <.spend_bars
        :if={@movers != []}
        id="finops-movers"
        title={gettext("What grew the most? · models")}
        rows={@movers}
        signed
      />

      <FinopsCharts.dual_trend_chart
        id="finops-trend-chart"
        title={gettext("Spend trend")}
        hint={
          if @hourly?,
            do: gettext("hourly buckets · users vs services · the money of the period"),
            else: gettext("daily buckets · users vs services · the money of the period")
        }
        series={@series}
        metric={@metric}
        toggle_event="set_finops_metric"
      />

      <%!-- Mapas de costo unitario: SUJETOS (usuarios/servicios) y ENTIDADES
           (modelos/proveedores) lado a lado. Cruz al centro del área dibujada y
           marquitas en los ejes para la mediana de cada grupo. --%>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="finops-efficiency">
        <FinopsCharts.efficiency_scatter
          id="finops-scatter"
          rows={@scatter}
          y_metric={@scatter_y}
          toggle_event="set_finops_scatter_y"
          period={@period}
          title={gettext("Unit cost map")}
        />

        <FinopsCharts.efficiency_scatter
          id="finops-entity-scatter"
          rows={@entity_rows}
          y_metric={@entity_metric}
          y_options={[
            {"cpr", gettext("$/req")},
            {"think", gettext("Reasoning %")}
          ]}
          toggle_event="set_finops_entity_metric"
          entity_toggle_event="set_finops_entity"
          entity_value={@entity}
          period={@period}
          title={
            if @entity == "models",
              do: gettext("Unit cost · models"),
              else: gettext("Unit cost · providers")
          }
        />
      </div>

      <.question
        title={gettext("Who spends the most?")}
        subtitle={gettext("Top 5 of each side; click a name for its detail")}
      />

      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4" id="finops-top">
        <.spend_bars
          id="finops-top-users"
          title={gettext("Top 5 users by cost")}
          rows={subject_rows(@top_users, @total_cost, @period, @prev_scatter)}
        />
        <.spend_bars
          id="finops-top-services"
          title={gettext("Top 5 services by cost")}
          rows={subject_rows(@top_services, @total_cost, @period, @prev_scatter)}
        />
      </div>

      <.spend_bars
        :if={@service_filter && @service_keys != []}
        id="finops-service-keys"
        title={gettext("API keys of this service")}
        rows={key_rows(@service_keys, @total_cost)}
      />

      <FinopsCharts.capability_bars
        id="finops-capabilities"
        rows={@request_types}
        title={gettext("Cost by capability")}
      />

      <FinopsCharts.global_legend
        subjects={@subjects_legend}
        entities={@entities_legend}
      />
    </div>
    """
  end

  ## Select de filtro --------------------------------------------------------

  # ── Bloque de exposición sin precio ──────────────────────────────────────

  attr :id, :string, required: true
  attr :coverage, :any, required: true

  # La pregunta de FinOps siempre advierte: ¿cuánto del tráfico del período
  # corre SIN precio conocido? La barra hace visible la proporción (la
  # identidad request_count = pagado + gratis + sin precio cuadra porque
  # sale de la MISMA lectura `cost_coverage/1`; el $0 sin fuente conocida
  # entra en gratis, ya no hay "sin clasificar").
  defp cost_exposure_block(assigns) do
    coverage = assigns.coverage
    total = Map.get(coverage, :request_count, 0)
    unpriced = Map.get(coverage, :unpriced_requests, 0)
    free = Map.get(coverage, :zero_cost_requests, 0)
    billable = Map.get(coverage, :billable_requests, 0)

    total_tokens =
      (Map.get(coverage, :prompt_tokens, 0) || 0) +
        (Map.get(coverage, :completion_tokens, 0) || 0)

    paid_tokens =
      (Map.get(coverage, :billable_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :billable_completion_tokens, 0) || 0)

    free_tokens =
      (Map.get(coverage, :effective_zero_cost_prompt_tokens) ||
         Map.get(coverage, :zero_cost_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :effective_zero_cost_completion_tokens) ||
           Map.get(coverage, :zero_cost_completion_tokens, 0) || 0)

    unpriced_tokens =
      (Map.get(coverage, :unpriced_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :unpriced_completion_tokens, 0) || 0)

    assigns =
      assigns
      |> assign(:total, total)
      |> assign(:unpriced, unpriced)
      |> assign(:free, free)
      |> assign(:billable, billable)
      |> assign(:unpriced_share, Stats.share_pct(unpriced, total))
      |> assign(:blind_share, Stats.share_pct(unpriced, total))
      |> assign(:total_tokens, total_tokens)
      |> assign(:paid_tokens, paid_tokens)
      |> assign(:free_tokens, free_tokens)
      |> assign(:unpriced_tokens, unpriced_tokens)
      |> assign(:paid_token_share, Stats.share_pct(paid_tokens, total_tokens))
      |> assign(:free_token_share, Stats.share_pct(free_tokens, total_tokens))
      |> assign(:unpriced_token_share, Stats.share_pct(unpriced_tokens, total_tokens))

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex items-center justify-between flex-wrap gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-eye-slash" class="w-5 h-5 text-base-content/60" />
            {gettext("Cost coverage")}
          </h2>
          <span class="text-xs text-base-content/50 tabular-nums whitespace-nowrap">
            {gettext("%{count} requests · %{tokens} tokens",
              count: Stats.format_number(@total),
              tokens: Stats.format_number(@total_tokens)
            )}
          </span>
        </div>

        <div :if={@total > 0} class="space-y-3">
          <div>
            <div class="flex items-center justify-between text-[11px] text-base-content/60">
              <span>{gettext("With a known price (paid or free)")}</span>
              <span class="tabular-nums">
                {gettext("%{count} of %{total} · %{priced}%",
                  count: Stats.format_number(@billable + @free),
                  total: Stats.format_number(@total),
                  priced: 100.0 - @blind_share
                )}
              </span>
            </div>
            <div
              class="flex h-2.5 w-full overflow-hidden rounded-full bg-base-300/30 mt-1"
              id="finops-coverage-blind"
            >
              <div
                id="finops-coverage-blind-gap"
                class="h-full bg-warning"
                style={"width: #{@blind_share}%"}
              />
            </div>
            <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-[10px] text-base-content/50 mt-1">
              <span class="flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-sm bg-warning" />
                {gettext("No price known")}
              </span>
              <span class="tabular-nums">
                {gettext("%{count} unpriced", count: Stats.format_number(@unpriced))}
              </span>
              <span class="tabular-nums">
                {gettext("%{count} free", count: Stats.format_number(@free))}
              </span>
              <span class="tabular-nums">
                {gettext("%{count} paid", count: Stats.format_number(@billable))}
              </span>
            </div>
          </div>

          <div
            :if={@total_tokens > 0}
            id="finops-coverage-tokens"
            class="pt-2.5 border-t border-base-200 space-y-1.5"
          >
            <div class="flex items-center justify-between text-[11px] text-base-content/60">
              <span>{gettext("Tokens by billing status")}</span>
              <span class="tabular-nums font-mono">
                {gettext("%{total} total tokens", total: Stats.format_number(@total_tokens))}
              </span>
            </div>
            <div class="flex h-2 w-full overflow-hidden rounded-full bg-base-200">
              <div
                id="finops-coverage-tokens-paid-bar"
                class="h-full bg-primary"
                style={"width: #{@paid_token_share}%"}
              />
              <div
                id="finops-coverage-tokens-free-bar"
                class="h-full bg-success"
                style={"width: #{@free_token_share}%"}
              />
              <div
                id="finops-coverage-tokens-unpriced-bar"
                class="h-full bg-warning"
                style={"width: #{@unpriced_token_share}%"}
              />
            </div>
            <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-[10px] text-base-content/60 tabular-nums">
              <span id="finops-coverage-tokens-paid" class="flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-sm bg-primary" />
                {gettext("%{tokens} paid (%{share}%)",
                  tokens: Stats.format_number(@paid_tokens),
                  share: @paid_token_share
                )}
              </span>
              <span id="finops-coverage-tokens-free" class="flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-sm bg-success" />
                {gettext("%{tokens} free (%{share}%)",
                  tokens: Stats.format_number(@free_tokens),
                  share: @free_token_share
                )}
              </span>
              <span id="finops-coverage-tokens-unpriced" class="flex items-center gap-1.5">
                <span class="w-2 h-2 rounded-sm bg-warning" />
                {gettext("%{tokens} unpriced (%{share}%)",
                  tokens: Stats.format_number(@unpriced_tokens),
                  share: @unpriced_token_share
                )}
              </span>
            </div>
          </div>

          <p class="text-[10px] text-base-content/40 tabular-nums">
            <%= if @unpriced_share > 0 do %>
              {gettext("%{share}% of this period's requests had no price to bill at all.",
                share: @unpriced_share
              )}
            <% else %>
              {gettext("Every paid-or-free request carried a known price.")}
            <% end %>
          </p>
        </div>

        <p :if={@total == 0} class="text-sm text-base-content/40">
          {gettext("No data in this period.")}
        </p>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil
  attr :options, :list, required: true
  attr :empty_label, :string, required: true

  defp filter_select(assigns) do
    ~H"""
    <label class="flex flex-col gap-1">
      <span class="text-[10px] uppercase tracking-wide text-base-content/40">{@label}</span>
      <select id={@id} name={@name} class="select select-sm select-bordered max-w-52">
        <option value="" selected={is_nil(@value)}>{@empty_label}</option>
        <option :for={{value, label} <- @options} value={value} selected={value == @value}>
          {label}
        </option>
      </select>
    </label>
    """
  end

  ## Marcador (usuarios / servicios) ---------------------------------------

  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :block, :any, required: true
  attr :total_cost, :any, required: true
  attr :total_requests, :integer, required: true
  attr :per_subject_label, :string, required: true

  defp scorecard(assigns) do
    block = assigns.block

    assigns =
      assigns
      |> assign(:cost_share, Stats.cost_share_pct(block.cost_usd, assigns.total_cost))
      |> assign(:req_share, Stats.share_pct(block.requests, assigns.total_requests))
      |> assign(:per_subject, per_active(block.cost_usd, block.active_subjects))
      |> assign(:avg_in, avg_tokens(block.prompt_tokens, block.requests))
      |> assign(:avg_out, avg_tokens(block.completion_tokens, block.requests))

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name={@icon} class="w-5 h-5 text-base-content/60" />
            {@label}
          </h2>
          <span class="text-[10px] text-base-content/40">
            {gettext("%{count} active", count: Stats.format_number(@block.active_subjects))}
          </span>
        </div>

        <div class="flex items-baseline gap-2">
          <span class="text-2xl font-bold tabular-nums">{Stats.money(@block.cost_usd)}</span>
          <span class="text-xs text-base-content/50 tabular-nums">
            {gettext("%{share}% of spend", share: @cost_share)}
          </span>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-2 gap-x-4 gap-y-1">
          <.score_row label={gettext("Requests")} value={Stats.format_number(@block.requests)} />
          <.score_row
            label={gettext("Share of requests")}
            value={"#{@req_share}%"}
          />
          <.score_row
            label={gettext("$/req")}
            value={Stats.cost_per_request(@block.cost_usd, @block.requests)}
          />
          <.score_row
            label={gettext("$/1M tok")}
            value={
              Stats.effective_cost_per_1m(
                @block.cost_usd,
                @block.prompt_tokens,
                @block.completion_tokens
              )
            }
          />
          <.score_row
            label={gettext("Out/In")}
            value={Stats.out_in_ratio(@block.completion_tokens, @block.prompt_tokens)}
          />
          <.score_row label={gettext("Avg in tokens/req")} value={@avg_in} />
          <.score_row label={gettext("Avg out tokens/req")} value={@avg_out} />
          <.score_row
            label={@per_subject_label}
            value={@per_subject}
          />
          <.score_row
            label={gettext("Cache hit %")}
            value={Stats.cache_hit_pct(@block.prompt_tokens, @block.cache_read_tokens)}
          />
          <.score_row
            label={gettext("Error waste")}
            value={Stats.money(@block.error_cost_usd)}
            class="text-error"
          />
          <.score_row
            label={gettext("Thinking tax")}
            value={Stats.money(@block.think_cost_usd)}
            class="text-accent"
          />
        </div>

        <p class="text-[10px] text-base-content/40 tabular-nums">
          {gettext("%{errors} failed of %{total} requests · %{recovered} recovered",
            errors: Stats.format_number(@block.error_requests),
            total: Stats.format_number(@block.requests),
            recovered: Stats.format_number(@block.fallback_recovered_count)
          )}
        </p>
      </div>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :class, :string, default: nil

  defp score_row(assigns) do
    ~H"""
    <div class="flex items-baseline justify-between gap-2 text-xs">
      <span class="text-base-content/50 truncate">{@label}</span>
      <span class={["font-medium tabular-nums shrink-0", @class]}>{@value}</span>
    </div>
    """
  end

  ## Vista del CEO ---------------------------------------------------------

  attr :title, :string, required: true
  attr :subtitle, :string, default: nil

  # Cada bloque de la página responde una pregunta; el título es la pregunta.
  defp question(assigns) do
    ~H"""
    <div class="pt-2">
      <h2 class="text-lg font-semibold">{@title}</h2>
      <p :if={@subtitle} class="text-xs text-base-content/50">{@subtitle}</p>
    </div>
    """
  end

  attr :tile, :map, required: true

  defp kpi_tile(assigns) do
    ~H"""
    <div id={"finops-kpi-#{@tile.id}"} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-1">
        <span class="text-[11px] uppercase tracking-wide text-base-content/50">{@tile.label}</span>
        <span class="text-2xl font-semibold tabular-nums">{@tile.value}</span>
        <span class={["text-xs tabular-nums", tone_class(@tile.tone)]}>
          <%= if @tile.delta do %>
            <span aria-hidden="true">{delta_arrow(@tile.delta)}</span> {@tile.delta}
            <span class="text-base-content/40">{gettext("vs the previous period")}</span>
          <% else %>
            <span class="text-base-content/40">{gettext("no previous period to compare")}</span>
          <% end %>
        </span>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :rows, :list, required: true
  # `true` when each amount is a change (the "what grew" list), not a total.
  attr :signed, :boolean, default: false

  # Barras horizontales: cada renglón es una parte del gasto y su ancho es la
  # proporción del total, para que la suma se vea en lugar de calcularse. El
  # nombre filtra toda la página por esa entidad; el ícono abre su pestaña de
  # detalle. Cada renglón lleva su cambio contra el periodo anterior.
  defp spend_bars(assigns) do
    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-2">
        <h2 class="card-title text-sm">{@title}</h2>
        <p :if={@rows == []} class="text-sm text-base-content/40 py-4 text-center">
          {gettext("No data in this period.")}
        </p>
        <ul :if={@rows != []} class="flex flex-col gap-2">
          <li
            :for={{row, index} <- Enum.with_index(@rows, 1)}
            id={"#{@id}-row-#{index}"}
            class="grid grid-cols-[minmax(0,8rem)_1fr_auto] items-center gap-3 text-sm"
          >
            <span class="flex items-center gap-1 min-w-0">
              <a
                :if={row.href}
                href={row.href}
                class="link link-hover truncate"
                title={gettext("Filter the page by this name")}
              >
                {row.label}
              </a>
              <span :if={!row.href} class="truncate" title={row.label}>{row.label}</span>
              <a
                :if={row[:detail_href]}
                href={row.detail_href}
                class="link link-hover text-base-content/40 shrink-0"
                title={gettext("Open detail")}
              >
                <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5" />
              </a>
            </span>
            <div class="h-2.5 rounded-full bg-base-200 overflow-hidden" title={row.sub}>
              <div class="h-full rounded-full bg-primary" style={"width: #{min(row.share, 100.0)}%"} />
            </div>
            <span class="text-right tabular-nums whitespace-nowrap">
              {signed_money(row.cost_usd, @signed)}
              <span class="text-base-content/50 ml-1">{share_label(row.share)}</span>
              <span
                :if={row[:delta]}
                class={["ml-1 text-[11px] tabular-nums", delta_class(row.delta)]}
              >
                {row.delta}
              </span>
            </span>
          </li>
        </ul>
      </div>
    </div>
    """
  end

  defp signed_money(amount, true = _signed) do
    if Decimal.compare(amount, Decimal.new(0)) == :gt,
      do: "+" <> Stats.money(amount),
      else: Stats.money(amount)
  end

  defp signed_money(amount, _signed), do: Stats.money(amount)

  defp delta_class("new"), do: "text-warning"

  defp delta_class(delta),
    do: if(String.starts_with?(delta, "+"), do: "text-error", else: "text-success")

  defp tone_class(:good), do: "text-success"
  defp tone_class(:bad), do: "text-error"
  defp tone_class(:neutral), do: "text-info"
  defp tone_class(_other), do: "text-base-content/50"

  defp delta_arrow(delta), do: if(String.starts_with?(delta, "+"), do: "▲", else: "▼")

  # The four numbers a CEO asks for first, each with its change against the
  # previous period. `good_when` says which direction is the healthy one.
  defp hero_tiles(overall, users, prev_overview) do
    prev = prev_overview.overall
    prev_users = prev_overview.users
    users_share = Stats.cost_share_pct(users.cost_usd, overall.cost_usd)

    [
      %{
        id: "spend",
        label: gettext("Spend"),
        value: Stats.money(overall.cost_usd),
        delta: pct_change(overall.cost_usd, prev.cost_usd),
        good_when: :down
      },
      %{
        id: "requests",
        label: gettext("Requests"),
        value: Stats.format_number(overall.requests),
        delta: pct_change(Decimal.new(overall.requests), Decimal.new(prev.requests)),
        good_when: :neutral
      },
      %{
        id: "cpr",
        label: gettext("$/req"),
        value: Stats.cost_per_request(overall.cost_usd, overall.requests),
        delta: cpr_change(overall, prev),
        good_when: :down
      },
      %{
        id: "users-share",
        label: gettext("Users' share of spend"),
        value: share_label(users_share),
        delta:
          if(Decimal.equal?(prev.cost_usd, Decimal.new(0)),
            do: nil,
            else: pp_change(users_share, Stats.cost_share_pct(prev_users.cost_usd, prev.cost_usd))
          ),
        good_when: :neutral
      }
    ]
    |> Enum.map(&Map.put(&1, :tone, delta_tone(&1)))
  end

  defp delta_tone(%{delta: nil}), do: :none
  defp delta_tone(%{delta: "0.0%"}), do: :flat
  defp delta_tone(%{delta: "0.0 pp"}), do: :flat

  defp delta_tone(%{delta: delta, good_when: :down}),
    do: if(String.starts_with?(delta, "+"), do: :bad, else: :good)

  defp delta_tone(_tile), do: :neutral

  # `nil` when the previous period is zero: an infinite change says nothing.
  defp pct_change(_current, %Decimal{coef: 0}), do: nil

  defp pct_change(current, prev) do
    value =
      current
      |> Decimal.sub(prev)
      |> Decimal.div(prev)
      |> Decimal.mult(100)
      |> Decimal.round(1, :half_up)

    if Decimal.compare(value, Decimal.new(0)) == :gt,
      do: "+" <> Decimal.to_string(value) <> "%",
      else: Decimal.to_string(value) <> "%"
  end

  defp cpr_change(overall, prev) when overall.requests > 0 and prev.requests > 0 do
    pct_change(
      Decimal.div(overall.cost_usd, overall.requests),
      Decimal.div(prev.cost_usd, prev.requests)
    )
  end

  defp cpr_change(_overall, _prev), do: nil

  defp pp_change(current, prev) do
    value = Float.round(current - prev, 1)
    prefix = if(value > 0, do: "+", else: "")
    prefix <> Float.to_string(value) <> " pp"
  end

  defp share_label(share), do: Float.to_string(share) <> "%"

  # The short answer: what was spent, who moves it, where it went and how much
  # of it was errors or thinking. A line with nothing behind it is dropped.
  defp takeaways(overall, users, services, prev_overview, by_model, movers) do
    spend_line =
      case pct_change(overall.cost_usd, prev_overview.overall.cost_usd) do
        nil ->
          gettext("Spend was %{amount} this period.", amount: Stats.money(overall.cost_usd))

        delta ->
          gettext("Spend was %{amount}, %{delta} vs the previous period.",
            amount: Stats.money(overall.cost_usd),
            delta: delta
          )
      end

    where_line =
      case by_model do
        [top | _] ->
          gettext("The costliest model was %{model} (%{share} of the spend).",
            model: top.label,
            share: share_label(top.share)
          )

        [] ->
          nil
      end

    waste = Decimal.add(overall.error_cost_usd, overall.think_cost_usd)

    # "What grew" names the model that added the most money, with that money.
    growth_line =
      case movers do
        [top | _] ->
          gettext("The model that grew the most was %{model} (+%{amount}, %{delta}).",
            model: top.label,
            amount: Stats.money(top.cost_usd),
            delta: top.delta || gettext("new")
          )

        [] ->
          nil
      end

    [
      %{id: "spend", icon: "hero-banknotes", text: spend_line},
      %{id: "who", icon: "hero-user-group", text: cost_gap_sentence(users, services)},
      %{id: "where", icon: "hero-cube", text: where_line},
      %{id: "growth", icon: "hero-arrow-trending-up", text: growth_line},
      %{
        id: "waste",
        icon: "hero-exclamation-triangle",
        text:
          gettext("Errors and thinking cost %{amount} (%{share} of the spend).",
            amount: Stats.money(waste),
            share: share_label(Stats.cost_share_pct(waste, overall.cost_usd))
          )
      }
    ]
    |> Enum.reject(&is_nil(&1.text))
  end

  defp spend_rows(rows, total_cost, kind, period, prev_rows) do
    rows
    |> Enum.sort_by(&as_float(&1.cost_usd), :desc)
    |> Enum.take(7)
    |> Enum.map(fn row ->
      prev_cost = prev_cost(prev_rows, :entity_id, row.entity_id)

      %{
        label: row.label,
        cost_usd: row.cost_usd,
        share: Stats.cost_share_pct(row.cost_usd, total_cost),
        sub: gettext("%{count} req", count: Stats.format_number(row.requests)),
        delta: delta_label(row.cost_usd, prev_cost),
        delta_amount: delta_amount(row.cost_usd, prev_cost),
        href: filter_href(kind, row.entity_id, period),
        detail_href: entity_href(kind, row.entity_id, period)
      }
    end)
  end

  defp subject_rows(rows, total_cost, period, prev_rows) do
    Enum.map(rows, fn row ->
      prev_cost = prev_cost(prev_rows, :subject_id, row.subject_id)

      %{
        label: row.label,
        cost_usd: row.cost_usd,
        share: Stats.cost_share_pct(row.cost_usd, total_cost),
        sub: gettext("%{count} req", count: Stats.format_number(row.request_count)),
        delta: delta_label(row.cost_usd, prev_cost),
        delta_amount: nil,
        href: filter_href(String.to_existing_atom(row.subject_type), row.subject_id, period),
        detail_href: href_or_nil(subject_href(row, period))
      }
    end)
  end

  defp key_rows(keys, total_cost) do
    keys
    |> Enum.sort_by(&as_float(&1.cost_usd), :desc)
    |> Enum.map(fn key ->
      %{
        label: key.label,
        cost_usd: key.cost_usd,
        share: Stats.cost_share_pct(key.cost_usd, total_cost),
        sub: gettext("%{count} req", count: Stats.format_number(key.request_count)),
        delta: nil,
        delta_amount: nil,
        href: nil,
        detail_href: nil
      }
    end)
  end

  # The models whose spend grew the most against the previous period, by the
  # money added (not by percentage: a new $0.01 model is not a mover).
  defp mover_rows(by_model) do
    movers =
      by_model
      |> Enum.filter(
        &(is_struct(&1.delta_amount, Decimal) and
            Decimal.compare(&1.delta_amount, Decimal.new(0)) == :gt)
      )
      |> Enum.sort_by(&as_float(&1.delta_amount), :desc)
      |> Enum.take(5)

    max = movers |> Enum.map(&as_float(&1.delta_amount)) |> Enum.max(fn -> 0.0 end)

    Enum.map(movers, fn row ->
      before = Decimal.sub(row.cost_usd, row.delta_amount)

      %{
        label: row.label,
        cost_usd: row.delta_amount,
        share: if(max > 0, do: as_float(row.delta_amount) / max * 100, else: 0.0),
        sub:
          gettext("from %{before} to %{after}",
            before: Stats.money(before),
            after: Stats.money(row.cost_usd)
          ),
        delta: row.delta,
        delta_amount: nil,
        href: row.href,
        detail_href: row.detail_href
      }
    end)
  end

  defp prev_cost(prev_rows, key, id) do
    case Enum.find(prev_rows, fn row -> Map.get(row, key) == id end) do
      nil -> nil
      row -> row.cost_usd
    end
  end

  # `nil` when the entity did not exist before; "new" when it spent nothing.
  defp delta_label(_cost, nil), do: nil
  defp delta_label(cost, %Decimal{coef: 0}), do: if(as_float(cost) > 0, do: gettext("new"))
  defp delta_label(cost, prev_cost), do: pct_change(cost, prev_cost)

  defp delta_amount(_cost, nil), do: nil
  defp delta_amount(cost, prev_cost), do: Decimal.sub(cost, prev_cost)

  defp as_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp as_float(value) when is_number(value), do: value * 1.0

  defp href_or_nil("#"), do: nil
  defp href_or_nil(href), do: href

  # The CSV carries the page's filters: a filtered view must not download the
  # unfiltered organization.
  defp csv_href(assigns) do
    [
      {"type", "finops"},
      {"period", assigns.period},
      {"model_id", assigns.model_filter},
      {"provider_id", assigns.provider_filter},
      {"user_id", assigns.user_filter},
      {"service_id", assigns.service_filter}
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> URI.encode_query()
    |> then(&("/stats/export?" <> &1))
  end

  # Clicking a name keeps the reader in FinOps: the whole page is recomputed
  # for that one model, provider, user or service.
  defp filter_href(_kind, nil, _period), do: nil
  defp filter_href(:model, id, period), do: "/stats/finops?period=#{period}&model_id=#{id}"
  defp filter_href(:provider, id, period), do: "/stats/finops?period=#{period}&provider_id=#{id}"
  defp filter_href(:user, id, period), do: "/stats/finops?period=#{period}&user_id=#{id}"
  defp filter_href(:service, id, period), do: "/stats/finops?period=#{period}&service_id=#{id}"

  defp entity_href(_kind, nil, _period), do: nil
  defp entity_href(:model, id, period), do: "/stats/models/#{id}?period=#{period}"
  defp entity_href(:provider, id, period), do: "/stats/providers/#{id}?period=#{period}"

  ## Helpers ---------------------------------------------------------------

  defp per_active(_cost, active) when active in [0, nil], do: "—"

  defp per_active(cost, active) do
    cost |> Decimal.div(Decimal.new(active)) |> Stats.money()
  end

  defp avg_tokens(_tokens, requests) when requests in [0, nil], do: "—"

  defp avg_tokens(tokens, requests) do
    tokens |> div(requests) |> Stats.format_compact()
  end

  ## Users vs services, side by side ----------------------------------------

  # Every metric of the twin scorecards with the signed gap (users − services):
  # positive reads "users higher", negative "services higher".
  defp compare_blocks(users, services) do
    [
      compare_row(
        "requests",
        gettext("Requests"),
        Stats.format_number(users.requests),
        Stats.format_number(services.requests),
        signed_number(users.requests - services.requests)
      ),
      compare_row(
        "cost",
        gettext("Cost"),
        Stats.money(users.cost_usd),
        Stats.money(services.cost_usd),
        signed_money(Decimal.sub(users.cost_usd, services.cost_usd))
      ),
      compare_row(
        "cpr",
        gettext("$/req"),
        Stats.cost_per_request(users.cost_usd, users.requests),
        Stats.cost_per_request(services.cost_usd, services.requests),
        decimal_gap(cost_per_request(users), cost_per_request(services))
      ),
      compare_row(
        "per-1m",
        gettext("$/1M tok"),
        Stats.effective_cost_per_1m(
          users.cost_usd,
          users.prompt_tokens,
          users.completion_tokens
        ),
        Stats.effective_cost_per_1m(
          services.cost_usd,
          services.prompt_tokens,
          services.completion_tokens
        ),
        decimal_gap(cost_per_1m(users), cost_per_1m(services))
      ),
      compare_row(
        "avg-out",
        gettext("Avg out tokens/req"),
        avg_out_label(users),
        avg_out_label(services),
        integer_gap(avg_out_tokens(users), avg_out_tokens(services))
      ),
      compare_row(
        "cache",
        gettext("Cache hit %"),
        Stats.cache_hit_pct(users.prompt_tokens, users.cache_read_tokens),
        Stats.cache_hit_pct(services.prompt_tokens, services.cache_read_tokens),
        signed_pp(cache_pct(users), cache_pct(services))
      ),
      compare_row(
        "errors",
        gettext("Error waste"),
        Stats.money(users.error_cost_usd),
        Stats.money(services.error_cost_usd),
        signed_money(Decimal.sub(users.error_cost_usd, services.error_cost_usd))
      ),
      compare_row(
        "think",
        gettext("Thinking tax"),
        Stats.money(users.think_cost_usd),
        Stats.money(services.think_cost_usd),
        signed_money(Decimal.sub(users.think_cost_usd, services.think_cost_usd))
      )
    ]
  end

  defp compare_row(id, label, users, services, gap),
    do: %{id: id, label: label, users: users, services: services, gap: gap}

  defp cost_per_request(block) do
    if block.requests > 0,
      do: Decimal.div(block.cost_usd, Decimal.new(block.requests)),
      else: nil
  end

  defp cost_per_1m(block) do
    tokens = block.prompt_tokens + block.completion_tokens

    if tokens > 0,
      do: block.cost_usd |> Decimal.mult(1_000_000) |> Decimal.div(tokens),
      else: nil
  end

  defp avg_out_tokens(block) do
    if block.requests > 0, do: div(block.completion_tokens, block.requests)
  end

  defp avg_out_label(block) do
    block.completion_tokens |> div(max(block.requests, 1)) |> Stats.format_compact()
  end

  # Same rounding as `Stats.cache_hit_pct/2`, as a bare number for the gap.
  defp cache_pct(block) do
    if block.prompt_tokens > 0,
      do: Float.round(block.cache_read_tokens / block.prompt_tokens * 100, 1)
  end

  # Signed gaps: "+" when users are higher, "-" when services are, no sign when even.
  defp signed_money(%Decimal{} = gap) do
    case Decimal.compare(gap, Decimal.new(0)) do
      :gt -> "+" <> Stats.money(gap)
      :lt -> "-" <> Stats.money(Decimal.abs(gap))
      :eq -> Stats.money(gap)
    end
  end

  defp signed_number(gap) when gap > 0, do: "+" <> Stats.format_number(gap)
  defp signed_number(gap) when gap < 0, do: "-" <> Stats.format_number(-gap)
  defp signed_number(gap), do: Stats.format_number(gap)

  defp decimal_gap(%Decimal{} = users, %Decimal{} = services),
    do: signed_money(Decimal.sub(users, services))

  defp decimal_gap(_users, _services), do: "—"

  defp integer_gap(users, services)
       when is_integer(users) and is_integer(services),
       do: signed_number(users - services)

  defp integer_gap(_users, _services), do: "—"

  defp signed_pp(users, services) when is_float(users) and is_float(services),
    do: signed_number(Float.round(users - services, 1)) <> " pp"

  defp signed_pp(_users, _services), do: "—"

  # Plain-language gap: who spends how many times the other, in total and per
  # request. `nil` when both sides are even or the lagging one spent nothing.
  defp cost_gap_sentence(users, services) do
    case leading_side(users.cost_usd, services.cost_usd) do
      {:users, ratio} -> gettext("Users spend %{ratio}× what services spend.", ratio: ratio)
      {:services, ratio} -> gettext("Services spend %{ratio}× what users spend.", ratio: ratio)
      nil -> nil
    end
  end

  defp cpr_gap_sentence(users, services) do
    case {cost_per_request(users), cost_per_request(services)} do
      {%Decimal{} = users_cpr, %Decimal{} = services_cpr} ->
        case leading_side(users_cpr, services_cpr) do
          {:users, ratio} -> gettext("Users cost %{ratio}× more per request.", ratio: ratio)
          {:services, ratio} -> gettext("Services cost %{ratio}× more per request.", ratio: ratio)
          nil -> nil
        end

      _other ->
        nil
    end
  end

  # `{:users | :services, "6.0"}` for the leading side; `nil` when both are even
  # or the lagging side is zero (an infinite ratio says nothing useful).
  defp leading_side(users, services) do
    case Decimal.compare(users, services) do
      :gt -> leading_ratio(:users, users, services)
      :lt -> leading_ratio(:services, services, users)
      :eq -> nil
    end
  end

  defp leading_ratio(side, lead, lag) do
    if Decimal.compare(lag, Decimal.new(0)) == :gt do
      ratio = lead |> Decimal.div(lag) |> Decimal.round(1, :half_up) |> Decimal.to_string()
      if ratio == "1.0", do: nil, else: {side, ratio}
    end
  end

  defp subject_href(%{subject_type: "user", subject_id: id}, period) when is_binary(id),
    do: "/stats/users/#{id}?period=#{period}"

  defp subject_href(%{subject_type: "service", subject_id: id}, period) when is_binary(id),
    do: "/stats/services/#{id}?period=#{period}"

  defp subject_href(_row, _period), do: "#"

  defp empty_overview do
    zero = zero_block()

    %{
      overall: zero,
      users: Map.put(zero, :active_subjects, 0),
      services: Map.put(zero, :active_subjects, 0)
    }
  end

  defp zero_block do
    %{
      requests: 0,
      cost_usd: Decimal.new(0),
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      error_requests: 0,
      error_cost_usd: Decimal.new(0),
      fallback_recovered_count: 0,
      think_requests: 0,
      think_cost_usd: Decimal.new(0),
      local_cache_hits: 0,
      router_decision_cost_usd: Decimal.new(0),
      prompt_tokens_saved_est: 0,
      topup_requests: 0,
      topup_cost_usd: Decimal.new(0)
    }
  end
end
