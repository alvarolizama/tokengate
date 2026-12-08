defmodule Tokengate.MCP.Prompts.BudgetRiskReview do
  @moduledoc """
  Budget risk review: who runs out of spending path this week and what to do
  about it — a decision prompt, not a report prompt.
  """

  use Anubis.Server.Component, type: :prompt, name: "budget_risk_review"

  alias Anubis.Server.Response
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:min_pct, :integer, default: 80, description: "Umbral de % de límite mensual consumido")
    field(:timezone, :string, description: "Zona IANA que define el mes y el día")
  end

  @impl true
  def description do
    "Revisión de riesgo de presupuesto: quién se topa con su techo esta semana y qué hacer"
  end

  @impl true
  def get_messages(args, frame) do
    min_pct = Common.integer_param(args, :min_pct, 80)
    tz = Common.param(args, :timezone) || "la zona por default del servidor"

    text = """
    Revisa el riesgo de presupuesto con timezone #{tz} y umbral #{min_pct} %.

    1. `tokengate_analytics__budget_risk` con min_pct=#{min_pct} — la lista de sujetos en
       riesgo, con `monthly_spend_usd`, `monthly_limit_usd`, `monthly_pct`,
       `remaining_topup_usd` y `has_path?`.
    2. Para CADA sujeto en riesgo, `tokengate_subjects__get` con su kind e id — para ver si
       el límite es propio o heredado del perfil, y cuántas keys tiene.
    3. `tokengate_topups__list` de los sujetos sin `has_path?` — para saber si un top-up
       todavía los salva o el próximo request responde 402.

    Reglas:

    * `has_path? = false` significa que el proxy ya responde 402 a ese sujeto:
      es un incidente, no una advertencia. Ponlo primero.
    * Un sujeto con `unlimited_spend` no es riesgo aunque su gasto sea alto.
    * No propongas subir límites sin decir el consumo real del mes y el
      remanente; una recomendación sin esos dos números no sirve.
    * Si hay que actuar, di exactamente qué tool y qué argumentos usarías
      (`tokengate_subjects__set_limit`), pero NO lo ejecutes: proponlo.
    """

    {:reply, Response.prompt() |> Response.user_message(text), frame}
  end
end
