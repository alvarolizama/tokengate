defmodule TokengateWeb.StatsLive do
  @moduledoc """
  Analytics dashboard with drill-down by model, user and group.

  Views via `live_action`:
    * `:live`    — real-time overview (no period selector)
    * `:index`   — period overview: contadores del período (con deltas) +
      perfil horario / modelo × proveedor
    * `:models`  — per-model breakdown + drill-down (provider, user, group)
    * `:model`   — one model's hub: metrics, who serves it, who uses it
    * `:services` — per-service breakdown + drill-down (models)
    * `:groups`  — per-group list
    * `:group`   — one group's hub: members, models, daily series
    * `:providers` — provider ranking table
    * `:agents`   — coding-agent ranking (identity normalized in read)
    * `:provider` — one provider's hub: metrics, models served, who uses it
    * `:users`   — per-user consolidated breakdown (all memberships)
    * `:finops`  — spend economics: users vs services, anatomy, capabilities

  Periods: Hoy, Ayer, Esta semana, 30d (all but :live) — the canonical
  set in `Tokengate.Periods`; a legacy `?period=month|last_month|7d` bookmark
  degrades to the default instead of resolving to another window.

  Scoping by role:
    * admin   — org-wide
    * manager — only groups they manage
    * user    — only their own consumption

  CSV export available via `/stats/export` controller.
  """
  use TokengateWeb, :live_view

  alias Tokengate.Accounts
  alias Tokengate.Budgets
  alias Tokengate.Logs
  alias Tokengate.Logs.Inflight
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.RealtimeSummary
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods
  alias Tokengate.SmartRouter.Analytics
  alias TokengateWeb.StatsFreshness
  import TokengateWeb.StatsLive.Agent, only: [agent: 1]
  import TokengateWeb.StatsLive.Agents, only: [agents: 1]
  import TokengateWeb.StatsLive.Index, only: [index: 1]
  import TokengateWeb.StatsLive.Models, only: [models: 1]
  import TokengateWeb.StatsLive.Model, only: [model: 1]
  import TokengateWeb.StatsLive.Groups, only: [groups: 1]
  import TokengateWeb.StatsLive.Group, only: [group: 1]
  import TokengateWeb.StatsLive.Services, only: [services: 1]
  import TokengateWeb.StatsLive.Users, only: [users: 1]
  import TokengateWeb.StatsLive.Providers, only: [providers: 1]
  import TokengateWeb.StatsLive.Provider, only: [provider: 1]
  import TokengateWeb.StatsLive.Router, only: [router: 1]
  import TokengateWeb.StatsLive.LiveSection, only: [live: 1]
  import TokengateWeb.StatsLive.Finops, only: [finops: 1]

  import TokengateWeb.StatsHelpers, only: [period_selector: 1, sort_rows: 3]

  alias TokengateWeb.StatsHelpers, as: Stats

  # Tables with sortable column headers (one entry per `<.table>`): see
  # @sortable_tables below.
  #
  # Resumen: cadencia de recarga de los contadores tras un broadcast
  # `logs:new` (son los únicos que el tráfico nuevo invalida).
  @reload_interval_ms 3_000

  # "En vivo" tab: cadence of the periodic realtime refresh (matching
  # MonitoringLive's inflight cadence).
  @live_refresh_interval_ms 3_000

  # TTL of the shared "live cost drivers" entry (global, sin scope). Tiene que
  # sobrevivir al intervalo del tick (3s): con un TTL menor la entrada caduca
  # ENTRE ticks y cada visor vuelve a calcular la suyo. El pulso realtime no
  # vive aquí: va por `Metrics.RealtimeSummary` (una sola entrada compartida
  # por todos los visores de la ventana de 5 min).
  @drivers_cache_ttl_ms 3_500

  # TTL of the shared "En vivo" activity entry (global, sin scope): the
  # activity package AND the models ranking are computed together in ONE entry,
  # so N viewers of a window cost ONE computation instead of N × ~12 statements
  # per tick. Single-flight comes with `DashboardCache.fetch_or_compute/3`.
  @live_activity_cache_ttl_ms 3_000

  # TTL of the peak-concurrency sweep. The peak is a MAXIMUM of the period, not
  # a live counter, so it does not belong to the 60s structural path: the sweep
  # sorts every event of the window (1.2s measured over 30d) and re-ran on
  # every structural refresh. It lives in its own entry with a long TTL.
  @peak_concurrency_cache_ttl 600_000

  # Overview requests table: the listing returns the newest rows of the window
  # in its own keyset order, so the cost ranking only sees the newest
  # `@overview_requests_limit` rows — `list_logs/1` clamps `:limit` to 500.
  @overview_requests_limit 500
  @overview_failed_limit 20

  # "En vivo" feed: how many recent requests to show.
  @live_feed_size 20

  # The Live tab reads ONE activity package per refresh; the models ranking is
  # the only dimension the package does not carry, so it is fetched through the
  # same public API over the same 15 minute window the package uses.
  @live_consumers_window_seconds 900

  # Consumer tabs and chart metrics accepted from the client. A forged value is
  # ignored, never turned into an atom.
  @activity_tabs %{
    "users" => :users,
    "services" => :services,
    "models" => :models,
    "providers" => :providers
  }

  @activity_metrics %{"requests" => :requests, "tokens" => :tokens, "cost" => :cost}

  @allowed_sort_fields %{
    "request_count" => :request_count,
    "cost_usd" => :cost_usd,
    "prompt_tokens" => :prompt_tokens,
    "completion_tokens" => :completion_tokens,
    "avg_tps" => :avg_tps,
    "avg_latency_ms" => :avg_latency_ms,
    "p95_latency_ms" => :p95_latency_ms,
    "avg_ttft_ms" => :avg_ttft_ms,
    "score" => :score,
    "error_rate" => :error_rate,
    "error_count" => :error_count,
    "cache_read_tokens" => :cache_read_tokens,
    "total_tokens" => :total_tokens,
    "paid_tokens" => :paid_tokens,
    "free_tokens" => :free_tokens,
    "unpriced_tokens" => :unpriced_tokens,
    "share" => :share,
    "label" => :label,
    "model_name" => :model_name,
    "provider_name" => :provider_name,
    "group_name" => :group_name,
    "user_email" => :user_email,
    "service_name" => :service_name,
    "provider_cost_usd" => :provider_cost_usd,
    "latency_ms" => :latency_ms
  }

  # Tables with sortable column headers, one entry per `<.table>`: the
  # sort state is keyed BY TABLE so sorting one list never moves another.
  # Each entry maps the table id to the breakdown assign that renders in it
  # plus the sort field the tab opens on (Providers prioritizes
  # reliability, everything else the impact in money).
  @sortable_tables %{
    "model-table" => {:breakdown_model, :cost_usd},
    "model-provider-table" => {:breakdown_model_by_provider, :cost_usd},
    "provider-table" => {:provider_ranking, :score},
    "group-table" => {:breakdown_group, :cost_usd},
    "user-table" => {:breakdown_user, :cost_usd},
    "service-table" => {:breakdown_service, :cost_usd},
    "agents-table" => {:agent_ranking, :cost_usd},
    "model-providers" => {:breakdown_provider, :cost_usd},
    "model-groups" => {:breakdown_group, :cost_usd},
    "model-members" => {:breakdown_member, :cost_usd},
    "group-models" => {:breakdown_model, :cost_usd},
    "group-members" => {:breakdown_member, :cost_usd},
    "overview-requests" => {:requests_rows, :provider_cost_usd}
  }

  # Validated per-table sort state from the URL. Entries are
  # `{table_id => {field, direction}}`; a forged table id, field or
  # direction is ignored (never `String.to_atom/1` on user input).

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    socket =
      socket
      |> assign(:page_title, tab_title(socket.assigns.live_action) <> " · Tokengate")
      |> assign(:period, Stats.default_period())
      |> assign(:model_filter, nil)
      |> assign(:group_filter, nil)
      |> assign(:scope_label, scope_label_for(user))
      |> assign(:scope_member_ids, Accounts.scope_member_ids(user))
      # Org-wide read flag for the templates (FinOps/Overview expose the
      # service-level cards only on org-wide scope).
      |> assign(:org_reader, Accounts.org_reader?(user))
      |> assign(:group_id, nil)
      |> assign(:agent_key, nil)
      |> assign(:shadow_config_id, nil)
      |> assign(:sorts, %{})
      # DayHourChart (Live tab) draws spend in USD by provider by default;
      # ActivityChart keeps its own default (:requests).
      |> assign(:chart_metric, "cost")
      |> assign(:activity_metric, :requests)
      |> assign(:activity_consumer_tab, :users)
      |> assign(:requests_mode, :cost)
      |> assign(:requests_search, "")
      |> assign(:requests_form, to_form(%{"q" => ""}, as: :requests))
      |> assign(:log_paused, false)
      |> assign(:paused_logs, [])
      |> assign(:finops_metric, "cost")
      |> assign(:finops_scatter_y, "cpr")
      |> assign(:finops_entity, "models")
      |> assign(:finops_entity_metric, "cpr")
      |> assign(:list_search, "")
      |> assign(:price_status, nil)
      |> assign(:models_view, "model")
      |> assign(:provider_id, nil)
      |> assign(:stats_loading, true)
      |> assign(:load_error, false)
      |> assign(:load_error_detail, nil)
      |> assign(:counters_error, false)
      |> assign(:per_page, 10)
      |> assign(:shown_counts, %{})
      |> assign(:reload_scheduled, false)
      |> assign(:pulse_scheduled, false)
      |> assign(:live_day_loaded, false)
      |> assign(:today_metrics, empty_today_metrics())
      |> assign(:day_by_hour, [])
      |> assign(:last_sync_at, DateTime.utc_now() |> DateTime.truncate(:second))
      |> assign(:logs_new_subscribed, false)
      |> assign(:metrics_updated_subscribed, false)
      |> assign(:live_drivers, %{
        window_minutes: 15,
        top_models: [],
        top_consumers: [],
        top_agents: []
      })
      |> assign(:yesterday_pace, nil)
      |> assign(:activity, empty_activity())
      |> assign(:activity_models, [])
      |> assign(empty_data_assigns())

    socket =
      if connected?(socket) do
        socket
      else
        # The "En vivo" template reads @streams.live_feed; register the
        # stream so the static (pre-connect) render has the assign.
        stream(socket, :live_feed, [], reset: true)
      end

    # Only the tabs that consume live traffic subscribe to it: "En vivo"
    # prepends rows and the Overview coalesces counter reloads. The other
    # ten read tabs used to wake up (and copy the payload) for every request
    # only to discard it in `handle_info({:new_log, _}, socket)`.
    socket = ensure_live_subscriptions(socket)

    if connected?(socket) and socket.assigns.live_action == :live do
      # Periodic tick so the page ages gracefully with zero traffic.
      send(self(), :live_tick)
      socket = assign(socket, :live_tick_timer, :scheduled)
      {:ok, socket}
    else
      {:ok, socket}
    end
  end

  # Idempotent PubSub subscription for the topics this LiveView consumes:
  # `"logs:new"` only on the tabs that read live traffic (`:live` and
  # `:index`), `"metrics:updated"` only on "En vivo". The flags live in
  # assigns so repeated `handle_params` calls never subscribe twice nor leak a
  # subscription for a tab that does not need it.
  defp ensure_live_subscriptions(socket) do
    if connected?(socket) do
      action = socket.assigns.live_action

      socket
      |> ensure_subscription(:logs_new_subscribed, "logs:new", action in [:live, :index])
      |> ensure_subscription(:metrics_updated_subscribed, "metrics:updated", action == :live)
    else
      socket
    end
  end

  defp ensure_subscription(socket, flag, topic, wanted?) do
    subscribed? = socket.assigns[flag] == true

    cond do
      wanted? and not subscribed? ->
        Phoenix.PubSub.subscribe(Tokengate.PubSub, topic)
        assign(socket, flag, true)

      not wanted? and subscribed? ->
        Phoenix.PubSub.unsubscribe(Tokengate.PubSub, topic)
        assign(socket, flag, false)

      true ->
        socket
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    period = parse_period(params["period"])
    model_filter = cast_uuid(params["model_id"])
    group_filter = cast_uuid(params["group_id"])
    # :group action carries the group in the URL path (/stats/profiles/:id);
    # :groups keeps ?group_id= as an alias of the detail, matching :models/:model.
    group_id =
      case socket.assigns.live_action do
        :group -> cast_uuid(params["group_id"])
        :groups -> group_filter
        _ -> nil
      end

    # :provider carries the provider in the URL path (/stats/providers/:id);
    # :finops lo usa como FILTRO en query string.
    provider_id =
      case socket.assigns.live_action do
        :provider -> cast_uuid(params["provider_id"])
        :finops -> cast_uuid(params["provider_id"])
        :models -> cast_uuid(params["provider_id"])
        _ -> nil
      end

    models_view =
      case socket.assigns.live_action do
        :models ->
          if params["view"] == "model_provider", do: "model_provider", else: "model"

        _ ->
          "model"
      end

    # Filtros propios de FinOps: permiten bajar del mapa de modelos/proveedores
    # a "quién gastó en esto" sin salir de la sección.
    {finops_user_id, finops_service_id} =
      case socket.assigns.live_action do
        :finops ->
          {cast_uuid(params["user_id"]), cast_uuid(params["service_id"])}

        _ ->
          {nil, nil}
      end

    agent_key =
      case socket.assigns.live_action do
        :agent -> params["agent_key"]
        _ -> nil
      end

    # `?shadow_config_id=` picks WHICH shadow version the /stats/router
    # migration breakdown inspects. It lives in the URL for the same reason the
    # period does: a shared link opens the same comparison, and the selector
    # patches it without dropping `?period=`.
    shadow_config_id =
      case socket.assigns.live_action do
        :router -> cast_uuid(params["shadow_config_id"])
        _ -> nil
      end

    socket =
      socket
      |> assign(:period, period)
      |> assign(:model_filter, model_filter)
      |> assign(:group_filter, group_filter)
      |> assign(:group_id, group_id)
      |> assign(:provider_id, provider_id)
      |> assign(:models_view, models_view)
      |> assign(:finops_user_id, finops_user_id)
      |> assign(:finops_service_id, finops_service_id)
      |> assign(:agent_key, agent_key)
      |> assign(:shadow_config_id, shadow_config_id)

    # Orden por estado de precio de la tabla de modelos (`?price_status=`):
    # el filtro vive en la URL como el buscador (`?q=`) y NO dispara carga
    # de datos — filtra el listado ya cargado. Un valor forjado se ignora,
    # nunca se vuelve átomo.
    price_status =
      case socket.assigns.live_action do
        :models ->
          case params["price_status"] do
            value when is_binary(value) and value != "" ->
              if Stats.known_price_status?(value), do: value, else: nil

            _ ->
              nil
          end

        _ ->
          nil
      end

    # Cada sección tiene su propio listado: el filtro y el orden de la
    # anterior no aplican y esconderían filas sin que se vea por qué.
    # Ambos viven en la URL de la sección (?q=, ?sort[<tabla>]=campo:dir):
    # entrar a un tab sin esos parámetros está limpio por construcción, y
    # cambiar de PERIODO (patch dentro de la misma sección) no los borra —
    # el selector de período arrastra la query completa.
    socket = assign(socket, :last_live_action, socket.assigns.live_action)

    # El buscador del listado vive en la URL (`?q=…`): un link compartido
    # abre la sección YA filtrada. No dispara carga de datos: el texto
    # también llega por el evento `filter_list` y se filtra en el render.
    socket =
      socket
      |> assign(:list_search, list_search_param(params))
      |> assign(:synced_query, socket.assigns.list_search)

    # Orden POR TABLA (`?sort[<table_id>]=campo:direccion`): cada tabla
    # sortable guarda y comparte su propio orden por URL. Las asignaciones
    # de orden de las tablas se aplican al aterrizar los datos.
    socket = assign(socket, :sorts, parse_sorts(params))

    # Filtro por estado de precio: sólo la pestaña de modelos lo consume.
    socket =
      case socket.assigns.live_action do
        :models -> assign(socket, :price_status, price_status)
        _ -> assign(socket, :price_status, nil)
      end

    socket =
      socket
      |> ensure_live_subscriptions()
      |> ensure_live_tick_timer()

    socket =
      case socket.assigns.live_action do
        :live -> load_live_data(socket)
        _ -> load_or_skip(socket)
      end

    {:noreply, socket}
  end

  # Arms the periodic :live_tick once per :live stay, including when the
  # visitor reaches :live through `push_patch` from another tab (`mount` does
  # not run on patch). `handle_info(:live_tick)` stops rescheduling off :live.
  defp ensure_live_tick_timer(socket) do
    if connected?(socket) and socket.assigns.live_action == :live and
         is_nil(socket.assigns[:live_tick_timer]) do
      send(self(), :live_tick)
      assign(socket, :live_tick_timer, :scheduled)
    else
      socket
    end
  end

  # El periodo vive en la URL (?period=): el selector hace patch y
  # handle_params es el único punto de carga. Sin handle_event de periodo.
  #
  # Target del selector según la pestaña/detalle actual: los botones patchean
  # la MISMA vista con el nuevo periodo, conservando el id en los detalles.
  def period_target(%{live_action: :provider, provider_id: id}) when is_binary(id),
    do: "/stats/providers/#{id}"

  def period_target(%{live_action: :model, model_filter: id}) when is_binary(id),
    do: "/stats/models/#{id}"

  def period_target(%{live_action: :group, group_id: id}) when is_binary(id),
    do: "/stats/profiles/#{id}"

  # Query-param drills (p.ej. /stats/models?model_id=x desde los detalles de
  # perfil/proveedor) mantienen live_action :models con el filtro en assigns:
  # sin estas cláusulas el cambio de periodo tiraría el drilldown en silencio.
  def period_target(%{live_action: :models, model_filter: id}) when is_binary(id),
    do: "/stats/models/#{id}"

  def period_target(%{live_action: :groups, group_id: id}) when is_binary(id),
    do: "/stats/profiles/#{id}"

  def period_target(%{live_action: :providers}), do: "/stats/providers"
  def period_target(%{live_action: :agents}), do: "/stats/agents"

  def period_target(%{live_action: :agent, agent_key: key}) when is_binary(key),
    do: ~p"/stats/agents/#{key}"

  def period_target(%{live_action: :models}), do: "/stats/models"
  def period_target(%{live_action: :router}), do: "/stats/router"
  def period_target(%{live_action: :groups}), do: "/stats/profiles"
  def period_target(%{live_action: :services}), do: "/stats/services"

  def period_target(%{live_action: :users}), do: "/stats/users"

  def period_target(%{live_action: :finops}), do: "/stats/finops"

  def period_target(_), do: "/stats/overview"

  # Query de la sección como sufijo de la URL del selector de período
  # (`&model_id=…`): los filtros de FinOps, el texto del buscador (?q=) y
  # el orden por tabla (?sort[<tabla>]=...) viajan juntos, así que cambiar
  # de ventana no tira ninguno.
  def stats_extra_query(assigns) do
    case stats_extras_query(assigns, assigns[:sorts] || %{}) do
      [] -> ""
      pairs -> "&" <> URI.encode_query(pairs)
    end
  end

  # `?sort[<table_id>]=campo:direccion`: la key lleva brackets, que Plug
  # expande al submap que `parse_sorts/1` consume del otro lado.
  defp sort_pairs(%{} = sorts) do
    Enum.map(sorts, fn {table_id, {field, direction}} ->
      {"sort[#{table_id}]", "#{field}:#{direction}"}
    end)
  end

  defp sort_pairs(_), do: []

  # The section URL for pushes (`stats_url/1` and the period selector):
  # only the period itself.
  defp stats_query(assigns) do
    [{"period", assigns.period} | stats_extras_query(assigns, assigns[:sorts] || %{})]
  end

  # Extras of the section URL in a deterministic order: FinOps filters,
  # the list search text and per-table sort entries. Only the FinOps tab
  # carries its filters (a previous section's filter never applies); the
  # search is shared by every list that renders the `list_search` component
  # (`?q=`). Non-binary values (forged links) collapse to an empty entry —
  # they never reach `URI.encode_query/1` as a crash.
  defp stats_extras_query(assigns, sorts) do
    [
      {"model_id", finops_filter(assigns.model_filter, assigns)},
      {"provider_id", provider_query_filter(assigns[:provider_id], assigns)},
      {"user_id", finops_filter(assigns[:finops_user_id], assigns)},
      {"service_id", finops_filter(assigns[:finops_service_id], assigns)},
      {"view", models_view_param(assigns)},
      {"price_status", models_price_status_param(assigns)},
      {"q", search_text(assigns)}
    ]
    |> Enum.reject(fn {_key, value} -> value == "" end)
    |> Enum.map(fn {key, value} -> {key, to_string(value)} end)
    |> Kernel.++(sort_pairs(sorts))
  end

  # FinOps filters travel only inside that tab; the other sections receive
  # no model/provider/user/service filter.
  defp finops_filter(nil, _assigns), do: ""
  defp finops_filter(value, %{live_action: :finops}), do: value
  defp finops_filter(_value, _assigns), do: ""

  defp provider_query_filter(nil, _assigns), do: ""

  defp provider_query_filter(value, %{live_action: action}) when action in [:finops, :models],
    do: value

  defp provider_query_filter(_value, _assigns), do: ""

  defp models_view_param(%{live_action: :models, models_view: "model_provider"}),
    do: "model_provider"

  defp models_view_param(_assigns), do: ""

  defp models_price_status_param(%{live_action: :models, price_status: status})
       when is_binary(status) and status != "",
       do: status

  defp models_price_status_param(_assigns), do: ""

  # The `?q=` value is text: a non-binary (forged link) is empty text.
  defp search_text(%{list_search: q}) when is_binary(q), do: q
  defp search_text(_assigns), do: ""

  defp list_search_param(%{"q" => q}) when is_binary(q), do: q
  defp list_search_param(%{} = _params), do: ""
  defp list_search_param(_), do: ""

  # The browser tab names the section: the nine tabs shared one title before.
  defp tab_title(:live), do: gettext("Live")
  defp tab_title(:index), do: gettext("Overview")
  defp tab_title(:finops), do: gettext("FinOps")
  defp tab_title(:providers), do: gettext("Providers")
  defp tab_title(:provider), do: gettext("Provider detail")
  defp tab_title(:models), do: gettext("Models")
  defp tab_title(:model), do: gettext("Model detail")
  defp tab_title(:router), do: gettext("Router")
  defp tab_title(:agents), do: gettext("Agents")
  defp tab_title(:agent), do: gettext("Agent detail")
  defp tab_title(:groups), do: gettext("Limit profiles")
  defp tab_title(:group), do: gettext("Limit profile detail")
  defp tab_title(:users), do: gettext("Users")
  defp tab_title(:services), do: gettext("Services")
  defp tab_title(_other), do: gettext("Statistics")

  # Buscador de los listados rankeados (Users, Models, Providers). El texto
  # vive en el socket y las secciones filtran sus propias filas en el render:
  # no toca la DB ni las claves del DashboardCache. La URL se sincroniza con
  # un patch (!q=…) SOLO cuando el texto cambia respecto del de la URL: la
  # carga de datos está bloqueada para un patch que no mueve la ventana
  # (load_or_skip) y el input conserva su foco.
  @impl true
  def handle_event("filter_list", %{"value" => query}, socket) do
    query = if is_binary(query), do: query, else: ""

    case query != socket.assigns[:synced_query] do
      false ->
        {:noreply, assign(socket, :list_search, query)}

      true ->
        {assigns, socket} =
          socket.assigns
          |> Map.put(:list_search, query)
          |> Map.put(:synced_query, query)
          |> then(&{&1, assign(socket, list_search: query, synced_query: query)})

        {:noreply, push_patch(socket, to: stats_url(assigns))}
    end
  end

  # Orden POR TABLA: el payload lleva `table` (el id del <.table> que el
  # core component pinta en phx-value-table). Cada tabla guarda su propio
  # par {campo, dirección}; las demás no se tocan.
  #
  # Ordenar es un estado de la URL: se aplica de golpe en las filas ya
  # cargadas y el URL se sincroniza con `?sort[<tabla>]=campo:dir`, de la
  # misma manera que el período — un link compartido y un patch posterior
  # (período, buscador) conservan el orden.
  def handle_event("sort", %{"field" => field, "table" => table_id}, socket)
      when is_binary(table_id) do
    with {rows_key, default_field} <- table_definition(table_id),
         field when is_atom(field) <- Map.get(@allowed_sort_fields, field),
         entry <- next_sort_entry(socket.assigns.sorts, table_id, field, default_field) do
      {sort_field, sort_direction} = entry

      socket = assign(socket, :sorts, Map.put(socket.assigns.sorts, table_id, entry))

      socket =
        socket
        |> resort_table(rows_key, sort_field, sort_direction)
        |> push_patch(to: stats_url(socket.assigns))

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("sort", _params, socket), do: {:noreply, socket}

  def handle_event("refresh", _params, socket) do
    {:noreply,
     socket
     |> start_data_load()
     |> assign(:loaded_params, data_signature(socket.assigns))}
  end

  def handle_event("set_models_view", %{"view" => view}, socket)
      when view in ~w(model model_provider) do
    socket = assign(socket, :models_view, view)
    {:noreply, push_patch(socket, to: stats_url(socket.assigns))}
  end

  def handle_event("set_models_view", _params, socket), do: {:noreply, socket}

  def handle_event("filter_models_provider", %{"provider_id" => provider_id}, socket) do
    socket = assign(socket, :provider_id, cast_uuid(provider_id))
    {:noreply, push_patch(socket, to: stats_url(socket.assigns))}
  end

  def handle_event("filter_models_provider", _params, socket), do: {:noreply, socket}

  def handle_event("set_chart_metric", %{"metric" => metric}, socket)
      when metric in ~w(requests cost) do
    {:noreply, assign(socket, :chart_metric, metric)}
  end

  def handle_event("set_chart_metric", _params, socket), do: {:noreply, socket}

  # The single chart of the live dashboard: the selector only changes which
  # metric the bars are drawn with — the series is already in the socket.
  def handle_event("chart_metric", %{"metric" => metric}, socket) do
    case Map.fetch(@activity_metrics, metric) do
      {:ok, metric} -> {:noreply, assign(socket, :activity_metric, metric)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("chart_metric", _params, socket), do: {:noreply, socket}

  # Consumer tabs: all four lists are loaded with the activity package, so a
  # switch is an assign — it never runs a query.
  def handle_event("activity_consumers_tab", %{"tab" => tab}, socket) do
    case Map.fetch(@activity_tabs, tab) do
      {:ok, dimension} -> {:noreply, assign(socket, :activity_consumer_tab, dimension)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("activity_consumers_tab", _params, socket), do: {:noreply, socket}

  # Pause/resume of the live log: while paused the incoming rows are counted
  # and kept aside; resuming inserts them into the stream (newest first) and
  # never reloads the list.
  def handle_event("toggle_live_log_pause", _params, socket) do
    if socket.assigns[:log_paused] do
      {:noreply, resume_live_log(socket)}
    else
      {:noreply, assign(socket, :log_paused, true)}
    end
  end

  # The requests table of Overview: the two lists travel with the package, so
  # both the switch and the search are assigns — neither runs a query.
  @requests_modes %{"cost" => :cost, "errors" => :errors}

  def handle_event("requests_mode", %{"mode" => mode}, socket) do
    case Map.fetch(@requests_modes, mode) do
      {:ok, mode} -> {:noreply, assign(socket, :requests_mode, mode)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("requests_mode", _params, socket), do: {:noreply, socket}

  def handle_event("filter_requests", params, socket) do
    query =
      case params do
        %{"requests" => %{"q" => query}} when is_binary(query) -> query
        %{"q" => query} when is_binary(query) -> query
        _other -> ""
      end

    {:noreply,
     socket
     |> assign(:requests_search, query)
     |> assign(:requests_form, to_form(%{"q" => query}, as: :requests))}
  end

  # FinOps: métrica de la tendencia (costo / requests / $/req) y eje Y de la
  # dispersión ($/req / caché). Todo es de presentación: las filas ya están
  # cargadas en el socket y el render se recalcula sin tocar la DB.
  def handle_event("set_finops_metric", %{"metric" => metric}, socket)
      when metric in ~w(cost requests cpr) do
    {:noreply, assign(socket, :finops_metric, metric)}
  end

  def handle_event("set_finops_metric", _params, socket), do: {:noreply, socket}

  def handle_event("set_finops_scatter_y", %{"metric" => metric}, socket)
      when metric in ~w(cpr cache) do
    {:noreply, assign(socket, :finops_scatter_y, metric)}
  end

  def handle_event("set_finops_scatter_y", _params, socket), do: {:noreply, socket}

  # Mapa de eficiencia de modelos/proveedores: qué entidad se cambia y con qué
  # eje (costo unitario o cuánto de su gasto fue razonamiento).
  def handle_event("set_finops_entity", %{"entity" => entity}, socket)
      when entity in ~w(models providers) do
    {:noreply, assign(socket, :finops_entity, entity)}
  end

  def handle_event("set_finops_entity", _params, socket), do: {:noreply, socket}

  def handle_event("set_finops_entity_metric", %{"metric" => metric}, socket)
      when metric in ~w(cpr think) do
    {:noreply, assign(socket, :finops_entity_metric, metric)}
  end

  def handle_event("set_finops_entity_metric", _params, socket), do: {:noreply, socket}

  # Filtros de FinOps desde los selects: arma el patch conservando el período y
  # descartando los vacíos. La URL manda: un link filtrado se puede compartir.
  def handle_event("finops_filter", params, socket) do
    query =
      [{"period", socket.assigns.period}] ++
        for key <- ~w(model_id provider_id user_id service_id),
            value = params[key],
            is_binary(value) and value != "" do
          {key, value}
        end

    {:noreply, push_patch(socket, to: "/stats/finops?" <> URI.encode_query(query))}
  end

  # "Ver más" de los listados largos: los detalles de proveedor y modelo (una
  # clave por tabla). El conteo desplegado vive en `shown_counts`, así que cada
  # listado se despliega por su cuenta sin recargar ni volver a consultar: las
  # filas ya están en memoria.
  def handle_event("show_more", %{"key" => key}, socket) do
    {:noreply, show_more(socket, key)}
  end

  def handle_event("show_more", %{"group-id" => group_id}, socket) do
    {:noreply, show_more(socket, group_id)}
  end

  # /stats/router: qué versión Shadow inspecciona la tabla de migraciones.
  # Patch (no navigate) para conservar `?period=`: el cambio vuelve por
  # `handle_params` y reusa el mismo cargador asíncrono de la pestaña.
  def handle_event("select_shadow_version", %{"shadow_config_id" => shadow_id}, socket) do
    case socket.assigns.live_action do
      :router ->
        query =
          case cast_uuid(shadow_id) do
            nil -> %{"period" => socket.assigns.period}
            id -> %{"period" => socket.assigns.period, "shadow_config_id" => id}
          end

        {:noreply, push_patch(socket, to: "/stats/router?" <> URI.encode_query(query))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("select_shadow_version", _params, socket), do: {:noreply, socket}

  defp show_more(socket, key) do
    shown = Map.get(socket.assigns.shown_counts, key, socket.assigns.per_page)

    assign(
      socket,
      :shown_counts,
      Map.put(socket.assigns.shown_counts, key, shown + socket.assigns.per_page)
    )
  end

  defp toggle_direction(:asc), do: :desc
  defp toggle_direction(:desc), do: :asc

  # Order state that travels per table in the URL (`?sort[<table_id>]=field:dir`).
  # Parsing is defensive: unknown table ids, unknown fields and foreign
  # values are ignored — never `String.to_atom/1` on user input.
  defp parse_sorts(%{"sort" => entries}) when is_map(entries) do
    Enum.reduce(entries, %{}, fn
      {table_id, spec}, acc when is_binary(table_id) and is_binary(spec) ->
        case sort_entry_spec(spec) do
          {field, direction} when is_atom(field) and direction in [:asc, :desc] ->
            if Map.has_key?(@sortable_tables, table_id),
              do: Map.put(acc, table_id, {field, direction}),
              else: acc

          _ ->
            acc
        end

      _other, acc ->
        acc
    end)
  end

  defp parse_sorts(_params), do: %{}

  # The shared `<.table>` component emits `field:direction`; the direction
  # is optional and falls back to `desc` (the way a fresh column sort works).
  defp sort_entry_spec(spec) when is_binary(spec) do
    case String.split(spec, ":", parts: 2) do
      [field, direction] ->
        field = Map.get(@allowed_sort_fields, field)

        direction =
          case direction do
            "asc" -> :asc
            "desc" -> :desc
            _ -> :desc
          end

        {field, direction}

      _ ->
        {nil, nil}
    end
  end

  defp table_definition(table_id) when is_binary(table_id),
    do: @sortable_tables[table_id]

  # The entry a fresh click lands on: the same field toggles the
  # direction (counting the table's default state, not just the URL), a
  # new field starts descending (same vocabulary every table had).
  defp next_sort_entry(sorts, table_id, field, default_field) do
    {current_field, current_direction} = Map.get(sorts, table_id, {default_field, :desc})

    if current_field == field do
      {field, toggle_direction(current_direction)}
    else
      {field, :desc}
    end
  end

  # Re-apply ONE table's order over the rows already loaded in the socket —
  # the other tables keep whatever order their own state says.
  defp resort_table(socket, key, field, direction) do
    case socket.assigns do
      %{^key => rows} when is_list(rows) -> assign(socket, key, sort_rows(rows, field, direction))
      _ -> socket
    end
  end

  # URL of the section for a push (sort/search): the same path the period
  # selector uses, carrying the whole current query (período, filtros de
  # FinOps, ?q= y ?sort[<tabla>]=).
  defp stats_url(assigns) do
    period_target(assigns) <> "?" <> URI.encode_query(stats_query(assigns))
  end

  ## Data loading ---------------------------------------------------------

  # TTLs of the structural bundles and the Resumen counters come from
  # `StatsFreshness` (per period). The counters TTL must outlive
  # `@reload_interval_ms` (3s) so a viewer's next tick reads the entry the
  # previous tick published instead of computing its own — with N viewers that
  # is one aggregate per window instead of N every 3s. Same rationale as the
  # 5s realtime pulse (`Metrics.RealtimeSummary`).
  #
  # In tests the cache is off (config :stats_structural_cache): specs share
  # the app's ETS table and would hand each other bundles.
  @period_prewarm_ttl 60_000

  defp structural_cache_enabled?,
    do: Application.get_env(:tokengate, :stats_structural_cache, enabled: true)[:enabled] != false

  # La llave describe TODO lo que cambia el bundle: pestaña, período,
  # timezone (horas locales), drilldown activo y scope (`nil` = admin global).
  # El orden de las tablas NO entra: se aplica al asignar
  # (ver `apply_sorting/2`), así dos visores con distinto sort comparten el
  # mismo cálculo.
  defp structural_cache_key(%{live_action: :router} = params) do
    {:stats_structural, :router, params.period, params.timezone, params.model_filter,
     params.group_filter, params.group_id, params.provider_id, params[:agent_key],
     params[:shadow_config_id], cache_scope(params)}
  end

  defp structural_cache_key(params) do
    provider_id =
      if params.live_action in [:provider, :finops], do: params.provider_id, else: nil

    {:stats_structural, params.live_action, params.period, params.timezone, params.model_filter,
     params.group_filter, params.group_id, provider_id, params[:agent_key],
     params[:finops_user_id], params[:finops_service_id], cache_scope(params)}
  end

  # Lectura/escritura del cache con el flag de tests: deshabilitado, ambos
  # lados son pass-through (compute directo, fetch siempre miss).
  defp cached_structural_bundle(key) do
    if structural_cache_enabled?() do
      case DashboardCache.fetch(key) do
        {:ok, %{stats_part_failed: _}} = _poisoned ->
          DashboardCache.invalidate(key)
          :miss

        other ->
          other
      end
    else
      :miss
    end
  end

  defp cached_structural_bundle(key, period, compute_fn) do
    compute = fn -> compute_fn.() |> reject_failed_bundle!() end

    if structural_cache_enabled?() do
      DashboardCache.fetch_or_compute(key, compute,
        ttl: StatsFreshness.structural_ttl(period),
        stale_ttl: StatsFreshness.structural_stale_ttl(period)
      )
    else
      compute.()
    end
  end

  @doc false
  # Never let a poisoned/failed bundle enter DashboardCache: a raise here makes
  # `DashboardCache.hold_and_compute/4` release its lock without writing.
  def reject_failed_bundle!(%{stats_part_failed: reason}) do
    cond do
      is_exception(reason) ->
        raise reason

      match?({kind, _} when kind in [:throw, :exit], reason) ->
        {kind, value} = reason
        :erlang.raise(kind, value, [])

      true ->
        raise "stats part failed: #{inspect(reason)}"
    end
  end

  def reject_failed_bundle!(bundle), do: bundle

  # Runs the structural load inside the async task and reports whether the
  # compute actually ran (`cold?`). A stale-within-grace reply never invokes
  # the compute closure, so it is not a cold load and must not kick the
  # canonical-period prewarm.
  defp load_structural_bundle(key, period, compute_fn) do
    ran = :counters.new(1, [:atomics])

    try do
      bundle =
        cached_structural_bundle(key, period, fn ->
          :counters.add(ran, 1, 1)
          compute_fn.()
        end)

      {:counters.get(ran, 1) > 0, bundle}
    rescue
      exception -> {false, %{stats_part_failed: exception}}
    catch
      kind, reason -> {false, %{stats_part_failed: {kind, reason}}}
    end
  end

  # Kick off an async data load. The socket renders right away with the
  # previous period's data (or empty values on first mount) plus an inline
  # loading indicator; when every query finishes, the new data lands in one
  # diff via handle_info/2. Switching periods quickly cancels the in-flight
  # load automatically.
  defp start_data_load(socket) do
    params = data_params(socket.assigns)
    key = structural_cache_key(params)

    case params.live_action do
      # El Resumen se parte en dos cargas: los contadores (resumen del
      # período + el anterior → deltas) y los agregados estructurales
      # (perfil horario, modelo×proveedor, picos y el sweep de
      # concurrencia). Sólo los contadores se recargan con `logs:new`;
      # lo estructural espera a un cambio de período, un refresh o un
      # cambio de pestaña.
      #
      # Las dos mitades van por `DashboardCache` con single-flight: un
      # bundle estructural que tarda decenas de segundos se calcula UNA vez
      # por scope/pestaña/período y los contadores se comparten entre
      # visores dentro de su TTL corto.
      :index ->
        socket =
          case cached_structural_bundle(key) do
            {:ok, bundle} ->
              # HIT: the structural data lands synchronously and no :stats_data
              # task runs, so nothing else would clear the spinner (the counters
              # task never touches stats_loading). Clear it here, otherwise the
              # overview wedges "loading" on every cached period switch.
              socket
              |> assign(bundle)
              |> assign(:stats_loading, false)
              |> assign(:load_error, false)
              |> assign(:load_error_detail, nil)

            :miss ->
              socket
              |> start_async(:stats_data, fn ->
                load_structural_bundle(key, params.period, fn ->
                  compute_structural_assigns(params)
                end)
              end)
              |> assign(:stats_loading, true)
          end

        start_async(socket, :stats_counters, fn -> compute_counter_assigns(params) end)

      # La vista Router: un bundle propio (analítica del SmartRouter sobre
      # `request_logs`), con el mismo cache estructural que el resto de tabs.
      :router ->
        case cached_structural_bundle(key) do
          {:ok, bundle} ->
            socket
            |> assign(:stats_loading, false)
            |> assign(:load_error, false)
            |> assign(:load_error_detail, nil)
            |> assign(empty_structural_assigns(:router))
            |> assign(bundle)

          :miss ->
            socket
            |> start_async(:stats_data, fn ->
              load_structural_bundle(key, params.period, fn -> compute_router_assigns(params) end)
            end)
            |> assign(:stats_loading, true)
        end

      # El resto de las pestañas: el mismo bundle único de siempre, ahora
      # bajo la clave estructural (rankings con percentile_cont, picos,
      # presupuestos de perfiles/servicios/usuarios: un cálculo por minuto
      # y scope en vez de uno por clic y visor). El hit responde ya, sin
      # spinner: el bundle no describe el instante.
      _ ->
        case cached_structural_bundle(key) do
          {:ok, bundle} ->
            socket
            |> assign(:stats_loading, false)
            |> assign(:load_error, false)
            |> assign(:load_error_detail, nil)
            |> assign(empty_structural_assigns(params.live_action))
            |> assign(apply_sorting(bundle, socket.assigns.sorts))

          :miss ->
            socket
            |> start_async(:stats_data, fn ->
              load_structural_bundle(key, params.period, fn -> compute_data_assigns(params) end)
            end)
            |> assign(:stats_loading, true)
        end
    end
  end

  # Recarga de contadores del Resumen, sin la parte estructural: la usa el
  # broadcast `logs:new` (ver handle_info/2).
  defp start_counters_load(socket) do
    params = data_params(socket.assigns)

    start_async(socket, :stats_counters, fn -> compute_counter_assigns(params) end)
  end

  ## Canonical-period prewarm ------------------------------------------------
  #
  # After a genuinely COLD structural load of one period, warm the sibling
  # canonical periods for the same action/filters/scope/zone in unlinked
  # background tasks, so a period switch finds the bundle already cached.
  # Throttled by a period-independent marker in `DashboardCache`: the marker
  # key carries the action and every filter/scope/timezone that changes the
  # bundle, but NOT the period — one cold load pays for the warmup once per
  # marker TTL, not once per period click.

  defp maybe_prewarm_canonical_periods(socket) do
    params = data_params(socket.assigns)

    if connected?(socket) and params.live_action != :live and structural_cache_enabled?() and
         StatsFreshness.prewarm_enabled?() and not drilldown_filter?(params) do
      prewarm_canonical_periods(params)
    end

    :ok
  end

  # A drilldown filter (a specific model, limit profile, provider, agent,
  # user/service in FinOps, or a Shadow version) makes the bundle key unique to
  # that filter combination, so the prewarm marker would miss on every new
  # selection and spawn three sibling-period computes for a view the operator
  # is only exploring. Prewarm is reserved for the clean canonical tabs.
  defp drilldown_filter?(params) do
    Enum.any?(
      [
        params.model_filter,
        params.group_filter,
        params.group_id,
        params.provider_id,
        params[:agent_key],
        params[:finops_user_id],
        params[:finops_service_id],
        params[:shadow_config_id]
      ],
      &(&1 not in [nil, ""])
    )
  end

  defp prewarm_canonical_periods(params) do
    marker_key = prewarm_marker_key(params)

    case DashboardCache.fetch(marker_key) do
      {:ok, _marker} ->
        :ok

      :miss ->
        DashboardCache.put(marker_key, %{}, @period_prewarm_ttl)
        # One background task computes the siblings sequentially: spawning one
        # task per period multiplied the nested max_concurrency (up to 9 heavy
        # queries against a pool of 10) and prewarming the 30d bundle was the
        # most expensive neighbour of all. 30d is never prewarmed in background.
        Task.start(fn -> prewarm_sibling_periods(params) end)
        :ok
    end
  end

  defp prewarm_sibling_periods(params) do
    params.period
    |> StatsFreshness.other_canonical_periods()
    |> Enum.reject(&(&1 == "30d"))
    |> Enum.reduce_while(:ok, fn period, _acc ->
      other_params = %{params | period: period}
      key = structural_cache_key(other_params)

      if DashboardCache.fetch(key) == :miss do
        case prewarm_period(other_params, key) do
          :ok -> {:cont, :ok}
          _error -> {:halt, :error}
        end
      else
        {:cont, :ok}
      end
    end)

    :ok
  end

  # The prewarm marker key is period-independent on purpose: it throttles the
  # warmup of ALL sibling periods, not one marker per period. Its first element
  # is unique to the marker so it never collides with a structural/prev/current
  # cache key (nor with the test helpers that tab2list key patterns).
  defp prewarm_marker_key(params) do
    {:stats_period_prewarm, params.live_action, params.model_filter, params.group_filter,
     params.group_id, params.provider_id, params[:agent_key], params[:finops_user_id],
     params[:finops_service_id], params[:shadow_config_id], params.timezone, cache_scope(params)}
  end

  # Unlinked background compute of ONE sibling period's structural bundle,
  # through the same cached path (and the same compute_*_assigns the
  # foreground uses for that live_action). A failure is logged and swallowed:
  # prewarming is opportunistic and must never crash the LiveView.
  defp prewarm_period(params, key) do
    compute_fn =
      case params.live_action do
        :router -> fn -> compute_router_assigns(params) end
        :index -> fn -> compute_structural_assigns(params) end
        _ -> fn -> compute_data_assigns(params) end
      end

    cached_structural_bundle(key, params.period, compute_fn)
    :ok
  rescue
    exception ->
      require Logger

      Logger.warning(
        "stats period prewarm failed for #{params.period}: #{Exception.format(:error, exception)}"
      )

      :error
  catch
    kind, reason ->
      require Logger

      Logger.warning(
        "stats period prewarm failed for #{params.period}: #{inspect({kind, reason})}"
      )

      :error
  end

  # Params de una carga: el socket ya trae todo lo que los loaders necesitan.
  defp data_params(assigns) do
    %{
      user: assigns.current_user,
      period: assigns.period,
      model_filter: assigns.model_filter,
      group_filter: assigns.group_filter,
      group_id: assigns.group_id,
      provider_id: assigns[:provider_id],
      finops_user_id: assigns[:finops_user_id],
      finops_service_id: assigns[:finops_service_id],
      agent_key: assigns[:agent_key],
      shadow_config_id: assigns[:shadow_config_id],
      scope_member_ids: assigns.scope_member_ids,
      live_action: assigns.live_action,
      timezone: assigns[:timezone] || "Etc/UTC"
    }
  end

  # Gate de cargas: un patch que no mueve el resultado (período, filtros,
  # drilldown y versión shadow idénticos) NO relanza queries — la timezone
  # entra en la firma porque los buckets horarios dependen de ella. Los
  # patches de presentación (?q=, ?sort[<tabla>]=) caen aquí y regresan sin
  # tocar la DB: el estado ya vive en el socket.
  defp load_or_skip(socket) do
    signature = data_signature(socket.assigns)

    if socket.assigns[:loaded_params] == signature do
      socket
    else
      socket
      |> start_data_load()
      |> assign(:loaded_params, data_signature(socket.assigns))
    end
  end

  defp data_signature(assigns) do
    provider_id =
      if assigns.live_action in [:provider, :finops], do: assigns[:provider_id], else: nil

    {assigns.live_action, assigns.period, assigns.model_filter, assigns.group_filter,
     assigns.group_id, provider_id, assigns[:finops_user_id], assigns[:finops_service_id],
     assigns[:agent_key], assigns[:shadow_config_id], assigns[:timezone] || "Etc/UTC"}
  end

  @impl true
  def handle_async(:stats_data, {:ok, {cold?, data}}, socket) do
    {failure, data} = Map.pop(data, :stats_part_failed)

    # Safety net: an Activity bundle with failed parts must never render as a
    # healthy partial period (and previous period assigns stay untouched).
    {activity_failure, data} =
      case data do
        %{activity: %{failed: [{_key, reason} | _]}} ->
          {reason,
           Map.drop(data, [
             :activity,
             :previous_activity,
             :activity_provider_consumers,
             :previous_provider_consumers,
             :previous_consumers,
             :activity_models
           ])}

        _ ->
          {nil, data}
      end

    failure = failure || activity_failure
    if failure, do: log_part_failed("stats data load", failure)

    # Carga parcial: no se resetean los defaults, así que todo assign que la
    # parte caída no reemplazó conserva lo que ya estaba en pantalla (el período
    # anterior). En una carga limpia se rearma el default como antes.
    incoming =
      if failure do
        data
      else
        Map.merge(empty_structural_assigns(socket.assigns.live_action), data)
      end

    socket =
      socket
      |> assign(:stats_loading, false)
      |> assign(:load_error, failure != nil)
      |> assign(:load_error_detail, describe_failure(failure))
      |> assign(incoming)
      |> assign(apply_sorting(data, socket.assigns.sorts))

    if cold? and is_nil(failure), do: maybe_prewarm_canonical_periods(socket)

    {:noreply, socket}
  end

  # La tarea murió con una query real explotada: el motivo original ya está
  # en el log (run_parallel lo re-eleva). En la UI no se finge éxito: se
  # declara el fallo y se dice que lo visible es el periodo anterior.
  def handle_async(:stats_data, {:exit, reason}, socket) do
    require Logger
    Logger.warning("stats data load failed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:stats_loading, false)
     |> assign(:load_error, true)
     |> assign(:load_error_detail, describe_failure(reason))}
  end

  # Los contadores del Resumen llegan en su propia tarea y se aplican solos:
  # no tocan `stats_loading` (quien la apaga es la parte estructural, que es
  # la pesada) ni pisan el resto de los assigns.
  def handle_async(:stats_counters, {:ok, data}, socket) do
    {failure, data} = Map.pop(data, :stats_part_failed)
    if failure, do: log_part_failed("stats counters load", failure)

    {:noreply, socket |> assign(data) |> assign(counters_error: failure != nil)}
  end

  # La banda de "En vivo" (paquete de actividad + ranking de modelos) llega en
  # su propia tarea, desde UNA entrada compartida. Sólo se aplica si la pestaña
  # sigue siendo :live: el resto de las pestañas usa `@activity` para otra cosa
  # y no debe recibir la ventana de minutos de la banda.
  @impl true
  def handle_async(
        :live_activity,
        {:ok,
         %{
           activity: activity,
           activity_models: models,
           today_metrics: today_metrics,
           org_budget: org_budget,
           day_by_hour: day_by_hour
         }},
        socket
      ) do
    if socket.assigns.live_action == :live do
      {:noreply,
       socket
       |> assign(:activity, activity)
       |> assign(:activity_models, models)
       |> assign(:today_metrics, today_metrics)
       |> assign(:org_budget, org_budget)
       |> assign(:day_by_hour, day_by_hour)
       |> assign(:last_sync_at, DateTime.utc_now())
       |> assign(:live_day_loaded, true)}
    else
      {:noreply, socket}
    end
  end

  # La banda no pudo leerse: se conserva lo que ya había en pantalla (la
  # ventana anterior) en vez de pintar una banda vacía. El flag de carga se
  # libera igual para que la vista no quede esperando para siempre.
  def handle_async(:live_activity, {:exit, reason}, socket) do
    require Logger
    Logger.warning("live activity load failed: #{inspect(reason)}")
    {:noreply, assign(socket, :live_day_loaded, true)}
  end

  # Los KPIs reventaron: el usuario veía ceros sin explicación. Mismo trato
  # honesto que el bundle estructural.
  def handle_async(:stats_counters, {:exit, reason}, socket) do
    require Logger
    Logger.warning("stats counters load failed: #{inspect(reason)}")

    {:noreply, assign(socket, counters_error: true)}
  end

  # Lo que la pantalla dice del fallo. El motivo ya se logueaba, pero el aviso
  # era genérico: con "no cargó" no se sabe si fue el paquete de consumidores,
  # una consulta que se pasó del timeout o el guard de cobertura, y sin acceso a
  # los logs de producción el operador no tiene con qué reportarlo.
  defp describe_failure(nil), do: nil

  defp describe_failure(%{__exception__: true} = exception) do
    exception |> Exception.message() |> truncate_detail()
  end

  defp describe_failure({kind, reason}) when kind in [:error, :throw, :exit] do
    "#{kind}: #{inspect(reason)}" |> truncate_detail()
  end

  defp describe_failure(reason), do: reason |> inspect() |> truncate_detail()

  defp truncate_detail(text) do
    text = to_string(text)

    if String.length(text) > 200 do
      String.slice(text, 0, 200) <> "…"
    else
      text
    end
  end

  defp log_part_failed(label, reason) do
    require Logger
    Logger.warning("#{label} failed for one part: #{inspect(reason)}")
  end

  # `logs:new` broadcast — route by tab:
  #   * live: prepend to the feed + refresh the pulse
  #   * overview: coalesce into a counters-only reload (KPIs y deltas);
  #     los agregados estructurales NO se re-ejecutan acá
  @impl true
  def handle_info({:new_log, log}, socket) do
    case socket.assigns.live_action do
      :live ->
        # El evento NO recalcula el pulso: bajo carga esto corría
        # `realtime_summary/1` una vez por request y por visor conectado. Se
        # marca sucio y se programa UN :reload_pulse por intervalo; el valor
        # sale de la entrada compartida de `Metrics.RealtimeSummary`, así que N
        # visores comparten un solo cálculo.
        #
        # With the log paused the new row does not enter the stream: it is
        # counted and kept aside to be inserted on resume. The loaded list is
        # never reloaded.
        socket =
          if socket.assigns[:log_paused] do
            buffer_paused_log(socket, log)
          else
            socket
            |> stream_insert(:live_feed, log, at: 0, limit: @live_feed_size)
            |> assign(:last_sync_at, DateTime.utc_now())
          end

        {:noreply, schedule_pulse_refresh(socket)}

      :index ->
        if not socket.assigns.reload_scheduled do
          Process.send_after(self(), :reload_counters, @reload_interval_ms)
          {:noreply, assign(socket, :reload_scheduled, true)}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # Recarga coalescida del Resumen: sólo los contadores que el broadcast
  # invalida. Los agregados estructurales — perfil horario, modelo×proveedor,
  # minutos/horas pico y el sweep de concurrencia — son scans crudos de toda
  # la ventana y el tráfico nuevo no cambia el perfil del período, así que no
  # entran en este camino: se recalculan al cambiar de período, con el
  # refresh o al volver a la pestaña.
  def handle_info(:reload_counters, socket) do
    {:noreply,
     socket
     |> assign(:reload_scheduled, false)
     |> start_counters_load()}
  end

  ## "En vivo" tab ----------------------------------------------------------

  # Realtime refresh: metrics_updated is broadcast on every proxied request;
  # coalesce into one reload per @live_refresh_interval_ms. The periodic
  # :live_tick keeps the page moving even with zero traffic (chart shifts,
  # "hace Ns" ages).
  def handle_info({:metrics_updated, _lite}, socket) do
    if socket.assigns.live_action == :live and not socket.assigns.reload_scheduled do
      Process.send_after(self(), :reload_live, @live_refresh_interval_ms)
      {:noreply, assign(socket, :reload_scheduled, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:reload_live, socket) do
    if socket.assigns.live_action == :live do
      {:noreply,
       socket
       |> assign(:reload_scheduled, false)
       |> load_live_data()}
    else
      {:noreply, assign(socket, :reload_scheduled, false)}
    end
  end

  # Pulso coalescido del feed. Llega como mucho una vez por
  # @live_refresh_interval_ms aunque el proxy emita cientos de `logs:new`.
  def handle_info(:reload_pulse, socket) do
    socket = assign(socket, :pulse_scheduled, false)

    if socket.assigns.live_action == :live do
      {:noreply,
       socket
       |> assign(:pulse, live_pulse())
       |> assign(:live_drivers, live_drivers())}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:live_tick, socket) do
    if socket.assigns.live_action == :live do
      ref = Process.send_after(self(), :live_tick, @live_refresh_interval_ms)

      {:noreply,
       socket |> assign(:live_tick_timer, ref) |> assign(:inflight_count, Inflight.count())}
    else
      {:noreply, assign(socket, :live_tick_timer, nil)}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Pure orchestration: no socket, no assigns — everything runs off plain
  # values so it can execute inside an async task (queries in parallel).
  # Bundle completo de las pestañas de datos (Modelos, Perfiles de límites, Servicios,
  # Usuarios, Proveedores): contadores (sólo si el template los lee) + desgloses.
  defp compute_data_assigns(params) do
    opts = period_opts(params)

    (metric_task_if_read(params, opts) ++ breakdown_tasks(params, opts))
    |> run_parallel()
    |> Map.new()
    |> unpack_models_bundle()
    |> unpack_overview_bundles()
    |> derive_series_labels()
  end

  defp unpack_models_bundle(%{models_bundle: {models, model_providers}} = data) do
    data
    |> Map.delete(:models_bundle)
    |> Map.put(:breakdown_model, models)
    |> Map.put(:breakdown_model_by_provider, model_providers)
  end

  defp unpack_models_bundle(data), do: data

  # Only the views whose template renders `@metrics` ask for the period
  # summary; the rest used to compute it (behind the rollup coverage guard)
  # and drop it in the render. These views don't render deltas either, so
  # they need the CURRENT window only — not the previous one.
  defp metric_task_if_read(%{live_action: :model} = params, opts), do: metric_task(params, opts)

  defp metric_task_if_read(%{live_action: :models, model_filter: id} = params, opts)
       when is_binary(id),
       do: metric_task(params, opts)

  defp metric_task_if_read(%{live_action: :group} = params, opts), do: metric_task(params, opts)

  defp metric_task_if_read(%{live_action: :groups, group_filter: id} = params, opts)
       when is_binary(id),
       do: metric_task(params, opts)

  defp metric_task_if_read(_params, _opts), do: []

  defp metric_task(params, opts) do
    [fn -> {:metrics, summary_to_metrics(fetch_current_summary(params, opts))} end]
  end

  # Contadores del Resumen (:index): resumen del período + del anterior (los
  # deltas de los KPI). Son los dos agregados livianos del bundle y lo único
  # que se re-ejecuta en cada recarga por `logs:new`.
  defp compute_counter_assigns(params) do
    # El centinela se saca antes de mezclar los deltas (que necesitan las dos
    # mitades) y vuelve a entrar después, para que `handle_async/3` lo vea.
    {failure, data} =
      params
      |> counter_tasks(period_opts(params))
      |> run_parallel()
      |> Map.new()
      |> Map.pop(:stats_part_failed)

    data = merge_prev_metrics(data)

    if failure, do: Map.put(data, :stats_part_failed, failure), else: data
  end

  # Agregados estructurales del Resumen: describen el período, no el tráfico
  # del momento (perfil horario, modelo×proveedor, horas/minutos pico y el
  # pico de concurrencia). Se recalculan al cambiar de período, con el
  # refresh o al volver a la pestaña — no en cada broadcast.
  defp compute_structural_assigns(params) do
    params
    |> breakdown_tasks(period_opts(params))
    |> run_parallel()
    |> Map.new()
    |> unpack_overview_bundles()
    |> derive_series_labels()
  end

  # Bundle de la vista Router. Todo sale de `SmartRouter.Analytics` sobre la
  # MISMA ventana canónica del selector de período; la página no recalcula
  # ningún ahorro por su cuenta.
  #
  # Los insights NO son una consulta más: se derivan en memoria del resumen,
  # del semáforo de falsos ahorros y del mix de casos de uso que esta misma
  # carga ya pidió. Volver a llamar a `decision_insights/1` repetía esos tres
  # escaneos (los más caros del módulo) para tirar el resultado.
  defp compute_router_assigns(params) do
    filters = router_filters(params)

    bundle =
      [
        fn -> {:router_summary, Analytics.summary(filters)} end,
        fn -> {:router_use_cases, Analytics.use_case_breakdown(filters)} end,
        fn -> {:router_model_perf, Analytics.model_performance(filters)} end,
        fn -> {:router_vs_direct, Analytics.router_vs_direct_by_subject(filters)} end,
        fn -> {:router_attribution, Analytics.who_spent_on_what(filters)} end,
        fn -> {:router_signals, Analytics.false_savings_signals(filters)} end,
        fn -> {:router_sources, Analytics.decision_source_breakdown(filters)} end,
        fn -> {:router_shadow_comparison, Analytics.shadow_comparison(filters)} end
      ]
      |> run_parallel()
      |> Map.new()

    bundle
    |> Map.put(
      :router_insights,
      Analytics.decision_insights_from(
        bundle.router_summary,
        bundle.router_signals,
        bundle.router_use_cases
      )
    )
    |> put_shadow_migrations(filters, params[:shadow_config_id])
  end

  # The migration breakdown is only ever rendered for ONE version (the table is
  # per migration, not per version), so loading it is a second read — and only
  # when there is something to select. The version the operator asked for in
  # `?shadow_config_id=` wins; it falls back to the busiest version when the
  # param is absent or points at a version with no evaluations in the window.
  defp put_shadow_migrations(%{router_shadow_comparison: []} = bundle, _filters, _requested_id) do
    bundle
    |> Map.put(:router_shadow_migrations, [])
    |> Map.put(:router_shadow_selected_id, nil)
  end

  defp put_shadow_migrations(bundle, filters, requested_id) do
    rows = bundle.router_shadow_comparison

    selected = Enum.find(rows, &(&1.shadow_config_id == requested_id)) || hd(rows)

    Map.merge(bundle, %{
      router_shadow_migrations: Analytics.shadow_migrations(selected.shadow_config_id, filters),
      router_shadow_selected_id: selected.shadow_config_id
    })
  end

  defp router_filters(params) do
    %{from: from, to: to} = Periods.period_bounds(params.period, params.timezone)
    [from: from, to: to]
  end

  # drilldown_series_labels se deriva EN MEMORIA de la daily series que ya se
  # calculó — no de una segunda ejecución de la misma query.
  defp derive_series_labels(%{drilldown_series: series} = assigns) when is_list(series) do
    Map.put(
      assigns,
      :drilldown_series_labels,
      series |> Enum.map(& &1.label) |> Enum.uniq() |> Enum.sort()
    )
  end

  defp derive_series_labels(assigns), do: assigns

  defp period_opts(params) do
    %{from: from, to: to} = Periods.period_bounds(params.period, params.timezone)
    [from: from, to: to, timezone: params.timezone]
  end

  defp counter_tasks(params, opts) do
    [
      fn -> {:metrics, summary_to_metrics(fetch_current_summary(params, opts))} end,
      fn ->
        {:prev_metrics,
         summary_to_metrics(previous_summary(params, params.period, params.timezone))}
      end
    ]
  end

  # Both halves of the Resumen counters are shared between viewers: the
  # previous window for 60s (closed and immutable) and the current one for
  # `StatsFreshness.counters_ttl/1` (long enough to outlive the per-viewer 3s
  # reload; no stale grace — the counters stay fresh-or-miss). With N open
  # overviews, the 3s tick used to run N pairs of hybrid summaries — each with
  # its rollup coverage guard — against the same pool the proxy is using. Now
  # it runs one pair per window.
  defp fetch_current_summary(params, opts) do
    if structural_cache_enabled?() do
      DashboardCache.fetch_or_compute(
        {:stats_current_summary, params.model_filter, params.group_filter, params.period,
         params.timezone, cache_scope(params)},
        fn -> fetch_summary(params, opts) end,
        ttl: StatsFreshness.counters_ttl(params.period)
      )
    else
      fetch_summary(params, opts)
    end
  end

  # Elemento de alcance del caché. Los que leen toda la organización (admins
  # y operadores de solo lectura) comparten UNA entrada global (`nil`); el
  # resto ve sus propios números, así que la clave lleva el id del USUARIO — no
  # los ids de membresía: un usuario sin membresía viva tiene `[]`, la misma
  # lista que un manager, y ambas respuestas se pisarían entre sí.
  defp cache_scope(%{user: user}) when not is_nil(user) do
    if Accounts.org_reader?(user), do: nil, else: {:user, user.id}
  end

  defp cache_scope(_params), do: :anonymous

  # Fetch the previous period's summary for delta comparison.
  # `previous_period_bounds` handles the whole canonical set (today, yesterday,
  # week, 30d) plus the legacy builders; every one of them stays inside the
  # retention window.
  defp previous_summary(params, period, timezone) do
    cached_prev_summary(params, period, timezone)
  end

  defp do_previous_summary(params, period, timezone) do
    %{from: prev_from, to: prev_to} = Periods.previous_period_bounds(period, timezone)
    prev_opts = [from: prev_from, to: prev_to, timezone: timezone]
    fetch_summary(params, prev_opts)
  end

  # La ventana ANTERIOR está cerrada e inmutable: su resumen no cambia entre
  # recargas, pero el Resumen se recarga cada 3 s por visor (`logs:new`) y
  # cada uno re-ejecutaba este agregado. Va por DashboardCache con TTL de
  # 60 s —la misma ventana que el bundle estructural— y llave que lleva TODO
  # lo que cambia el resultado: filtros, período, timezone y scope. El
  # contador del período actual sigue sin caché (un KPI viejo se lee como
  # número roto).
  @prev_summary_cache_ttl 60_000

  defp cached_prev_summary(params, period, timezone) do
    if structural_cache_enabled?() do
      DashboardCache.fetch_or_compute(
        prev_summary_cache_key(params, period, timezone),
        fn -> do_previous_summary(params, period, timezone) end,
        ttl: @prev_summary_cache_ttl
      )
    else
      do_previous_summary(params, period, timezone)
    end
  end

  defp prev_summary_cache_key(params, period, timezone) do
    {:stats_prev_summary, params.model_filter, params.group_filter, period, timezone,
     cache_scope(params)}
  end

  # Merge prev_metrics into the :metrics map as delta percentages.
  defp merge_prev_metrics(%{metrics: metrics, prev_metrics: prev} = data) do
    deltas =
      metrics
      |> compute_deltas(prev)
      |> Map.put(:cost_per_req, cost_per_req_delta(metrics, prev))
      |> Map.put(:cache_hit_pp, cache_hit_delta(metrics, prev))

    Map.put(data, :metrics, Map.put(metrics, :deltas, deltas))
  end

  defp merge_prev_metrics(data), do: data

  defp cost_per_req_delta(%{requests_total: cur_n, cost_usd: cur_c}, %{
         requests_total: prev_n,
         cost_usd: prev_c
       })
       when cur_n > 0 and prev_n > 0 do
    cur_avg = Decimal.div(cur_c, Decimal.new(cur_n))
    prev_avg = Decimal.div(prev_c, Decimal.new(prev_n))
    decimal_pct_delta(cur_avg, prev_avg)
  end

  defp cost_per_req_delta(_, _), do: nil

  # Diferencia en puntos porcentuales del cache hit. Es un 0.0 REAL cuando las
  # dos ventanas tienen entrada y ningún acierto — `Stats.cache_hit_pct/2`
  # devuelve "0.0%" en ese caso, no "—" —, así que el delta sólo es nil cuando
  # falta denominador en alguna de las dos ventanas.
  defp cache_hit_delta(
         %{prompt_tokens: cur_p} = cur,
         %{prompt_tokens: prev_p} = prev
       )
       when cur_p > 0 and prev_p > 0 do
    cur_r = Map.get(cur, :cache_read_tokens, 0)
    prev_r = Map.get(prev, :cache_read_tokens, 0)
    cur_pct = cur_r / cur_p * 100
    prev_pct = prev_r / prev_p * 100
    Float.round(cur_pct - prev_pct, 1)
  end

  defp cache_hit_delta(_, _), do: nil

  # Run every query function concurrently and collect results in order.
  # Queries share the Repo pool, so wall time is pool rounds, not the sum of
  # every query — this is what makes period switching feel fast.
  #
  # Una consulta que explota NO tumba la carga: el crash se atrapa DENTRO de la
  # tarea, porque el `{:exit, reason}` de `Task.async_stream` viaja sin la clave
  # de la parte (la produce el cuerpo de la función) y antes se convertía en un
  # `exit` que mataba el LiveView entero — el navegador reconectaba y volvía a
  # pedir el mismo bundle que acababa de morir. La parte fallida se reporta con
  # el centinela `:stats_part_failed`, que `handle_async/3` sabe leer: queda el
  # período anterior en pantalla más el aviso.
  defp run_parallel(fun_list) do
    fun_list
    # max_concurrency: 3 — lanzar 5+ escaneos fríos en paralelo contra un
    # pool de 10 los hace competir por conexiones y page cache: el 15s de
    # DBConnection incluye la espera en cola, no solo la ejecución.
    |> Task.async_stream(fn fun -> run_part(fun) end,
      timeout: :infinity,
      max_concurrency: 3
    )
    |> Enum.map(fn
      {:ok, {:ok, result}} -> result
      {:ok, {:error, reason}} -> {:stats_part_failed, reason}
      {:exit, reason} -> {:stats_part_failed, reason}
    end)
  end

  # Una lectura cuya conexión murió por una orden del administrador de la base
  # (`admin_shutdown` 57P01) se reintenta una vez. Ojo: 57P01 NO prueba que el
  # query nunca corrió — AlloyDB (`promote_cancel_to_terminate`) también lo
  # emite cuando cancela/termina una query en vuelo, y el reintento sólo es
  # seguro porque estas partes son SELECT de lectura. `TransientRetry` excluye
  # timeouts de cola/ejecución para no duplicar el costo de un 30d lento.
  @doc false
  def run_part(fun), do: Tokengate.Metrics.TransientRetry.run(fun)

  defp summary_to_metrics(summary) do
    %{
      requests_total: summary.request_count,
      cost_usd: summary.total_cost_usd,
      prompt_tokens: summary.total_prompt_tokens,
      completion_tokens: summary.total_completion_tokens,
      cache_read_tokens: Map.get(summary, :total_cache_read_tokens, 0),
      cache_creation_tokens: Map.get(summary, :total_cache_creation_tokens, 0),
      avg_tps: Map.get(summary, :avg_tps)
    }
  end

  # Delta percentages for KPI comparison vs the previous period.
  # Returns nil when the previous value was zero (can't compute % change).
  defp compute_deltas(current, prev) do
    %{
      requests_total: pct_delta(current.requests_total, prev.requests_total),
      cost_usd: decimal_pct_delta(current.cost_usd, prev.cost_usd),
      prompt_tokens: pct_delta(current.prompt_tokens, prev.prompt_tokens),
      completion_tokens: pct_delta(current.completion_tokens, prev.completion_tokens)
    }
  end

  defp pct_delta(_current, 0), do: nil
  defp pct_delta(_current, nil), do: nil

  defp pct_delta(current, prev) when is_number(prev) and prev != 0 do
    Float.round((current - prev) / abs(prev) * 100, 1)
  end

  defp decimal_pct_delta(_current, %Decimal{coef: 0}), do: nil
  defp decimal_pct_delta(_current, nil), do: nil

  defp decimal_pct_delta(current, prev) do
    if Decimal.equal?(prev, Decimal.new(0)) do
      nil
    else
      current
      |> Decimal.sub(prev)
      |> Decimal.div(Decimal.abs(prev))
      |> Decimal.mult(Decimal.from_float(100.0))
      |> Decimal.round(1)
      |> Decimal.to_float()
    end
  end

  # Each task returns {assign_key, rows} so results can be applied without
  # caring about completion order.
  defp breakdown_tasks(params, opts) do
    opts = Keyword.put(opts, :member_ids, params.scope_member_ids)

    case params.live_action do
      :index ->
        index_tasks(params, opts)

      :models ->
        # La pestaña es la tabla de consumo por modelo. El drill-down por query
        # string (?model_id=) sigue vivo como ALIAS del detalle: los enlaces que
        # ya existen (proveedor, perfil de límites, servicio) entran por ahí y renderizan la
        # misma vista que `/stats/models/:id`, con las mismas queries.
        case params.model_filter do
          nil ->
            # Sin ranking: la tabla muestra el consumo, y el tier/score (que sale
            # del ranking) vive en la cabecera del detalle, que sí la carga.
            # Lectura híbrida: el rollup responde los buckets de hora completos
            # y sólo la cola (≤3h) va cruda — con el guard de cobertura de
            # StatsQueries, que reconcilia conteos y cae al crudo completo de la
            # ventana si el rollup no cubre el tramo cerrado.
            [
              fn ->
                {:models_bundle, StatsQueries.breakdown_by_model_and_providers(nil, opts)}
              end
            ]

          model_id ->
            model_detail_tasks(model_id, params.user, opts)
        end

      :model ->
        # Interior de la tabla de modelos: métricas del modelo, los proveedores
        # que lo sirven y quién lo usa (perfiles de límites y miembros).
        model_detail_tasks(params.model_filter, params.user, opts)

      :providers ->
        # Sección Infra nueva: destino del ranking de proveedores.
        [fn -> {:provider_ranking, Rollup.provider_ranking(nil, opts)} end]

      :agents ->
        # Identidad del agente normalizada en LECTURA (sin migración ni
        # backfill): la query devuelve los buckets crudos y acá se mergean
        # por agente canónico. Un solo scan del período por bundle cacheado.
        [fn -> {:agent_ranking, TokengateWeb.StatsLive.Agents.build_ranking(opts)} end]

      :agent ->
        [fn -> {:agent_detail, Rollup.agent_detail(params.agent_key, opts)} end]

      :provider ->
        # Interior de la tabla de proveedores: métricas del proveedor, los
        # modelos que sirve y quién lo usa (usuarios, servicios, perfiles de límites).
        provider_id = params.provider_id
        org_wide? = Accounts.org_reader?(params.user)

        if is_nil(provider_id) do
          [fn -> {:provider, nil} end]
        else
          [
            fn -> {:provider, Tokengate.Providers.get_provider(provider_id)} end,
            # El ranking completo entra para tomar de ahí tier/score/p95/fallos:
            # la fila de la tabla y el detalle no pueden decir cosas distintas.
            fn ->
              {:provider_ranking, List.wrap(Rollup.provider_ranking_row(provider_id, opts))}
            end,
            fn -> {:provider_metrics, provider_metrics(provider_id, opts)} end,
            fn ->
              {:drilldown_series, Rollup.daily_series_by_model_for_provider(provider_id, opts)}
            end,
            fn ->
              {:breakdown_model,
               StatsQueries.breakdown_by_model(nil, Keyword.put(opts, :provider_id, provider_id))}
            end,
            fn ->
              {:breakdown_user,
               StatsQueries.breakdown_by_user(Keyword.put(opts, :provider_id, provider_id))}
            end,
            fn ->
              {:breakdown_service,
               if org_wide? do
                 Rollup.breakdown_by_service(Keyword.put(opts, :provider_id, provider_id))
               else
                 []
               end}
            end,
            fn ->
              {:breakdown_group, breakdown_by_group_for_provider(params.user, provider_id, opts)}
            end
          ]
        end

      :groups ->
        org_wide? = Accounts.org_reader?(params.user)

        case params.group_filter do
          nil ->
            [
              fn -> {:breakdown_group, breakdown_by_group_if_org_wide(org_wide?, opts)} end
            ] ++
              if org_wide? do
                [fn -> {:group_budgets, Budgets.list_group_budgets(params.timezone)} end]
              else
                []
              end

          group_id ->
            group_detail_tasks(group_id, params.user, params.timezone, opts)
        end

      :group ->
        group_detail_tasks(params.group_id, params.user, params.timezone, opts)

      :users ->
        [
          # Híbrido por identidad durable (`user_id` del bucket): el histórico
          # de una membresía rotada sigue apareciendo bajo su usuario.
          fn -> {:breakdown_user, StatsQueries.breakdown_by_user(opts)} end,
          fn -> {:budgets_by_user, Budgets.spend_by_user(params.timezone)} end
        ]

      :services ->
        org_wide? = Accounts.org_reader?(params.user)

        # Services have a dedicated service_id column. El detalle completo
        # vive en /stats/services/:service_id (navegación, no drilldown).
        [fn -> {:service_budgets, Budgets.list_service_budgets()} end] ++
          [fn -> {:breakdown_service, breakdown_by_service_if_org_wide(org_wide?, opts)} end]

      :finops ->
        # Economía del período en cuatro lecturas acotadas (overview, serie,
        # capabilities y dispersión), todas de la misma ventana canónica. La
        # ruta es de lectura de organización (admin u operador de solo
        # lectura); el guard mantiene el bundle coherente si la acción se
        # reusara desde una vista con scope.
        if Accounts.org_reader?(params.user) do
          # "Hoy"/"Ayer" se leen por hora: en el día, un punto por día no dice
          # nada. El resto, por día.
          granularity = if params.period in ["today", "yesterday"], do: :hour, else: :day

          # Filtros de la sección: bajar de una burbuja (modelo, proveedor,
          # usuario o servicio) a "quién gastó en esto" sin salir de FinOps.
          opts =
            opts
            |> put_finops_filter(:model_id, params.model_filter)
            |> put_finops_filter(:provider_id, params[:provider_id])
            |> put_finops_filter(:user_id, params[:finops_user_id])
            |> put_finops_filter(:service_id, params[:finops_service_id])

          [
            fn -> {:finops_overview, Rollup.finops_overview(opts)} end,
            # La exposición del período: qué parte del tráfico no tiene
            # precio conocido, con la MISMA lectura híbrida del hub.
            fn -> {:cost_coverage, Rollup.cost_coverage(opts)} end,
            fn ->
              {:finops_series,
               Rollup.finops_subject_series(
                 Keyword.merge(opts, granularity: granularity, timezone: params.timezone)
               )}
            end,
            fn -> {:finops_request_types, Rollup.finops_request_type_breakdown(opts)} end,
            fn -> {:finops_scatter, Rollup.finops_subject_scatter(opts)} end,
            fn -> {:finops_models, Rollup.finops_entity_scatter(:model, opts)} end,
            fn -> {:finops_providers, Rollup.finops_entity_scatter(:provider, opts)} end,
            # The CEO reads FinOps as "this period against the last one": the
            # previous window under the same filters feeds the deltas.
            fn ->
              {:finops_prev_overview,
               Rollup.finops_overview(previous_finops_opts(opts, params.period, params.timezone))}
            end,
            # The selected service's spend split by its own API keys.
            fn ->
              {:finops_service_keys, service_finops_keys(params[:finops_service_id], opts)}
            end,
            # "¿Qué creció?": the previous period per model, provider and
            # subject, so every bar can show its change.
            fn ->
              {:finops_prev_models,
               Rollup.finops_entity_scatter(
                 :model,
                 previous_finops_opts(opts, params.period, params.timezone)
               )}
            end,
            fn ->
              {:finops_prev_providers,
               Rollup.finops_entity_scatter(
                 :provider,
                 previous_finops_opts(opts, params.period, params.timezone)
               )}
            end,
            fn ->
              {:finops_prev_scatter,
               Rollup.finops_subject_scatter(
                 previous_finops_opts(opts, params.period, params.timezone)
               )}
            end
          ]
        else
          []
        end

      _ ->
        []
    end
  end

  # Detalle de un modelo: el bundle que alimenta la vista de detalle, tanto por
  # la ruta propia (`/stats/models/:id`, action `:model`) como por el alias
  # `?model_id=` de la pestaña Modelos. Los proveedores que lo sirven y los
  # perfiles de límites/miembros que lo usan son los MISMOS tres desgloses que ya tenía el
  # drill-down: acá sólo cambia de dónde entran.
  defp model_detail_tasks(nil, _user, _opts), do: [fn -> {:model, nil} end]

  defp model_detail_tasks(model_id, user, opts) do
    org_wide? = Accounts.org_reader?(user)

    [
      fn -> {:model, Tokengate.Providers.get_model(model_id)} end,
      # El ranking completo entra para tomar de ahí tier/score/p95/fallos: la
      # fila de la tabla y el detalle no pueden decir cosas distintas (mismo
      # criterio que el detalle de proveedor).
      fn -> {:model_ranking, List.wrap(Rollup.model_ranking_row(model_id, opts))} end,
      fn -> {:breakdown_provider, Rollup.breakdown_by_provider_for_model(model_id, opts)} end,
      fn -> {:breakdown_group, breakdown_group_for_model(user, model_id, opts)} end,
      fn -> {:breakdown_member, StatsQueries.breakdown_by_member_for_model(model_id, opts)} end,
      fn ->
        {:breakdown_service,
         if(org_wide?, do: StatsQueries.breakdown_by_service_for_model(model_id, opts), else: [])}
      end,
      fn -> {:breakdown_agent, Rollup.breakdown_by_agent_for_model(model_id, opts)} end,
      fn ->
        {:drilldown_series, StatsQueries.daily_series_by_provider_for_model(model_id, opts)}
      end
    ]
  end

  # Detalle de un perfil de límites: mismo bundle tanto para la ruta propia
  # (`/stats/profiles/:id`, action `:group`) como para el alias `?group_id=`
  # de la pestaña Perfiles de límites.
  defp group_detail_tasks(nil, _user, _timezone, _opts), do: [fn -> {:group, nil} end]

  defp group_detail_tasks(group_id, user, timezone, opts) do
    if group_drilldown_allowed?(user, group_id) do
      # El perfil se traduce a sus membresías VIVAS: es la misma población que
      # resuelve el lector crudo, que filtra `group_members.group_id` sobre la
      # membresía del log de cada fila. Sin la traducción el híbrido declina
      # (el guard no tiene un alcance por `group_id`) y las dos tablas del
      # detalle se agregaban crudas de ventana completa.
      member_ids = Accounts.list_member_ids_for_group(group_id)
      member_opts = Keyword.put(opts, :member_ids, member_ids)

      [
        fn -> {:group, Accounts.get_group(group_id)} end,
        fn ->
          {:group_budget, Budgets.get_group_budget(group_id, timezone)}
        end,
        fn -> {:breakdown_member, StatsQueries.breakdown_by_member(nil, member_opts)} end,
        fn -> {:breakdown_model, StatsQueries.breakdown_by_model(nil, member_opts)} end,
        # Una sola ejecución: drilldown_series_labels se deriva en memoria
        # del mismo resultado (la query era idéntica y corría dos veces).
        # La serie sigue cruda: agrupa por `model_requested`, que el rollup no
        # guarda (ver `StatsQueries`).
        fn -> {:drilldown_series, Rollup.daily_series_by_model_for_group(group_id, opts)} end
      ]
    else
      [fn -> {:group, nil} end]
    end
  end

  # Filtro opcional de FinOps: `nil`/`"all"` no filtran; un uuid sí.
  defp put_finops_filter(opts, _key, nil), do: opts
  defp put_finops_filter(opts, _key, "all"), do: opts
  defp put_finops_filter(opts, key, value), do: Keyword.put(opts, key, value)

  ## Overview data -----------------------------------------------------------

  # Overview reads ONE activity package per period plus the series of the
  # period right before it (`Activity.overview_with_providers/1`): the
  # totals band, "what changed the most", the chart with the previous period
  # over it, the consumer tabs and the providers table all come out of these
  # calls. The requests table is the only block with its own read, and it
  # reuses the existing log listing of `Tokengate.Logs` over the same window.
  #
  # The users/services halves come inside the package; the models dimension is
  # read through `Consumers.fetch_with_previous/2`, which answers the current
  # ranking AND the previous one from the same two reads. The provider block
  # (bundle's provider table + consumers tab) is part of the same call: both
  # halves read `Rollup.provider_ranking/2` over the SAME window, and reading
  # it from two parallel tasks was the most expensive duplicated scan of the
  # load — the ranking is read once inside the bundle and handed to the
  # consumers tab.
  defp index_tasks(params, opts) do
    [
      # Each task returns a composite value, because the results are folded
      # with `Map.new/1`; the composite values are unpacked by
      # `unpack_overview_bundles/1` into the assigns the template reads.
      #
      # The package already READS the users and services breakdowns (current
      # and previous window) for its own consumers, so it hands their previous
      # halves back: this list no longer launches the same two breakdowns again
      # only to keep half of each. The models dimension is the one thing the
      # package does not carry, so it keeps its single read.
      fn -> {:activity_overview, Activity.overview_with_providers(opts)} end,
      fn -> {:consumers_models, Activity.Consumers.fetch_with_previous(:models, opts)} end,
      fn -> {:peak_concurrency, cached_peak_concurrency(params, opts)} end,
      # Cobertura de coste del período (la LECTURA híbrida de Rollup): la
      # card responde cuánto del tráfico del período fue de pago, gratis,
      # sin precio o sin clasificar. El LiveView nunca consulta
      # `request_logs` directamente.
      fn -> {:cost_coverage, Rollup.cost_coverage(opts)} end,
      fn -> {:requests_rows, overview_requests(opts)} end,
      fn ->
        {:requests_failed_rows,
         overview_requests(opts, status_class: "errors", limit: @overview_failed_limit)}
      end
    ]
  end

  # `Rollup.peak_concurrency/2` sweeps every event of the window (two sorts
  # that spill to disk at 30d: 1.2s measured) and it is a MAXIMUM of the period,
  # not a live counter — it does not change with the traffic a refresh brings
  # in. It left the 60s structural path behind: its own entry, long TTL. The
  # key is what changes the answer (the period and the timezone that sets the
  # window's bounds); the query itself reads no scope, so a single entry can
  # serve every viewer of that period.
  defp cached_peak_concurrency(params, opts) do
    if structural_cache_enabled?() do
      DashboardCache.fetch_or_compute(
        {:stats_peak_concurrency, params.period, params.timezone},
        fn -> Rollup.peak_concurrency(nil, opts) end,
        ttl: @peak_concurrency_cache_ttl
      )
    else
      Rollup.peak_concurrency(nil, opts)
    end
  end

  # Expands the composite values of the Overview bundle into the flat assigns
  # the template renders (`@activity`, `@previous_activity`, the consumer
  # tabs and the previous-period rows of the "what changed" table). Both
  # no-op for every other tab, which never produces these keys.
  defp unpack_overview_bundles(data) do
    data
    |> unpack_activity_overview()
    |> unpack_consumers_bundle()
  end

  defp unpack_activity_overview(
         %{
           activity_overview:
             {activity, previous_series, {provider_consumers, previous_providers},
              {previous_users, previous_services}}
         } = data
       ) do
    data
    |> Map.delete(:activity_overview)
    |> Map.put(:activity, activity)
    # Only the previous period's SERIES is rendered (the chart lays it over
    # the current one), so the rest stays the empty package instead of
    # carrying the current period's totals under a previous label.
    |> Map.put(:previous_activity, %{empty_activity() | series: previous_series})
    |> Map.put(:activity_provider_consumers, provider_consumers)
    |> Map.put(:previous_provider_consumers, previous_providers)
    # The previous halves of the two breakdowns the package already read.
    # `unpack_consumers_bundle/1` takes them from here; it drops the key when
    # the models half is missing, so nothing scratch reaches the assigns.
    |> Map.put(:previous_users_services, {previous_users, previous_services})
  end

  defp unpack_activity_overview(data), do: data

  defp unpack_consumers_bundle(
         %{
           consumers_models: {models, previous_models},
           previous_users_services: {previous_users, previous_services}
         } = data
       ) do
    data
    |> Map.drop([:consumers_models, :previous_users_services])
    |> Map.put(:activity_models, models)
    # The provider consumers ride inside the activity overview
    # (`unpack_activity_overview/1`), which is what reads their rankings.
    |> Map.put(
      :previous_consumers,
      %{
        users: previous_users,
        services: previous_services,
        models: previous_models,
        providers: Map.get(data, :previous_provider_consumers, [])
      }
    )
  end

  # The overview part died or the models half did: nothing scratch may reach
  # the assigns, and the load is a partial one anyway — the screen keeps the
  # previous period's rows plus the error banner.
  defp unpack_consumers_bundle(data),
    do: Map.drop(data, [:previous_users_services, :consumers_models])

  # The requests table reuses the log listing as it is: the period bounds plus
  # the status filter. The classifier's own calls are not served traffic and
  # never reach the table: excluded in SQL so LIMIT counts served rows only.
  defp overview_requests(opts, extra \\ []) do
    filters = %{
      from: opts[:from],
      to: opts[:to],
      limit: Keyword.get(extra, :limit, @overview_requests_limit),
      exclude_router_decision: true
    }

    filters
    |> Map.merge(Map.new(Keyword.delete(extra, :limit)))
    |> Logs.list_logs()
  end

  # One order state per table: each `<.table>` renders sorted by its own
  # state (default field when the URL carries no entry yet), so the bundle
  # is computed once and every list lands already in the order its header
  # shows.
  defp apply_sorting(data, sorts) when is_map(sorts) do
    Enum.reduce(
      @sortable_tables,
      annotate_total_tokens(data),
      fn {table_id, {key, default_field}}, acc ->
        case acc do
          %{^key => rows} ->
            {field, direction} = Map.get(sorts, table_id, {default_field, :desc})
            Map.put(acc, key, sort_rows(rows, field, direction))

          _ ->
            acc
        end
      end
    )
  end

  # Total tokens come from counters every ranking row already carries, so
  # each sortable list gets the key once, before sorting: templates, the sort
  # itself and the CSV exports then read the same value.
  defp annotate_total_tokens(data) do
    Enum.reduce(@sortable_tables, data, fn {_table_id, {key, _default_field}}, acc ->
      case acc do
        %{^key => rows} when is_list(rows) ->
          Map.put(acc, key, Stats.with_total_tokens(rows))

        _ ->
          acc
      end
    end)
  end

  # Empty values for the structural assigns of a load. The Resumen (:index)
  # keeps `:metrics` out of this wipe: those counters travel in their own
  # async task (`:stats_counters`) and clearing them here would blank the KPI
  # row whenever the structural half lands last.
  defp empty_structural_assigns(:index), do: Map.delete(empty_data_assigns(), :metrics)

  defp empty_structural_assigns(_live_action), do: empty_data_assigns()

  # Empty values for every data assign — used on mount so the first render
  # (while the async load runs) shows empty states instead of stale assigns.
  defp empty_data_assigns do
    %{
      metrics: empty_metrics(),
      breakdown_model: [],
      breakdown_model_by_provider: [],
      breakdown_member: [],
      breakdown_group: [],
      breakdown_provider: [],
      breakdown_service: [],
      breakdown_agent: [],
      breakdown_user: [],
      agent_ranking: [],
      agent_detail: nil,
      provider_ranking: [],
      provider: nil,
      provider_metrics: empty_provider_metrics(),
      model_ranking: [],
      group: nil,
      activity: empty_activity(),
      previous_activity: empty_activity(),
      activity_models: [],
      activity_provider_consumers: [],
      previous_consumers: %{users: [], services: [], models: [], providers: []},
      requests_rows: [],
      requests_failed_rows: [],
      peak_concurrency: nil,
      model: nil,
      drilldown_series: [],
      drilldown_series_labels: [],
      org_budget: nil,
      budgets_by_user: %{},
      service_budgets: [],
      group_budgets: [],
      group_budget: nil,
      router_summary: nil,
      router_use_cases: [],
      router_model_perf: [],
      router_vs_direct: [],
      router_attribution: [],
      router_signals: nil,
      router_insights: [],
      router_sources: [],
      router_shadow_comparison: [],
      router_shadow_migrations: [],
      router_shadow_selected_id: nil,
      finops_overview: nil,
      finops_series: [],
      finops_request_types: [],
      finops_scatter: [],
      finops_models: [],
      finops_providers: [],
      finops_prev_overview: nil,
      finops_service_keys: [],
      finops_prev_models: [],
      finops_prev_providers: [],
      finops_prev_scatter: [],
      # Cobertura de coste del período (hub y FinOps): identidad
      # request_count = pagado + gratis + sin precio.
      cost_coverage: empty_cost_coverage()
    }
  end

  # El valor vacío de la cobertura: ceros de su propio shape, para que la
  # card del hub y el bloque FinOps rendericen "sin datos" en mount y
  # mientras la carga asíncrona aterriza. Público: es el contrato que las
  # superficies usan cuando el cálculo todavía no aterrizó.
  def empty_cost_coverage do
    %{
      request_count: 0,
      billable_requests: 0,
      zero_cost_requests: 0,
      unpriced_requests: 0,
      billable_prompt_tokens: 0,
      billable_completion_tokens: 0,
      zero_cost_prompt_tokens: 0,
      zero_cost_completion_tokens: 0,
      effective_zero_cost_prompt_tokens: 0,
      effective_zero_cost_completion_tokens: 0,
      unpriced_prompt_tokens: 0,
      unpriced_completion_tokens: 0,
      prompt_tokens: 0,
      completion_tokens: 0
    }
  end

  # FinOps compares the period against the previous one under the same filters.
  defp previous_finops_opts(opts, period, timezone) do
    bounds = Periods.previous_period_bounds(period, timezone)

    opts
    |> Keyword.put(:from, bounds.from)
    |> Keyword.put(:to, bounds.to)
  end

  defp service_finops_keys(nil, _opts), do: []

  defp service_finops_keys(service_id, opts),
    do: Rollup.service_finops_summary(service_id, opts).by_key

  ## Scoping helpers ------------------------------------------------------

  defp group_drilldown_allowed?(user, group_id) do
    case Accounts.scope_group_ids(user) do
      nil -> true
      group_ids -> group_id in group_ids
    end
  end

  # Group table for a model drill-down: admins see every group; managers only
  # groups they manage; regular users don't see group-level data at all.
  defp breakdown_group_for_model(user, model_id, opts) do
    case Accounts.scope_group_ids(user) do
      nil -> StatsQueries.breakdown_by_group_for_model(model_id, opts)
      [] -> []
    end
  end

  # Mismo criterio de scoping para los perfiles de límites que usan un proveedor.
  defp breakdown_by_group_for_provider(user, provider_id, opts) do
    case Accounts.scope_group_ids(user) do
      nil -> StatsQueries.breakdown_by_group(Keyword.put(opts, :provider_id, provider_id))
      [] -> []
    end
  end

  # Costo y tokens del proveedor en el período. La confiabilidad (tier, score,
  # p95, fallos) NO se recalcula acá: sale de la fila del ranking, que es la
  # misma que pinta la tabla de proveedores. Lectura híbrida de tráfico
  # servido (rollup tras el guard de cobertura + bordes crudos) con overlay
  # crudo de TTFT de ventana completa — ver `StatsQueries.provider_metrics/2`.
  defp provider_metrics(provider_id, opts) do
    StatsQueries.provider_metrics(provider_id, from: opts[:from], to: opts[:to])
  end

  defp empty_provider_metrics do
    %{
      total_cost_usd: Decimal.new(0),
      total_prompt_tokens: 0,
      total_completion_tokens: 0,
      total_cache_read_tokens: 0,
      total_cache_creation_tokens: 0,
      request_count: 0,
      avg_latency_ms: nil,
      avg_ttft_ms: nil,
      avg_tps: nil
    }
  end

  # Breakdowns que solo tienen sentido con alcance de organización (llevan
  # emails de otras personas): admins y operadores de solo lectura.
  defp breakdown_by_group_if_org_wide(true, opts), do: StatsQueries.breakdown_by_group(opts)
  defp breakdown_by_group_if_org_wide(false, _opts), do: []

  defp breakdown_by_service_if_org_wide(true, opts), do: Rollup.breakdown_by_service(opts)
  defp breakdown_by_service_if_org_wide(false, _opts), do: []

  defp fetch_summary(%{user: user} = params, opts) when not is_nil(user) do
    if Accounts.org_reader?(user) do
      # Hybrid read: rollup for the bulk of the window + raw tail (last 3h)
      # — see Tokengate.Metrics.StatsQueries. Falls back to raw when the
      # window is recent-only or the rollup flag is off.
      opts
      |> apply_stats_filters(params)
      |> StatsQueries.summary()
    else
      own_summary(user, opts)
    end
  end

  defp fetch_summary(_params, _opts), do: empty_summary()

  defp own_summary(%{global_role: "user"} = user, opts) do
    # Durable identity, NOT the current memberships: a rotated membership
    # (key/member re-created for the same user) must keep its historical spend
    # in the KPI. `request_logs.user_id` / the rollup's `user_id` column carry
    # it; `group_member_ids` would silently drop everything logged under the
    # old membership. A user with no live membership still answers (their
    # rotated history), so no empty-list short-circuit here.
    opts
    |> Map.new()
    |> Map.put(:user_ids, [user.id])
    |> StatsQueries.summary()
  end

  defp own_summary(_user, _opts), do: empty_summary()

  # Build a filter map from the active stats page filter so cost_summary
  # returns data scoped to the selected model / group / service.
  defp apply_stats_filters(opts, params) do
    base = Map.new(opts)

    cond do
      params.model_filter ->
        Map.put(base, :model_id, params.model_filter)

      params.group_filter ->
        Map.put(base, :group_id, params.group_filter)

      true ->
        base
    end
  end

  ## "En vivo" data ---------------------------------------------------------

  # Shape of the activity package with nothing in it: the first render (and
  # every render before the load lands) reads the same keys as a real package
  # instead of guarding every block.
  defp empty_activity do
    %{
      mode: :now,
      window: %{from: nil, to: nil, seconds: 300},
      generated_at: nil,
      totals: Totals.empty(),
      previous: Totals.empty(),
      deltas: %{requests: nil, tokens: nil, errors: nil, cost_usd: nil},
      consumers: %{users: [], services: []},
      providers: [],
      attention: [],
      series: [],
      source: :raw
    }
  end

  # A row that arrives while the log is paused is counted and kept aside (never
  # inserted), bounded by the feed size: resuming inserts them newest first.
  defp buffer_paused_log(socket, log) do
    paused = socket.assigns[:paused_logs] || []
    assign(socket, :paused_logs, Enum.take([log | paused], @live_feed_size))
  end

  defp resume_live_log(socket) do
    paused = socket.assigns[:paused_logs] || []

    socket =
      paused
      |> Enum.reverse()
      |> Enum.reduce(assign(socket, :log_paused, false), fn log, acc ->
        stream_insert(acc, :live_feed, log, at: 0, limit: @live_feed_size)
      end)

    assign(socket, :paused_logs, [])
  end

  # Coalesce: un :reload_pulse pendiente absorbe todos los `logs:new` que
  # lleguen mientras tanto (flag por visor, cadencia la del tab).
  defp schedule_pulse_refresh(socket) do
    if socket.assigns[:pulse_scheduled] do
      socket
    else
      Process.send_after(self(), :reload_pulse, @live_refresh_interval_ms)
      assign(socket, :pulse_scheduled, true)
    end
  end

  # El pulso es global (sin filtros de usuario): una entrada compartida sirve
  # a todos los visores del tab, también a Monitoring y al detalle de
  # servicio — todos leen la misma entrada de `Metrics.RealtimeSummary`.
  defp live_pulse do
    RealtimeSummary.fetch(%{})
  end

  defp live_drivers do
    DashboardCache.fetch_or_compute(
      {:stats_live_drivers},
      fn -> Logs.live_cost_drivers(15, 5) end,
      ttl: @drivers_cache_ttl_ms
    )
  end

  defp yesterday_pace do
    DashboardCache.fetch_or_compute(
      {:stats_live_yesterday_pace},
      fn -> Logs.yesterday_same_elapsed_summary() end,
      ttl: 60_000
    )
  end

  # One bundled realtime refresh. The day partition is scanned ONCE per
  # cache cycle (flat KPI totals + hour × provider profile + budget spend
  # all come out of `Logs.today_live_bundle/0`) and shared across connected
  # live tabs via the DashboardCache TTL so a busy proxy doesn't multiply
  # Postgres load.
  #
  # Every heavy read of the tab (the day bundle, the day p95 that sorts the
  # whole partition, the activity package and the models ranking) runs in ONE
  # async task, never in the LiveView process: a cold miss used to block the
  # socket on the full-day aggregates every ~6 seconds. The task reads the
  # shared DashboardCache entries, so N viewers of a window still cost one
  # computation instead of N.
  defp load_live_data(socket) do
    # El feed inicial se monta UNA vez por proceso: los refrescos
    # (:reload_live, :live_tick) ya no re-traen list_logs — el broadcast
    # {:new_log, log} inserta cada request nueva en el stream en tiempo
    # real, y refrescar los KPIs no cambia el contenido del feed.
    socket =
      if socket.assigns[:live_feed_loaded] do
        socket
      else
        feed_logs = Logs.list_feed(%{limit: @live_feed_size})

        socket
        |> stream(:live_feed, feed_logs, reset: true)
        |> assign(:live_feed_loaded, true)
      end

    socket
    |> assign(:stats_loading, false)
    |> assign(:pulse, live_pulse())
    |> assign(:live_drivers, live_drivers())
    |> assign(:yesterday_pace, yesterday_pace())
    |> assign(:inflight_count, Inflight.count())
    |> start_async(:live_activity, &live_activity/0)
  end

  # ONE task, ONE shared entry per read for the whole live band:
  #   * `{:stats_live}` — day bundle (KPIs "Hoy" + hour × provider + budget),
  #     default 5 s TTL;
  #   * `{:stats_live_p95}` — the day p95 (sorts the whole day partition),
  #     60 s TTL;
  #   * `{:stats_live_activity}` — `Activity.now/1` (the band, attention,
  #     chart series, provider rows) + the models ranking over the same 15
  #     minute window, 3 s TTL.
  # `now` is read inside the computation, so every viewer of an entry sees the
  # same window it would have computed itself.
  defp live_activity do
    p95_latency_ms =
      DashboardCache.fetch_or_compute(
        {:stats_live_p95},
        fn -> Logs.today_p95_latency_ms("Etc/UTC") end,
        ttl: 60_000
      )

    day =
      DashboardCache.fetch_or_compute({:stats_live}, fn ->
        # KPIs "Hoy" = día UTC (misma ventana que el kill-switch y que el
        # card de tope de arriba) — no el día local del usuario. UN solo
        # scan del día alimenta los totales planos, el perfil hora ×
        # proveedor y el gasto del tope.
        live = Logs.today_live_bundle()

        # Gasto real del día UTC — el mismo número que muestra Mantenimiento
        # y que el card de arriba. Día UTC y no local: el KPI de costo y el
        # histórico del día se leen sobre la misma ventana. Nada de contador
        # ETS (holds): el spend sale del scan del día (`cost_usd` del bundle).
        %{
          today_metrics: live.today,
          day_by_hour: live.day_by_hour,
          org_budget: %{daily_spend_usd: live.today.cost_usd}
        }
      end)

    activity =
      DashboardCache.fetch_or_compute(
        {:stats_live_activity},
        fn ->
          now = DateTime.utc_now() |> DateTime.truncate(:second)

          %{
            activity: Activity.now(now: now),
            activity_models: Activity.consumers(:models, consumers_window(now))
          }
        end,
        ttl: @live_activity_cache_ttl_ms
      )

    %{
      activity: activity.activity,
      activity_models: activity.activity_models,
      # El p95 va aparte del bundle: vive en su propio cache de 60s y no se
      # congela dentro del bundle de 5s.
      today_metrics: Map.put(day.today_metrics, :p95_latency_ms, p95_latency_ms),
      org_budget: day.org_budget,
      day_by_hour: day.day_by_hour
    }
  end

  # The 15 minute window the package ranks its consumers over: the models
  # ranking has to rank the same stretch of time, so both calls share `now`.
  defp consumers_window(now) do
    [
      from: DateTime.add(now, -@live_consumers_window_seconds, :second),
      to: now,
      limit: 10
    ]
  end

  ## Helpers --------------------------------------------------------------

  # The period lives in the URL; anything outside the canonical vocabulary
  # (`?period=month`, `last_month`, `7d`, a forged value) degrades to the
  # canonical default (week) instead of being reinterpreted as another window.
  # A missing param keeps the page's own default (today).
  defp cast_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp cast_uuid(_), do: nil

  defp parse_period(nil), do: Stats.default_period()
  defp parse_period(period), do: Periods.normalize_period(period)

  # Zero placeholder for the "En vivo" day card until the async task lands its
  # first result (the template reads these keys on the very first render).
  defp empty_today_metrics do
    %{
      requests_total: 0,
      cost_usd: Decimal.new(0),
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      avg_latency_ms: nil,
      p95_latency_ms: nil,
      error_count: 0
    }
  end

  defp empty_metrics do
    %{
      requests_total: 0,
      cost_usd: Decimal.new(0),
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      avg_tps: nil,
      deltas: %{
        requests_total: nil,
        cost_usd: nil,
        prompt_tokens: nil,
        completion_tokens: nil
      }
    }
  end

  defp empty_summary do
    %{
      total_cost_usd: Decimal.new(0),
      total_prompt_tokens: 0,
      total_completion_tokens: 0,
      request_count: 0,
      avg_tps: nil
    }
  end

  defp scope_label_for(user) when not is_nil(user) do
    cond do
      Accounts.org_reader?(user) -> gettext("Whole organization")
      user.global_role == "user" -> gettext("Your usage")
      true -> "—"
    end
  end

  defp scope_label_for(_), do: "—"
end
