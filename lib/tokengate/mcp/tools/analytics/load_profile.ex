defmodule Tokengate.MCP.Tools.Analytics.LoadProfile do
  @moduledoc """
  Load shape of the period: peak concurrency (sweep over start/end events),
  busiest hours and minutes, and the per-minute request series of the last N
  minutes.

  Readers: `Rollup.peak_concurrency/2`, `StatsQueries.busiest_hours/2`,
  `Rollup.busiest_minutes/2` and `Logs.requests_per_minute/1`. The per-minute
  series is a LIVE read (last `minutes` from now, not from the resolved
  window) — the response says so, porque es la única forma en que el lector
  existe; las horas/minutos más cargados sí se acotan a la ventana.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries

  @period_labels Common.period_labels()

  schema do
    field(:period, {:enum, @period_labels}, default: "week")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:group_id, :string)
    field(:limit, :integer, default: 5)
    # Ventana en vivo del requests-per-minute (lectores crudos del dashboard).
    field(:rate_minutes, :integer, default: 60)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, window} <- Common.resolve_window(params) do
      group_id = Common.param(params, :group_id)
      limit = Common.clamp_limit(Common.integer_param(params, :limit, 5))
      rate_minutes = Common.integer_param(params, :rate_minutes, 60)

      opts = Common.window_opts(window) ++ [limit: limit]

      Common.reply(
        %{
          period_resolved: Common.period_resolved(window),
          # pico de in-flight estimado (sweep line del lector).
          peak_concurrency: Common.serialize(Rollup.peak_concurrency(group_id, opts)),
          busiest_hours: Common.serialize(StatsQueries.busiest_hours(group_id, opts)),
          busiest_minutes: Common.serialize(Rollup.busiest_minutes(group_id, opts)),
          # Estas dos series traen `cost_usd`: sin cobertura, un cero se lee
          # como "no costó nada" cuando puede ser "no está valorizado".
          cost_coverage: Common.serialize(Common.cost_coverage(window)),
          # Lectura EN VIVO (por diseño del lector): los últimos N minutos.
          requests_per_minute: %{
            minutes: rate_minutes,
            note: "live read of the last N minutes, not the resolved period",
            series: Common.serialize(Logs.requests_per_minute(rate_minutes))
          }
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end
end
