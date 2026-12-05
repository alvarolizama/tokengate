defmodule TokengateWeb.ActivityProviders do
  @moduledoc """
  The providers table of the live dashboard: one row per active provider with
  its state and its served traffic of the window, and one row per credential
  with the breaker state and the requests in flight the source can see.

  Breakers and in-flight requests only exist in memory, so they are always
  the current ones; the error rate is the provider's rate over the window the
  bundle was built for — the package aggregates errors per provider, not per
  credential, so the credential rows do not invent a per-key rate.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the table"
  attr :providers, :list, required: true, doc: "`Activity.Provider` rows"

  def activity_providers(assigns) do
    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-server-stack" class="w-5 h-5 text-base-content/60" />
            {gettext("Providers right now")}
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {gettext("breaker and in flight are live · error rate of the window")}
          </span>
        </div>

        <table class="w-full text-xs" id={"#{@id}-table"}>
          <thead>
            <tr class="text-[10px] uppercase tracking-wide text-base-content/40">
              <th class="text-left font-normal py-1">{gettext("Provider")}</th>
              <th class="text-left font-normal">{gettext("State")}</th>
              <th class="text-right font-normal">{gettext("Requests")}</th>
              <th class="text-right font-normal">{gettext("Error rate")}</th>
              <th class="text-right font-normal">{gettext("In flight")}</th>
            </tr>
          </thead>
          <tbody>
            <%= if @providers == [] do %>
              <tr>
                <td colspan="5" id={"#{@id}-empty"} class="py-4 text-center text-base-content/40">
                  {gettext("No active providers")}
                </td>
              </tr>
            <% end %>
            <%= for {provider, index} <- Enum.with_index(@providers) do %>
              <tr
                id={"#{@id}-provider-#{index}"}
                class="border-t border-base-200/60 align-top"
              >
                <td class="py-1.5">
                  <div class="flex items-center gap-2 min-w-0">
                    <Stats.provider_logo logo_url={provider.logo_url} />
                    <div class="min-w-0">
                      <span class="font-medium truncate block" title={provider.name}>
                        {provider.name || provider.key || "—"}
                      </span>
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
                class="text-[11px] text-base-content/70"
              >
                <td class="pl-6 pb-1 truncate" title={credential.name}>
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
      </div>
    </div>
    """
  end

  ## Figures ----------------------------------------------------------------

  defp inflight(provider) do
    Enum.reduce(provider.credentials, 0, &(&1.inflight + &2))
  end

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
