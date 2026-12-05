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

  def index(assigns) do
    interval = series_interval(assigns.activity)
    window_label = window_label(assigns.activity, assigns.timezone)

    assigns =
      assign(assigns,
        interval: interval,
        window_label: window_label,
        range_label: range_label(assigns.activity, interval),
        end_label: end_label(assigns.activity, interval)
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
          />
        </div>

        <%!-- Concurrency peak: its own raw sweep and its own cache, outside
             the activity package. Admin-only, like on Live. --%>
        <%= if @current_user && @current_user.global_role == "admin" do %>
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

  ## Period labels -----------------------------------------------------------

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
