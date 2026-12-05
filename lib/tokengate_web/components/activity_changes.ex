defmodule TokengateWeb.ActivityChanges do
  @moduledoc """
  "What changed the most": the largest movements between the period and the one
  before it, per dimension (users, services, models, providers).

  Two movements are ranked for every dimension, biggest absolute change first:

      * cost — dollars gained or lost against the previous period
      * error rate — points of error rate gained or lost against the previous
        period (the previous rate comes from the previous period's own
        ranking, `rate = errors / requests`)

  The rows are the ones the package already ranks (`Activity.Consumer`): the
  current period carries its previous period's baseline, and the previous
  period's rows arrive as their own list. Nothing here runs a query.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias Tokengate.Metrics.Activity.Consumer
  alias TokengateWeb.StatsHelpers, as: Stats

  @limit 3
  @dimensions [:users, :services, :models, :providers]

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"

  attr :users, :list, required: true, doc: "current period `Activity.Consumer` rows"
  attr :services, :list, required: true, doc: "current period `Activity.Consumer` rows"
  attr :models, :list, required: true, doc: "current period `Activity.Consumer` rows"
  attr :providers, :list, required: true, doc: "current period `Activity.Consumer` rows"

  attr :previous_users, :list, default: [], doc: "previous period `Activity.Consumer` rows"
  attr :previous_services, :list, default: [], doc: "previous period `Activity.Consumer` rows"
  attr :previous_models, :list, default: [], doc: "previous period `Activity.Consumer` rows"
  attr :previous_providers, :list, default: [], doc: "previous period `Activity.Consumer` rows"

  attr :window_label, :string, default: nil, doc: "the period, for the hint"

  def activity_changes(assigns) do
    dimensions =
      Enum.map(@dimensions, fn dimension ->
        current = Map.fetch!(assigns, dimension)
        previous = Map.fetch!(assigns, previous_field(dimension))

        %{
          dimension: dimension,
          label: dimension_label(dimension),
          cost: cost_moves(current),
          errors: error_moves(current, previous)
        }
      end)

    assigns = assign(assigns, dimensions: dimensions)

    ~H"""
    <div id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-arrows-right-left" class="w-5 h-5 text-base-content/60" />
            {gettext("What changed the most")}
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {gettext("biggest movements vs the previous period · %{window}",
              window: @window_label || gettext("the period")
            )}
          </span>
        </div>

        <div class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-4 gap-3">
          <div
            :for={dim <- @dimensions}
            id={"#{@id}-#{dim.dimension}"}
            class="rounded-lg bg-base-200/40 p-3 space-y-2"
          >
            <h3 class="text-[10px] uppercase tracking-wide text-base-content/50">
              {dim.label}
            </h3>

            <.movement
              id={"#{@id}-#{dim.dimension}-cost"}
              title={gettext("Cost")}
              rows={dim.cost}
              value_fun={&cost_label/1}
            />

            <.movement
              id={"#{@id}-#{dim.dimension}-errors"}
              title={gettext("Error rate")}
              rows={dim.errors}
              value_fun={&points_label/1}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  ## One ranked mini-list -----------------------------------------------------

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :rows, :list, required: true
  attr :value_fun, :fun, required: true

  defp movement(assigns) do
    ~H"""
    <div id={@id}>
      <div class="flex items-center justify-between text-[10px] text-base-content/40">
        <span>{@title}</span>
        <span :if={@rows == []} id={"#{@id}-quiet"} class="text-base-content/30">
          {gettext("no change")}
        </span>
      </div>
      <ul class="mt-0.5 space-y-0.5">
        <li
          :for={{row, index} <- Enum.with_index(@rows)}
          id={"#{@id}-row-#{index}"}
          class="flex items-center justify-between gap-2 text-[11px]"
        >
          <span class="truncate min-w-0" title={row.label}>{row.label}</span>
          <span
            id={"#{@id}-row-#{index}-value"}
            class={["font-mono tabular-nums shrink-0", sign_class(row.change)]}
          >
            {@value_fun.(row.change)}
          </span>
        </li>
      </ul>
    </div>
    """
  end

  ## Movements ---------------------------------------------------------------

  # Cost gained or lost: the current row's cost minus the baseline the package
  # attached to it (a consumer with no previous traffic baselines at zero, so
  # spending where there was none is the biggest movement there is).
  defp cost_moves(rows) do
    rows
    |> Enum.map(fn row ->
      change = Decimal.sub(row.cost_usd || Decimal.new(0), previous_cost(row))
      %{label: row.label || "—", change: change, weight: Decimal.abs(change) |> decimal_weight()}
    end)
    |> Enum.reject(&(&1.weight == 0))
    |> biggest_first()
  end

  # Error rate gained or lost, in points. The previous rate comes from the
  # previous period's own rows: a consumer absent there had no traffic, so its
  # rate was zero — never an invented baseline.
  defp error_moves(rows, previous_rows) do
    previous_rates =
      Map.new(previous_rows, fn row ->
        rate = if row.requests > 0, do: row.errors / row.requests * 100, else: 0.0
        {row.id, rate}
      end)

    rows
    |> Enum.map(fn row ->
      before = Map.get(previous_rates, row.id, 0.0)
      change = Float.round((row.error_rate || 0.0) - before, 1)
      %{label: row.label || "—", change: change, weight: abs(change)}
    end)
    |> Enum.reject(&(&1.weight < 0.05))
    |> biggest_first()
  end

  defp biggest_first(rows) do
    rows
    |> Enum.sort_by(& &1.weight, :desc)
    |> Enum.take(@limit)
  end

  defp previous_cost(%Consumer{previous: %{cost_usd: %Decimal{} = cost}}), do: cost

  defp previous_cost(%Consumer{previous: %{cost_usd: cost}}) when is_number(cost),
    do: Decimal.new(to_string(cost))

  defp previous_cost(_row), do: Decimal.new(0)

  defp decimal_weight(%Decimal{} = value), do: value |> Decimal.to_float() |> abs()
  defp decimal_weight(value) when is_number(value), do: abs(value)

  ## Labels -----------------------------------------------------------------

  defp cost_label(%Decimal{} = change) do
    sign = if Decimal.compare(change, Decimal.new(0)) == :lt, do: "-", else: "+"
    sign <> Stats.money(Decimal.abs(change))
  end

  defp points_label(change) when is_number(change) do
    sign = if change < 0, do: "", else: "+"
    sign <> :erlang.float_to_binary(change * 1.0, decimals: 1) <> " pp"
  end

  defp sign_class(%Decimal{} = change) do
    case Decimal.compare(change, Decimal.new(0)) do
      :lt -> "text-success"
      :gt -> "text-warning"
      :eq -> "text-base-content/40"
    end
  end

  defp sign_class(change) when change < 0, do: "text-success"
  defp sign_class(change) when change > 0, do: "text-warning"
  defp sign_class(_change), do: "text-base-content/40"

  defp previous_field(:users), do: :previous_users
  defp previous_field(:services), do: :previous_services
  defp previous_field(:models), do: :previous_models
  defp previous_field(:providers), do: :previous_providers

  defp dimension_label(:users), do: gettext("Users")
  defp dimension_label(:services), do: gettext("Services")
  defp dimension_label(:models), do: gettext("Models")
  defp dimension_label(:providers), do: gettext("Providers")
end
