defmodule Tokengate.MCP.Prompts.WeeklyCostReport do
  @moduledoc """
  Weekly cost report: the period's KPIs, the top spenders, the cost coverage and
  the budget risk — in that order, because coverage qualifies the number that
  came before it.

  The prompt exists so the agent does not improvise the sequence: asking "how
  much did we spend" and reaching for `tokengate_requests__list` is the classic wrong
  first move. It names the tools AND the shape of the answer.
  """

  use Anubis.Server.Component, type: :prompt, name: "weekly_cost_report"

  alias Anubis.Server.Response
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:period, :string,
      default: "7d",
      description: "Ventana a reportar (today | 24h | 7d | 30d | mtd | last_month)"
    )

    field(:timezone, :string, description: "Zona IANA que define los bordes del período")
  end

  @impl true
  def description do
    "Reporte semanal de costo: KPIs del período, top consumidores, cobertura de costo y riesgo de presupuesto"
  end

  @impl true
  def get_messages(args, frame) do
    period = Common.param(args, :period) || "7d"
    tz = Common.param(args, :timezone)
    scope = if tz, do: "timezone #{tz}", else: "la zona por default del servidor"

    text = """
    Arma el reporte de costo del período `#{period}` (#{scope}) usando el MCP de
    TokenGate. Sigue este orden y no improvises otro:

    1. `tokengate_analytics__period_summary` con period=#{period} — KPIs y deltas contra el
       período anterior. Cita el `period_resolved` que responda.
    2. `tokengate_analytics__top_spenders` con dimension="service" y dimension="user"
       (limit 5) — quién gasta.
    3. `tokengate_analytics__cost_coverage` con period=#{period} — qué parte del gasto tiene
       precio conocido. Si `unpriced` no es cero, dilo ANTES del total.
    4. `tokengate_analytics__budget_risk` — quién está por toparse con su límite.
    5. `tokengate_analytics__cost_by_dimension` con dimension="model" — concentración por
       modelo, solo si hace falta explicar el top.

    Reglas del reporte:

    * Nunca presentes un costo sin su cobertura: un $0 con `unpriced` alto es
      «no sabemos», no «no gastamos».
    * Distingue gasto real de presión de presupuesto: `monthly_pct` es consumo
      contra el techo, no factura.
    * No inventes cifras: si un tool no respondió, dilo con el error tal cual.
    * Cierra con dos o tres frases de conclusión, no con una lista de números.
    """

    {:reply, Response.prompt() |> Response.user_message(text), frame}
  end
end
