defmodule Tokengate.MCP.Tools.Analytics.CostByDimension do
  @moduledoc """
  Cost breakdown of the period along ONE dimension (`service`, `user`,
  `group`, `member`, `model`, `provider`, `agent`), most expensive first.

  Every dimension maps to exactly the reader the equivalent dashboard page
  uses (see `Common.breakdown_rows/3`). The window, the scopes and the cost
  coverage ride the shared plumbing — `Tokengate.Periods` for the window, so
  no tool computes dates, and no aggregation is written here.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common

  @dimensions ~w(service user group member model provider agent)
  @period_labels Common.period_labels()

  schema do
    field(:dimension, {:enum, @dimensions}, required: true)
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
    field(:group_id, :string)
    field(:provider_id, :string)
    field(:limit, :integer, default: 20)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, dimension} <- Common.dimension_param(params, :dimension, @dimensions),
         {:ok, window} <- Common.resolve_window(params) do
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 20))
      rows = Common.breakdown_rows(dimension, window, params)

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          dimension: dimension,
          rows: rows |> Enum.take(limit) |> Common.serialize(),
          total_rows: length(rows),
          # Dinero = cobertura: el desglose del período viaja con la suya.
          cost_coverage: Common.serialize(Common.dimension_coverage(window))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
