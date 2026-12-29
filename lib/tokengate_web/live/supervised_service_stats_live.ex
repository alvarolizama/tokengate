defmodule TokengateWeb.SupervisedServiceStatsLive do
  @moduledoc """
  Full read-only stats for **one** supervised service.

  This is the drill-down of `/services/supervised`: the summary card answers
  "how is this service doing?" in one line, and this page answers "what exactly
  happened?" — the same stats body the admin sees at `/stats/services/:id`
  (API key selector, KPI strip, per-key table, model × key pivot, log filters
  and request stream), plus the read-only configuration (API key prefix,
  limits, granted models) and who else supervises it.

  El cuerpo de stats vive en `TokengateWeb.ServiceStatsBody` — una sola fuente
  de markup, carga y helpers para las dos vistas. Este módulo sólo se queda con
  el header, el badge de solo lectura, el acceso por supervisión y el realtime.

  ## Reading order (the same one as the personal dashboard)

  The supervisor opens the page and the FIRST thing they see is the service's
  own consumption of the period, then how it compares, then the rest of the
  stats body:

      * the header: the service, the read-only badge, who else supervises it and
        the canonical period selector (the period travels in the URL)
      * "Service consumption" (`activity_totals` + `activity_chart`, then "By
        model" and "By key"): what the window cost, consumed and served, with
        the change against the window before, the service's series, its models
        and what each key spent
      * "Service position" (`activity_position`): rank among services and share
        of the instance for requests and for cost, and one row per model
      * "What the other services consumed" (`activity_top`): the peers' ranking,
        this service's row highlighted
      * the shared stats body (key selector, KPI strip, per-key table, model ×
        key pivot, log filters, request stream) and the read-only configuration

  Everything above the body comes out of ONE call to
  `Tokengate.Metrics.Activity.for_subject({:service, id}, …)` per period, cached
  in `Tokengate.Metrics.DashboardCache` (5s TTL, keyed by service, period and
  timezone) and computed by an async task: the first paint never waits on
  Postgres.

  ## Access

  Nothing but a live `service_supervisors` row for **this** service opens this
  page: neither a global role nor supervising a *different* service is enough.
  The check runs on every mount (socket reconnects included), and an open view
  navigates away the instant the row is removed — `Accounts.remove_service_supervisor/2`
  broadcasts `{:supervisor_removed, service_id}` on
  `Accounts.supervised_services_topic/1`.

  ## Read-only contract

  Same as the list view: no mutation callback exists, and the `:read_only` hook
  halts every event except the read-only allowlist (`load_more` pagination, the
  app-wide `set-timezone` selector and the two view-only filters of the shared
  body: `set_key` and `filter`). The period is switched through `patch`
  navigation, which does not go through events at all.
  """

  use TokengateWeb, :live_view
  require Logger

  # The period selector is the SAME canonical one as /stats and the personal
  # dashboard: one source for the four windows and their labels.
  import TokengateWeb.StatsHelpers, only: [period_selector: 1]

  alias Tokengate.Accounts
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Periods
  alias Tokengate.Providers
  alias TokengateWeb.ActivityChart
  alias TokengateWeb.ActivityConsumers
  alias TokengateWeb.ActivityPosition
  alias TokengateWeb.ActivityTop
  alias TokengateWeb.ActivityTotals
  alias TokengateWeb.ServiceStatsBody
  alias TokengateWeb.StatsHelpers, as: Stats

  # Every /stats page opens on the same window as the hub. The value is the
  # ONE default of the /stats area (TokengateWeb.StatsHelpers), shared with
  # the other three LiveViews of the section.
  @default_period TokengateWeb.StatsHelpers.default_period()

  @page_size 25
  @summary_refresh_interval_ms 2_000

  # Events that do not touch service state and stay allowed on a read-only
  # page: pagination, the app-wide timezone selector, the view-only filters of
  # the shared stats body (key scope + log filters) and the two view-only
  # controls of the activity cards (chart metric, ranking order). Everything
  # else is halted by the hook.
  @allowed_events [
    "load_more",
    "set-timezone",
    "set_key",
    "filter",
    "chart_metric",
    "sort_top"
  ]

  # The chart's metric selector travels as a string in the payload; the map is
  # the allowlist, so a forged value can never become an atom.
  @chart_metrics %{"requests" => :requests, "tokens" => :tokens, "cost" => :cost}
  @top_sorts %{"cost" => :cost, "requests" => :requests}

  # Tabs del detalle (supervisado): overview, finops, logs en vivo y config
  # read-only. Lista única en `ServiceStatsBody.tabs/2` (también la usa el
  # admin) — este LiveView sólo declara que sí tiene config.
  @tabs ServiceStatsBody.tabs(true, true)

  @impl true
  def mount(%{"service_id" => service_id}, _session, socket) do
    user = socket.assigns.current_user

    case fetch_service(service_id) do
      nil ->
        {:ok, deny(socket, gettext("That service does not exist."))}

      service ->
        if Accounts.supervises_service?(user.id, service.id) do
          if connected?(socket) do
            Phoenix.PubSub.subscribe(
              Tokengate.PubSub,
              Accounts.supervised_services_topic(user.id)
            )

            # Same realtime feed as the admin view: new requests land in the
            # stream and coalesce a summary recompute.
            Phoenix.PubSub.subscribe(Tokengate.PubSub, "logs:new")
          end

          granted_models = Providers.granted_models_by_service([service.id])

          {:ok,
           socket
           |> assign(:denied?, false)
           |> assign(:page_title, "Stats · #{service.name} · Tokengate")
           |> assign(:service, service)
           |> assign(:granted_models, granted_models)
           |> assign(
             :models,
             granted_models |> Map.values() |> List.flatten() |> Providers.models_by_ids()
           )
           |> assign(:supervisors, Accounts.service_supervisors(service.id))
           |> assign(:period, @default_period)
           |> assign(:timezone, socket.assigns[:timezone] || "Etc/UTC")
           # Todas las keys del servicio (revocadas incluidas) — la fuente de
           # las filas de la tabla de API keys del cuerpo compartido.
           |> assign(:service_api_keys, Accounts.list_api_keys_for_service_all(service.id))
           |> assign(:key_filter, "all")
           |> assign(:key_filter_form, to_form(%{"key_id" => "all"}, as: :key_filter))
           |> assign(:summary, ServiceStatsBody.default_summary())
           |> assign(:key_rows, [])
           |> assign(:model_breakdown, %{rows: [], key_labels: %{}})
           |> assign(:filters, ServiceStatsBody.default_filters())
           |> assign(:form, to_form(ServiceStatsBody.default_filters(), as: :filter))
           |> assign(:cursor, nil)
           |> assign(:has_more, false)
           # El stream no es enumerable: `.table` necesita el flag explícito
           # para el empty-state (lo recalcula `ServiceStatsBody.apply_logs/3`).
           |> assign(:logs_empty?, true)
           |> assign(:page_size, @page_size)
           |> assign(:summary_refresh_scheduled, false)
           |> assign(:load_error, nil)
           |> assign(:stats_loading, false)
           |> assign(:tab, "overview")
           |> assign(:usage_series, [])
           |> assign(:spend_total_usd, Decimal.new(0))
           |> assign(:finops_summary, ServiceStatsBody.default_finops_summary())
           |> assign(:finops_series, [])
           |> assign(:finops_prev_overview, nil)
           |> assign(:tabs, @tabs)
           # El bundle de actividad del sujeto (el mismo que lee el dashboard
           # personal). Arranca en nil: el primer paint pinta el esqueleto y
           # `handle_params/3` lo carga async después del mount conectado.
           |> assign(:activity, nil)
           |> assign(:activity_loading, true)
           |> assign(:activity_metric, :cost)
           |> assign(:top_sort, :cost)
           |> assign(:displayed_activity_period, nil)
           # El cuerpo compartido lee `@streams.logs`: la carga async llega
           # después del primer render (estático y conectado), así que el
           # stream se registra vacío aquí y `apply_bundle/2` lo rellena.
           |> stream(:logs, [], reset: true)
           |> attach_read_only_hook()}
        else
          {:ok, deny(socket, gettext("You do not supervise that service."))}
        end
    end
  end

  ## No supervisor row for this service → no detail. The page renders a denied
  ## placeholder (so the dead render is always valid) and sends the client back
  ## to the supervised list, where the hook decides whether the user still has
  ## anything to see at all.
  defp deny(socket, message) do
    socket
    |> assign(:denied?, true)
    |> assign(:page_title, gettext("No access") <> " · Tokengate")
    |> put_flash(:error, message)
    |> push_navigate(to: ~p"/services/supervised")
  end

  defp attach_read_only_hook(socket) do
    attach_hook(socket, :read_only, :handle_event, fn event, _params, socket ->
      if event in @allowed_events do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("This view is read-only."))}
      end
    end)
  end

  ## Params / period ------------------------------------------------------

  # `service_id` comes from the URL: a non-UUID value used to reach Ecto as a
  # binary_id and raised `CastError` inside mount, killing the LiveView.
  defp fetch_service(service_id) when is_binary(service_id) do
    case Ecto.UUID.cast(service_id) do
      {:ok, uuid} -> Accounts.get_service(uuid)
      :error -> nil
    end
  end

  defp fetch_service(_service_id), do: nil

  @impl true
  def handle_params(params, _uri, socket) do
    if socket.assigns.denied? do
      {:noreply, socket}
    else
      key_filter = parse_key_filter(params["key_id"], socket.assigns.service_api_keys)
      period = parse_period(params["period"])

      socket =
        socket
        |> assign(:period, period)
        |> assign(:tab, parse_tab(params["tab"]))
        |> assign(:key_filter, key_filter)
        |> assign(:key_filter_form, to_form(%{"key_id" => key_filter}, as: :key_filter))

      # A patch that lands on the period already on screen (a tab switch, the
      # same period re-clicked) must not re-read the subject bundle: the cards
      # already show it.
      socket =
        if socket.assigns.displayed_activity_period == period do
          socket
        else
          load_activity_async(socket)
        end

      {:noreply, load_bundle(socket)}
    end
  end

  defp parse_period(period) do
    if period in TokengateWeb.StatsHelpers.canonical_periods(), do: period, else: @default_period
  end

  # Deep-link (?tab=): un tab desconocido cae a overview, nunca explota.
  defp parse_tab(tab), do: if(tab in @tabs, do: tab, else: "overview")

  # `?key_id=` conservado por los links de tab/periodo. Un id ajeno al
  # servicio (o "all") cae a "all": el scope nunca inventa una key.
  defp parse_key_filter(nil, _api_keys), do: "all"
  defp parse_key_filter("all", _api_keys), do: "all"

  defp parse_key_filter(key_id, api_keys) when is_binary(key_id) do
    if Enum.any?(api_keys, &(&1.id == key_id)), do: key_id, else: "all"
  end

  defp parse_key_filter(_key_id, _api_keys), do: "all"

  ## Revocation -----------------------------------------------------------

  ## Removing the user as supervisor of this service closes the page: the
  ## detail exists only while the row does.
  @impl true
  def handle_info({:supervisor_removed, service_id}, socket) do
    if socket.assigns.service.id == service_id do
      {:noreply,
       socket
       |> put_flash(:error, gettext("You no longer supervise this service."))
       |> push_navigate(to: ~p"/services/supervised")}
    else
      {:noreply, socket}
    end
  end

  ## Real-time -------------------------------------------------------------

  ## Same feed and coalescing as the admin view: only logs of THIS service that
  ## pass the active filters/key scope enter the stream, and at most one
  ## summary recompute per interval per connected LiveView.
  def handle_info({:new_log, log}, socket) do
    if log.service_id == socket.assigns.service.id and
         ServiceStatsBody.log_matches_filters?(
           log,
           socket.assigns.filters,
           socket.assigns.timezone,
           socket.assigns.key_filter
         ) do
      socket =
        socket
        |> stream_insert(:logs, log, at: 0, limit: @page_size)
        |> assign(:logs_empty?, false)

      socket =
        if socket.assigns[:summary_refresh_scheduled] do
          socket
        else
          Process.send_after(self(), :refresh_summary, @summary_refresh_interval_ms)
          assign(socket, :summary_refresh_scheduled, true)
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:refresh_summary, socket) do
    {:noreply,
     socket
     |> assign(:summary_refresh_scheduled, false)
     |> refresh_realtime_slice()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  ## Events ---------------------------------------------------------------

  @impl true
  def handle_event("set_key", %{"key_filter" => %{"key_id" => key_id}}, socket) do
    known_ids = MapSet.new(socket.assigns.service_api_keys, & &1.id)

    if key_id == "all" or MapSet.member?(known_ids, key_id) do
      {:noreply,
       socket
       |> assign(:key_filter, key_id)
       |> assign(:key_filter_form, to_form(%{"key_id" => key_id}, as: :key_filter))
       |> assign(:cursor, nil)
       |> load_bundle()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_key", _params, socket), do: {:noreply, socket}

  def handle_event("filter", params, socket) do
    # A forged payload without the nested map must not raise. The "Desde"/
    # "Hasta" strings are parsed to UTC datetimes by `ServiceStatsBody` (dropped
    # when they do not parse), so a bad date never reaches Ecto as a string.
    filter_params =
      case Map.get(params, "filter") do
        %{} = given -> Map.merge(ServiceStatsBody.default_filters(), given)
        _ -> ServiceStatsBody.default_filters()
      end

    socket =
      socket
      |> assign(:filters, filter_params)
      |> assign(:form, to_form(filter_params, as: :filter))
      |> assign(:cursor, nil)
      |> ServiceStatsBody.load_logs(:reset)

    {:noreply, socket}
  end

  def handle_event("load_more", _params, socket) do
    if socket.assigns.has_more do
      {:noreply, ServiceStatsBody.load_logs(socket, :more)}
    else
      {:noreply, socket}
    end
  end

  # The chart's metric selector: the bundle is already loaded, so switching the
  # metric is an assign, never a query.
  def handle_event("chart_metric", %{"metric" => metric}, socket) when is_binary(metric) do
    case Map.fetch(@chart_metrics, metric) do
      {:ok, metric} -> {:noreply, assign(socket, :activity_metric, metric)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("chart_metric", _params, socket), do: {:noreply, socket}

  # The services' ranking re-sorts in memory: one bundle per period, and the
  # toggle only decides the order the already-loaded rows render in.
  def handle_event("sort_top", %{"sort" => sort}, socket) when is_binary(sort) do
    case Map.fetch(@top_sorts, sort) do
      {:ok, sort} -> {:noreply, assign(socket, :top_sort, sort)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("sort_top", _params, socket), do: {:noreply, socket}

  ## Data loading ---------------------------------------------------------

  ## Carga inicial del período en una tarea (`start_async`), igual que el
  ## admin en `/stats`: el socket responde sin bloquearse en las queries y el
  ## resultado entra en un `handle_async/3`. El cuerpo compartido calcula y
  ## aplica — acá sólo se arma el viaje.
  defp load_bundle(socket) do
    stats_params = ServiceStatsBody.stats_params(socket.assigns)

    # Los logs solo se leen desde el tab Live logs: el Overview carga
    # KPIs/desglose/tendencia sin la query de logs que nadie está mirando.
    # Volver al tab de logs siempre refresca (siempre fresco, nunca stale).
    logs_params =
      if socket.assigns.tab == "logs", do: ServiceStatsBody.logs_params(socket.assigns)

    socket
    |> assign(:load_error, nil)
    |> assign(:stats_loading, true)
    |> start_async(:service_bundle, fn ->
      ServiceStatsBody.compute_bundle(stats_params, logs_params)
    end)
  end

  # Live tick from `logs:new`: refreshes ONLY the 5-minute realtime block. The
  # period bundle (summary core, key stats, model pivot, trend, FinOps) keeps
  # its `StatsFreshness` TTL and is not re-run here.
  defp refresh_realtime_slice(socket) do
    service_id = socket.assigns.service.id
    key_filter = socket.assigns.key_filter

    start_async(socket, :supervised_realtime, fn ->
      ServiceStatsBody.realtime_slice(service_id, key_filter)
    end)
  end

  ## El bundle de actividad del sujeto: camino rápido = hit del caché (cero
  ## queries, se aplica en el acto); camino lento = `start_async/3`, así el
  ## render (primer paint incluido) nunca espera a Postgres. La tarea captura
  ## sólo valores planos (service_id, period, timezone), nunca el socket.
  defp load_activity_async(socket) do
    service = socket.assigns.service
    period = socket.assigns[:period] || @default_period
    timezone = socket.assigns[:timezone] || "Etc/UTC"
    cache_key = activity_cache_key(service.id, period, timezone)

    case DashboardCache.fetch(cache_key) do
      {:ok, bundle} ->
        apply_activity_bundle(socket, bundle)

      :miss ->
        if connected?(socket) do
          socket
          |> assign(:activity_loading, true)
          |> start_async(:service_activity, fn ->
            bundle =
              DashboardCache.fetch_or_compute(cache_key, fn ->
                compute_activity_bundle(service.id, period, timezone)
              end)

            {period, bundle}
          end)
        else
          socket
        end
    end
  end

  # La llave lleva el SUJETO, la ventana y la zona — nunca el socket: dos
  # supervisores del mismo servicio comparten un cómputo por TTL, y el id en la
  # llave impide que el bundle de un servicio se sirva a otro.
  defp activity_cache_key(service_id, period, timezone) do
    DashboardCache.build_key({:supervised_service_activity, service_id}, period, timezone)
  end

  # El camino caro: sólo en un miss del caché, dentro de la tarea async.
  defp compute_activity_bundle(service_id, period, timezone) do
    %{from: from, to: to} = Periods.period_bounds(period, timezone)

    Activity.for_subject({:service, service_id}, from: from, to: to)
  end

  # Camino barato: sólo assigns, ninguna query. Registra qué período está en
  # pantalla para que un patch al mismo período no vuelva a leer.
  defp apply_activity_bundle(socket, bundle) do
    socket
    |> assign(:activity, bundle)
    |> assign(:displayed_activity_period, socket.assigns[:period])
    |> assign(:activity_loading, false)
  end

  ## El bundle llegó: stats + primera página del stream en un solo diff.
  @impl true
  def handle_async(:service_bundle, {:ok, bundle}, socket) do
    {:noreply,
     socket
     |> ServiceStatsBody.apply_bundle(bundle)
     |> assign(:stats_loading, false)
     |> assign(:load_error, nil)}
  end

  ## La tarea murió (timeout de las queries frías o una query explotada): no se
  ## finge éxito — se muestra el aviso y lo visible sigue siendo el período
  ## anterior. El motivo original ya está en el log.
  def handle_async(:service_bundle, {:exit, reason}, socket) do
    require Logger
    Logger.warning("supervised service stats load failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:stats_loading, false)
     |> assign(:load_error, :load_failed)}
  end

  def handle_async(:service_stats, {:ok, stats}, socket) do
    {:noreply, assign(socket, stats)}
  end

  def handle_async(:service_stats, {:exit, reason}, socket) do
    Logger.warning("supervised service stats refresh failed: #{inspect(reason)}")
    {:noreply, socket}
  end

  # The live tick updated ONLY the 5-minute block: the period summary, the key
  # table, the model pivot, the trend and FinOps are untouched.
  def handle_async(:supervised_realtime, {:ok, realtime}, socket) do
    {:noreply, update(socket, :summary, fn s -> Map.put(s || %{}, :realtime_5min, realtime) end)}
  end

  def handle_async(:supervised_realtime, {:exit, reason}, socket) do
    Logger.warning("supervised service stats realtime refresh failed: #{inspect(reason)}")
    {:noreply, socket}
  end

  # Stale-result guard: the supervisor may have switched periods again while
  # the task was in flight. The newest request owns the socket; a late arrival
  # is dropped so an older period never overwrites a newer one.
  def handle_async(:service_activity, {:ok, {period, bundle}}, socket) do
    if socket.assigns[:period] == period do
      {:noreply, apply_activity_bundle(socket, bundle)}
    else
      {:noreply, socket}
    end
  end

  # The bundle died: the stats body still loads on its own, so the cards stay
  # in their skeleton/previous state and the reason is logged; nothing here
  # pretends a period loaded.
  def handle_async(:service_activity, {:exit, reason}, socket) do
    require Logger
    Logger.warning("supervised service activity load failed: #{inspect(reason)}")
    {:noreply, assign(socket, :activity_loading, false)}
  end

  ## Template helpers -----------------------------------------------------

  defp limit_label(%{unlimited_spend: true}), do: gettext("Unlimited credit")

  defp limit_label(%{monthly_spend_limit_usd: %Decimal{} = limit}),
    do: gettext("Cap $%{amount}/month", amount: Decimal.to_string(limit))

  defp limit_label(_service), do: gettext("No budget") <> " " <> gettext("(top-ups only)")

  defp supervisor_label(%{user: %{name: name, email: email}}) when is_binary(name),
    do: "#{name} · #{email}"

  defp supervisor_label(%{user: %{email: email}}), do: email
  defp supervisor_label(_), do: "—"

  # Who else watches this service, in one line of the header: the roster keeps
  # living in the Config tab; this is the at-a-glance answer the brief asks for.
  defp supervisors_summary([]), do: "—"

  defp supervisors_summary(supervisors),
    do: supervisors |> Enum.map(&supervisor_label/1) |> Enum.join(" · ")

  # The header selector keeps the active tab/key scope when the supervisor
  # switches period, so a deep link into the logs tab is not lost.
  defp period_extra_query("overview", "all"), do: ""

  defp period_extra_query(tab, key_filter) do
    tab_query = if tab != "overview", do: "&tab=#{tab}", else: ""
    key_query = if key_filter != "all", do: "&key_id=#{key_filter}", else: ""
    tab_query <> key_query
  end

  @doc """
  The window of the bundle as `from → to`, in the user's timezone. The band and
  the chart both label themselves with it, so two blocks of the same period can
  never disagree about which days they cover.
  """
  def window_label(%{window: %{from: from, to: to}}, timezone)
      when not is_nil(from) and not is_nil(to) do
    "#{format_window_day(from, timezone)} → #{format_window_day(to, timezone)}"
  end

  def window_label(_bundle, _timezone), do: nil

  @doc """
  The step the subject's series was cut in (`:hour` up to a week, `:day`
  beyond it), read off the bundle itself: the page never guesses.
  """
  def series_interval(%{series: [%{interval: interval} | _rest]}), do: interval
  def series_interval(_bundle), do: :hour

  # The chart's own edge labels, read off the bundle's window (never guessed).
  defp range_label(%{window: %{from: from}}) when not is_nil(from),
    do: Calendar.strftime(from, "%b %d, %H:%M")

  defp range_label(_bundle), do: nil

  defp end_label(%{window: %{to: to}}, :hour) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d, %H:%M")

  defp end_label(%{window: %{to: to}}, _interval) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d")

  defp end_label(_bundle, _interval), do: nil

  defp format_window_day(%DateTime{} = dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, local} -> Calendar.strftime(local, "%b %d, %H:%M")
      _other -> Calendar.strftime(dt, "%b %d, %H:%M")
    end
  end

  defp format_window_day(%NaiveDateTime{} = dt, _timezone),
    do: Calendar.strftime(dt, "%b %d, %H:%M")

  ## Render ---------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.dashboard
      flash={@flash}
      current_scope={@current_user}
      impersonator={@impersonator}
      current_path={@current_path}
    >
      <div
        :if={@denied?}
        id="supervised-service-denied"
        class="card bg-base-100 border border-base-300"
      >
        <div class="card-body items-center text-center py-12">
          <.icon name="hero-lock-closed" class="w-12 h-12 text-base-content/30" />
          <h3 class="text-lg font-semibold mt-2">{gettext("No access to this service.")}</h3>
        </div>
      </div>

      <div :if={not @denied?} class="space-y-6">
        <header class="flex flex-wrap items-start justify-between gap-4 pb-4">
          <div>
            <div class="flex items-center gap-2 text-xs text-base-content/60">
              <.link navigate={~p"/services/supervised"} class="hover:underline">
                {gettext("Supervised services")}
              </.link>
              <span>›</span>
              <span>{gettext("Full stats")}</span>
            </div>
            <h1 class="text-lg font-semibold leading-8 mt-1 flex items-center gap-2">
              {@service.name}
              <span class="badge badge-ghost badge-sm" id="supervised-service-readonly">
                <.icon name="hero-eye" class="w-3 h-3 mr-1" /> {gettext("Read-only")}
              </span>
            </h1>
            <p class="text-sm text-base-content/70">
              {gettext("Budget:")} {limit_label(@service)}
            </p>
            <p
              id="service-supervisors-summary"
              class="text-xs text-base-content/50 mt-1 flex items-center gap-1.5"
            >
              <.icon name="hero-user" class="w-3.5 h-3.5 shrink-0" />
              <span>
                {gettext("Supervised by")}
                <span class="text-base-content/70">{supervisors_summary(@supervisors)}</span>
              </span>
            </p>
          </div>

          <%!-- The period lives in the URL (`?period=week`), exactly as on the
               personal dashboard. The shared selector is the only one on the
               page: the stats body hides its own (it would be a second copy
               of the same control). --%>
          <div class="flex items-center gap-3">
            <span
              :if={@activity_loading and @activity != nil}
              class="loading loading-spinner loading-sm text-primary"
              id="service-activity-loading"
              title={gettext("Refreshing metrics…")}
            ></span>
            <.period_selector
              target={~p"/services/supervised/#{@service.id}"}
              period={@period}
              id="activity-period-selector"
              extra_query={period_extra_query(@tab, @key_filter)}
            />
          </div>
        </header>

        <%!-- ================= B. Consumo del servicio ================= --%>
        <section id="service-consumption" class="space-y-4">
          <div class="flex flex-wrap items-baseline justify-between gap-2">
            <h2 class="text-lg font-semibold text-base-content">
              {gettext("Service consumption")}
            </h2>
            <span class="text-xs text-base-content/50" id="service-consumption-window">
              {window_label(@activity, @timezone)}
            </span>
          </div>

          <div
            :if={@activity == nil}
            id="service-activity-skeleton"
            class="space-y-4"
            aria-busy="true"
            aria-live="polite"
          >
            <div class="grid grid-cols-1 sm:grid-cols-3 gap-4">
              <div
                :for={i <- 1..3}
                class="card bg-base-100 border border-base-300 shadow-sm animate-pulse"
                data-skeleton={i}
              >
                <div class="card-body p-5 space-y-3">
                  <div class="h-3 w-24 rounded bg-base-300"></div>
                  <div class="h-7 w-32 rounded bg-base-300"></div>
                  <div class="h-2 w-20 rounded bg-base-200"></div>
                </div>
              </div>
            </div>
            <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
              <div
                :for={i <- 1..2}
                class="card bg-base-100 border border-base-300 shadow-sm animate-pulse"
                data-skeleton-chart={i}
              >
                <div class="card-body p-5 space-y-3">
                  <div class="h-3 w-20 rounded bg-base-300"></div>
                  <div class="h-40 rounded bg-base-200"></div>
                </div>
              </div>
            </div>
            <span class="sr-only">{gettext("Loading metrics…")}</span>
          </div>

          <%= if @activity do %>
            <% bundle = @activity %>
            <%= if bundle.totals.requests == 0 do %>
              <div
                id="service-empty-state"
                class="flex flex-col items-center justify-center py-10 text-center card bg-base-100 border border-base-300 shadow-sm"
              >
                <div class="w-20 h-20 rounded-full bg-base-300 flex items-center justify-center mb-4">
                  <.icon name="hero-chart-bar" class="w-10 h-10 text-base-content/40" />
                </div>
                <h3 class="text-lg font-semibold text-base-content">
                  {gettext("No requests yet")}
                </h3>
                <p class="mt-2 text-sm text-base-content/60 max-w-md px-4">
                  {gettext("This service has no requests in this period.")}
                </p>
              </div>
            <% end %>

            <ActivityTotals.activity_totals
              id="service-totals"
              mode={:period}
              window_label={window_label(bundle, @timezone)}
              totals={bundle.totals}
              previous={bundle.previous}
              deltas={bundle.deltas}
              providers={[]}
              show_split={false}
              show_breaker_opens={false}
            />

            <ActivityChart.activity_chart
              id="service-chart"
              interval={series_interval(bundle)}
              series={bundle.series}
              metric={@activity_metric}
              range_label={range_label(bundle)}
              end_label={end_label(bundle, series_interval(bundle))}
              legend_subjects={[:service]}
            />

            <div class="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
              <ActivityConsumers.activity_consumers
                id="service-models"
                mode={:period}
                show_tabs={false}
                tab={:models}
                title={gettext("By model")}
                window_label={window_label(bundle, @timezone)}
                users={[]}
                services={[]}
                models={bundle.models}
                providers={[]}
              />

              <%!-- Por llave: el consumo del período por clave del servicio. El
                   rollup no tiene columna de key, así que esta parte sale
                   siempre de los logs retenidos. --%>
              <div id="service-by-key" class="card bg-base-100 border border-base-300 shadow-sm">
                <div class="card-body p-4 gap-3">
                  <h2 class="card-title text-base">
                    <.icon name="hero-key" class="w-5 h-5 text-base-content/60" />
                    {gettext("By key")}
                  </h2>
                  <p
                    :if={bundle.keys == []}
                    id="service-by-key-empty"
                    class="text-xs text-base-content/40 py-4 text-center"
                  >
                    {gettext("No consumption in this period")}
                  </p>
                  <table :if={bundle.keys != []} class="table table-sm">
                    <thead>
                      <tr>
                        <th>{gettext("Key")}</th>
                        <th class="text-right">{gettext("Requests")}</th>
                        <th class="text-right">{gettext("Errors")}</th>
                        <th class="text-right">{gettext("Tokens")}</th>
                        <th class="text-right">{gettext("Cost")}</th>
                      </tr>
                    </thead>
                    <tbody id="service-by-key-rows">
                      <tr
                        :for={row <- bundle.keys}
                        id={"service-by-key-row-#{row.id || "unattributed"}"}
                      >
                        <td class="font-medium truncate">{row.name}</td>
                        <td class="text-right font-mono tabular-nums">
                          {Stats.format_number(row.requests)}
                        </td>
                        <td class="text-right font-mono tabular-nums">
                          {Stats.format_number(row.errors)}
                        </td>
                        <td class="text-right font-mono tabular-nums">
                          {Stats.format_compact(row.total_tokens)}
                        </td>
                        <td class="text-right font-mono tabular-nums">
                          {Stats.money(row.cost_usd)}
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </div>
          <% end %>
        </section>

        <%!-- ================= C. Posición del servicio ================= --%>
        <ActivityPosition.activity_position
          :if={@activity}
          id="service-position"
          kind={:service}
          position={@activity.position}
          models={@activity.models}
        />

        <%!-- ============ D. Lo que consumieron los demás servicios ============ --%>
        <ActivityTop.activity_top
          :if={@activity}
          id="service-top"
          kind={:service}
          subject_name={@service.name}
          rows={@activity.top}
          sort={@top_sort}
          window_label={window_label(@activity, @timezone)}
        />

        <%!-- Load failure banner: a failed async load must be visible, not just
        a log line — the panel would otherwise keep showing the previous
        period's numbers under the newly-active period. --%>
        <div
          :if={@load_error}
          id="supervised-stats-load-error"
          class="alert alert-warning text-sm"
          role="alert"
        >
          <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
          <span>
            {gettext("Could not load this period. The data below is from the previous period.")}
          </span>
        </div>

        <%!-- Stats body shared with the admin view: tabs (overview / logs en
        vivo / config), key selector, KPIs, per-key table, desglose jerárquico
        modelo → key y la gráfica de tendencia. La config read-only y el
        roster de supervisores viven en el slot :config (tab Config). --%>
        <ServiceStatsBody.panel
          service={@service}
          service_api_keys={@service_api_keys}
          key_filter_form={@key_filter_form}
          summary={@summary}
          key_rows={@key_rows}
          model_breakdown={@model_breakdown}
          usage_series={@usage_series}
          tab={@tab}
          period={@period}
          period_target={~p"/services/supervised/#{@service.id}"}
          timezone={@timezone}
          key_filter={@key_filter}
          form={@form}
          streams={@streams}
          has_more={@has_more}
          logs_empty?={@logs_empty?}
          logs_id="supervised-service-logs"
          logs_empty_text={gettext("This service has no requests yet.")}
          load_more_id="load-more-supervised-logs"
          show_service_summary={false}
          compact_numbers={true}
          stats_loading={@stats_loading}
          tabs={@tabs}
          show_period_selector={false}
          spend_total_usd={@spend_total_usd}
          finops_summary={@finops_summary}
          finops_series={@finops_series}
          finops_prev_overview={@finops_prev_overview}
        >
          <:config>
            <%!-- Read-only configuration --%>
            <div class="card bg-base-100 border border-base-300 shadow-sm" id="service-config">
              <div class="card-body p-4 gap-3">
                <h2 class="card-title text-base">
                  <.icon name="hero-wrench-screwdriver" class="w-5 h-5 text-base-content/60" />
                  {gettext("Configuration (read-only)")}
                </h2>

                <dl class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3 text-sm">
                  <div class="rounded-xl border border-base-300 px-3 py-2">
                    <dt class="text-[10px] uppercase tracking-wide text-base-content/60">API key</dt>
                    <dd class="mt-1 flex flex-wrap items-center gap-2">
                      <% active_keys = Enum.filter(@service_api_keys, &(&1.status == "active")) %>
                      <%= if active_keys != [] do %>
                        <div :for={key <- active_keys} class="inline-flex items-center gap-1.5">
                          <span class="font-mono">{key.key_prefix}…</span>
                          <span class="badge badge-xs badge-success">{key.status}</span>
                        </div>
                      <% else %>
                        <span class="text-base-content/40">{gettext("No key")}</span>
                      <% end %>
                    </dd>
                  </div>

                  <div class="rounded-xl border border-base-300 px-3 py-2">
                    <dt class="text-[10px] uppercase tracking-wide text-base-content/60">
                      {gettext("Concurrency")}
                    </dt>
                    <dd class="mt-1 font-mono">{@service.concurrency_limit || 5}</dd>
                  </div>

                  <div class="rounded-xl border border-base-300 px-3 py-2">
                    <dt class="text-[10px] uppercase tracking-wide text-base-content/60">
                      {gettext("RPM")}
                    </dt>
                    <dd class="mt-1 font-mono">{@service.rpm_limit || 60}</dd>
                  </div>

                  <div class="rounded-xl border border-base-300 px-3 py-2">
                    <dt class="text-[10px] uppercase tracking-wide text-base-content/60">
                      {gettext("Credit")}
                    </dt>
                    <dd class="mt-1">{limit_label(@service)}</dd>
                  </div>
                </dl>

                <div class="flex flex-wrap items-center gap-2">
                  <span class="text-xs font-medium text-base-content/60 uppercase tracking-wide">
                    {gettext("Allowed models")}
                  </span>
                  <div class="flex flex-wrap gap-2" id={"models-#{@service.id}"}>
                    <%= if model_names_for(@granted_models, @service.id, @models) == [] do %>
                      <span class="text-xs text-base-content/40">
                        {gettext("This service has no models assigned.")}
                      </span>
                    <% else %>
                      <span
                        :for={model <- model_names_for(@granted_models, @service.id, @models)}
                        id={"model-badge-#{@service.id}-#{model.id}"}
                        class="badge badge-primary badge-sm"
                      >
                        {model.name}
                      </span>
                    <% end %>
                  </div>
                </div>
              </div>
            </div>

            <%!-- Who else supervises it --%>
            <div class="card bg-base-100 border border-base-300 shadow-sm" id="service-supervisors">
              <div class="card-body p-4 gap-2">
                <h3 class="card-title text-sm">{gettext("Service supervisors")}</h3>
                <ul class="space-y-1">
                  <li
                    :for={supervisor <- @supervisors}
                    id={"service-supervisor-#{supervisor.user_id}"}
                    class="flex items-center gap-2 text-sm"
                  >
                    <.icon name="hero-user" class="w-4 h-4 text-base-content/40" />
                    <span class="truncate">{supervisor_label(supervisor)}</span>
                  </li>
                </ul>
                <p class="text-xs text-base-content/40">
                  {gettext("The assignment is managed by an administrator from Services.")}
                </p>
              </div>
            </div>
          </:config>
        </ServiceStatsBody.panel>
      </div>
    </Layouts.dashboard>
    """
  end

  defp model_names_for(granted_models, service_id, all_models) do
    Map.get(granted_models, service_id, [])
    |> Enum.map(&Enum.find(all_models, fn a -> a.id == &1 end))
    |> Enum.reject(&is_nil/1)
  end
end
