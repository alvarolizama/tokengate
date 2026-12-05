defmodule TokengateWeb.ActivityAttention do
  @moduledoc """
  What deserves attention right now, straight off the bundle's `attention`
  list: providers with an open breaker or failing over the threshold and
  consumers spending far above their previous window.

  The words are the interface's job, so every row paints its severity, its
  label and the numbers the alert carries in `details`. With nothing to
  report the panel says so instead of disappearing — silence is a state, not
  an empty box.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the panel"
  attr :alerts, :list, required: true, doc: "`Activity.Alert` rows, high severity first"

  def activity_attention(assigns) do
    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-exclamation-triangle" class="w-5 h-5 text-base-content/60" />
            {gettext("Needs attention")}
          </h2>
          <span class="badge badge-sm badge-ghost tabular-nums" id={"#{@id}-count"}>
            {length(@alerts)}
          </span>
        </div>

        <%= if @alerts == [] do %>
          <div id={"#{@id}-clear"} class="flex items-center gap-2 py-3 text-sm text-success">
            <.icon name="hero-check-circle" class="w-5 h-5" />
            <span>{gettext("Everything is in order.")}</span>
          </div>
        <% else %>
          <ul id={"#{@id}-list"} class="divide-y divide-base-200/60">
            <li
              :for={{alert, index} <- Enum.with_index(@alerts)}
              id={"#{@id}-alert-#{index}"}
              class="flex items-start gap-2 py-2"
            >
              <.icon
                name={kind_icon(alert.kind)}
                class="w-4 h-4 mt-0.5 shrink-0 text-base-content/50"
              />
              <div class="min-w-0 flex-1">
                <div class="flex items-center gap-2">
                  <span
                    id={"#{@id}-alert-#{index}-severity"}
                    class={["badge badge-xs", severity_class(alert.severity)]}
                  >
                    {severity_label(alert.severity)}
                  </span>
                  <span
                    id={"#{@id}-alert-#{index}-label"}
                    class="text-sm font-medium truncate"
                    title={alert.label}
                  >
                    {alert.label || "—"}
                  </span>
                </div>
                <p id={"#{@id}-alert-#{index}-details"} class="text-xs text-base-content/60 mt-0.5">
                  {alert_details(alert)}
                </p>
              </div>
            </li>
          </ul>
        <% end %>
      </div>
    </div>
    """
  end

  ## Paint ------------------------------------------------------------------

  defp severity_label(:high), do: gettext("High")
  defp severity_label(:warning), do: gettext("Warning")
  defp severity_label(_severity), do: "—"

  defp severity_class(:high), do: "badge-error"
  defp severity_class(:warning), do: "badge-warning"
  defp severity_class(_severity), do: "badge-ghost"

  defp kind_icon(:breaker_open), do: "hero-shield-exclamation"
  defp kind_icon(:provider_failing), do: "hero-exclamation-triangle"
  defp kind_icon(:consumer_spending), do: "hero-banknotes"
  defp kind_icon(_kind), do: "hero-information-circle"

  ## Details ----------------------------------------------------------------

  defp alert_details(%{kind: :breaker_open, details: details}) do
    join([gettext("Circuit breaker opened"), Map.get(details, :credential_name)])
  end

  defp alert_details(%{kind: :provider_failing, details: details}) do
    error_rate = Map.get(details, :error_rate, 0.0)
    errors = Map.get(details, :errors, 0)
    requests = Map.get(details, :requests, 0)

    "#{gettext("Error rate")} #{percent(error_rate)} · " <>
      "#{Stats.format_number(errors)}/#{Stats.format_number(requests)}"
  end

  defp alert_details(%{kind: :consumer_spending, details: details}) do
    join([
      "#{gettext("Spend")} #{Stats.money(Map.get(details, :cost_usd))}",
      factor_label(Map.get(details, :factor))
    ])
  end

  defp alert_details(_alert), do: "—"

  defp factor_label(:infinity), do: "∞×"
  defp factor_label(nil), do: "—"
  defp factor_label(factor), do: "#{Float.round(factor * 1.0, 1)}×"

  defp percent(value) when is_number(value),
    do: :erlang.float_to_binary(value * 1.0, decimals: 1) <> "%"

  defp percent(_value), do: "—"

  defp join(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
end
