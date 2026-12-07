defmodule TokengateWeb.ActivityTotals do
  @moduledoc """
  The band at the top of the dashboard: what the window cost, consumed and
  served — each figure split between users and services and with its change
  against the window before — plus what is moving in it.

  The same band serves both time scales: Live reads it over the last 5 minutes
  (`mode: :now`, what is in flight right now) and Overview over the whole
  period (`mode: :period`, the error rate, the average latency and the
  breaker opens of the period).

  Every number is read off the package the caller passes in
  (`Tokengate.Metrics.Activity.now/1` or `period/1`): the component fetches
  nothing. A change without a baseline renders `—`, never an invented zero.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the band"
  attr :totals, :map, required: true, doc: "`Activity.Totals` of the window"

  attr :previous, :map,
    required: true,
    doc: "`Activity.Totals` of the window before (the delta baseline)"

  attr :deltas, :map, required: true, doc: "percent change against `previous`"
  attr :providers, :list, required: true, doc: "`Activity.Provider` rows"

  attr :mode, :atom,
    default: :now,
    values: [:now, :period],
    doc: ":now renders what is in flight; :period the figures of the window"

  attr :window_label, :string, default: nil, doc: "range text of the period, in period mode"

  attr :show_split, :boolean,
    default: true,
    doc:
      "false hides the users/services split under each figure — a single subject is all one kind"

  attr :show_breaker_opens, :boolean,
    default: true,
    doc: "false hides the breaker tile — a single subject has no providers of its own"

  def activity_totals(assigns) do
    top_providers = top_providers_by_spend(assigns.providers, assigns.totals.cost_usd)

    assigns =
      assign(assigns,
        tokens: tokens(assigns.totals),
        inflight: inflight(assigns.providers),
        open_breakers: open_breakers(assigns.providers),
        providers_up: count_state(assigns.providers, :up),
        providers_down: count_state(assigns.providers, :down),
        period_error_rate: error_rate(assigns.totals),
        period_latency: latency(assigns.totals),
        breaker_opens: breaker_opens(assigns.providers),
        top_providers: top_providers
      )

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-bolt" class="w-5 h-5 text-base-content/60" />
            <%= if @mode == :period do %>
              {gettext("Selected period")}
              <span
                :if={@window_label}
                id={"#{@id}-window"}
                class="text-xs font-normal text-base-content/40"
              >
                {@window_label}
              </span>
            <% else %>
              {gettext("Rolling 5-minute window")}
            <% end %>
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-caption"}>
            {gettext("vs previous period")}
          </span>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-3 gap-3">
          <.total
            id={"#{@id}-cost"}
            icon="hero-currency-dollar"
            label={gettext("Cost")}
            value={Stats.money(@totals.cost_usd)}
            previous={Stats.money(@previous.cost_usd)}
            delta={@deltas[:cost_usd]}
            by_subject={if(@show_split, do: @totals.by_subject)}
            metric={:cost_usd}
            total={@totals.cost_usd}
          />
          <.total
            id={"#{@id}-tokens"}
            icon="hero-cpu-chip"
            label={gettext("Tokens")}
            value={Stats.format_compact(@tokens)}
            previous={Stats.format_compact(tokens(@previous))}
            delta={@deltas[:tokens]}
            by_subject={if(@show_split, do: @totals.by_subject)}
            metric={:tokens}
            total={@tokens}
          />
          <.total
            id={"#{@id}-requests"}
            icon="hero-arrow-trending-up"
            label={gettext("Requests")}
            value={Stats.format_number(@totals.requests)}
            previous={Stats.format_number(@previous.requests)}
            delta={@deltas[:requests]}
            by_subject={if(@show_split, do: @totals.by_subject)}
            metric={:requests}
            total={@totals.requests}
          />
        </div>

        <div class="grid grid-cols-2 sm:grid-cols-3 gap-3 pt-3 border-t border-base-200">
          <%= if @mode == :period do %>
            <.stat
              id={"#{@id}-error-rate"}
              icon="hero-exclamation-triangle"
              label={gettext("Error rate")}
              title={gettext("errors over the requests of the period")}
            >
              {@period_error_rate}
            </.stat>
            <.stat
              id={"#{@id}-latency"}
              icon="hero-clock"
              label={gettext("Avg latency")}
              title={gettext("average latency of the period, from the hourly rollup")}
            >
              {@period_latency}
            </.stat>
            <.stat
              :if={@show_breaker_opens}
              id={"#{@id}-breaker-opens"}
              icon="hero-shield-exclamation"
              label={gettext("Breaker opens")}
              title={gettext("times a provider breaker opened during the period")}
            >
              {Stats.format_number(@breaker_opens)}
            </.stat>
          <% else %>
            <.stat
              id={"#{@id}-inflight"}
              icon="hero-paper-airplane"
              label={gettext("In flight")}
              title={gettext("requests in flight right now")}
            >
              {Stats.format_number(@inflight)}
            </.stat>
            <.stat id={"#{@id}-providers"} icon="hero-server-stack" label={gettext("Providers")}>
              <span id={"#{@id}-providers-up"}>{@providers_up} {gettext("up")}</span>
              <span class="text-base-content/30">·</span>
              <span id={"#{@id}-providers-down"}>{@providers_down} {gettext("down")}</span>
            </.stat>
            <.stat id={"#{@id}-breakers"} icon="hero-shield-exclamation" label={gettext("Breakers")}>
              {@open_breakers} {gettext("open")}
            </.stat>
          <% end %>
        </div>

        <div
          :if={@top_providers != []}
          id={"#{@id}-top-providers"}
          class="pt-2.5 border-t border-base-200 flex flex-wrap items-center gap-x-4 gap-y-1.5 text-xs"
        >
          <span class="text-[10px] uppercase tracking-wide text-base-content/40 shrink-0">
            {gettext("Spend by provider")}
          </span>
          <div class="flex flex-wrap items-center gap-2">
            <span
              :for={{provider, idx} <- Enum.with_index(@top_providers)}
              id={"#{@id}-top-provider-#{idx}"}
              class="inline-flex items-center gap-1.5 rounded-md bg-base-200/50 px-2 py-0.5"
            >
              <Stats.provider_logo logo_url={provider.logo_url} />
              <span class="font-medium truncate max-w-[10rem]">{provider.label}</span>
              <span class="font-mono tabular-nums font-semibold text-warning">
                {Stats.money(provider.cost_usd)}
              </span>
              <span class="font-mono tabular-nums text-[10px] text-base-content/50">
                {provider.share_pct}%
              </span>
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  ## One metric of the band -------------------------------------------------

  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :previous, :string, required: true
  attr :delta, :any, required: true
  attr :by_subject, :map, default: nil
  attr :metric, :atom, required: true, values: [:requests, :tokens, :cost_usd]
  attr :total, :any, required: true

  defp total(assigns) do
    assigns =
      assign(assigns,
        user_share: share_subject(assigns, :user),
        service_share: share_subject(assigns, :service)
      )

    ~H"""
    <div class="rounded-lg bg-base-200/40 p-3" id={@id}>
      <div class="flex items-center gap-1.5 text-[10px] uppercase tracking-wide text-base-content/50">
        <.icon name={@icon} class="w-4 h-4" />
        {@label}
      </div>
      <div class="mt-1 flex items-baseline gap-2">
        <span class="text-xl font-semibold font-mono tabular-nums" id={"#{@id}-value"}>{@value}</span>
        <span
          id={"#{@id}-delta"}
          class={["text-xs font-mono tabular-nums", delta_class(@delta)]}
          title={@previous}
        >
          {delta_label(@delta)}
        </span>
      </div>
      <div
        :if={@by_subject}
        class="mt-1 flex flex-wrap items-center gap-2 text-[10px] text-base-content/50"
        id={"#{@id}-split"}
      >
        <span id={"#{@id}-share-user"}>
          {gettext("Users")} {Stats.format_percent(@user_share)}
        </span>
        <span id={"#{@id}-share-service"}>
          {gettext("Services")} {Stats.format_percent(@service_share)}
        </span>
      </div>
    </div>
    """
  end

  defp share_subject(%{by_subject: nil}, _kind), do: nil

  defp share_subject(assigns, kind),
    do: share(assigns.by_subject, kind, assigns.metric, assigns.total)

  ## One live counter -------------------------------------------------------

  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :title, :string, default: nil
  slot :inner_block, required: true

  defp stat(assigns) do
    ~H"""
    <div class="flex items-center gap-2" id={@id} title={@title}>
      <.icon name={@icon} class="w-4 h-4 shrink-0 text-base-content/40" />
      <div class="min-w-0">
        <div class="text-[10px] uppercase tracking-wide text-base-content/40">{@label}</div>
        <div class="text-sm font-mono tabular-nums" id={"#{@id}-value"}>
          {render_slot(@inner_block)}
        </div>
      </div>
    </div>
    """
  end

  ## Figures ----------------------------------------------------------------

  defp tokens(%{prompt_tokens: prompt, completion_tokens: completion}), do: prompt + completion
  defp tokens(_totals), do: 0

  # Share of the metric each subject carries, as a 0..1 float, or nil when the
  # window has no total to split (the band then renders "—", not 0%).
  defp share(by_subject, subject, metric, total) do
    total = number(total)
    value = by_subject |> Map.get(subject, %{}) |> value_of(metric) |> number()

    if total > 0, do: value / total, else: nil
  end

  defp value_of(subject_totals, :requests), do: Map.get(subject_totals, :requests, 0)
  defp value_of(subject_totals, :tokens), do: tokens(subject_totals)
  defp value_of(subject_totals, :cost_usd), do: Map.get(subject_totals, :cost_usd, 0)

  defp number(%Decimal{} = value), do: Decimal.to_float(value)
  defp number(nil), do: 0
  defp number(value) when is_number(value), do: value

  defp top_providers_by_spend(providers, total_cost) when is_list(providers) do
    paid =
      providers
      |> Enum.filter(fn p ->
        Decimal.compare(p.cost_usd || Decimal.new(0), Decimal.new(0)) == :gt
      end)
      |> Enum.sort_by(fn p ->
        {-Decimal.to_float(p.cost_usd), -(p.requests || 0), p.name || p.key || ""}
      end)

    base =
      if is_struct(total_cost, Decimal) and Decimal.compare(total_cost, Decimal.new(0)) == :gt do
        total_cost
      else
        Enum.reduce(paid, Decimal.new(0), &Decimal.add(&2, &1.cost_usd))
      end

    paid
    |> Enum.take(4)
    |> Enum.map(fn p ->
      %{
        label: p.name || p.key || "—",
        logo_url: p.logo_url,
        cost_usd: p.cost_usd,
        share_pct: Stats.cost_share_pct(p.cost_usd, base)
      }
    end)
  end

  defp top_providers_by_spend(_, _), do: []

  defp inflight(providers) do
    Enum.reduce(providers, 0, fn provider, acc ->
      acc + Enum.reduce(provider.credentials, 0, &(&1.inflight + &2))
    end)
  end

  defp open_breakers(providers) do
    Enum.reduce(providers, 0, fn provider, acc ->
      acc + Enum.count(provider.credentials, &(&1.breaker == :open))
    end)
  end

  defp count_state(providers, state), do: Enum.count(providers, &(&1.state == state))

  # The period figures of the band. The error rate travels as a 0..100 float
  # (the package's definition), so it is formatted with one decimal — never
  # through `Stats.format_percent/1`, which expects a 0..1 share.
  defp error_rate(%{error_rate: rate}) when is_number(rate),
    do: :erlang.float_to_binary(rate * 1.0, decimals: 1) <> "%"

  defp error_rate(_totals), do: "—"

  defp latency(%{avg_latency_ms: ms}) when is_number(ms), do: Stats.format_ms(ms)
  defp latency(_totals), do: "—"

  defp breaker_opens(providers) do
    Enum.reduce(providers, 0, fn provider, acc ->
      case provider.outages do
        %{opens: opens} when is_integer(opens) -> acc + opens
        _ -> acc
      end
    end)
  end

  defp delta_label(nil), do: "—"
  defp delta_label(delta) when delta > 0, do: "+" <> percent(delta)
  defp delta_label(delta), do: percent(delta)

  defp percent(value), do: :erlang.float_to_binary(value * 1.0, decimals: 1) <> "%"

  defp delta_class(nil), do: "text-base-content/30"
  defp delta_class(delta) when delta > 0, do: "text-warning"
  defp delta_class(delta) when delta < 0, do: "text-success"
  defp delta_class(_delta), do: "text-base-content/40"
end
