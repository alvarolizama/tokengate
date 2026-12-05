defmodule TokengateWeb.ActivityPosition do
  @moduledoc """
  Where the subject stands inside its peers: the compact strip of its rank and
  its share of the instance for requests and for cost, and below it one row per
  model with that model's rank among the peers.

  Every figure comes from the `position` map of
  `Tokengate.Metrics.Activity.for_subject/2` — the component fetches nothing.
  A rank is `nil` when the subject had no traffic in the window (or no cost),
  and then the slot reads "No consumption in this period" instead of a number:
  a missing rank is not a zero, and "0 la instancia" reads as a real position.
  """

  use Phoenix.Component
  use Gettext, backend: TokengateWeb.Gettext

  import TokengateWeb.CoreComponents

  alias TokengateWeb.StatsHelpers, as: Stats

  attr :id, :string, required: true, doc: "prefix of every DOM id of the card"

  attr :position, :map,
    required: true,
    doc: "the `position` of the subject bundle (ranks, shares, per-model ranks)"

  attr :models, :list,
    default: [],
    doc: "`Activity.Consumer` rows of the subject's models — the names and costs of each row"

  attr :kind, :atom,
    default: :user,
    values: [:user, :service],
    doc: "the kind of subject the strip ranks — it only changes the wording"

  def activity_position(assigns) do
    assigns =
      assign(assigns,
        rank_requests: rank(assigns.position[:rank_requests], assigns.position[:peers]),
        rank_cost: rank(assigns.position[:rank_cost], assigns.position[:peers]),
        share_requests:
          share(assigns.position[:share_requests], assigns.position[:rank_requests]),
        share_cost: share(assigns.position[:share_cost], assigns.position[:rank_cost]),
        peers: assigns.position[:peers],
        model_rows: model_rows(assigns.position, assigns.models),
        title: title(assigns.kind)
      )

    ~H"""
    <section id={@id} class="card bg-base-100 border border-base-300 shadow-sm">
      <div class="card-body p-4 gap-3">
        <div class="flex flex-wrap items-center justify-between gap-2">
          <h2 class="card-title text-base">
            <.icon name="hero-trophy" class="w-5 h-5 text-base-content/60" />
            {@title}
          </h2>
          <span class="text-[10px] text-base-content/40" id={"#{@id}-hint"}>
            {hint(@kind)}
          </span>
        </div>

        <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
          <.tile
            id={"#{@id}-requests"}
            label={gettext("Requests")}
            rank={@rank_requests}
            share={@share_requests}
          />
          <.tile
            id={"#{@id}-cost"}
            label={gettext("Cost")}
            rank={@rank_cost}
            share={@share_cost}
          />
        </div>

        <table :if={@model_rows != []} class="table table-sm" id={"#{@id}-models"}>
          <thead>
            <tr>
              <th>{gettext("Model")}</th>
              <th class="text-right">{cost_column(@kind)}</th>
              <th class="text-right">{rank_column(@kind)}</th>
              <th class="text-right">{share_column(@kind)}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @model_rows} id={"#{@id}-model-#{row.id || "unknown"}"}>
              <td class="font-medium">{row.label}</td>
              <td class="text-right font-mono tabular-nums">{Stats.money(row.cost_usd)}</td>
              <td
                class="text-right"
                id={"#{@id}-model-#{row.id || "unknown"}-rank"}
              >
                {rank_label(row.rank_cost, @peers)}
              </td>
              <td
                class="text-right font-mono tabular-nums"
                id={"#{@id}-model-#{row.id || "unknown"}-share"}
              >
                {share_label(row.share_cost)}
              </td>
            </tr>
          </tbody>
        </table>

        <p
          :if={@model_rows == []}
          id={"#{@id}-models-empty"}
          class="text-xs text-base-content/40 py-2 text-center"
        >
          {gettext("No consumption in this period")}
        </p>
      </div>
    </section>
    """
  end

  ## One figure of the strip -------------------------------------------------

  # The strip is the subject's, not always the reader's: a supervisor looking at
  # a service reads "the service's", never "my". The wording is the only thing
  # the kind changes — the figures come from the same `position` map.
  defp title(:service), do: gettext("Service position")
  defp title(_kind), do: gettext("Your position")

  defp hint(:service),
    do: gettext("among the services of the instance, by the selected period")

  defp hint(_kind), do: gettext("among the users of the instance, by the selected period")

  defp cost_column(:service), do: gettext("Cost")
  defp cost_column(_kind), do: gettext("My cost")

  defp rank_column(:service), do: gettext("Rank")
  defp rank_column(_kind), do: gettext("My rank")

  defp share_column(:service), do: gettext("Share")
  defp share_column(_kind), do: gettext("My share")

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :rank, :any, required: true, doc: "`{position, total}` or nil"
  attr :share, :string, default: nil

  defp tile(assigns) do
    ~H"""
    <div class="rounded-lg bg-base-200/40 p-3" id={@id}>
      <div class="text-[10px] uppercase tracking-wide text-base-content/50">{@label}</div>
      <div class="mt-1 text-lg font-semibold font-mono tabular-nums" id={"#{@id}-rank"}>
        <%= if @rank do %>
          {@rank}
        <% else %>
          <span class="text-sm font-normal text-base-content/40">
            {gettext("No consumption in this period")}
          </span>
        <% end %>
      </div>
      <div :if={@share} class="text-[11px] text-base-content/50" id={"#{@id}-share"}>
        {@share}
      </div>
    </div>
    """
  end

  ## Figures -----------------------------------------------------------------

  # Competition ranking reads "#3 of 14 users": the position among the peers
  # that had traffic, never the position among every user of the instance.
  defp rank({position, total}, :users),
    do: gettext("#%{rank} of %{total} users", rank: position, total: total)

  defp rank({position, total}, :services),
    do: gettext("#%{rank} of %{total} services", rank: position, total: total)

  defp rank({position, total}, _peers),
    do: gettext("#%{rank} of %{total}", rank: position, total: total)

  defp rank(_nil_rank, _peers), do: nil

  defp rank_label(value, peers) when is_tuple(value), do: rank(value, peers)
  defp rank_label(_value, _peers), do: gettext("No consumption in this period")

  # A share without a rank is a share of nothing: the slot stays empty instead
  # of printing a 0.0% that reads as a measured figure.
  defp share(_share, nil), do: nil
  defp share(nil, _rank), do: nil
  defp share(share, _rank) when is_float(share), do: percent(share)
  defp share(_share, _rank), do: nil

  defp share_label(share) when is_float(share), do: percent(share)
  defp share_label(_share), do: "—"

  defp percent(value), do: :erlang.float_to_binary(value * 100, decimals: 1) <> " %"

  ## Per-model rows ----------------------------------------------------------

  defp model_rows(position, models) do
    by_id = Map.new(models, &{&1.id, &1})

    position
    |> Map.get(:models, [])
    |> Enum.map(fn row ->
      model = Map.get(by_id, row.model_id)

      %{
        id: row.model_id,
        label: (model && (model.label || "—")) || "—",
        cost_usd: (model && model.cost_usd) || Decimal.new(0),
        rank_cost: row.rank_cost,
        share_cost: row.share_cost
      }
    end)
  end
end
