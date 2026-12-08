defmodule Tokengate.MCP.Prompts.ProviderOptimization do
  @moduledoc """
  Provider optimization: what we pay per provider and model, what that buys in
  latency and errors, and where routing could move traffic without hurting.

  The order matters: cost first, then the quality that cost is buying, and only
  then a recommendation. A recommendation made from cost alone moves traffic
  onto a provider that answers 500s faster.
  """

  use Anubis.Server.Component, type: :prompt, name: "provider_optimization"

  alias Anubis.Server.Response
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:period, :string, default: "30d", description: "Ventana a analizar (7d | 30d | mtd)")
    field(:timezone, :string, description: "Zona IANA que define los bordes del período")
  end

  @impl true
  def description do
    "Optimización de proveedor: costo por proveedor/modelo, calidad vs precio y oportunidades de routing"
  end

  @impl true
  def get_messages(args, frame) do
    period = Common.param(args, :period) || "30d"
    tz = Common.param(args, :timezone) || "la zona por default del servidor"

    text = """
    Busca oportunidades de optimización de proveedor para el período
    `#{period}` (timezone #{tz}).

    1. `tokengate_analytics__cost_by_dimension` con dimension="provider" y limit=10 — el
       costo por proveedor con su participación.
    2. `tokengate_analytics__latency` — p50/p95 y TTFT del mismo período. Sirve para saber
       qué se está comprando con ese costo.
    3. `tokengate_analytics__errors` — tasa de error y fallbacks por proveedor.
    4. `tokengate_providers__list` — estado de las credenciales y límites efectivos.
    5. `tokengate_router__analytics` — ahorro del router vs directo y, sobre todo,
       `false_savings_signals`: un ahorro falso es peor que no ahorrar.
    6. `tokengate_analytics__cost_coverage` — si parte del gasto no tiene precio, cualquier
       comparación entre proveedores está incompleta.

    Reglas:

    * Nunca recomiendes mover tráfico mirando solo el costo: cruza latencia y
      errores. El proveedor más barato con p95 malo sale caro en reintentos.
    * Trata `false_savings_signals` como bloqueante: si el router está contando
      como ahorro los fallbacks que no sirvieron nada, la conclusión cambia.
    * Si `cost_coverage` no es completa, dilo y acota la recomendación a la parte
      que sí tiene precio.
    * Termina con 2-3 movimientos concretos y su riesgo, no con un ranking.
    """

    {:reply, Response.prompt() |> Response.user_message(text), frame}
  end
end
