defmodule TokengateWeb.ActivityChart do
  @moduledoc """
  The single chart of the live dashboard: the last 60 minutes, one bar per
  minute, stacked by users and services, for the metric the operator picks —
  requests, tokens or cost.

  Pure markup and Tailwind, no JavaScript chart library: the bars are divs
  whose heights are percentages of the busiest minute. A minute without
  traffic is a bucket of zeros, so the hour always renders its 60 slots; with
  no series at all the chart still draws the 60 baseline bars instead of
  collapsing to an empty box.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  @metrics [:requests, :tokens, :cost]

  # A populated bar must never render as a zero-height sliver: at a busy peak a
  # quiet minute with a single request rounds away and reads as "no traffic",
  # the opposite of what the chart is for. Any non-zero minute keeps a visible
  # floor; only a genuinely empty one renders at 0.
  @min_bar_pct 2

  @minutes 60
  @empty_subject %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}

  attr :id, :string, required: true, doc: "prefix of every DOM id of the chart"
  attr :series, :list, required: true, doc: "`Activity.Series` buckets, oldest first"
  attr :metric, :atom, required: true, values: [:requests, :tokens, :cost]

  def activity_chart(assigns) do
    bars = bars(assigns.series)
    peak = bars |> Enum.map(&total_value(&1, assigns.metric)) |> Enum.max(fn -> 0.0 end)

    bars =
      bars
      |> Enum.with_index()
      |> Enum.map(fn {bucket, index} ->
        {user_pct, service_pct} = stack(bucket, assigns.metric, peak)
        %{bucket: bucket, index: index, user_pct: user_pct, service_pct: service_pct}
      end)

    assigns = assign(assigns, bars: bars, peak: peak, metrics: @metrics)

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-2">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-chart-bar" class="w-5 h-5 text-base-content/60" />
            {gettext("Last 60 minutes")}
          </h2>

          <div class="join" id={"#{@id}-metrics"}>
            <button
              :for={metric <- @metrics}
              type="button"
              id={"#{@id}-metric-#{metric}"}
              phx-click="chart_metric"
              phx-value-metric={metric}
              aria-pressed={to_string(metric == @metric)}
              class={[
                "btn btn-xs join-item",
                if(metric == @metric, do: "btn-primary", else: "btn-ghost")
              ]}
            >
              {metric_label(metric)}
            </button>
          </div>
        </div>

        <div class="flex flex-wrap items-center justify-between gap-2">
          <p class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {gettext("bars · 1 bar = 1 min · last 60 min")}
          </p>
          <div class="flex items-center gap-3 text-[10px] text-base-content/50" id={"#{@id}-legend"}>
            <span class="inline-flex items-center gap-1">
              <span class="w-2 h-2 rounded-sm bg-primary/70"></span> {gettext("Users")}
            </span>
            <span class="inline-flex items-center gap-1">
              <span class="w-2 h-2 rounded-sm bg-accent/70"></span> {gettext("Services")}
            </span>
          </div>
        </div>

        <div id={"#{@id}-bars"} class="flex items-end gap-px h-40 mt-2 border-b border-base-300/50">
          <div
            :for={bar <- @bars}
            id={"#{@id}-bar-#{bar.index}"}
            class="flex-1 group relative flex flex-col justify-end h-full"
            title={bucket_title(bar.bucket, @metric)}
          >
            <div
              :if={bar.user_pct > 0}
              id={"#{@id}-bar-#{bar.index}-users"}
              class="w-full bg-primary/70 group-hover:bg-primary transition-colors"
              style={"height: #{bar.user_pct}%"}
            >
            </div>
            <div
              :if={bar.service_pct > 0}
              id={"#{@id}-bar-#{bar.index}-services"}
              class="w-full bg-accent/70 group-hover:bg-accent transition-colors"
              style={"height: #{bar.service_pct}%"}
            >
            </div>
            <div :if={bar.user_pct + bar.service_pct == 0} class="w-full h-px bg-base-300/50"></div>
          </div>
        </div>

        <div class="flex items-center justify-between text-[10px] text-base-content/40">
          <span>-60 min</span>
          <span :if={@peak == 0} id={"#{@id}-empty"} class="text-base-content/30">
            {gettext("no traffic in the last hour")}
          </span>
          <span>{gettext("now")}</span>
        </div>
      </div>
    </div>
    """
  end

  ## Bars -------------------------------------------------------------------

  # No series (a period bundle, or the first render before traffic): the chart
  # still draws the full hour as a flat baseline.
  defp bars([]) do
    List.duplicate(
      %{minute: nil, by_subject: %{user: @empty_subject, service: @empty_subject}},
      @minutes
    )
  end

  defp bars(series), do: series

  # Height of the two segments of one bucket, as percentages of the busiest
  # minute. The bucket's total keeps the visible floor and the segments split
  # it in proportion to their share.
  defp stack(_bucket, _metric, peak) when peak <= 0, do: {0.0, 0.0}

  defp stack(bucket, metric, peak) do
    user = metric_value(bucket, :user, metric)
    service = metric_value(bucket, :service, metric)
    total = user + service

    if total > 0 do
      total_pct = max(total / peak * 100, @min_bar_pct)
      {round1(user / total * total_pct), round1(service / total * total_pct)}
    else
      {0.0, 0.0}
    end
  end

  defp total_value(bucket, metric) do
    metric_value(bucket, :user, metric) + metric_value(bucket, :service, metric)
  end

  defp metric_value(bucket, subject, metric) do
    bucket
    |> Map.get(:by_subject, %{})
    |> Map.get(subject, @empty_subject)
    |> Map.get(leaf(metric), 0)
    |> number()
  end

  defp leaf(:requests), do: :requests
  defp leaf(:tokens), do: :tokens
  defp leaf(:cost), do: :cost_usd

  defp number(%Decimal{} = value), do: Decimal.to_float(value)
  defp number(nil), do: 0.0
  defp number(value) when is_number(value), do: value * 1.0

  defp round1(value), do: Float.round(value, 1)

  ## Labels ----------------------------------------------------------------

  defp metric_label(:requests), do: gettext("Requests")
  defp metric_label(:tokens), do: gettext("Tokens")
  defp metric_label(:cost), do: gettext("Cost")

  defp bucket_title(%{minute: nil}, _metric), do: ""

  defp bucket_title(%{minute: minute} = bucket, :requests) do
    gettext("%{dt} · %{count} req",
      dt: Stats.format_dt(minute),
      count: Stats.format_number(round(total_value(bucket, :requests)))
    )
  end

  defp bucket_title(%{minute: minute} = bucket, :tokens) do
    gettext("%{dt} · %{count} tok",
      dt: Stats.format_dt(minute),
      count: Stats.format_compact(round(total_value(bucket, :tokens)))
    )
  end

  defp bucket_title(%{minute: minute} = bucket, :cost) do
    gettext("%{dt} · $%{cost}",
      dt: Stats.format_dt(minute),
      cost: bucket |> cost_total() |> Decimal.round(6) |> Stats.format_decimal()
    )
  end

  # The cost stays in `Decimal` all the way to the label: turning it into a
  # float first would drop the fractions of a cent that some models cost.
  defp cost_total(bucket) do
    [:user, :service]
    |> Enum.map(&subject_cost(bucket, &1))
    |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
  end

  defp subject_cost(bucket, subject) do
    case bucket |> Map.get(:by_subject, %{}) |> Map.get(subject, @empty_subject) do
      %{cost_usd: %Decimal{} = cost} -> cost
      %{cost_usd: cost} when is_number(cost) -> Decimal.new(to_string(cost))
      _subject -> Decimal.new(0)
    end
  end
end
