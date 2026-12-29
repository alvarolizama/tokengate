defmodule TokengateWeb.ServiceStatsLive do
  @moduledoc """
  Admin-only consolidated stats page for a **service**, aggregating its
  request logs (services carry `service_id`, not `group_member_id`).

  Mirror of `UserStatsLive` for the service subject: aggregated stat cards
  (requests, cost, tokens, top models, status breakdown, last request) and a
  paginated stream of the service's recent logs. Real-time updates via the
  same `logs:new` PubSub as `/logs`.

  Path: `/stats/services/:service_id`

  El cuerpo de stats (selector de key, KPIs, tabla de API keys, pivote modelo ×
  key, filtros y tabla de logs) vive en `TokengateWeb.ServiceStatsBody`, que es
  también el que usa la vista supervisada: este módulo sólo se queda con el
  header, el hook de admin, el periodo por URL y el realtime.

  Read-only surface gated by the router (live_session :stats_viewer, abierta a
  admins y a operadores de solo lectura); el hook de defensa en profundidad
  `require_read_scope_hook/1` rechaza los eventos de quien no lee la
  organización (un cliente malicioso podría dispararlos por el WebSocket).
  """

  use TokengateWeb, :live_view
  require Logger
  alias Tokengate.Accounts
  alias TokengateWeb.ServiceStatsBody
  alias TokengateWeb.StatsHelpers

  @page_size 50
  @summary_refresh_interval_ms 2_000

  # Selector global de periodo: maneja los KPIs, el desglose, los top models
  # y la tabla de keys — una sola ventana por consulta. El periodo viaja en la
  # URL (?period=) con el set canónico de /stats; las bounds vienen SIEMPRE de
  # Periods.period_bounds/2 (fuente única — nada de period_from local).
  # Every /stats page opens on the same window as the hub. The value is the
  # ONE default of the /stats area (TokengateWeb.StatsHelpers), shared with
  # the other three LiveViews of the section.
  @default_period TokengateWeb.StatsHelpers.default_period()

  # Tabs del detalle (admin): overview, finops y logs en vivo. Sin tab de
  # config: la administración del servicio vive en /access/services. La lista
  # sale de `ServiceStatsBody.tabs/2` — única fuente con `?tab=` whitelist.
  @tabs ServiceStatsBody.tabs(false, true)

  @impl true
  def mount(%{"service_id" => service_id} = params, _session, socket) do
    case fetch_service(service_id) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That service does not exist."))
         |> push_navigate(to: ~p"/stats/services")}

      service ->
        mount_service(socket, service, params)
    end
  end

  defp mount_service(socket, service, params) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Tokengate.PubSub, "logs:new")
    end

    socket =
      socket
      |> assign(:page_title, gettext("Stats") <> " · #{service.name} · Tokengate")
      |> assign(:service, service)
      # Todas las keys del servicio (activas y revocadas, más recientes
      # primero) — la fuente de las filas de la tabla de API keys.
      |> assign(:service_api_keys, Accounts.list_api_keys_for_service_all(service.id))
      |> assign(:key_filter, "all")
      |> assign(:key_filter_form, to_form(%{"key_id" => "all"}, as: :key_filter))
      # El ?period= del deep-link llega a mount: respetarlo aquí evita el
      # doble service_stats (mount con el default + handle_params corrigiendo).
      |> assign(:period, parse_period(params["period"]))
      |> assign(:timezone, socket.assigns[:timezone] || "Etc/UTC")
      |> assign(:can_read_org, Accounts.org_reader?(socket.assigns[:current_user]))
      |> assign(:filters, ServiceStatsBody.default_filters())
      |> assign(:form, to_form(ServiceStatsBody.default_filters(), as: :filter))
      |> assign(:cursor, nil)
      |> assign(:has_more, false)
      # El stream no es enumerable: `.table` necesita el flag explícito para el
      # empty-state (lo recalcula `ServiceStatsBody.apply_logs/3`).
      |> assign(:logs_empty?, true)
      |> assign(:page_size, @page_size)
      |> assign(:summary, ServiceStatsBody.default_summary())
      |> assign(:key_rows, [])
      |> assign(:model_breakdown, %{rows: [], key_labels: %{}})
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
      |> stream(:logs, [], reset: true)
      |> require_read_scope_hook()

    {:ok, socket}
  end

  defp fetch_service(service_id) when is_binary(service_id) do
    case Ecto.UUID.cast(service_id) do
      {:ok, uuid} -> Accounts.get_service(uuid)
      :error -> nil
    end
  end

  defp fetch_service(_service_id), do: nil

  # Los eventos de esta pantalla son todos de lectura (filtros, pestañas,
  # paginado): el alcance de organización — admin u operador de solo lectura —
  # es lo que autoriza, no la escritura.
  defp require_read_scope_hook(socket) do
    attach_hook(socket, :require_read_scope, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:can_read_org] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("Not authorized."))}
      end
    end)
  end

  ## Real-time -------------------------------------------------------------

  @impl true
  def handle_info({:new_log, log}, socket) do
    if log.service_id == socket.assigns.service.id do
      timezone = socket.assigns.timezone
      filters = socket.assigns.filters

      if ServiceStatsBody.log_matches_filters?(
           log,
           filters,
           timezone,
           socket.assigns.key_filter
         ) do
        socket =
          socket
          |> stream_insert(:logs, log, at: 0, limit: @page_size)
          |> assign(:logs_empty?, false)

        # Coalesce summary reloads: at most one service_stats recompute per
        # interval per connected LiveView, regardless of broadcast rate.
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

  ## Events ----------------------------------------------------------------

  @impl true
  def handle_event("filter", params, socket) do
    filter_params =
      params
      |> Map.get("filter", %{})
      |> then(&Map.merge(ServiceStatsBody.default_filters(), &1))

    socket =
      socket
      |> assign(:filters, filter_params)
      |> assign(:form, to_form(filter_params, as: :filter))
      |> assign(:cursor, nil)
      |> ServiceStatsBody.load_logs(:reset)

    {:noreply, socket}
  end

  # Retry from the error banner: the same load a period change runs.
  def handle_event("refresh", _params, socket) do
    {:noreply, load_stats_async(socket)}
  end

  def handle_event("load_more", _params, socket) do
    if socket.assigns.has_more do
      {:noreply, ServiceStatsBody.load_logs(socket, :more)}
    else
      {:noreply, socket}
    end
  end

  # Selector de key del reporte: "all" (todas, revocadas incluidas) o el id de
  # una key del servicio. Con una key específica, summary/desglose/top models
  # se scopean por `api_key_id` (Logs.service_stats/2), la tabla muestra sólo
  # esa fila y la lista de logs se refiltra. Ids que no son del servicio se
  # ignoran (payload manual por el socket).
  #
  # El form serializa anidado (as: :key_filter → name="key_filter[key_id]").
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

  # El periodo viaja en la URL (?period=): el selector (botones patch) llega
  # aquí y handle_params es el único punto de carga. Sin handle_event de
  # periodo.
  @impl true
  def handle_params(params, _uri, socket) do
    key_filter = parse_key_filter(params["key_id"], socket.assigns.service_api_keys)

    {:noreply,
     socket
     |> assign(:period, parse_period(params["period"]))
     |> assign(:tab, parse_tab(params["tab"]))
     |> assign(:key_filter, key_filter)
     |> assign(:key_filter_form, to_form(%{"key_id" => key_filter}, as: :key_filter))
     |> load_bundle()}
  end

  # Deep-link (?tab=): desconocido cae a overview, nunca explota.
  defp parse_tab(tab), do: if(tab in @tabs, do: tab, else: "overview")

  # `?key_id=` en la URL: los links de tab/periodo lo conservan. Un id ajeno al
  # servicio (o un "all" explícito) cae a "all" — nunca scopea a una key que no
  # es de este servicio.
  defp parse_key_filter(nil, _api_keys), do: "all"
  defp parse_key_filter("all", _api_keys), do: "all"

  defp parse_key_filter(key_id, api_keys) when is_binary(key_id) do
    if Enum.any?(api_keys, &(&1.id == key_id)), do: key_id, else: "all"
  end

  defp parse_key_filter(_key_id, _api_keys), do: "all"

  defp load_bundle(socket) do
    stats_params = ServiceStatsBody.stats_params(socket.assigns)

    # Los logs solo se leen desde el tab Live logs (ver el detalle supervisado:
    # misma regla del cuerpo compartido).
    logs_params =
      if socket.assigns.tab == "logs", do: ServiceStatsBody.logs_params(socket.assigns)

    socket
    |> assign(:load_error, nil)
    |> assign(:stats_loading, true)
    |> start_async(:service_bundle, fn ->
      ServiceStatsBody.compute_bundle(stats_params, logs_params)
    end)
  end

  defp load_stats_async(socket) do
    stats_params = ServiceStatsBody.stats_params(socket.assigns)

    start_async(socket, :service_stats, fn ->
      ServiceStatsBody.compute_stats_assigns(stats_params)
    end)
  end

  # Live tick from `logs:new`: refreshes ONLY the 5-minute realtime block. The
  # period bundle (summary core, key stats, model pivot, trend, FinOps) keeps
  # its `StatsFreshness` TTL and is not re-run here.
  defp refresh_realtime_slice(socket) do
    service_id = socket.assigns.service.id
    key_filter = socket.assigns.key_filter

    start_async(socket, :service_realtime, fn ->
      ServiceStatsBody.realtime_slice(service_id, key_filter)
    end)
  end

  @impl true
  def handle_async(:service_bundle, {:ok, bundle}, socket) do
    {:noreply,
     socket
     |> ServiceStatsBody.apply_bundle(bundle)
     |> assign(:stats_loading, false)
     |> assign(:load_error, nil)}
  end

  def handle_async(:service_bundle, {:exit, reason}, socket) do
    require Logger
    Logger.warning("service stats load failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:stats_loading, false)
     |> assign(:load_error, :load_failed)}
  end

  def handle_async(:service_stats, {:ok, stats}, socket) do
    {:noreply, assign(socket, stats)}
  end

  def handle_async(:service_stats, {:exit, reason}, socket) do
    require Logger
    Logger.warning("service stats refresh failed: #{inspect(reason)}")
    {:noreply, socket}
  end

  # The live tick updated ONLY the 5-minute block: the period summary, the key
  # table, the model pivot, the trend and FinOps are untouched.
  def handle_async(:service_realtime, {:ok, realtime}, socket) do
    {:noreply, update(socket, :summary, fn s -> Map.put(s || %{}, :realtime_5min, realtime) end)}
  end

  def handle_async(:service_realtime, {:exit, reason}, socket) do
    Logger.warning("service stats realtime refresh failed: #{inspect(reason)}")
    {:noreply, socket}
  end

  defp parse_period(period) do
    if period in StatsHelpers.canonical_periods(),
      do: period,
      else: @default_period
  end

  ## Render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.dashboard
      flash={@flash}
      current_scope={@current_user}
      impersonator={@impersonator}
      current_path={@current_path}
    >
      <div class="space-y-6">
        <%!-- Header --%>
        <header class="flex flex-wrap items-start justify-between gap-6 pb-4">
          <div>
            <div class="flex items-center gap-2 text-xs text-base-content/60">
              <.link navigate={~p"/stats/services"} class="hover:underline">{gettext("Services")}</.link>
              <span>›</span>
              <span>{gettext("Detail")}</span>
            </div>
            <h1 class="text-lg font-semibold leading-8 mt-1">
              {@service.name}
            </h1>
            <p class="text-sm text-base-content/70">
              {gettext("Budget:")} {ServiceStatsBody.limit_label(@service)}
            </p>
          </div>
        </header>

        <div
          :if={@load_error}
          id="service-stats-load-error"
          class="alert alert-warning text-sm"
          role="alert"
        >
          <.icon name="hero-exclamation-triangle" class="w-5 h-5 shrink-0" />
          <span>
            {gettext("Could not load this period. What you see may be out of date.")}
          </span>
          <button
            type="button"
            class="btn btn-xs btn-outline ml-auto shrink-0"
            phx-click="refresh"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5" /> {gettext("Retry")}
          </button>
        </div>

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
          period_target={~p"/stats/services/#{@service.id}"}
          timezone={@timezone}
          key_filter={@key_filter}
          form={@form}
          streams={@streams}
          has_more={@has_more}
          logs_empty?={@logs_empty?}
          stats_loading={@stats_loading}
          tabs={@tabs}
          spend_total_usd={@spend_total_usd}
          finops_summary={@finops_summary}
          finops_series={@finops_series}
          finops_prev_overview={@finops_prev_overview}
        />
      </div>
    </Layouts.dashboard>
    """
  end
end
