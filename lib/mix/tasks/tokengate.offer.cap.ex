defmodule Mix.Tasks.Tokengate.Offer.Cap do
  @shortdoc "Explica el tope diario de las ofertas de un modelo: quién sirve y por qué"

  @moduledoc """
  Answers "I capped the offer and it does not bite" with the actual rows.

      mix tokengate.offer.cap gpt-4o
      mix tokengate.offer.cap <model-uuid>

  Prints, in the order the router walks them:

    * the model the name resolves to (a name and an alias are different rows);
    * every route of that model: priority, enabled, scope, provider, upstream
      model and the offer's daily cap;
    * per offer, the live counter — consumed today, cap, exhausted?, time to
      the UTC reset — read from the same `TokenBudget.status/2` the operator
      screen paints;
    * which `provider_model_id` actually served the last hour, so a cap on an
      offer that never serves is visible at a glance.

  Read-only: it queries and reads ETS, nothing else.
  """

  use Mix.Task

  import Ecto.Query

  alias Tokengate.Logs.RequestLog
  alias Tokengate.Providers
  alias Tokengate.Providers.ProviderLimits
  alias Tokengate.Repo

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config", [])

    # Se corre para LEER el diagnóstico: sin el SQL de cada query en la salida.
    Logger.configure(level: :warning)

    {:ok, _} = Application.ensure_all_started(:ecto_sql)

    start_repo =
      if Process.whereis(Tokengate.Repo), do: :already, else: Tokengate.Repo.start_link()

    {:ok, _pid} = start_repo

    # TokenBudget owns an ETS table; the reads below need it up.
    if Process.whereis(Tokengate.Limits.TokenBudget) == nil do
      {:ok, _} = Tokengate.Limits.TokenBudget.start_link()
    end

    try do
      case args do
        [name_or_id] -> report(name_or_id)
        _other -> Mix.shell().error("uso: mix tokengate.offer.cap <modelo-o-uuid>")
      end
    after
      Tokengate.Repo.stop()
    end
  end

  defp report(name_or_id) do
    model = resolve(name_or_id)

    if model == nil do
      Mix.shell().error("no encontré un modelo llamado #{inspect(name_or_id)} (ni como alias)")
    else
      routes = Providers.list_routes(model.id) |> Repo.preload(provider_model: [:provider])

      Mix.shell().info("modelo: #{model.name} · #{model.id}")
      Mix.shell().info("rutas:  #{length(routes)} (en el orden en que el router las camina)")
      Mix.shell().info("")

      if routes == [] do
        Mix.shell().info(
          "  NINGUNA ruta: el modelo no tiene ofertas, así que no hay tope que aplicar."
        )
      else
        Enum.each(routes, &print_route/1)
        print_first_servable(routes)
      end

      print_served(model.id)
    end
  end

  defp resolve(name_or_id) do
    Providers.get_model_by_name(name_or_id) || by_id(name_or_id)
  end

  defp by_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Tokengate.Providers.Model, uuid)
      :error -> nil
    end
  end

  defp print_route(route) do
    provider_model = route.provider_model
    provider = provider_model && provider_model.provider
    scope = Tokengate.Providers.ModelRoute.scope(route)

    Mix.shell().info(
      "  prio #{String.pad_leading(to_string(route.priority), 3)} · " <>
        "#{scope_label(scope)} · #{if route.enabled, do: "enabled", else: "DISABLED"} · " <>
        "#{provider_name(provider)} → #{provider_model && provider_model.upstream_model}"
    )

    case ProviderLimits.daily_limit(provider_model) do
      :none ->
        Mix.shell().info("      tope diario: SIN TOPE (ilimitado)")

      limit ->
        status = Tokengate.Limits.TokenBudget.status(provider_model.id, limit)

        Mix.shell().info(
          "      tope diario: #{fmt(status.unit, status.limit)} · " <>
            "consumido hoy: #{fmt(status.unit, status.used)} · " <>
            if(status.exhausted?,
              do: "AGOTADO, reabre en #{fmt_wait(status.resets_in)}",
              else:
                "queda #{fmt(status.unit, status.remaining)}, reinicia en #{fmt_wait(status.resets_in)}"
            )
        )
    end

    if provider_model == nil or provider.status != "active" do
      Mix.shell().info("      ¡esta oferta NO puede servir! (provider nil o status != active)")
    end
  end

  # The punchline: the router walks `priority ASC` and the FIRST servable
  # candidate takes the request. A cap on a route that never gets there reads
  # exactly like "the cap does not work".
  defp print_first_servable(routes) do
    case Enum.find(routes, &Tokengate.Routing.Candidates.servable?/1) do
      nil ->
        Mix.shell().info("")

        Mix.shell().info(
          "  ninguna ruta puede servir (enabled/provider status): el modelo no responde"
        )

      route ->
        provider_model = route.provider_model

        cap =
          case ProviderLimits.daily_limit(provider_model) do
            :none -> "SIN TOPE"
            limit -> "#{fmt(limit.unit, limit.amount)} de tope"
          end

        Mix.shell().info("")

        Mix.shell().info(
          "  el router intenta PRIMERO: #{provider_name(provider_model.provider)} → " <>
            "#{provider_model.upstream_model} (prio #{route.priority}, #{cap})"
        )
    end
  end

  # Which offer served the last hour: a cap on an offer that never serves looks
  # exactly like "the cap does not work".
  defp print_served(model_id) do
    rows =
      Repo.all(
        from l in RequestLog,
          where: l.model_id == ^model_id and l.inserted_at >= ago(1, "hour"),
          group_by: l.provider_model_id,
          select: {l.provider_model_id, count(l.id)},
          order_by: [desc: count(l.id)]
      )

    Mix.shell().info("")

    case rows do
      [] ->
        Mix.shell().info("última hora: sin requests para este modelo")

      rows ->
        Mix.shell().info("última hora, quién sirvió de verdad:")

        Enum.each(rows, fn {provider_model_id, count} ->
          Mix.shell().info("  #{count} requests → provider_model #{provider_model_id || "(nil)"}")
        end)
    end
  end

  defp scope_label(:global), do: "global"
  defp scope_label(:router), do: "router"
  defp scope_label(:service), do: "service"
  defp scope_label(:member), do: "member"
  defp scope_label(:group), do: "group"

  defp provider_name(nil), do: "(sin provider)"
  defp provider_name(provider), do: provider.name

  defp fmt(:tokens, value), do: "#{fmt_tokens(value)} tok"
  defp fmt(:usd, %Decimal{} = value), do: "$#{Decimal.to_string(value, :normal)}"
  defp fmt(_unit, nil), do: "—"

  defp fmt_tokens(nil), do: "—"
  defp fmt_tokens(value) when value >= 1_000_000, do: "#{Float.round(value / 1_000_000, 2)}M"
  defp fmt_tokens(value) when value >= 1_000, do: "#{Float.round(value / 1_000, 1)}k"
  defp fmt_tokens(value), do: to_string(value)

  defp fmt_wait(seconds) do
    hours = div(seconds, 3600)
    minutes = div(rem(seconds, 3600), 60)
    "#{hours}h #{minutes}m"
  end
end
