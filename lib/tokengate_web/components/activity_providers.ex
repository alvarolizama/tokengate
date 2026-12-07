defmodule TokengateWeb.ActivityProviders do
  @moduledoc """
  The providers table: one row per provider with its state and the traffic it
  served in the window.

  The same table serves both time scales. Live (`mode: :now`) adds one row per
  credential with the breaker state and the requests in flight the source can
  see — breakers and in-flight requests only exist in memory, so they are
  always the current ones. Overview (`mode: :period`) shows the figures of the
  period instead: error rate, average latency, rescued fallbacks and breaker
  opens, and drops the credential rows (no per-key history exists for a closed
  window).
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the table"
  attr :providers, :list, required: true, doc: "`Activity.Provider` rows"

  attr :mode, :atom,
    default: :now,
    values: [:now, :period],
    doc: ":now shows breaker and in flight; :period the figures of the period"

  attr :window_label, :string, default: nil, doc: "the period, for the hint"
  attr :period, :string, default: nil, doc: "optional period for provider drill-down links"

  def activity_providers(assigns) do
    sorted = sort_by_spend(assigns.providers)
    total_cost = sum_provider_cost(sorted)

    assigns =
      assign(assigns,
        sorted_providers: sorted,
        total_cost: total_cost
      )

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-server-stack" class="w-5 h-5 text-base-content/60" />
            <%= if @mode == :period do %>
              {gettext("Providers · period")}
            <% else %>
              {gettext("Providers right now")}
            <% end %>
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            <%= if @mode == :period do %>
              {gettext("error rate, average latency, fallbacks and breaker opens · %{window}",
                window: @window_label || gettext("the period")
              )}
            <% else %>
              {gettext("breaker and in flight are live · error rate of the window")}
            <% end %>
          </span>
        </div>

        <%= if @mode == :period do %>
          <table class="w-full text-xs" id={"#{@id}-table"}>
            <thead>
              <tr class="text-[10px] uppercase tracking-wide text-base-content/40">
                <th class="text-left font-normal py-1">{gettext("Provider")}</th>
                <th class="text-left font-normal">{gettext("State")}</th>
                <th class="text-right font-normal">{gettext("Cost")}</th>
                <th class="text-right font-normal">{gettext("Share")}</th>
                <th class="text-right font-normal">{gettext("Requests")}</th>
                <th class="text-right font-normal">{gettext("Error rate")}</th>
                <th class="text-right font-normal">{gettext("Avg latency")}</th>
                <th class="text-right font-normal">{gettext("Fallbacks")}</th>
                <th class="text-right font-normal">{gettext("Breaker opens")}</th>
              </tr>
            </thead>
            <tbody>
              <%= if @sorted_providers == [] do %>
                <tr>
                  <td colspan="9" id={"#{@id}-empty"} class="py-4 text-center text-base-content/40">
                    {gettext("No traffic in this period")}
                  </td>
                </tr>
              <% end %>
              <%= for {provider, index} <- Enum.with_index(@sorted_providers) do %>
                <tr
                  id={"#{@id}-provider-#{index}"}
                  class="border-t border-base-200/60 align-top [&>td]:py-2.5"
                >
                  <td>
                    <div class="flex items-center gap-2 min-w-0">
                      <Stats.provider_logo logo_url={provider.logo_url} />
                      <div class="min-w-0">
                        <.provider_title provider={provider} period={@period} />
                        <span class="block text-[10px] text-base-content/40">{provider.key}</span>
                      </div>
                    </div>
                  </td>
                  <td>
                    <span
                      id={"#{@id}-provider-#{index}-state"}
                      class={["badge badge-xs", state_class(provider.state)]}
                    >
                      {state_label(provider.state)}
                    </span>
                  </td>
                  <td
                    class={[
                      "text-right font-mono tabular-nums",
                      positive_cost?(provider.cost_usd) && "font-semibold text-warning"
                    ]}
                    id={"#{@id}-provider-#{index}-cost"}
                  >
                    {Stats.money(provider.cost_usd)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums text-base-content/70"
                    id={"#{@id}-provider-#{index}-share"}
                  >
                    {share_label(provider.cost_usd, @total_cost)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-requests"}
                  >
                    {Stats.format_number(provider.requests)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-error-rate"}
                  >
                    {error_rate(provider.error_rate)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-avg-latency"}
                  >
                    {Stats.format_ms(provider.avg_latency_ms)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-fallbacks"}
                  >
                    {Stats.format_number(provider.fallbacks || 0)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-opens"}
                  >
                    {Stats.format_number(opens(provider))}
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        <% else %>
          <table class="w-full text-xs" id={"#{@id}-table"}>
            <thead>
              <tr class="text-[10px] uppercase tracking-wide text-base-content/40">
                <th class="text-left font-normal py-1">{gettext("Provider")}</th>
                <th class="text-left font-normal">{gettext("State")}</th>
                <th class="text-right font-normal">{gettext("Cost")}</th>
                <th class="text-right font-normal">{gettext("Share")}</th>
                <th class="text-right font-normal">{gettext("Requests")}</th>
                <th class="text-right font-normal">{gettext("Error rate")}</th>
                <th class="text-right font-normal">{gettext("In flight")}</th>
              </tr>
            </thead>
            <tbody>
              <%= if @sorted_providers == [] do %>
                <tr>
                  <td colspan="7" id={"#{@id}-empty"} class="py-4 text-center text-base-content/40">
                    {gettext("No active providers")}
                  </td>
                </tr>
              <% end %>
              <%= for {provider, index} <- Enum.with_index(@sorted_providers) do %>
                <tr
                  id={"#{@id}-provider-#{index}"}
                  class="border-t border-base-200/60 align-top [&>td]:py-2.5"
                >
                  <td>
                    <div class="flex items-center gap-2 min-w-0">
                      <Stats.provider_logo logo_url={provider.logo_url} />
                      <div class="min-w-0">
                        <.provider_title provider={provider} period={@period} />
                        <span class="block text-[10px] text-base-content/40">{provider.key}</span>
                      </div>
                    </div>
                  </td>
                  <td>
                    <span
                      id={"#{@id}-provider-#{index}-state"}
                      class={["badge badge-xs", state_class(provider.state)]}
                    >
                      {state_label(provider.state)}
                    </span>
                  </td>
                  <td
                    class={[
                      "text-right font-mono tabular-nums",
                      positive_cost?(provider.cost_usd) && "font-semibold text-warning"
                    ]}
                    id={"#{@id}-provider-#{index}-cost"}
                  >
                    {Stats.money(provider.cost_usd)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums text-base-content/70"
                    id={"#{@id}-provider-#{index}-share"}
                  >
                    {share_label(provider.cost_usd, @total_cost)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-requests"}
                  >
                    {Stats.format_number(provider.requests)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-error-rate"}
                  >
                    {error_rate(provider.error_rate)}
                  </td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-inflight"}
                  >
                    {Stats.format_number(inflight(provider))}
                  </td>
                </tr>
                <tr
                  :for={{credential, key_index} <- Enum.with_index(provider.credentials)}
                  id={"#{@id}-provider-#{index}-credential-#{key_index}"}
                  class="text-[11px] text-base-content/70 [&>td]:py-1"
                >
                  <td class="pl-6 truncate" title={credential.name}>
                    {credential.name || credential.id}
                  </td>
                  <td>
                    <span
                      id={"#{@id}-provider-#{index}-credential-#{key_index}-breaker"}
                      class={["badge badge-xs", breaker_class(credential.breaker)]}
                    >
                      {breaker_label(credential.breaker)}
                    </span>
                  </td>
                  <td class="text-right text-base-content/30">—</td>
                  <td class="text-right text-base-content/30">—</td>
                  <td class="text-right text-base-content/30">—</td>
                  <td class="text-right text-base-content/30">—</td>
                  <td
                    class="text-right font-mono tabular-nums"
                    id={"#{@id}-provider-#{index}-credential-#{key_index}-inflight"}
                  >
                    {Stats.format_number(credential.inflight)}
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        <% end %>
      </div>
    </div>
    """
  end

  attr :provider, :map, required: true
  attr :period, :string, default: nil

  defp provider_title(assigns) do
    ~H"""
    <%= if @provider.id && @period do %>
      <.link
        patch={"/stats/providers/#{@provider.id}?period=#{@period}"}
        class="link link-hover font-medium truncate block"
        title={@provider.name}
      >
        {@provider.name || @provider.key || "—"}
      </.link>
    <% else %>
      <span class="font-medium truncate block" title={@provider.name}>
        {@provider.name || @provider.key || "—"}
      </span>
    <% end %>
    """
  end

  ## Figures ----------------------------------------------------------------

  defp sort_by_spend(providers) when is_list(providers) do
    Enum.sort_by(
      providers,
      fn p ->
        cost = p.cost_usd || Decimal.new(0)
        {-Decimal.to_float(cost), -(p.requests || 0), p.name || p.key || ""}
      end
    )
  end

  defp sum_provider_cost(providers) do
    Enum.reduce(providers, Decimal.new(0), fn p, acc ->
      Decimal.add(acc, p.cost_usd || Decimal.new(0))
    end)
  end

  defp positive_cost?(%Decimal{} = cost), do: Decimal.compare(cost, Decimal.new(0)) == :gt
  defp positive_cost?(_), do: false

  defp share_label(cost, total) do
    if positive_cost?(total) do
      "#{Stats.cost_share_pct(cost, total)}%"
    else
      "—"
    end
  end

  defp inflight(provider) do
    Enum.reduce(provider.credentials, 0, &(&1.inflight + &2))
  end

  defp opens(%{outages: %{opens: opens}}) when is_integer(opens), do: opens
  defp opens(_provider), do: 0

  defp error_rate(rate) when is_number(rate),
    do: :erlang.float_to_binary(rate * 1.0, decimals: 1) <> "%"

  defp error_rate(_rate), do: "—"

  ## Labels -----------------------------------------------------------------

  defp state_label(:up), do: gettext("up")
  defp state_label(:degraded), do: gettext("degraded")
  defp state_label(:down), do: gettext("down")
  defp state_label(_state), do: "—"

  defp state_class(:up), do: "badge-success"
  defp state_class(:degraded), do: "badge-warning"
  defp state_class(:down), do: "badge-error"
  defp state_class(_state), do: "badge-ghost"

  defp breaker_label(:closed), do: gettext("closed")
  defp breaker_label(:open), do: gettext("open")
  defp breaker_label(:half_open), do: gettext("half-open")
  defp breaker_label(_breaker), do: "—"

  defp breaker_class(:closed), do: "badge-success"
  defp breaker_class(:open), do: "badge-error"
  defp breaker_class(:half_open), do: "badge-warning"
  defp breaker_class(_breaker), do: "badge-ghost"
end
