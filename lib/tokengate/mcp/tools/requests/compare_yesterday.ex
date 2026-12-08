defmodule Tokengate.MCP.Tools.Requests.CompareYesterday do
  @moduledoc """
  «¿Vamos bien?» — today so far against the SAME elapsed stretch of yesterday.

  Readers: `Tokengate.Logs.today_summary/1` (local-midnight → now, one index
  range scan) and `Tokengate.Logs.yesterday_same_elapsed_summary/1` (the same
  number of seconds into yesterday, read through `StatsQueries.summary/1` so it
  hits the hourly rollup). The deltas are presentation arithmetic over those
  two reads (`Activity.delta_pct/2`), and the cost coverage of today rides
  along: a `$0` today without coverage is ambiguous.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Periods

  schema do
    field(:timezone, :string, description: "IANA zone that defines «today»")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, tz} <- Common.timezone_param(params) do
      today = Logs.today_summary(tz)
      yesterday = Logs.yesterday_same_elapsed_summary()

      Common.reply(
        %{
          timezone: tz,
          today: Common.serialize(today),
          yesterday_same_elapsed: Common.serialize(yesterday),
          deltas: deltas(today, yesterday),
          cost_coverage: Common.serialize(coverage(tz))
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # La cobertura se mide sobre el MISMO tramo que respondió el resumen: desde
  # la medianoche local del sujeto hasta ahora, no un día UTC.
  defp coverage(tz) do
    from = Periods.start_of_day_utc(tz)
    Rollup.cost_coverage(from: from, to: DateTime.utc_now())
  end

  # Los dos lectores son hermanos pero no hablan igual: `today_summary/1`
  # publica `requests_total` y `yesterday_same_elapsed_summary/1` publica
  # `request_count`. Leer una sola llave devolvía `nil` en un lado y el delta
  # desaparecía sin error — se normaliza aquí, en el borde, y no se toca el
  # lector que ya consumen los dashboards.
  defp deltas(today, yesterday) do
    %{
      cost_usd: Activity.delta_pct(Map.get(today, :cost_usd), Map.get(yesterday, :cost_usd)),
      requests: Activity.delta_pct(requests_of(today), requests_of(yesterday))
    }
    |> Common.serialize()
  end

  defp requests_of(summary),
    do: Map.get(summary, :request_count) || Map.get(summary, :requests_total)
end
