defmodule Tokengate.MCP.Tools.Analytics.ComparePeriods do
  @moduledoc """
  Explicit A/B between two arbitrary period labels, by dimension: each side
  gets its own KPI summary (read once) and, when a `dimension` is asked, its
  cost breakdown rows over that side's OWN window.

  Both windows resolve through `Tokengate.Periods.period_bounds/3` against the
  same clock, so the comparison is always two real reads — never a
  re-anchoring done by hand.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.StatsQueries

  @labels Enum.reject(Common.period_labels(), &(&1 == "custom"))
  @dimensions ~w(user group member model provider agent)

  schema do
    field(:period_a, {:enum, @labels}, required: true)
    field(:period_b, {:enum, @labels}, required: true)
    field(:dimension, {:enum, @dimensions})
    field(:timezone, :string)
    field(:limit, :integer, default: 10)
    field(:service_id, :string)
    field(:user_ids, {:list, :string})
    field(:member_ids, {:list, :string})
    field(:group_id, :string)
    field(:model_id, :string)
    field(:provider_id, :string)
  end

  # Scopes que `StatsQueries.summary/1` reconoce (sin `group_id`: el lado
  # rollup del hybrid summary no lo mapea — el breakdown sí lo acepta).
  @summary_scopes Common.summary_scopes()

  @impl true
  def execute(params, frame) do
    with {:ok, dimension} <- Common.dimension_param(params, :dimension, @dimensions),
         {:ok, window_a} <- label_window(params, :period_a),
         {:ok, window_b} <- label_window(params, :period_b) do
      Common.reply(
        %{
          period_a: Common.serialize(read_side(window_a, params, dimension)),
          period_b: Common.serialize(read_side(window_b, params, dimension))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # El mismo lector en los DOS lados — la comparación no es lógica nueva:
  # son dos llamadas idénticas con ventanas distintas.
  defp read_side(window, params, dimension) do
    summary = StatsQueries.summary(Common.window_opts(window, @summary_scopes))

    rows =
      if dimension do
        limit = Common.clamp_limit(Common.integer_param(params, :limit, 10))

        Common.breakdown_rows(dimension, window, params)
        |> Enum.take(limit)
        |> Common.serialize()
      end

    %{
      window: %{from: window.from, to: window.to, timezone: window.timezone},
      summary: Common.serialize(summary),
      rows: rows,
      cost_coverage: Common.serialize(Common.cost_coverage(window, @summary_scopes))
    }
  end

  # La etiqueta A o B va como `period` por la MISMA resolución que todos los
  # demás tools usan: una sola puerta hacia `Periods.period_bounds/3`.
  defp label_window(params, key) do
    period =
      case Common.param(params, key) do
        label when is_binary(label) -> label
        _ -> nil
      end

    # `period_a`/`period_b` son required en el schema; un nil solo puede
    # llegar por caller directo, donde `resolve_window` aplica su default.
    Common.resolve_window(%{:period => period, :timezone => Common.param(params, :timezone)})
  end
end
