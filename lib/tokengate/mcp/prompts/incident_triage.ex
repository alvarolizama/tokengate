defmodule Tokengate.MCP.Prompts.IncidentTriage do
  @moduledoc """
  Incident triage: error rate, breakers, degraded credentials and the failed
  requests of the incident — in the order that narrows the blast radius.
  """

  use Anubis.Server.Component, type: :prompt, name: "incident_triage"

  alias Anubis.Server.Response
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:minutes, :integer, default: 30, description: "Ventana del incidente en minutos")
    field(:timezone, :string, description: "Zona IANA para leer las horas")
  end

  @impl true
  def description do
    "Triage de incidente: tasa de error, breakers, credenciales degradadas y las requests fallidas"
  end

  @impl true
  def get_messages(args, frame) do
    minutes = Common.integer_param(args, :minutes, 30)
    tz = Common.param(args, :timezone) || "la zona por default del servidor"

    text = """
    Estamos en un incidente en los últimos #{minutes} minutos (timezone #{tz}).
    Ve de lo general a lo específico, sin saltarte pasos:

    1. `tokengate_health__traffic` con minutes=#{minutes} — ¿cayó el tráfico o subió el
       error? Son incidentes distintos. Mira las DOS ventanas (5 min y la larga).
    2. `tokengate_health__providers` — breakers abiertos y credenciales degradadas. Un
       breaker abierto explica la caída mejor que cualquier tasa de error.
    3. `tokengate_analytics__errors` con la ventana del incidente — top de errores y costo
       desperdiciado.
    4. `tokengate_requests__top` con mode="failed" — las requests fallidas concretas.
    5. `tokengate_requests__get` sobre la más representativa — el detalle de UNA, no de
       todas.
    6. `tokengate_maintenance__status` — ¿la cobertura del rollup está sana, o estamos
       leyendo un hueco de datos como si fuera una caída?

    Reglas:

    * No confundas causa con síntoma: «más errores 429» puede ser el proveedor
      protegiéndose, no el proveedor caído.
    * Si el paso 6 muestra cobertura rota, dilo ANTES de las conclusiones: un
      hueco de agregación se ve igual que una caída.
    * No ejecutes ningún tool destructivo ni de escritura durante el triage.
    * Cierra con: qué se rompió, a quién afectó y el siguiente paso concreto.
    """

    {:reply, Response.prompt() |> Response.user_message(text), frame}
  end
end
