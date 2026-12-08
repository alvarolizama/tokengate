defmodule Tokengate.MCP.Tools.Analytics.TopSpenders do
  @moduledoc """
  Top N spenders of the period along one dimension, each row with its share of
  the period's total cost and its change against the previous window.

  Same readers as the cost breakdowns (one per dimension, the ones the
  dashboards already use) read TWICE — the current window and the previous
  one — so the variation is a comparison between two real reads, never a
  recomputation. The share is presentation arithmetic over the period total
  from `StatsQueries.summary/1`.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.StatsQueries

  @dimensions ~w(user group member model provider agent)

  schema do
    field(:dimension, {:enum, @dimensions}, required: true)
    field(:limit, :integer, default: 5)
    field(:period, {:enum, Common.period_labels()}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
    field(:group_id, :string)
    field(:provider_id, :string)
  end

  # Identidad con la que cada lector ya agrupa sus filas: la llave con la que
  # la fila del período anterior se enfrenta a la actual. NO es una
  # agregación nueva — es la llave que el propio lector trae agrupada.
  @row_key %{
    "user" => :user_id,
    "group" => :group_id,
    "member" => :group_member_id,
    "model" => :model_id,
    "provider" => :provider_id
  }

  # Scopes que las filas del lector de cada dimensión honran. Fuera de este
  # set la respuesta es error antes de leer: summary, cobertura y filas
  # describen al mismo tiempo la población y las tres piezas deben describirla
  # IGUAL — un total filtrado contra filas org-wide abandona el porcentaje
  # (`percent_of_period_cost`) que el tool anuncia.
  # `group_id` es honrada por traducción: la población resuelta ya viene en
  # member ids y las filas de member/model/group/agent la aplican.
  @dimension_scopes %{
    "user" => [:provider_id],
    "group" => [:provider_id, :model_id, :member_ids, :user_ids],
    "member" => [:group_id, :provider_id, :model_id, :member_ids, :user_ids],
    "model" => [:group_id, :provider_id, :service_id, :member_ids, :user_ids],
    "provider" => [:group_id],
    "agent" => [:group_id, :member_ids]
  }

  @impl true
  def execute(params, frame) do
    case Common.dimension_param(params, :dimension, @dimensions) do
      {:ok, dimension} ->
        execute_dimension(dimension, params, frame)

      {:error, message} ->
        Common.error_reply(message, frame)
    end
  end

  defp execute_dimension(dimension, params, frame) do
    with {:ok, window} <- Common.resolve_window(params),
         {:ok, scopes} <- Common.resolve_scopes(params),
         :ok <-
           Common.assert_scopes_declared(
             params,
             @dimension_scopes[dimension],
             "dimension \"#{dimension}\""
           ) do
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 5))
      # La población resuelta vive en la ventana: breakdown_rows (filas) la
      # lee de `params`, summary y cobertura del mismo mapa de scopes.
      window = Common.with_resolved_scopes(window, scopes)

      current_rows = Common.breakdown_rows(dimension, window, window.params)

      previous_rows =
        Common.breakdown_rows(dimension, Common.previous_window(window), window.params)

      # El total de la MISMA población que las filas y la cobertura: un solo
      # mapa de scopes (`group_id` traducido a member ids, el idioma en que
      # summary y cobertura lo aplican), nunca una lista reconstruida aparte.
      total_cost = StatsQueries.summary(Common.summary_opts(window, scopes)).total_cost_usd

      previous_by_key = Map.new(previous_rows, &{key(dimension, &1), &1})

      ranked =
        current_rows
        |> Enum.take(limit)
        |> Enum.map(fn row ->
          row_key = key(dimension, row)
          previous = previous_by_key[row_key]

          %{
            key: Common.serialize(row_key),
            row: Map.delete(row, :user_email) |> Map.delete(:user_email),
            percent_of_period_cost: pct_of_total(row_cost(dimension, row), total_cost),
            previous_cost_usd: Map.get(previous || %{}, :cost_usd) |> Common.serialize(),
            cost_change_pct:
              Activity.delta_pct(row_cost(dimension, row), row_cost(dimension, previous))
          }
        end)

      payload = %{
        period_resolved: Common.period_resolved(window),
        dimension: dimension,
        rows: Common.serialize(ranked),
        period_total_cost_usd: Common.serialize(total_cost),
        cost_coverage: Common.serialize(Common.population_coverage(window, scopes))
      }

      Common.reply(payload, frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # `Common.breakdown_rows/3` lleva las filas de cada dimensión.
  defp key("agent", row), do: {row.agent_type, row.client_agent}
  defp key(dimension, row), do: Map.get(row, @row_key[dimension])

  # `row_cost/2` tolera fila previa inexistente: no hay variación sin contraste.
  defp row_cost(_dimension, nil), do: nil
  defp row_cost(_dimension, %{cost_usd: cost}), do: cost

  # El % del top es aritmética de presentación: misma ventana, mismo reader y
  # un Decimal.div sobre el total ya leído. Nada de agrupaciones nuevas.
  defp pct_of_total(nil, _total), do: nil
  defp pct_of_total(_cost, nil), do: nil

  defp pct_of_total(cost, total) do
    if Decimal.equal?(total, Decimal.new(0)) do
      nil
    else
      cost
      |> Decimal.div(total)
      |> Decimal.mult(Decimal.new(100))
      |> Decimal.round(1)
      |> Decimal.to_float()
    end
  end
end
