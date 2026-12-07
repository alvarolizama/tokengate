defmodule TokengateWeb.StatsLive.LiveSection do
  @moduledoc """
  The "Live" section of /stats — the dashboard of what is happening right now,
  org-wide.

  ONE dashboard fed by `Tokengate.Metrics.Activity.now/1` (one call per
  refresh), in reading order:

    * today's KPIs (UTC calendar day): cost, tokens and requests with their
      latency — not part of the redesign, kept as they were
    * pulse: requests/min and error rate (in-flight lives in the band now)
    * the totals band (`activity_totals`): the last 5 minutes split between
      users and services, with their change and what is moving right now
    * what needs attention (`activity_attention`)
    * a single chart of the last hour with a metric selector
      (`activity_chart`) — replaces the three per-minute charts
    * consumer tabs: users, services, models and providers
      (`activity_consumers`) — replace the "cost drivers" cards
    * providers table (`activity_providers`): breaker, in flight and the
      error rate of the moment
    * the UTC day by hour · provider
    * the live log: a stream inserted request by request from `logs:new`, with
      a subject column, pause and filter (the filter runs in the browser over
      the rows already loaded)

  No period selector: everything is "now".
  """
  use TokengateWeb, :html

  import TokengateWeb.KpiHelpers, only: [kpi_card: 1, format_cache_value: 2]

  alias TokengateWeb.ActivityAttention
  alias TokengateWeb.ActivityChart
  alias TokengateWeb.ActivityConsumers
  alias TokengateWeb.ActivityProviders
  alias TokengateWeb.ActivityTotals
  alias TokengateWeb.StatsHelpers, as: Stats
  alias TokengateWeb.StatsLive.DayHourChart

  attr :activity, :any, required: true
  attr :activity_models, :any, default: []
  attr :activity_consumer_tab, :any, default: :users
  attr :activity_metric, :any, default: :requests
  attr :pulse, :any, required: true
  attr :today_metrics, :any, required: true
  attr :org_budget, :any, default: nil
  attr :live_drivers, :any, default: nil
  attr :yesterday_pace, :any, default: nil
  attr :chart_metric, :string, default: "cost"
  attr :inflight_count, :any, required: true
  attr :day_by_hour, :any, required: true
  attr :last_sync_at, :any, required: true
  attr :timezone, :any, required: true
  attr :stats_loading, :any, required: true
  attr :log_paused, :any, default: false
  attr :paused_logs, :any, default: []
  attr :streams, :any, required: true

  def live(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- KPIs de hoy (día calendario UTC) — primera fila de tarjetas, mismo
           orden de filas que el Resumen: KPIs principales → KPIs secundarios.
           Un solo card de gasto UTC del día (`#live-today-cost`, preservando
           `#live-org-budget-spend`), junto a Tokens y Requests con latencia. --%>
      <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4" id="live-today-kpis">
        <% today_cost =
          (@org_budget && @org_budget.daily_spend_usd) || @today_metrics.cost_usd %>
        <% pace_delta = pace_delta_pct(today_cost, @yesterday_pace) %>
        <.kpi_card
          id="live-today-cost"
          label={gettext("Today · cost (UTC)")}
          icon="hero-currency-dollar"
          accent="accent"
          title={gettext("UTC day spend (00:00–24:00 UTC)")}
        >
          <span id="live-org-budget-spend">
            ${Stats.format_decimal(today_cost)}
          </span>
          <:sub>
            {gettext("all subjects · incl. SmartRouter · 00:00–24:00 UTC window")}
            <span :if={@today_metrics.requests_total > 0} class="tabular-nums">
              · {Stats.cost_per_request(today_cost, @today_metrics.requests_total)}/req
            </span>
            <span
              :if={pace_delta != nil}
              id="live-yesterday-pace"
              class={[
                "font-medium tabular-nums",
                if(pace_delta > 0, do: "text-warning", else: "text-success")
              ]}
            >
              · {gettext("vs yesterday at this hour")}: {if(pace_delta >= 0, do: "+", else: "")}{pace_delta}% (${Stats.format_decimal(
                @yesterday_pace.cost_usd
              )})
            </span>
          </:sub>
        </.kpi_card>

        <.kpi_card
          id="live-today-tokens"
          label={gettext("Today · tokens")}
          icon="hero-cpu-chip"
          accent="primary"
          title={
            gettext("%{input} in / %{output} out",
              input: Stats.format_number(@today_metrics.prompt_tokens),
              output: Stats.format_number(@today_metrics.completion_tokens)
            )
          }
        >
          <span class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5">
            {Stats.format_compact(@today_metrics.prompt_tokens)}
            <span class="text-sm text-base-content/50">in</span>
            <span class="text-base-content/30">/</span>
            {Stats.format_compact(@today_metrics.completion_tokens)}
            <span class="text-sm text-base-content/50">out</span>
            <span class="text-base-content/30">/</span>
            {format_cache_value(
              @today_metrics.cache_read_tokens,
              @today_metrics.cache_creation_tokens
            )}
            <span class="text-sm text-base-content/50">cache</span>
          </span>
          <:sub>
            {Stats.cache_hit_pct(@today_metrics.prompt_tokens, @today_metrics.cache_read_tokens)} hit
          </:sub>
        </.kpi_card>

        <%!-- Requests + latencia: el valor grande es el volumen de requests,
             que es el dato principal; la latencia (media y p95) va como
             sub-línea bajo él. Mismo criterio de ventana que el resto de la
             fila: día UTC. --%>
        <.kpi_card
          id="live-today-requests"
          label={gettext("Today · requests")}
          icon="hero-arrow-trending-up"
          accent="primary"
          title={gettext("Latency of today's requests — average and p95")}
        >
          {Stats.format_number(@today_metrics.requests_total)}
          <:sub>
            <span id="live-today-latency">
              {gettext("latency %{avg} · p95: %{p95}",
                avg: Stats.format_ms(@today_metrics.avg_latency_ms),
                p95: Stats.format_ms(@today_metrics.p95_latency_ms)
              )}
            </span>
          </:sub>
        </.kpi_card>
      </div>

      <%!-- Pulse (secondary): req/min and error rate. In-flight left this row:
           the totals band below shows the same number (ETS registry) without
           repeating it. --%>
      <div class="grid grid-cols-1 sm:grid-cols-2 gap-4">
        <.kpi_card
          id="live-rpm"
          label={gettext("Requests / min")}
          icon="hero-bolt"
          accent="primary"
          title={gettext("Rolling 5-minute window")}
        >
          {@pulse.req_per_min}
          <:sub>
            {gettext("%{count} requests · 5-min window",
              count: Stats.format_number(@pulse.request_count)
            )}
          </:sub>
        </.kpi_card>

        <.kpi_card
          id="live-errors"
          label={gettext("Error rate")}
          icon="hero-exclamation-triangle"
          accent="error"
        >
          {format_error_rate(@pulse.error_rate)}
          <:sub>
            {gettext("%{count} errors in 5 min", count: Stats.format_number(@pulse.error_count))}
          </:sub>
        </.kpi_card>
      </div>

      <%!-- The dashboard itself: totals band → attention → single chart →
           consumers. Every number comes out of the SAME package
           (`Activity.now/1`). --%>
      <ActivityTotals.activity_totals
        id="live-totals"
        totals={@activity.totals}
        previous={@activity.previous}
        deltas={@activity.deltas}
        providers={@activity.providers}
      />

      <ActivityAttention.activity_attention id="live-attention" alerts={@activity.attention} />

      <ActivityChart.activity_chart
        id="live-chart"
        series={@activity.series}
        metric={@activity_metric}
      />

      <ActivityConsumers.activity_consumers
        id="live-consumers"
        tab={@activity_consumer_tab}
        users={@activity.consumers.users}
        services={@activity.consumers.services}
        models={@activity_models}
        providers={@activity.providers}
      />

      <%!-- Providers and agents: what is being served and with what. The table
           carries, per provider and per credential, the breaker and what is in
           flight. --%>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
        <ActivityProviders.activity_providers
          id="live-providers"
          providers={@activity.providers}
          period="today"
        />

        <% drivers =
          @live_drivers || %{window_minutes: 15, top_models: [], top_consumers: [], top_agents: []} %>
        <div class="card bg-base-100 border border-base-300 shadow-sm" id="live-drivers-agents">
          <div class="card-body p-4 gap-2">
            <div class="flex items-center justify-between gap-2">
              <h2 class="card-title text-sm font-semibold">
                <.icon name="hero-command-line" class="w-4 h-4 text-base-content/60" />
                {gettext("Active agents · %{mins} min", mins: drivers.window_minutes)}
              </h2>
              <span class="text-[10px] text-base-content/40">{gettext("by cost")}</span>
            </div>
            <%= if drivers.top_agents != [] do %>
              <ul class="divide-y divide-base-200/60">
                <li
                  :for={row <- drivers.top_agents}
                  class="py-1.5 flex items-center justify-between gap-2 text-xs"
                >
                  <div class="min-w-0 flex-1 flex items-center gap-2">
                    <.agent_logo logo={row.logo} icon={row.icon} />
                    <div class="min-w-0">
                      <.link
                        patch={~p"/stats/agents/#{row.key}?period=today"}
                        class="link link-hover font-medium truncate block"
                        title={row.label}
                      >
                        {row.label}
                      </.link>
                      <span class="text-[10px] text-base-content/50 tabular-nums">
                        {Stats.format_number(row.request_count)} req
                        <span :if={row.error_count > 0} class="text-warning">
                          · {row.error_count} err
                        </span>
                      </span>
                    </div>
                  </div>
                  <div class="text-right shrink-0 font-mono tabular-nums">
                    <div class="font-semibold text-warning">
                      ${Stats.format_decimal(row.cost_usd)}
                    </div>
                    <div class="text-[10px] text-base-content/50">
                      {Stats.cost_per_request(row.cost_usd, row.request_count)}/req
                    </div>
                  </div>
                </li>
              </ul>
            <% else %>
              <p class="text-xs text-base-content/40 py-4 text-center">
                {gettext("No spend in the last %{mins} min", mins: drivers.window_minutes)}
              </p>
            <% end %>
          </div>
        </div>
      </div>

      <%!-- The UTC day by hour and provider, next to the live log. --%>
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
        <%!-- Hoy por hora · por proveedor: la MISMA tarjeta que dibuja el
             Resumen sobre el período (lib/tokengate_web/live/stats/
             day_hour_chart.ex), aquí sobre el día UTC en curso. --%>
        <DayHourChart.day_hour_chart
          id="live-day-hour-chart"
          rows={@day_by_hour}
          title={gettext("Today by hour · by provider")}
          hint={
            gettext(
              "stacked bars · 1 bar = 1 hour of the UTC day · color = provider · current hour marked"
            )
          }
          hour_suffix="UTC"
          empty_note={gettext("no traffic in the UTC day yet")}
          now_hour={DateTime.utc_now().hour}
          metric={@chart_metric}
          toggle_event="set_chart_metric"
        />

        <%!-- Live log: a stream inserted request by request (`logs:new`). Pause
             stops the insertion (new rows are counted and enter when resumed,
             never reloading the list); the filter runs in the browser over the
             rows already loaded. The body is positioned absolute over the card
             (`lg:absolute lg:inset-0`), so the chart next to it drives the row
             height. --%>
        <div
          class="card bg-base-100 border border-base-300 shadow-sm lg:relative"
          id="live-feed-card"
        >
          <div class="card-body p-4 lg:absolute lg:inset-0">
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="card-title text-base">
                <.icon name="hero-signal" class="w-5 h-5 text-base-content/60" /> {gettext(
                  "Last requests"
                )}
              </h2>
              <div class="flex items-center gap-2">
                <span
                  :if={@log_paused}
                  id="live-feed-paused"
                  class="badge badge-xs badge-warning tabular-nums"
                >
                  {gettext("%{count} new", count: length(@paused_logs))}
                </span>
                <input
                  type="search"
                  id="live-feed-filter"
                  phx-hook=".LiveLogFilter"
                  data-filter-target="live-feed"
                  placeholder={gettext("Filter user, key or provider")}
                  autocomplete="off"
                  class="input input-xs input-bordered w-48"
                />
                <button
                  type="button"
                  id="live-feed-pause"
                  phx-click="toggle_live_log_pause"
                  aria-pressed={to_string(@log_paused)}
                  class={[
                    "btn btn-xs",
                    if(@log_paused, do: "btn-warning", else: "btn-ghost")
                  ]}
                >
                  <.icon
                    name={if(@log_paused, do: "hero-play", else: "hero-pause")}
                    class="w-3 h-3"
                  />
                  {if(@log_paused, do: gettext("Resume"), else: gettext("Pause"))}
                </button>
                <.link
                  navigate={~p"/operations/monitoring"}
                  class="btn btn-xs btn-ghost"
                  id="live-feed-all"
                >
                  {gettext("View all")} <.icon name="hero-arrow-right" class="w-3 h-3" />
                </.link>
              </div>
            </div>

            <%!-- Column header: the subject (user or service) is the column
                 the feed did not have. --%>
            <div
              id="live-feed-header"
              class="hidden sm:flex items-center justify-between gap-2 mt-3 pb-1 border-b border-base-200 text-[10px] uppercase tracking-wide text-base-content/40"
            >
              <span class="w-[140px] shrink-0">{gettext("Model")}</span>
              <span class="flex-1" id="live-feed-header-subject">{gettext("Subject")}</span>
              <span class="shrink-0">{gettext("Provider")}</span>
              <span class="shrink-0">{gettext("Status")}</span>
              <span class="shrink-0 hidden sm:inline">{gettext("Latency")}</span>
              <span class="shrink-0 hidden md:inline">{gettext("Tokens")}</span>
              <span class="shrink-0">{gettext("Cost")}</span>
            </div>

            <div
              id="live-feed"
              phx-update="stream"
              class="mt-1 space-y-1 overflow-y-auto lg:mt-0 lg:min-h-0 lg:flex-1"
            >
              <div
                :for={{id, log} <- @streams.live_feed}
                id={id}
                class="flex items-center justify-between gap-2 text-xs py-1 border-b border-base-200/60 last:border-0"
              >
                <span class="font-mono truncate w-[140px] shrink-0" title={log.model_requested}>
                  {log.model_requested || "—"}
                </span>
                <span class="live-feed-subject flex items-center gap-1.5 min-w-0 flex-1">
                  <span class="truncate text-base-content/50" title={feed_subject(log)}>
                    {feed_subject(log)}
                  </span>
                  <%!-- Qué key del sujeto consumió: la misma persona puede tener
                       varias, y el nombre es lo que dice cuál. Sin nombre, el
                       prefijo que la base guardó al crearla. --%>
                  <span
                    :if={feed_key(log)}
                    class="shrink-0 max-w-[9rem] truncate rounded-full bg-base-200/70 px-1.5 py-0.5 font-mono text-[10px] text-base-content/60"
                    id={"live-feed-key-#{log.id}"}
                    title={gettext("API key that made the request")}
                  >
                    {feed_key(log)}
                  </span>
                </span>
                <%!-- Logo del proveedor del catálogo (models.dev): junto al
                     status, el upstream que atendió la request — sólo si la
                     log trae proveedor preloaded. --%>
                <span :if={log.provider} class="shrink-0">
                  <Stats.provider_logo logo_url={log.provider.logo_url} />
                </span>
                <span
                  :if={provider_mismatch?(log)}
                  class="shrink-0"
                  title={provider_mismatch_title(log)}
                >
                  <span class="badge badge-xs badge-warning">{provider_cause(log)}</span>
                </span>
                <span
                  :if={log.error_reason}
                  class="shrink-0 badge badge-xs badge-error"
                  title={log.error_message || log.error_reason}
                >
                  {log.error_reason}
                </span>
                <span
                  class={["shrink-0 font-mono", status_class(log.status_code)]}
                  title={gettext("Status returned to the client")}
                >
                  {log.status_code}
                </span>
                <span class="hidden sm:inline shrink-0 font-mono text-base-content/40 tabular-nums">
                  {Stats.format_ms(log.latency_ms)}
                </span>
                <span class="hidden md:inline shrink-0 font-mono text-base-content/40 tabular-nums">
                  {Stats.format_compact((log.prompt_tokens || 0) + (log.completion_tokens || 0))} tok
                </span>
                <span class="shrink-0 font-mono text-base-content/60 tabular-nums">
                  {feed_cost(log)}
                </span>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>

    <%!-- Log filter: cuts the rows ALREADY loaded by text (user, service or
         provider). It fires no event and runs no query; it re-applies when the
         stream inserts a new row. --%>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".LiveLogFilter">
      export default {
        mounted() {
          this.apply = () => {
            const query = this.el.value.trim().toLowerCase()
            const target = document.getElementById(this.el.dataset.filterTarget)
            if (!target) return
            for (const row of target.children) {
              const text = (row.textContent || "").toLowerCase()
              row.style.display = !query || text.includes(query) ? "" : "none"
            }
          }
          this.el.addEventListener("input", () => this.apply())
          const target = document.getElementById(this.el.dataset.filterTarget)
          if (target) {
            this.observer = new MutationObserver(() => this.apply())
            this.observer.observe(target, { childList: true })
          }
        },
        destroyed() {
          if (this.observer) this.observer.disconnect()
        }
      }
    </script>
    """
  end

  ## Live log ---------------------------------------------------------------

  # The subject of the row: the service, the member's user, or "—" when the
  # row belongs to neither (e.g. the classifier's own row).
  defp feed_subject(%{subject_type: "service"} = log) do
    case Map.get(log, :service) do
      %{name: name} when is_binary(name) -> "svc · #{name}"
      _service -> "svc · —"
    end
  end

  defp feed_subject(log) do
    case Map.get(log, :group_member) do
      %{user: %{email: email}} when is_binary(email) -> email
      _member -> "—"
    end
  end

  # Qué key del sujeto hizo la request. En vivo llega el nombre desde el
  # payload (`api_key_label`); en histórico se resuelve el join con `api_keys`.
  # Sin nombre cargado — key sin label, o fila vieja sin `api_key_id` — se cae al
  # prefijo que la base sí guarda (`api_key_prefix`: los primeros 8 caracteres
  # del token). El token completo no existe en la base: sólo su hash.
  defp feed_key(log) do
    cond do
      is_binary(Map.get(log, :api_key_label)) and Map.get(log, :api_key_label) != "" ->
        Map.get(log, :api_key_label)

      is_binary(Map.get(log, :api_key_prefix)) and Map.get(log, :api_key_prefix) != "" ->
        Map.get(log, :api_key_prefix)

      true ->
        nil
    end
  end

  defp feed_cost(%{provider_cost_usd: %Decimal{} = d}) do
    "$" <> Stats.format_decimal(Decimal.round(d, 4))
  end

  defp feed_cost(_log), do: "$0"

  # `Logs.realtime_summary/2` ya entrega el error rate en escala 0..100
  # (`Float.round(errors / total * 100, 1)`). Se formatea AQUÍ, no con
  # `Stats.format_percent/1` (que multiplica por 100 otra vez y lo dejaría en
  # 350%): una decimal fija, así el número no cambia de forma entre 0.0 y 100.0.
  defp format_error_rate(rate) when is_float(rate),
    do: "#{:erlang.float_to_binary(rate, decimals: 1)}%"

  defp format_error_rate(rate) when is_integer(rate), do: "#{rate}.0%"
  defp format_error_rate(_), do: "—"

  defp status_class(code) when code >= 400, do: "text-warning"
  defp status_class(_code), do: "text-success"

  # El número del feed es el status que TokenGate devolvió AL CLIENTE
  # (`status_code`), no el del proveedor. Cuando el proveedor contestó algo
  # distinto — típicamente un fallback que recuperó la request (provider 429/5xx
  # pero cliente 200) — mostramos la causa del upstream a la izquierda del
  # status, para que un 200 no oculte el error real.
  defp provider_mismatch?(%{provider_status_code: nil}), do: false

  defp provider_mismatch?(%{provider_status_code: provider, status_code: client}) do
    provider != client
  end

  defp provider_cause(%{provider_status_code: provider}), do: "prov #{provider}"

  defp provider_mismatch_title(%{provider_status_code: provider, status_code: client}) do
    gettext("The provider answered %{provider}; the client received %{client}",
      provider: provider,
      client: client
    ) <>
      if(client == 200, do: gettext(" (recovered by fallback)"), else: "")
  end

  defp pace_delta_pct(_today_cost, nil), do: nil

  defp pace_delta_pct(%Decimal{} = today_cost, %{cost_usd: %Decimal{} = prev_cost}) do
    if Decimal.compare(prev_cost, Decimal.new(0)) == :gt do
      today_cost
      |> Decimal.sub(prev_cost)
      |> Decimal.div(prev_cost)
      |> Decimal.mult(Decimal.new(100))
      |> Decimal.round(1, :half_up)
      |> Decimal.to_float()
    else
      nil
    end
  end

  defp pace_delta_pct(_, _), do: nil
end
