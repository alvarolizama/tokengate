defmodule TokengateWeb.StatsLive.Index do
  @moduledoc """
  The Overview section of /stats: the same dashboard as Live, over the period
  the operator picked and compared with the period right before it.

  Every block comes out of two calls to `Tokengate.Metrics.Activity.period/1`
  (the period and the previous one) — the screen runs no aggregate of its own:

      * the period KPIs with their deltas (`kpi_cards`, cached summaries)
      * the totals band (`activity_totals`): cost, tokens and requests split
        between users and services, each with its change
      * what changed the most (`activity_changes`): the largest movements of
        cost and error rate per dimension
      * the chart (`activity_chart`): one bar per hour or per day, with the
        previous period laid over it
      * the consumer tabs (`activity_consumers`): per-row previous figure and
        its change
      * the providers table (`activity_providers`): error rate, average
        latency, fallbacks and breaker opens of the period
      * the requests that cost the most or failed (`activity_requests`), with
        a search box and the sort state in the URL

  The concurrency peak keeps its own block and its own cache: it is a raw
  sweep, outside the activity package.
  """

  use TokengateWeb, :html

  alias TokengateWeb.ActivityChanges
  alias TokengateWeb.ActivityChart
  alias TokengateWeb.ActivityConsumers
  alias TokengateWeb.ActivityProviders
  alias TokengateWeb.ActivityRequests
  alias TokengateWeb.ActivityTotals
  alias TokengateWeb.StatsHelpers, as: Stats

  import TokengateWeb.KpiHelpers, only: [kpi_cards: 1]

  attr :metrics, :any, required: true
  attr :activity, :any, required: true
  attr :previous_activity, :any, required: true
  attr :activity_models, :any, default: []
  attr :activity_provider_consumers, :any, default: []
  attr :previous_consumers, :any, default: %{users: [], services: [], models: [], providers: []}
  attr :activity_consumer_tab, :any, default: :users
  attr :activity_metric, :any, default: :requests
  attr :requests_rows, :any, default: []
  attr :requests_failed_rows, :any, default: []
  attr :requests_mode, :any, default: :cost
  attr :requests_search, :string, default: ""
  attr :requests_form, :any, required: true
  attr :sorts, :any, default: %{}
  attr :peak_concurrency, :any, required: true
  attr :period, :any, required: true
  attr :timezone, :any, required: true
  attr :current_user, :any, required: true
  # Alcance de lectura de organización (admin u operador de solo lectura): la
  # card de concurrencia pico no se sirve a un alcance personal.
  attr :org_reader, :boolean, default: false
  # Cobertura de coste del período: la lectura híbrida `Rollup.cost_coverage/1`
  # cargada por `index_tasks/2` — la card del hub la pinta tal cual.
  attr :cost_coverage, :any, required: true

  def index(assigns) do
    interval = series_interval(assigns.activity)
    window_label = window_label(assigns.activity, assigns.timezone)

    assigns =
      assign(assigns,
        interval: interval,
        window_label: window_label,
        range_label: range_label(assigns.activity, interval),
        end_label: end_label(assigns.activity, interval),
        provider_spend: provider_spend(assigns)
      )

    ~H"""
    <div class="space-y-6">
      <%!-- Period KPIs with their change against the previous period: the two
           cached summaries (`compute_deltas/2` turns the previous one into
           the deltas the cards render). --%>
      <.kpi_cards
        metrics={@metrics}
        deltas={@metrics[:deltas]}
        period={@period}
        timezone={@timezone}
      />

      <%!-- Cobertura de coste del período: la lectura híbrida `Rollup.cost_
           coverage/1` cargada en `index_tasks/2`. Cuánto del tráfico fue de
           pago, gratis (absorbe el $0 sin fuente conocida) y sin precio —
           los porcentajes se calculan contra el TOTAL del período (la
           identidad cuadra por construcción). --%>
      <.cost_coverage_card id="cost-coverage" coverage={@cost_coverage} />

      <ActivityTotals.activity_totals
        id="overview-totals"
        mode={:period}
        window_label={@window_label}
        totals={@activity.totals}
        previous={@activity.previous}
        deltas={@activity.deltas}
        providers={@activity.providers}
      />

      <ActivityChanges.activity_changes
        id="overview-changes"
        window_label={@window_label}
        users={@activity.consumers.users}
        services={@activity.consumers.services}
        models={@activity_models}
        providers={@activity_provider_consumers}
        previous_users={@previous_consumers.users}
        previous_services={@previous_consumers.services}
        previous_models={@previous_consumers.models}
        previous_providers={@previous_consumers.providers}
      />

      <ActivityChart.activity_chart
        id="overview-chart"
        interval={@interval}
        range_label={@range_label}
        end_label={@end_label}
        series={@activity.series}
        previous_series={@previous_activity.series}
        metric={@activity_metric}
      />

      <ActivityConsumers.activity_consumers
        id="overview-consumers"
        mode={:period}
        window_label={@window_label}
        tab={@activity_consumer_tab}
        users={@activity.consumers.users}
        services={@activity.consumers.services}
        models={@activity_models}
        providers={@activity_provider_consumers}
      />

      <div class="grid grid-cols-1 xl:grid-cols-3 gap-4 items-start">
        <div class="xl:col-span-2">
          <ActivityProviders.activity_providers
            id="overview-providers"
            mode={:period}
            window_label={@window_label}
            providers={@activity.providers}
            period={@period}
          />
        </div>

        <div class="space-y-4">
          <%!-- Spend by provider of the period: a ranking built from the rows
             ALREADY in the package (`@activity_provider_consumers`, falling
             back to the package's providers when the consumer read returns
             nothing). Pure render math over assigns — one more read, no new
             query. --%>
          <div id="overview-provider-spend" class="card bg-base-100 border border-base-300 shadow-sm">
            <div class="card-body p-5 gap-3">
              <div class="flex items-center justify-between gap-2">
                <div>
                  <span class="text-xs font-medium text-base-content/60 uppercase tracking-wide">
                    {gettext("Spend by provider")}
                  </span>
                  <p class="text-xs text-base-content/40 mt-0.5">
                    {Stats.period_label(@period)}
                  </p>
                </div>
                <span class="flex items-center justify-center w-9 h-9 rounded-lg bg-primary/10">
                  <.icon name="hero-banknotes" class="w-5 h-5 text-primary" />
                </span>
              </div>

              <p class="text-2xl font-bold text-base-content tabular-nums font-mono">
                {Stats.money(@provider_spend.total_cost)}
              </p>

              <%= if @provider_spend.top == [] do %>
                <p class="text-sm text-base-content/40 mt-2">
                  {gettext("No spend in this period")}
                </p>
              <% else %>
                <ul class="divide-y divide-base-200/60">
                  <li
                    :for={{row, ix} <- Enum.with_index(@provider_spend.top)}
                    id={"overview-provider-spend-#{ix}"}
                    class="py-2 first:pt-0 last:pb-0"
                  >
                    <div class="flex items-center justify-between gap-3 text-sm">
                      <div class="min-w-0 flex-1">
                        <%= if row.id do %>
                          <.link
                            href={"/stats/providers/#{row.id}?period=#{@period}"}
                            class="link link-hover font-medium truncate block"
                            title={row.name}
                          >
                            {row.name}
                          </.link>
                        <% else %>
                          <span class="font-medium truncate block" title={row.name}>
                            {row.name}
                          </span>
                        <% end %>
                        <span class="text-[10px] text-base-content/50 tabular-nums">
                          {Stats.format_number(row.requests)}
                          {gettext("requests")}
                          <span
                            :if={not is_nil(row.delta_pct)}
                            class={if(row.delta_pct >= 0, do: "text-warning", else: "text-success")}
                            title={gettext("spend vs previous period")}
                          >
                            · {if(row.delta_pct >= 0, do: "+", else: "")}{row.delta_pct}%
                          </span>
                        </span>
                      </div>
                      <div class="text-right shrink-0 font-mono tabular-nums">
                        <div class="font-semibold">
                          {Stats.money(row.cost)}
                        </div>
                        <div class="text-[10px] text-base-content/40">{row.share}%</div>
                      </div>
                    </div>
                    <div
                      class="h-1 mt-1 rounded-full bg-base-200 overflow-hidden"
                      role="presentation"
                    >
                      <div
                        class="h-full rounded-full bg-primary/70 transition-all duration-300"
                        style={"width: #{row.share}%"}
                      >
                      </div>
                    </div>
                  </li>
                </ul>
              <% end %>
            </div>
          </div>

          <%!-- Concurrency peak: its own raw sweep and its own cache, outside
             the activity package. Org-wide scope only (admin u operador de
             solo lectura), like on Live. --%>
          <%= if @org_reader do %>
            <div id="peak-concurrency" class="card bg-base-100 border border-base-300 shadow-sm">
              <div class="card-body p-5">
                <div class="flex items-center justify-between">
                  <span class="text-xs font-medium text-base-content/60 uppercase tracking-wide">
                    {gettext("Peak concurrency")}
                  </span>
                  <span class="flex items-center justify-center w-9 h-9 rounded-lg bg-primary/10">
                    <.icon name="hero-arrow-trending-up" class="w-5 h-5 text-primary" />
                  </span>
                </div>
                <%= if @peak_concurrency && @peak_concurrency.max_concurrent > 0 do %>
                  <p class="mt-2 text-2xl font-bold text-base-content">
                    {Stats.format_number(@peak_concurrency.max_concurrent)}
                  </p>
                  <p class="text-xs text-base-content/40 mt-1">
                    {gettext("concurrent requests · %{bucket}",
                      bucket: format_bucket(@peak_concurrency.at, @timezone)
                    )}
                  </p>
                <% else %>
                  <p class="text-sm text-base-content/40 mt-2">
                    {gettext("No data")}
                  </p>
                <% end %>
              </div>
            </div>
          <% end %>
        </div>
      </div>

      <ActivityRequests.activity_requests
        id="overview-requests"
        window_label={@window_label}
        rows={@requests_rows}
        failed={@requests_failed_rows}
        mode={@requests_mode}
        search={@requests_search}
        form={@requests_form}
        sort_field={Stats.sort_field_of(@sorts, "overview-requests", :provider_cost_usd)}
        sort_direction={Stats.sort_direction_of(@sorts, "overview-requests", :desc)}
      />
    </div>
    """
  end

  # ── Spend by provider card ──────────────────────────────────────────────

  # How many providers `#overview-provider-spend` lists (the rest of the
  # window is the total on top).
  @provider_spend_top 8

  # Ranking of spend by provider for the card: built EXCLUSIVELY from the
  # rows the package already carried — the provider consumers read
  # (`@activity_provider_consumers`) when it returned rows, the package's
  # own providers otherwise. Pure render math over assigns: no new query.
  defp provider_spend(assigns) do
    rows =
      if assigns.activity_provider_consumers == [],
        do: assigns.activity.providers,
        else: assigns.activity_provider_consumers

    total =
      Enum.reduce(rows, Decimal.new(0), fn row, acc ->
        Decimal.add(acc, decimal_of(Map.get(row, :cost_usd)))
      end)

    top =
      rows
      |> Enum.map(&spend_row(&1, total))
      |> Enum.sort(fn left, right ->
        Decimal.compare(left.cost, right.cost) != :lt
      end)
      |> Enum.take(@provider_spend_top)

    %{total_cost: total, top: top}
  end

  # One display row of the card: `Stats.money/1` wants a Decimal, the share
  # is a percentage of the period's total provider spend and the delta is the
  # consumer's own change against the previous period (nil without base).
  defp spend_row(row, total) do
    cost = decimal_of(Map.get(row, :cost_usd))

    %{
      id: Map.get(row, :id),
      name: display_name(row),
      cost: cost,
      share: Stats.cost_share_pct(cost, total),
      requests: Map.get(row, :requests) || 0,
      delta_pct: delta_pct(row)
    }
  end

  # The consumers rank by label; the package's providers (the fallback when
  # the consumers read came back empty) name and key.
  defp display_name(row) do
    Map.get(row, :label) || Map.get(row, :name) || Map.get(row, :key) || "—"
  end

  defp delta_pct(%{deltas: %{} = deltas}), do: rounded_pct(Map.get(deltas, :cost_usd))
  defp delta_pct(_row), do: nil

  defp rounded_pct(nil), do: nil
  defp rounded_pct(%Decimal{} = value), do: rounded_pct(Decimal.to_float(value))
  defp rounded_pct(value) when is_number(value), do: (value * 1.0) |> Float.round(1)
  defp rounded_pct(_other), do: nil

  defp decimal_of(%Decimal{} = value), do: value
  defp decimal_of(value) when is_integer(value), do: Decimal.new(value)
  defp decimal_of(value) when is_float(value), do: Decimal.from_float(value)
  defp decimal_of(_other), do: Decimal.new(0)

  ## Period labels -----------------------------------------------------------

  # ── Card de cobertura de coste ───────────────────────────────────────────

  attr :id, :string, required: true
  attr :coverage, :any, required: true

  defp cost_coverage_card(assigns) do
    coverage = assigns.coverage
    total = Map.get(coverage, :request_count, 0)

    total_tokens =
      (Map.get(coverage, :prompt_tokens, 0) || 0) +
        (Map.get(coverage, :completion_tokens, 0) || 0)

    paid_tokens =
      (Map.get(coverage, :billable_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :billable_completion_tokens, 0) || 0)

    known_free_tokens =
      (Map.get(coverage, :zero_cost_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :zero_cost_completion_tokens, 0) || 0)

    free_tokens =
      (Map.get(coverage, :effective_zero_cost_prompt_tokens) ||
         Map.get(coverage, :zero_cost_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :effective_zero_cost_completion_tokens) ||
           Map.get(coverage, :zero_cost_completion_tokens, 0) || 0)

    unpriced_tokens =
      (Map.get(coverage, :unpriced_prompt_tokens, 0) || 0) +
        (Map.get(coverage, :unpriced_completion_tokens, 0) || 0)

    lines =
      [
        {"paid", gettext("Paid"), Map.get(coverage, :billable_requests, 0), paid_tokens},
        {"free", gettext("Free"), Map.get(coverage, :zero_cost_requests, 0), free_tokens},
        {"unpriced", gettext("Unpriced"), Map.get(coverage, :unpriced_requests, 0),
         unpriced_tokens}
      ]
      |> Enum.map(fn {key, label, count, tokens} ->
        %{
          key: key,
          label: label,
          count: count,
          share: Stats.share_pct(count, total),
          tokens: tokens,
          token_share: Stats.share_pct(tokens, total_tokens)
        }
      end)

    assigns =
      assigns
      |> assign(:total, total)
      |> assign(:total_tokens, total_tokens)
      |> assign(:paid_tokens, paid_tokens)
      |> assign(:free_tokens, free_tokens)
      |> assign(:unpriced_tokens, unpriced_tokens)
      |> assign(:lines, lines)
      |> assign(
        :tokens_line,
        if(known_free_tokens + unpriced_tokens > 0,
          do:
            gettext("%{tokens} tokens ran free or without a known price",
              tokens: Stats.format_number(known_free_tokens + unpriced_tokens)
            ),
          else: nil
        )
      )

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-5">
        <div class="flex items-center justify-between gap-2">
          <div>
            <span class="text-xs font-medium text-base-content/60 uppercase tracking-wide">
              {gettext("Cost coverage")}
            </span>
            <p class="text-xs text-base-content/40 mt-0.5">
              {gettext("Requests & tokens of the period")}
            </p>
          </div>
          <span class="flex items-center justify-center w-9 h-9 rounded-lg bg-primary/10">
            <.icon name="hero-currency-dollar" class="w-5 h-5 text-primary" />
          </span>
        </div>

        <p :if={@total == 0} class="text-sm text-base-content/40 mt-2">
          {gettext("No data")}
        </p>

        <ul :if={@total > 0} class="mt-3 space-y-2">
          <li
            :for={line <- @lines}
            id={"cost-coverage-#{line.key}"}
            class="flex items-center justify-between gap-3 text-sm"
          >
            <span class="text-base-content/60">{line.label}</span>
            <span class="flex items-baseline gap-2 tabular-nums font-mono">
              <span class={[
                "font-medium",
                line.key == "unpriced" && "text-warning"
              ]}>
                {Stats.format_number(line.count)}
              </span>
              <span class="text-xs text-base-content/40">{line.share}% req</span>
              <span
                id={"cost-coverage-#{line.key}-tokens"}
                class="text-xs text-base-content/70 border-l border-base-300 pl-2"
              >
                {Stats.format_number(line.tokens)} tok · {line.token_share}%
              </span>
            </span>
          </li>
        </ul>

        <p
          :if={@total > 0}
          id="overview-cost-coverage-tokens"
          class="text-[11px] text-base-content/50 mt-2.5 pt-2 border-t border-base-200 tabular-nums font-mono"
        >
          {gettext("Total tokens: %{total} (%{paid} paid · %{free} free · %{unpriced} unpriced)",
            total: Stats.format_number(@total_tokens),
            paid: Stats.format_number(@paid_tokens),
            free: Stats.format_number(@free_tokens),
            unpriced: Stats.format_number(@unpriced_tokens)
          )}
        </p>

        <p :if={@tokens_line} class="text-[10px] text-base-content/40 mt-1 tabular-nums">
          {@tokens_line}
        </p>
      </div>
    </div>
    """
  end

  # The bucket the series was cut in, read off the package itself: the period
  # series carries its own `:interval`, so the page never guesses.
  defp series_interval(%{series: [%{interval: interval} | _rest]}), do: interval
  defp series_interval(_activity), do: :hour

  defp window_label(%{window: %{from: from, to: to}}, timezone)
       when not is_nil(from) and not is_nil(to) do
    "#{format_day(from, timezone)} → #{format_day(to, timezone)}"
  end

  defp window_label(_activity, _timezone), do: nil

  defp range_label(%{window: %{from: from}}, _interval) when not is_nil(from),
    do: Calendar.strftime(from, "%b %d, %H:%M")

  defp range_label(_activity, _interval), do: nil

  defp end_label(%{window: %{to: to}}, :hour) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d, %H:%M")

  defp end_label(%{window: %{to: to}}, _interval) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d")

  defp end_label(_activity, _interval), do: nil

  defp format_day(%DateTime{} = dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, local} -> Calendar.strftime(local, "%b %d, %H:%M")
      _other -> Calendar.strftime(dt, "%b %d, %H:%M")
    end
  end

  defp format_day(%NaiveDateTime{} = dt, _timezone), do: Calendar.strftime(dt, "%b %d, %H:%M")
end
