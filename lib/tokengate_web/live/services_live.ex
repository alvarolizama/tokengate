defmodule TokengateWeb.ServicesLive do
  @moduledoc """
  Admin-only CRUD for services (API keys sin usuario asociado).

  Listado en tabla compacta (mismo patrón que Users/Groups): búsqueda en
  header, columnas ordenables, stream, y modales para editar, gestionar
  modelos, supervisores y clave API.
  """

  use TokengateWeb, :live_view

  import Ecto.Query, only: [from: 2]
  import TokengateWeb.AdminComponents
  import TokengateWeb.KeysPanel
  import TokengateWeb.KpiHelpers, only: [metric_tile: 1]
  import TokengateWeb.StatsHelpers, only: [budget_cell: 1, format_usd: 1]
  alias TokengateWeb.StatsHelpers, as: Stats
  alias Tokengate.Accounts
  alias Tokengate.Accounts.Service
  alias Tokengate.Credits
  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers
  alias Tokengate.Providers.{Model, ServiceModel}
  alias Tokengate.Repo

  require Logger

  @sort_columns ~w(name limit requests monthly_spend total_spend inserted_at)a

  # Page size for the table: the slice asked from Postgres and the ONLY set the
  # per-row aggregates (stats/credit/supervisors/keys) are computed for. Same
  # size as the Users table. Before this, the listing pulled up to 500 rows and
  # aggregated over every one of them on each load.
  @per_page 30

  # Per-page read TTL: a warm page (search keystroke, sort, page change) is
  # pure hits; a cold one pays a single batched load. Raised from 5s: at 5s
  # almost every re-entry was cold, and the data it guards (a 30d window, a
  # UTC-month cap, a key/supervisor badge) tolerates 20s of staleness far better
  # than it tolerates re-running the scan on every keystroke. The mutate paths
  # (`refresh_keys_badge/2`, `refresh_supervisors_badge/2`,
  # `toggle_service_model/3`) rewrite their own cache entry, so 20s never shows
  # a pre-action badge.
  @credit_ttl_ms 20_000

  # granted_models was the ONE reading of the listing that ran on every warm
  # load (stats/credit/keys/supervisors already hit the cache). 5s per page-id
  # set, the same single-flight contract as the stats cache: the warm path drops
  # from 3 queries to 2.
  @granted_models_ttl_ms 5_000

  # Upper bound for a single page read. The 30d aggregate used to wait up to
  # 120s on one connection; with a 10-connection pool shared with the daily
  # proxy traffic, one slow read that long is what turned the GET into a 500.
  # 20s leaves room for the pool queue on a healthy scan and bounds the degraded
  # render instead of blowing the request budget.
  @page_read_timeout_ms 20_000

  # The subset of `Service.changeset/2`'s `@permitted` fields worth recording
  # in `service.update`; auditing anything else logs keys the row never stores.
  @service_audit_fields ~w(name concurrency_limit rpm_limit monthly_spend_limit_usd unlimited_spend router_enabled)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    if is_nil(user) or user.global_role != "admin" do
      {:ok,
       socket
       |> put_flash(:error, gettext("You do not have permission to access this section."))
       |> redirect(to: "/dashboard")}
    else
      socket =
        socket
        |> assign(:page_title, gettext("Services") <> " · Tokengate")
        |> stream_configure(:services, dom_id: &"service-#{&1.id}")
        |> assign(:is_admin, true)
        |> require_admin_hook()
        |> assign(:form, nil)
        |> assign(:editing_service_id, nil)
        |> assign(:editing_service, nil)
        |> assign(:new_token, nil)
        |> assign(:keys_service_id, nil)
        |> assign(:keys_service_name, nil)
        |> assign(:keys, [])
        |> assign(:keys_by_service, %{})
        |> assign(:editing_key_id, nil)
        |> assign(:delete_target_id, nil)
        |> assign(:delete_target_name, nil)
        |> assign(:detail_service_id, nil)
        |> assign(:models_service_id, nil)
        |> assign(:models, [])
        |> assign(:models_search_query, "")
        |> assign(:supervisor_search_service_id, nil)
        |> assign(:supervisor_search_query, "")
        |> assign(:supervisor_search_results, [])
        |> assign(:search_query, "")
        |> assign(:filter_status, "all")
        |> assign(:sort_field, :name)
        |> assign(:sort_direction, :asc)
        |> assign(:page, 1)
        |> assign(:per_page, @per_page)
        |> assign(:total_count, 0)
        |> assign(:total_pages, 1)
        |> assign(:loaded?, false)
        |> assign(:services_load_error, false)
        |> assign(:services_failed_labels, [])

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if socket.assigns[:is_admin] do
      q = Map.get(params, "q", "") |> to_string()
      filter = parse_filter(Map.get(params, "filter"))
      {sort_field, sort_direction} = parse_sort_params(params)
      page = parse_page(Map.get(params, "page"))

      changed? =
        not socket.assigns.loaded? or
          socket.assigns.search_query != q or
          socket.assigns.filter_status != filter or
          socket.assigns.sort_field != sort_field or
          socket.assigns.sort_direction != sort_direction or
          socket.assigns.page != page

      if changed? do
        {:noreply,
         socket
         |> assign(:search_query, q)
         |> assign(:filter_status, filter)
         |> assign(:sort_field, sort_field)
         |> assign(:sort_direction, sort_direction)
         |> assign(:page, page)
         |> assign(:loaded?, true)
         |> load_services()}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Defense-in-depth: the router already gates this LiveView behind
  # live_session :admin, but a malicious client could fire events directly
  # over the WebSocket. Halt every event for non-admins.
  defp require_admin_hook(socket) do
    attach_hook(socket, :require_admin, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:is_admin] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("Not authorized."))}
      end
    end)
  end

  ## Data loading ---------------------------------------------------------

  # Loads ONE page of services and the per-row data ONLY for that page, then
  # re-streams it. Every read runs as an INDEPENDENT part under `run_part/1`:
  # one dead read (a pool-queue timeout, an instance restart) degrades its OWN
  # column to an empty map plus a discreet notice, instead of raising in the GET
  # and taking the whole LiveView down — the same contract `/stats` already
  # gives the operator (`StatsLive.run_parallel/1`).
  #
  # The page slice is the prerequisite: every other read is keyed by its ids, so
  # it runs first (protected too). The remaining reads fan out with a bounded
  # concurrency (3) against the shared pool.
  defp load_services(socket) do
    params = %{
      search: socket.assigns[:search_query] || "",
      filter: socket.assigns[:filter_status] || "all",
      page: socket.assigns.page,
      per_page: socket.assigns.per_page,
      sort_field: socket.assigns.sort_field,
      sort_direction: socket.assigns.sort_direction
    }

    timezone = socket.assigns[:timezone] || "Etc/UTC"

    case run_part(fn -> Accounts.list_services_page(params) end) do
      {:ok, page} ->
        services = page.entries
        service_ids = Enum.map(services, & &1.id)

        parts = [
          {:granted_models, fn -> granted_models_for(service_ids) end},
          {:service_stats, fn -> services_stats(service_ids, timezone) end},
          {:service_credit, fn -> service_credit(services) end},
          {:total_spend_by_service, fn -> total_spend_by_service(service_ids) end},
          {:supervisors_map, fn -> supervisors_by_service(service_ids) end},
          {:keys_by_service, fn -> keys_by_service_counts(service_ids) end}
        ]

        {computed, failed} = run_page_parts(parts)

        # A failed read leaves its own map empty, so its column renders as
        # "—" / $0.00 instead of the process dying. credit and the monthly-spend
        # column are coupled: if credit failed, both stay empty rather than
        # pretending the spend is zero.
        credit_map = Map.get(computed, :service_credit, %{})

        page_assigns =
          %{
            granted_models: %{},
            service_stats: %{},
            service_credit: %{},
            total_spend_by_service: %{},
            supervisors_map: %{},
            keys_by_service: %{}
          }
          |> Map.merge(computed)
          |> Map.put(
            :monthly_spend_by_service,
            Map.new(credit_map, fn {service_id, credit} -> {service_id, credit.spend_usd} end)
          )

        socket
        |> assign(page_assigns)
        |> notify_degraded(failed)
        |> assign(:all_services, services)
        |> assign(:page, page.page)
        |> assign(:total_count, page.total)
        |> assign(:total_pages, page.total_pages)
        |> stream_services()

      {:error, reason} ->
        # The listing itself is down: there is no page to render. Degrade to an
        # empty table with the notice instead of a 500 on the GET.
        socket
        |> assign(:all_services, [])
        |> assign(:granted_models, %{})
        |> assign(:service_stats, %{})
        |> assign(:service_credit, %{})
        |> assign(:monthly_spend_by_service, %{})
        |> assign(:total_spend_by_service, %{})
        |> assign(:supervisors_map, %{})
        |> assign(:keys_by_service, %{})
        |> assign(:total_count, 0)
        |> assign(:total_pages, 1)
        |> notify_degraded([{:listing, reason}])
        |> stream_services()
    end
  end

  # Runs the per-page parts concurrently and partitions the outcomes: successes
  # become assigns, failures become the discreet notice. `run_part/1` already
  # catches every raise/throw/exit inside a part, so an `{:exit, _}` here only
  # happens if the task itself is killed externally.
  defp run_page_parts(parts) do
    parts
    |> Task.async_stream(fn {key, fun} -> {key, run_part(fun)} end,
      timeout: :infinity,
      max_concurrency: 3
    )
    |> Enum.reduce({%{}, []}, fn
      {:ok, {key, {:ok, value}}}, {computed, failed} ->
        {Map.put(computed, key, value), failed}

      {:ok, {key, {:error, reason}}}, {computed, failed} ->
        {computed, [{key, reason} | failed]}

      {:exit, reason}, {computed, failed} ->
        {computed, [{:unknown, reason} | failed]}
    end)
    |> then(fn {computed, failed} -> {computed, Enum.reverse(failed)} end)
  end

  # Turns the failed-part list into the banner state: no failures clear it, any
  # failure names the affected columns and logs the real reason.
  defp notify_degraded(socket, []),
    do: assign(socket, services_load_error: false, services_failed_labels: [])

  defp notify_degraded(socket, failed) do
    Enum.each(failed, fn {key, reason} ->
      Logger.warning("services page part #{inspect(key)} failed: #{inspect(reason)}")
    end)

    labels =
      failed
      |> Enum.map(fn {key, _reason} -> failing_part_label(key) end)
      |> Enum.uniq()

    assign(socket, services_load_error: true, services_failed_labels: labels)
  end

  defp failing_part_label(:granted_models), do: gettext("models")
  defp failing_part_label(:service_stats), do: gettext("30-day requests")
  defp failing_part_label(:service_credit), do: gettext("monthly cap")
  defp failing_part_label(:total_spend_by_service), do: gettext("total spend")
  defp failing_part_label(:supervisors_map), do: gettext("supervisors")
  defp failing_part_label(:keys_by_service), do: gettext("keys")
  defp failing_part_label(:listing), do: gettext("the services list")
  defp failing_part_label(_), do: gettext("data")

  # Una lectura que explota NO tumba la carga de la página: el crash se atrapa
  # DENTRO de la tarea y se reporta como `{:error, reason}`, que
  # `run_page_parts/1` degrada a columna vacía + aviso. Mismo contrato que
  # `StatsLive.run_part/1`.
  #
  # Una conexión que murió por una orden del administrador de la base
  # (`admin_shutdown` 57P01) no es un query roto: es la instancia
  # reiniciándose. El query nunca corrió, así que reintentarlo una vez es
  # barato y evita pintar el aviso por un evento de infraestructura.
  # `cannot_connect_now` (57P03) es el mismo caso desde el otro lado.
  @transient_db_codes [:admin_shutdown, :cannot_connect_now, :connection_failure]
  @part_attempts 2
  @retry_backoff_ms 150

  @doc false
  def run_part(fun), do: attempt_part(fun, @part_attempts)

  defp attempt_part(fun, attempts_left) do
    {:ok, fun.()}
  rescue
    exception ->
      if attempts_left > 1 and transient_db_error?(exception) do
        Process.sleep(@retry_backoff_ms)
        attempt_part(fun, attempts_left - 1)
      else
        {:error, exception}
      end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp transient_db_error?(%Postgrex.Error{postgres: %{code: code}}),
    do: code in @transient_db_codes

  defp transient_db_error?(_other), do: false

  # The page's 30d aggregate, cached 20s per page-id set + timezone. Single-
  # flight via `DashboardCache`: N viewers of the same page cost ONE scan per
  # window instead of one each.
  defp services_stats([], _timezone), do: %{}

  defp services_stats(service_ids, timezone) do
    DashboardCache.fetch_or_compute(
      {:services_stats_30d, Enum.sort(service_ids), timezone},
      fn -> service_stats(service_ids, timezone) end,
      ttl: @credit_ttl_ms
    )
  end

  # Lifetime total: it walks every retained partition (Merge Append over ~90 of
  # them), so it keeps the 60s TTL its Users twin already uses — lifetime spend
  # barely moves in seconds and this is the page's most expensive scan. Scoped
  # to the page's own ids (`:only_ids`) and keyed by them: the column only ever
  # reads the 30 visible rows, so grouping every service (the cold-start
  # fallback, when the counters have no rows yet) is work the page throws away.
  # The cached map holds only the page's ids, hence the page in the key.
  defp total_spend_by_service(service_ids) do
    DashboardCache.fetch_or_compute(
      {:services_total_spend, Enum.sort(service_ids)},
      fn -> Logs.total_spend_by_service(only_ids: service_ids) end,
      ttl: 60_000
    )
  end

  # Granted models for the page's services, cached 5s per page-id set. This was
  # the only listing read that ran on EVERY warm load, so caching it drops the
  # warm path from 3 queries to 2. `toggle_service_model/3` rewrites the entry,
  # so a 5s window never serves a pre-toggle count.
  defp granted_models_for([]), do: %{}

  defp granted_models_for(service_ids) do
    DashboardCache.fetch_or_compute(
      {:services_granted_models, Enum.sort(service_ids)},
      fn -> load_granted_models(service_ids) end,
      ttl: @granted_models_ttl_ms
    )
  end

  defp load_granted_models(service_ids) do
    from(sma in ServiceModel,
      where: sma.service_id in ^service_ids,
      select: {sma.service_id, sma.model_id}
    )
    |> Repo.all()
    |> Enum.group_by(fn {service_id, _} -> service_id end, fn {_, model_id} -> model_id end)
  end

  # Each service's cap + debited consumption (the same consumed/cap pair the
  # Users column renders), computed ONLY for the services on the page.
  #
  # One cache entry per service (5s TTL) instead of one whole-table entry: a
  # warm page is pure hits, a cold page pays a single batched
  # `Credits.service_summaries/1`. The entry's key embeds the row's own cap, so
  # editing the cap is never served stale from the cache.
  defp service_credit([]), do: %{}

  defp service_credit(services) do
    {hits, missed} =
      Enum.reduce(services, {%{}, []}, fn service, {hits, missed} ->
        case DashboardCache.fetch(service_credit_key(service)) do
          {:ok, credit} -> {Map.put(hits, service.id, credit), missed}
          :miss -> {hits, [service | missed]}
        end
      end)

    case missed do
      [] ->
        hits

      missed ->
        missed = Enum.reverse(missed)
        computed = Credits.service_summaries(missed, timeout: @page_read_timeout_ms)
        keys = Map.new(missed, fn service -> {service.id, service_credit_key(service)} end)

        Enum.each(computed, fn {service_id, credit} ->
          DashboardCache.put(Map.fetch!(keys, service_id), credit, @credit_ttl_ms)
        end)

        Map.merge(hits, computed)
    end
  end

  defp service_credit_key(service) do
    {:service_credit, service.id, service.monthly_spend_limit_usd, service.unlimited_spend}
  end

  # Per-service 30d aggregate, published as the four fields the tiles and the
  # sorter read. HYBRID like the rest of `/stats`: `service_id` IS a rollup
  # dimension (`request_metrics_hourly.service_id`, added with the FinOps
  # dimensions), so the closed hours come from `request_metrics_hourly` and only
  # the fresh tail is aggregated from `request_logs`, behind the coverage guard
  # (`StatsQueries.service_summaries/2`, which also keeps the raw full-window
  # read as its reserve).
  # `avg_latency_ms` is gone: no surface renders it, and the repo rule is to
  # select only the columns that are used.
  defp service_stats(service_ids, timezone) do
    thirty_days_ago = Tokengate.Periods.period_bounds("30d", timezone).from

    service_ids
    |> StatsQueries.service_summaries(from: thirty_days_ago)
    |> Map.new(fn {service_id, row} ->
      {service_id,
       %{
         service_id: service_id,
         total_cost: row.cost_usd,
         total_requests: row.request_count,
         total_input_tokens: row.prompt_tokens,
         total_output_tokens: row.completion_tokens
       }}
    end)
  end

  # Re-streams the page `load_services/1` already fetched. Pure assign work:
  # zero queries — the search and the page slice were resolved in Postgres, so
  # the only ordering left here is the one SQL cannot express.
  #
  # LIMITATION: `limit` (rendered text), `requests`, `monthly_spend` and
  # `total_spend` (aggregates computed outside Postgres) are sorted WITHIN the
  # current page only — the page slice itself comes from the DB in name order.
  # Making those global again would need the aggregate as a SQL join, which is
  # a much larger change than this table justifies (the Users table carries the
  # same documented limitation). `name` and `inserted_at` are ordered in SQL, so
  # those two are global across pages.
  defp stream_services(socket) do
    services = socket.assigns.all_services

    sorted =
      if socket.assigns.sort_field in Accounts.service_page_sql_sorts() do
        services
      else
        sort_services(services, socket.assigns.sort_field, socket.assigns.sort_direction, socket)
      end

    socket
    |> stream(:services, sorted, reset: true)
    |> assign(:services_empty?, socket.assigns.total_count == 0)
  end

  defp build_supervisors_map(service_ids) do
    if service_ids == [] do
      %{}
    else
      Repo.all(
        from(ss in Tokengate.Accounts.ServiceSupervisor,
          where: ss.service_id in ^service_ids,
          preload: [:user]
        )
      )
      |> Enum.group_by(& &1.service_id)
    end
  end

  # Active-key count per service, cached 5s per service id — the same TTL and
  # the same two-stage shape as `service_credit/1`: the page's ids are checked
  # one by one in the cache and only the misses go to Postgres, in ONE batched
  # query. Before this, every warm reload (search keystroke, sort, page change)
  # re-ran the whole `GROUP BY service_id` count for ids whose answer had not
  # moved.
  #
  # A service with no active keys is cached as `0` but kept OUT of the returned
  # map: the assign only ever carries services that do have keys (the shape the
  # `count_active_api_keys_by_service/1` map had), so the table renders the same
  # badge and the same `Map.keys/1` set.
  defp keys_by_service_counts([]), do: %{}

  defp keys_by_service_counts(service_ids) do
    {hits, missed} =
      Enum.reduce(service_ids, {%{}, []}, fn service_id, {hits, missed} ->
        case DashboardCache.fetch({:service_active_keys, service_id}) do
          {:ok, 0} -> {hits, missed}
          {:ok, count} -> {Map.put(hits, service_id, count), missed}
          :miss -> {hits, [service_id | missed]}
        end
      end)

    case missed do
      [] ->
        hits

      missed ->
        computed = Accounts.count_active_api_keys_by_service(Enum.reverse(missed))

        Enum.each(missed, fn service_id ->
          DashboardCache.put(
            {:service_active_keys, service_id},
            Map.get(computed, service_id, 0),
            @credit_ttl_ms
          )
        end)

        Map.merge(hits, computed)
    end
  end

  # Supervisor rows (with `:user` preloaded) per service, cached 5s per service
  # id. Same batched-miss fill as the key counts: a warm page reads ETS and
  # never touches `service_supervisors`, a cold one pays a single query.
  defp supervisors_by_service([]), do: %{}

  defp supervisors_by_service(service_ids) do
    {hits, missed} =
      Enum.reduce(service_ids, {%{}, []}, fn service_id, {hits, missed} ->
        case DashboardCache.fetch({:service_supervisors, service_id}) do
          {:ok, []} -> {hits, missed}
          {:ok, supervisors} -> {Map.put(hits, service_id, supervisors), missed}
          :miss -> {hits, [service_id | missed]}
        end
      end)

    case missed do
      [] ->
        hits

      missed ->
        missed = Enum.reverse(missed)
        computed = build_supervisors_map(missed)

        Enum.each(missed, fn service_id ->
          DashboardCache.put(
            {:service_supervisors, service_id},
            Map.get(computed, service_id, []),
            @credit_ttl_ms
          )
        end)

        Map.merge(hits, computed)
    end
  end

  ## Sorting ---------------------------------------------------------------

  defp sort_services(services, field, direction, socket) do
    ctx = %{
      stats: socket.assigns.service_stats,
      credit: socket.assigns.service_credit,
      monthly_spend: socket.assigns.monthly_spend_by_service,
      total_spend: socket.assigns.total_spend_by_service
    }

    Enum.sort_by(
      services,
      fn s -> {sort_value(s, field, ctx), String.downcase(s.name || "")} end,
      fn {val_a, name_a}, {val_b, name_b} ->
        case compare_sort_values(val_a, val_b, direction) do
          :eq -> compare_sort_values(name_a, name_b, :asc) != :gt
          order -> order == :lt
        end
      end
    )
  end

  # Consumo contra el techo mensual (nil = ilimitado o sin presupuesto, siempre al final).
  # Mismo criterio numérico que la columna equivalente en UsersLive.
  defp sort_value(s, :limit, ctx) do
    case Map.get(ctx.credit, s.id) do
      %{limit_usd: limit, limit_spend_usd: %Decimal{} = spent} when not is_nil(limit) ->
        Decimal.to_float(spent)

      _ ->
        nil
    end
  end

  defp sort_value(s, :name, _ctx), do: String.downcase(s.name || "")

  defp sort_value(s, :requests, ctx), do: stat_value(s, ctx.stats, :total_requests)
  defp sort_value(s, :monthly_spend, ctx), do: Map.get(ctx.monthly_spend, s.id)
  defp sort_value(s, :total_spend, ctx), do: Map.get(ctx.total_spend, s.id)
  defp sort_value(s, :inserted_at, _ctx), do: s.inserted_at

  defp stat_value(s, stats, key) do
    case Map.get(stats, s.id) do
      nil -> nil
      stat -> Map.get(stat, key) || Decimal.new(0)
    end
  end

  defp compare_vals(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b)

  # Calendar structs: term order compares the struct as a map — day before
  # month/year — so a column that hands one over would read as unsorted. Each
  # module's own compare/2 is the chronological one.
  defp compare_vals(%mod{} = a, %mod{} = b) when mod in [DateTime, NaiveDateTime, Date],
    do: mod.compare(a, b)

  defp compare_vals(a, b) when is_binary(a) and is_binary(b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  defp compare_vals(a, b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  # Sin dato (nil) va SIEMPRE al final, en ambas direcciones: el listado pinta
  # $0.00 en esas celdas, así que no pueden encabezar un "de mayor a menor".
  # :lt/:gt/:eq para poder desempatar por el nombre.
  defp compare_sort_values(nil, nil, _direction), do: :eq
  defp compare_sort_values(nil, _b, _direction), do: :gt
  defp compare_sort_values(_a, nil, _direction), do: :lt

  defp compare_sort_values(a, b, direction) do
    case {compare_vals(a, b), direction} do
      {:eq, _} -> :eq
      {:lt, :asc} -> :lt
      {:lt, :desc} -> :gt
      {:gt, :asc} -> :gt
      {:gt, :desc} -> :lt
    end
  end

  ## Events — search / filter / sort ---------------------------------------

  @impl true
  def handle_event("search_services", %{"q" => query}, socket) do
    socket =
      socket
      |> assign(:search_query, query)
      |> assign(:page, 1)
      |> load_services()

    {:noreply, push_patch(socket, to: services_path(socket), replace: true)}
  end

  def handle_event("filter_services", %{"filter" => filter}, socket) do
    filter = parse_filter(filter)

    socket =
      socket
      |> assign(:filter_status, filter)
      |> assign(:page, 1)
      |> load_services()

    {:noreply, push_patch(socket, to: services_path(socket), replace: true)}
  end

  ## Events — paginado ------------------------------------------------------

  # Read-only navigation: the DB clamps an out-of-range page and reports the
  # effective one back (mirror of the Users table).
  def handle_event("go_to_page", %{"page" => page}, socket) do
    socket =
      socket
      |> assign(:page, parse_page(page))
      |> load_services()

    {:noreply, push_patch(socket, to: services_path(socket), replace: true)}
  end

  def handle_event("sort_services", %{"field" => field}, socket) do
    with {:ok, field} <- to_sort_field(field),
         true <- field in @sort_columns do
      {sort_field, sort_direction} =
        if socket.assigns.sort_field == field do
          {field, toggle_sort_direction(socket.assigns.sort_direction)}
        else
          {field, default_direction_for(field)}
        end

      socket =
        socket
        |> assign(:sort_field, sort_field)
        |> assign(:sort_direction, sort_direction)
        |> assign(:page, 1)
        |> load_services()

      {:noreply, push_patch(socket, to: services_path(socket), replace: true)}
    else
      _ -> {:noreply, socket}
    end
  end

  ## Events — service CRUD --------------------------------------------------

  def handle_event("new_service", _params, socket) do
    changeset = Accounts.change_service(%Service{})

    {:noreply,
     socket
     |> assign(:form, to_form(changeset, as: :service))
     |> assign(:editing_service_id, :new)
     |> assign(:editing_service, nil)}
  end

  def handle_event("cancel_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:form, nil)
     |> assign(:editing_service_id, nil)
     |> assign(:editing_service, nil)}
  end

  def handle_event("edit_service", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id),
         %Service{} = service <- Accounts.get_service(service_id) do
      changeset = Accounts.change_service(service)

      {:noreply,
       socket
       |> assign(:form, to_form(changeset, as: :service))
       |> assign(:editing_service_id, service.id)
       # The row is read ONCE, when the modal opens: `validate_service/2` builds
       # every keystroke's changeset from this struct instead of re-reading the
       # service per key.
       |> assign(:editing_service, service)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Service not found."))}
    end
  end

  def handle_event("edit_service", _params, socket), do: {:noreply, socket}

  def handle_event("validate_service", %{"service" => service_params}, socket) do
    changeset =
      case socket.assigns.editing_service_id do
        nil ->
          nil

        _new_or_existing ->
          (socket.assigns[:editing_service] || %Service{})
          |> Accounts.change_service(service_params)
      end

    if changeset do
      {:noreply,
       assign(socket, :form, to_form(Map.put(changeset, :action, :validate), as: :service))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save_service", %{"service" => service_params}, socket) do
    save_service(socket, socket.assigns.editing_service_id, service_params)
  end

  # La confirmación la dibuja el assign (la primitiva <.modal> se gatea con
  # `:if`): no hay diálogo escondido en el DOM esperando un push del cliente.
  def handle_event("open_delete_modal", %{"id" => service_id, "name" => name}, socket) do
    {:noreply,
     socket
     |> assign(:delete_target_id, service_id)
     |> assign(:delete_target_name, name)}
  end

  # Cerrar la confirmación (✕, Escape o click-away) olvida el objetivo.
  def handle_event("cancel_delete", _params, socket) do
    {:noreply,
     socket
     |> assign(:delete_target_id, nil)
     |> assign(:delete_target_name, nil)}
  end

  def handle_event("delete_service", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id),
         %Service{} = service <- Accounts.get_service(service_id) do
      delete_service_row(socket, service)
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Service not found."))}
    end
  end

  def handle_event("delete_service", _params, socket), do: {:noreply, socket}

  ## Events — detail / models modals ---------------------------------------

  def handle_event("view_detail", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id) do
      {:noreply, assign(socket, :detail_service_id, service_id)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("view_detail", _params, socket), do: {:noreply, socket}

  def handle_event("close_detail", _params, socket) do
    {:noreply, assign(socket, :detail_service_id, nil)}
  end

  def handle_event("edit_models", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id) do
      # The model catalog is loaded HERE, not in `load_services/1`: the listing
      # only needs it when this modal opens, and it used to be a whole-table
      # read on every keystroke, sort and page change.
      models =
        from(ma in Model, order_by: [asc: ma.name])
        |> Repo.all()

      {:noreply,
       socket
       |> assign(:models, models)
       |> assign(:models_search_query, "")
       |> assign(:models_service_id, service_id)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("edit_models", _params, socket), do: {:noreply, socket}

  def handle_event("search_models_modal", %{"q" => query}, socket) do
    {:noreply, assign(socket, :models_search_query, query)}
  end

  def handle_event("close_models", _params, socket) do
    {:noreply,
     socket
     |> assign(:models_service_id, nil)
     |> assign(:models_search_query, "")}
  end

  ## Events — API keys (N keys con etiqueta, igual que un usuario) ---------

  # Las claves de un servicio se cargan solo al abrir su panel: el listado no
  # paga N+1 por cada fila.
  def handle_event("manage_keys", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id),
         %Service{} = service <- Accounts.get_service(service_id) do
      {:noreply,
       socket
       |> assign(:keys_service_id, service.id)
       |> assign(:keys_service_name, service.name)
       |> assign(:new_token, nil)
       |> load_service_keys(service.id)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Service not found."))}
    end
  end

  def handle_event("manage_keys", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_manage_keys", _params, socket) do
    {:noreply,
     socket
     |> assign(:keys_service_id, nil)
     |> assign(:keys_service_name, nil)
     |> assign(:keys, [])
     |> assign(:new_token, nil)
     |> assign(:editing_key_id, nil)}
  end

  def handle_event("create_service_key", %{"key" => key_params}, socket) do
    service_id = socket.assigns.keys_service_id

    if service_id do
      {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      attrs = %{
        "subject_type" => "service",
        "service_id" => service_id,
        "label" => String.trim(key_params["label"] || ""),
        "key_hash" => key_hash,
        "key_prefix" => key_prefix,
        "status" => "active"
      }

      attrs = if attrs["label"] == "", do: Map.delete(attrs, "label"), else: attrs

      case Accounts.create_api_key(attrs) do
        {:ok, api_key} ->
          audit(socket, "api_key.create", "api_key", api_key.id, %{
            "label" => api_key.label,
            "service_id" => service_id
          })

          {:noreply,
           socket
           |> assign(:new_token, token)
           |> put_flash(:info, gettext("Key created. Copy it now: it is not shown again."))
           |> load_service_keys(service_id)
           |> refresh_keys_badge(service_id)}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, gettext("Could not create the key."))}
      end
    else
      {:noreply, socket}
    end
  end

  # Submit del form inline: cambia el label de la key del servicio en edición.
  # Va ANTES del clause del lápiz — su pattern es un superconjunto (el payload
  # del submit también trae "key-id") y el orden de clauses decide.
  #
  # `Accounts.rename_api_key/3` is the single rename path for users and
  # services: it re-reads the row, enforces `service_id` ownership and writes
  # the `api_key.rename` audit entry with old/new label. The surface only
  # keeps the session-side guard (panel closed ⇒ nobody renames anything).
  def handle_event(
        "rename_service_key",
        %{"key-id" => key_id, "key" => %{"label" => label}},
        socket
      )
      when is_binary(label) do
    service_id = socket.assigns.keys_service_id

    with true <- is_binary(service_id),
         {:ok, key_id} <- cast_id(key_id),
         %{} = api_key <- Accounts.get_service_api_key(key_id),
         # Chequeo hermético: keys_service_id nil (panel cerrado) + una key de
         # usuario (service_id nil) era true por nil == nil.
         true <- api_key.service_id == service_id,
         {:ok, _renamed} <-
           Accounts.rename_api_key(api_key, label,
             service_id: service_id,
             actor: socket.assigns.current_user
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Key renamed."))
       |> assign(:editing_key_id, nil)
       |> load_service_keys(service_id)}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not rename the key."))}
    end
  end

  # Lápiz de la fila: abre el form inline de rename.
  def handle_event("rename_service_key", %{"key-id" => key_id}, socket)
      when is_binary(key_id) do
    {:noreply, assign(socket, :editing_key_id, key_id)}
  end

  def handle_event("rename_service_key", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_rename_key", _params, socket) do
    {:noreply, assign(socket, :editing_key_id, nil)}
  end

  # Revoke = issue a new key and invalidate the previous one (W2 lifecycle): the
  # old row stays `revoked` (its hash is what keeps the historical attribution)
  # and the replacement token is shown once in `new_token`.
  def handle_event("revoke_service_key", %{"key-id" => api_key_id}, socket) do
    service_id = socket.assigns.keys_service_id

    with true <- is_binary(service_id),
         {:ok, api_key_id} <- cast_id(api_key_id),
         %{} = api_key <- Accounts.get_service_api_key(api_key_id),
         # Mismo chequeo hermético que el rename: nil == nil dejaba pasar una
         # key de usuario con el panel cerrado.
         true <- api_key.service_id == service_id,
         {:ok, replacement, token} <- Accounts.revoke_and_replace_api_key(api_key) do
      audit(socket, "api_key.revoke", "api_key", api_key.id, %{
        "label" => api_key.label,
        "service_id" => api_key.service_id,
        "replacement_id" => replacement.id
      })

      {:noreply,
       socket
       |> assign(:new_token, token)
       |> assign(:editing_key_id, nil)
       |> put_flash(:info, gettext("Key revoked."))
       |> load_service_keys(service_id)
       |> refresh_keys_badge(service_id)}
    else
      {:error, :not_active} ->
        {:noreply, put_flash(socket, :error, gettext("That key is no longer active."))}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, put_flash(socket, :error, gettext("Could not revoke the key."))}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  # Delete = soft-hide (W2): the row disappears from every listing and its token
  # stops authenticating; `request_logs` keeps the attribution because that
  # table has no FK to `api_keys`.
  def handle_event("hide_service_key", %{"key-id" => api_key_id}, socket) do
    service_id = socket.assigns.keys_service_id

    with true <- is_binary(service_id),
         {:ok, api_key_id} <- cast_id(api_key_id),
         %{} = api_key <- Accounts.get_service_api_key(api_key_id),
         true <- api_key.service_id == service_id,
         {:ok, _hidden} <- Accounts.hide_api_key(api_key) do
      audit(socket, "api_key.hide", "api_key", api_key.id, %{
        "label" => api_key.label,
        "service_id" => api_key.service_id
      })

      {:noreply,
       socket
       |> put_flash(:info, gettext("Key deleted. Its historical consumption is preserved."))
       |> assign(:editing_key_id, nil)
       |> load_service_keys(service_id)
       |> refresh_keys_badge(service_id)}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  def handle_event("hide_service_key", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_new_key_token", _params, socket) do
    {:noreply, assign(socket, :new_token, nil)}
  end

  # Limpia las sticky routes del SERVICIO (todas sus keys): su próxima petición
  # re-evalúa proveedores en vez de quedarse pegado a uno degradado.
  def handle_event("clear_service_sticky_routes", %{"id" => service_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id),
         %Service{} = service <- Accounts.get_service(service_id) do
      Accounts.clear_service_sticky_routes(service_id)

      audit(socket, "routing.clear_sticky", "service", service_id, %{"name" => service.name})

      {:noreply,
       socket
       |> put_flash(
         :info,
         gettext("Sticky routes cleared for %{who}. Their next request will be re-routed.",
           who: service.name
         )
       )
       |> load_service_keys(service_id)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Service not found."))}
    end
  end

  def handle_event("clear_service_sticky_routes", _params, socket), do: {:noreply, socket}

  ## Events — model grants ------------------------------------------------

  def handle_event("toggle_model", %{"target-id" => service_id, "model-id" => model_id}, socket) do
    with {:ok, service_id} <- cast_id(service_id),
         {:ok, model_id} <- cast_id(model_id) do
      toggle_service_model(socket, service_id, model_id)
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Could not update the model."))}
    end
  end

  def handle_event("toggle_model", _params, socket), do: {:noreply, socket}

  ## Events — supervisor management -----------------------------------------

  def handle_event("toggle_supervisor_form", %{"service-id" => service_id}, socket) do
    open? = socket.assigns.supervisor_search_service_id == service_id

    new_id = if open?, do: nil, else: service_id

    {:noreply,
     socket
     |> assign(:supervisor_search_service_id, new_id)
     |> assign(:supervisor_search_query, "")
     |> assign(:supervisor_search_results, [])}
  end

  def handle_event("search_supervisor_users", %{"supervisor_query" => query}, socket) do
    do_search_supervisor_users(query, socket)
  end

  def handle_event("search_supervisor_users", %{"value" => query}, socket) do
    do_search_supervisor_users(query, socket)
  end

  def handle_event("add_supervisor", %{"service-id" => service_id, "user-id" => user_id}, socket) do
    # Both ids come from the client: cast + existence check BEFORE the insert,
    # so a forged/non-UUID payload is a flash and never a CastError or a
    # ForeignKeyViolation (W6 adds the FK constraint on `service_supervisors`,
    # and its changeset error lands in the same `{:error, changeset}` branch).
    with {:ok, service_id} <- cast_id(service_id),
         {:ok, user_id} <- cast_id(user_id),
         %Service{} <- Accounts.get_service(service_id),
         %{} <- Accounts.get_user(user_id),
         {:ok, _supervisor} <- Accounts.add_service_supervisor(service_id, user_id) do
      audit(socket, "service_supervisor.add", "service", service_id, %{"user_id" => user_id})

      {:noreply,
       socket
       |> put_flash(:info, gettext("Supervisor added."))
       |> assign(:supervisor_search_results, [])
       |> assign(:supervisor_search_query, "")
       |> refresh_supervisors_badge(service_id)}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not add the supervisor."))}
    end
  end

  def handle_event("add_supervisor", _params, socket), do: {:noreply, socket}

  def handle_event(
        "remove_supervisor",
        %{"service-id" => service_id, "user-id" => user_id},
        socket
      ) do
    with {:ok, service_id} <- cast_id(service_id),
         {:ok, user_id} <- cast_id(user_id),
         {:ok, _} <- Accounts.remove_service_supervisor(service_id, user_id) do
      audit(socket, "service_supervisor.remove", "service", service_id, %{"user_id" => user_id})

      {:noreply,
       socket
       |> put_flash(:info, gettext("Supervisor removed."))
       |> refresh_supervisors_badge(service_id)}
    else
      _ ->
        {:noreply, put_flash(socket, :error, gettext("Could not remove the supervisor."))}
    end
  end

  def handle_event("remove_supervisor", _params, socket), do: {:noreply, socket}

  defp do_search_supervisor_users(query, socket) do
    results =
      if is_binary(query) and String.trim(query) != "" do
        service_id = socket.assigns.supervisor_search_service_id
        supervisor_ids = service_supervisor_user_ids(socket, service_id)

        query
        |> String.trim()
        |> Accounts.search_users_for_picker(25)
        |> Enum.reject(fn user -> user.id in supervisor_ids end)
      else
        []
      end

    {:noreply,
     socket
     |> assign(:supervisor_search_query, query || "")
     |> assign(:supervisor_search_results, results)}
  end

  defp service_supervisor_user_ids(socket, service_id) do
    case Map.get(socket.assigns.supervisors_map, service_id, []) do
      list when is_list(list) -> Enum.map(list, & &1.user_id)
      _ -> []
    end
  end

  ## Private helpers — save ----------------------------------------------

  # Client-supplied ids arrive as strings: cast before ANY DB call so a
  # malformed id becomes a flash / empty state instead of an
  # `Ecto.Query.CastError` that takes the whole LiveView down.
  defp cast_id(id) when is_binary(id), do: Ecto.UUID.cast(id)
  defp cast_id(_id), do: :error

  defp delete_service_row(socket, service) do
    case Accounts.delete_service(service) do
      {:ok, _} ->
        audit(socket, "service.delete", "service", service.id, %{"name" => service.name})

        {:noreply,
         socket
         |> put_flash(:info, gettext("Service deleted."))
         |> assign(:delete_target_id, nil)
         |> assign(:delete_target_name, nil)
         |> load_services()}

      {:error, %Ecto.Changeset{} = changeset} ->
        msg =
          changeset.errors
          |> Enum.map(fn {field, {message, _}} -> "#{field} #{message}" end)
          |> Enum.join(", ")

        {:noreply, put_flash(socket, :error, gettext("Could not delete: %{reason}", reason: msg))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Could not delete the service."))}
    end
  end

  defp toggle_service_model(socket, service_id, model_id) do
    service_alias_ids = Map.get(socket.assigns.granted_models, service_id, [])

    granted? = model_id not in service_alias_ids

    result =
      if granted? do
        Providers.grant_model_to_service(service_id, model_id)
      else
        Providers.revoke_model_from_service(service_id, model_id)
      end

    case result do
      {:ok, _} ->
        audit(socket, "service.model_access_toggle", "service", service_id, %{
          "model_id" => model_id,
          "granted" => granted?
        })

        # Surgical refresh: only granted_models for the visible page changes here.
        page_service_ids = Enum.map(socket.assigns.all_services, & &1.id)

        granted_models =
          if page_service_ids == [] do
            %{}
          else
            from(sma in ServiceModel,
              where: sma.service_id in ^page_service_ids,
              select: {sma.service_id, sma.model_id}
            )
            |> Repo.all()
            |> Enum.group_by(fn {sid, _} -> sid end, fn {_, mid} -> mid end)
          end

        # Keep the cache consistent with this surgical refresh: a page load
        # inside the TTL must not be served the pre-toggle granted models.
        DashboardCache.put(
          {:services_granted_models, Enum.sort(page_service_ids)},
          granted_models,
          @granted_models_ttl_ms
        )

        {:noreply,
         socket
         |> put_flash(:info, gettext("Models updated."))
         |> assign(:granted_models, granted_models)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Could not update the model."))}
    end
  end

  # Keys activas del servicio, cargadas solo al abrir el panel. Revoked keys
  # are soft-deleted: only active keys render (attribution survives in the DB,
  # but revoked rows are never listed in the panel).
  #
  # No consumption line here: `Accounts.spend_by_api_key/2` aggregated 60 days
  # of `request_logs` per key (heap fetch per row, cost scaling with the key's
  # traffic) to feed one text line per row. The panel renders without it.
  defp load_service_keys(socket, service_id) do
    socket
    |> assign(:keys, Accounts.list_api_keys_for_service(service_id))
  end

  # Surgical refresh of the row's Keys badge (F1). A key action only changes the
  # count of the service it touched; `load_services/1` used to re-page the table
  # and recompute the 30d stats, credit and lifetime spend of all 30 visible rows
  # just to repaint that one badge.
  #
  # The count comes from the keys already in assigns (`load_service_keys/2` runs
  # first), so this adds no query. The cache entry is rewritten too: a later
  # page load inside the TTL must not be served the pre-action count.
  defp refresh_keys_badge(socket, service_id) do
    count = length(socket.assigns.keys)

    keys_by_service =
      if count > 0 do
        Map.put(socket.assigns.keys_by_service, service_id, count)
      else
        Map.delete(socket.assigns.keys_by_service, service_id)
      end

    DashboardCache.put({:service_active_keys, service_id}, count, @credit_ttl_ms)

    socket
    |> assign(:keys_by_service, keys_by_service)
    |> restream_service_row(service_id)
    |> maybe_reload_no_keys_page()
  end

  # The services table is a LiveView stream (`phx-update="stream"`): assigning
  # `:keys_by_service`/`:supervisors_map` alone never repaints the rows — only
  # `stream_insert` does. Re-inserting the page's own `%Service{}` struct (no
  # query) refreshes the row's badges in place, the same pattern groups_live
  # uses after updating its granted-models map.
  defp restream_service_row(socket, service_id) do
    case Enum.find(socket.assigns.all_services, &(&1.id == service_id)) do
      nil -> socket
      service -> stream_insert(socket, :services, service)
    end
  end

  # The `no_keys` filter decides row MEMBERSHIP by key count: a row that just won
  # or lost its last key has to enter or leave the listing, and that moves the
  # total and the page slice — only the paged load can resolve it. Under every
  # other filter the row set is unchanged, so the badge is all that refreshes.
  defp maybe_reload_no_keys_page(socket) do
    if socket.assigns.filter_status == "no_keys" do
      load_services(socket)
    else
      socket
    end
  end

  # Surgical refresh of the row's supervisor count (F1): one query for the ONE
  # service instead of a whole page load. The rows carry `:user` preloaded
  # because the detail modal renders the chip with the supervisor's name.
  defp refresh_supervisors_badge(socket, service_id) do
    supervisors = Accounts.service_supervisors(service_id)

    DashboardCache.put({:service_supervisors, service_id}, supervisors, @credit_ttl_ms)

    supervisors_map =
      if supervisors == [] do
        Map.delete(socket.assigns.supervisors_map, service_id)
      else
        Map.put(socket.assigns.supervisors_map, service_id, supervisors)
      end

    socket
    |> assign(:supervisors_map, supervisors_map)
    |> restream_service_row(service_id)
  end

  defp save_service(socket, :new, service_params) do
    case Accounts.create_service(service_params) do
      {:ok, service} ->
        audit(socket, "service.create", "service", service.id, %{"name" => service.name})

        {:noreply,
         socket
         |> put_flash(:info, gettext("Service created."))
         |> assign(:form, nil)
         |> assign(:editing_service_id, nil)
         |> assign(:editing_service, nil)
         |> load_services()}

      {:error, changeset} ->
        {:noreply, assign(socket, :form, to_form(changeset, as: :service))}
    end
  end

  # L38 — doble submit o submit encolado detrás de Cancelar: el id de edición
  # ya es nil. No-op en vez de FunctionClauseError.
  defp save_service(socket, nil, _service_params), do: {:noreply, socket}

  defp save_service(socket, service_id, service_params) when is_binary(service_id) do
    with {:ok, service_id} <- cast_id(service_id),
         %Service{} = service <- Accounts.get_service(service_id) do
      case Accounts.update_service(service, service_params) do
        {:ok, updated} ->
          # Only fields the changeset actually accepts may be audited: a
          # `Map.take` over params that `@permitted` never casts logs keys the
          # service does not have (`status`, `default_*_limit`) and hides the
          # ones it does.
          audit(socket, "service.update", "service", updated.id, %{
            "name" => updated.name,
            "changes" => Map.take(service_params, @service_audit_fields)
          })

          {:noreply,
           socket
           |> put_flash(:info, gettext("Service updated."))
           |> assign(:form, nil)
           |> assign(:editing_service_id, nil)
           |> assign(:editing_service, nil)
           |> load_services()}

        {:error, changeset} ->
          {:noreply, assign(socket, :form, to_form(changeset, as: :service))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Service not found."))}
    end
  end

  ## Template helpers -----------------------------------------------------

  defp to_sort_field(field) when is_binary(field) do
    {:ok, String.to_existing_atom(field)}
  rescue
    ArgumentError -> :error
  end

  # `go_to_page` carries the page as a string from the client: garbage is page 1
  # (the DB clamps the upper bound and reports the effective page back).
  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {i, ""} when i > 0 -> i
      _ -> 1
    end
  end

  defp parse_page(_page), do: 1

  defp toggle_sort_direction(:asc), do: :desc
  defp toggle_sort_direction(:desc), do: :asc

  # Numeric columns start desc (biggest spenders / most requests first).
  defp default_direction_for(field)
       when field in [:limit, :requests, :monthly_spend, :total_spend, :inserted_at],
       do: :desc

  defp default_direction_for(_), do: :asc

  @valid_filters ~w(all budgeted unlimited no_budget no_keys)

  defp parse_filter(filter) when filter in @valid_filters, do: filter
  defp parse_filter(_), do: "all"

  defp parse_sort_params(params) do
    field =
      case params["sort"] do
        nil ->
          :name

        raw ->
          case to_sort_field(raw) do
            {:ok, atom} when atom in @sort_columns -> atom
            _ -> :name
          end
      end

    direction =
      case params["dir"] do
        "asc" -> :asc
        "desc" -> :desc
        _ -> default_direction_for(field)
      end

    {field, direction}
  end

  defp services_path(socket) do
    params =
      []
      |> maybe_put_param("q", socket.assigns.search_query, "")
      |> maybe_put_param("filter", socket.assigns.filter_status, "all")
      |> maybe_put_param("sort", Atom.to_string(socket.assigns.sort_field), "name")
      |> maybe_put_dir(socket.assigns.sort_field, socket.assigns.sort_direction)
      |> maybe_put_page(socket.assigns.page)

    case params do
      [] -> ~p"/access/services"
      _ -> ~p"/access/services?#{params}"
    end
  end

  defp maybe_put_param(acc, _key, val, default) when val in [nil, default], do: acc
  defp maybe_put_param(acc, key, val, _default), do: [{key, val} | acc]

  defp maybe_put_dir(acc, :name, :asc), do: acc
  defp maybe_put_dir(acc, _field, dir), do: [{"dir", Atom.to_string(dir)} | acc]

  defp maybe_put_page(acc, page) when page <= 1, do: acc
  defp maybe_put_page(acc, page), do: [{"page", Integer.to_string(page)} | acc]

  def granted_alias_ids(granted_models, service_id) do
    Map.get(granted_models, service_id, [])
  end

  defp filtered_modal_models(models, query) do
    needle = query |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      models
    else
      Enum.filter(models, &String.contains?(String.downcase(&1.name || ""), needle))
    end
  end

  defp stats_for(assigns, service_id) do
    Map.get(
      assigns.service_stats,
      service_id,
      %{total_cost: nil, total_requests: 0, total_input_tokens: 0, total_output_tokens: 0}
    )
  end

  defp detail_service(assigns) do
    Enum.find(assigns.all_services, &(&1.id == assigns.detail_service_id))
  end

  # Sub label for display: the name, or the unlimited marker when the service has no cap
  defp limit_label(%{unlimited_spend: true}), do: gettext("Unlimited")

  defp limit_label(%{monthly_spend_limit_usd: %Decimal{} = limit}),
    do: gettext("$%{amount}/month", amount: Decimal.to_string(limit))

  defp limit_label(_service), do: gettext("No budget")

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
        <.header>
          {gettext("Services")}
          <:subtitle>{gettext("API keys for services without an associated user")}</:subtitle>
          <:actions>
            <div class="flex flex-wrap items-center gap-3">
              <.admin_search
                event="search_services"
                value={@search_query}
                placeholder={gettext("Search by name or budget…")}
                input_id="service-search"
              />
              <.button phx-click="new_service" id="new-service-btn">
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("New service")}
              </.button>
            </div>
          </:actions>
        </.header>

        <div class="flex flex-wrap items-center gap-1.5" id="service-filter-pills">
          <button
            :for={
              {filter, label} <- [
                {"all", gettext("All")},
                {"budgeted", gettext("With budget")},
                {"unlimited", gettext("Unlimited")},
                {"no_budget", gettext("No budget")},
                {"no_keys", gettext("No keys")}
              ]
            }
            type="button"
            phx-click="filter_services"
            phx-value-filter={filter}
            id={"filter-service-#{filter}"}
            class={[
              "btn btn-xs",
              if(@filter_status == filter, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {label}
          </button>
        </div>

        <%!-- Degraded load: one read failed but the page still renders. Every
             failed part shows its column empty ("—"/$0.00); this says which. --%>
        <div
          :if={@services_load_error}
          id="services-degraded-notice"
          role="status"
          class="flex items-start gap-2 rounded-lg border border-amber-300/70 bg-amber-50 px-3 py-2 text-xs text-amber-800"
        >
          <.icon name="hero-exclamation-triangle" class="w-4 h-4 shrink-0 mt-0.5" />
          <span>
            {gettext(
              "Some data could not be loaded right now (%{parts}). Those columns are shown empty and will retry on the next reload; the rest of the page is up to date.",
              parts: Enum.join(@services_failed_labels, ", ")
            )}
          </span>
        </div>

        <%!-- Service form (create / edit) — modal --%>
        <.modal
          :if={@form}
          id="service-form-modal"
          title={
            if @editing_service_id == :new, do: gettext("New service"), else: gettext("Edit service")
          }
          on_close="cancel_form"
        >
          <.form
            for={@form}
            id="service-form"
            phx-change="validate_service"
            phx-submit="save_service"
          >
            <.input
              field={@form[:name]}
              type="text"
              label={gettext("Name")}
              hint={
                gettext(
                  "Identifying name of the service, e.g. \"Telegram bot\" or \"Shopify webhook\"."
                )
              }
            />
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-3 mt-3">
              <.input
                field={@form[:monthly_spend_limit_usd]}
                type="number"
                step="0.01"
                min="0"
                label={gettext("Monthly cap (USD)")}
                hint={gettext("0 = zero spend. Empty = no budget (top-ups only).")}
              />
              <.input
                field={@form[:unlimited_spend]}
                type="checkbox"
                label={gettext("Unlimited")}
                hint={gettext("The only path to unlimited; it wins over the cap.")}
              />
            </div>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-3 mt-3">
              <.input
                field={@form[:concurrency_limit]}
                type="number"
                label={gettext("Concurrency")}
                hint={gettext("Absolute cap (defaults to 5 when empty).")}
              />
              <.input
                field={@form[:rpm_limit]}
                type="number"
                label="RPM"
                hint={gettext("Absolute cap (defaults to 60 when empty).")}
              />
            </div>
            <%!-- SmartRouter del consumidor machine: flag propio, sin perfil que
                 heredar (un servicio no pertenece a un perfil de límites). --%>
            <div class="rounded-lg border border-base-300 bg-base-200/40 p-3 mt-4">
              <p class="text-xs font-medium uppercase tracking-wide text-base-content/50 mb-2">
                {gettext("SmartRouter access")}
              </p>
              <.input
                field={@form[:router_enabled]}
                type="checkbox"
                label={gettext("Allow the SmartRouter for this service")}
                hint={gettext("Independent of limit profiles: the service's own flag.")}
              />
            </div>
          </.form>
          <:footer>
            <button type="button" phx-click="cancel_form" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button
              type="submit"
              form="service-form"
              class="btn btn-primary btn-sm"
              id="save-service-btn"
            >
              {gettext("Save")}
            </button>
          </:footer>
        </.modal>

        <%!-- Keys modal — N claves con etiqueta (mismo panel que Usuarios) --%>
        <.modal
          :if={@keys_service_id}
          id="service-keys-modal"
          title={gettext("API keys of %{name}", name: @keys_service_name)}
          on_close="cancel_manage_keys"
          max_w="max-w-2xl"
        >
          <p class="text-xs text-base-content/50 mb-4">
            {gettext("A service can have several active keys, each with its own label.")}
          </p>

          <.keys_panel
            subject_kind="service"
            subject_id={@keys_service_id}
            keys={@keys}
            new_token={@new_token}
            create_event="create_service_key"
            revoke_event="revoke_service_key"
            hide_event="hide_service_key"
            dismiss_event="dismiss_new_key_token"
            sticky_event="clear_service_sticky_routes"
            rename_event="rename_service_key"
            cancel_rename_event="cancel_rename_key"
            editing_key_id={@editing_key_id}
            empty_text={gettext("This service has no active keys.")}
          />

          <:footer>
            <button type="button" phx-click="cancel_manage_keys" class="btn btn-ghost btn-sm">
              {gettext("Close")}
            </button>
          </:footer>
        </.modal>

        <%!-- Models modal — manage model grants per service --%>
        <.modal
          :if={@models_service_id}
          id={"models-modal-#{@models_service_id}"}
          title={gettext("Service models")}
          on_close="close_models"
          max_w="max-w-2xl"
        >
          <form
            id="models-modal-search-form"
            phx-change="search_models_modal"
            phx-submit="search_models_modal"
            class="mb-3"
          >
            <input
              type="text"
              name="q"
              value={@models_search_query}
              placeholder={gettext("Filter models by name…")}
              phx-debounce="200"
              autocomplete="off"
              class="input input-sm input-bordered w-full"
              id="models-modal-search"
            />
          </form>
          <.model_picker
            id={"model-picker-#{@models_service_id}"}
            models={filtered_modal_models(@models, @models_search_query)}
            granted_ids={granted_alias_ids(@granted_models, @models_service_id)}
            toggle_event="toggle_model"
            target_value={@models_service_id}
          />
          <:footer>
            <button
              type="button"
              phx-click="close_models"
              class="btn btn-primary btn-sm"
              id="close-models-btn"
            >
              {gettext("Done")}
            </button>
          </:footer>
        </.modal>

        <%!-- Detail modal — stats + supervisores (las claves viven en su propio modal) --%>
        <.modal
          :if={@detail_service_id && detail_service(assigns)}
          id="service-detail-modal"
          title={detail_service(assigns).name}
          on_close="close_detail"
          max_w="max-w-2xl"
        >
          <%!-- El límite del servicio viajaba en el título del modal; con el
               título de la primitiva <.modal> va como caption del cuerpo. --%>
          <p class="text-xs text-base-content/50 mb-4">
            · {gettext("Cap:")} {limit_label(detail_service(assigns))}
          </p>

          <%!-- Stats 30d --%>
          <% stats = stats_for(assigns, @detail_service_id) %>
          <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3">
            <.metric_tile
              id="detail-stat-cost"
              label={gettext("Actual spend")}
              value={Stats.money(stats.total_cost)}
              icon="hero-currency-dollar"
              accent="success"
              sub={gettext("30 days")}
            />
            <.metric_tile
              id="detail-stat-requests"
              label={gettext("Requests")}
              value={Stats.format_number(stats.total_requests)}
              icon="hero-bolt"
              accent="primary"
              sub={gettext("30 days")}
            />
            <.metric_tile
              id="detail-stat-tokens-in"
              label={gettext("Tokens In")}
              value={Stats.format_number(stats.total_input_tokens)}
              icon="hero-arrow-down-tray"
              accent="accent"
              sub={gettext("30 days")}
            />
            <.metric_tile
              id="detail-stat-tokens-out"
              label={gettext("Tokens Out")}
              value={Stats.format_number(stats.total_output_tokens)}
              icon="hero-arrow-up-tray"
              accent="neutral"
              sub={gettext("30 days")}
            />
          </div>

          <%!-- Supervisores --%>
          <% supervisors = Map.get(@supervisors_map, @detail_service_id, []) %>
          <div class="mt-4 p-3 bg-base-200 rounded-lg">
            <div class="flex items-center justify-between mb-2">
              <div>
                <p class="text-sm font-medium">{gettext("Supervisors")}</p>
                <p class="text-xs text-base-content/60">
                  {gettext("They see their assigned services at")} <code>/services/supervised</code>
                  {gettext(
                    "(read-only): a per-service summary and full per-service stats. Removing a supervisor"
                  )}
                  {gettext("revokes the access immediately.")}
                </p>
              </div>
              <div class="flex items-center gap-2 shrink-0">
                <.link
                  navigate={~p"/access/services/#{@detail_service_id}/members"}
                  class="btn btn-ghost btn-xs"
                  id="manage-service-members-link"
                >
                  {gettext("Manage members")}
                </.link>
                <button
                  phx-click="toggle_supervisor_form"
                  phx-value-service-id={@detail_service_id}
                  class="btn btn-ghost btn-xs"
                >
                  {if @supervisor_search_service_id == @detail_service_id,
                    do: gettext("Close"),
                    else: gettext("Add supervisor")}
                </button>
              </div>
            </div>

            <div :if={supervisors == []} class="text-xs text-base-content/40">
              {gettext("No supervisors assigned.")}
            </div>

            <div :if={supervisors != []} class="flex flex-wrap gap-2">
              <span
                :for={supervisor <- supervisors}
                class="badge badge-primary badge-sm gap-1"
                id={"supervisor-#{supervisor.user_id}"}
              >
                <span>
                  {(supervisor.user && (supervisor.user.name || supervisor.user.email)) ||
                    supervisor.user_id}
                </span>
                <button
                  type="button"
                  phx-click="remove_supervisor"
                  phx-value-service-id={@detail_service_id}
                  phx-value-user-id={supervisor.user_id}
                  class="ml-1 leading-none opacity-70 hover:opacity-100"
                  title={gettext("Remove supervisor")}
                  aria-label={gettext("Remove supervisor")}
                >
                  ×
                </button>
              </span>
            </div>

            <div :if={@supervisor_search_service_id == @detail_service_id} class="mt-3">
              <form
                id="supervisor-search-form"
                phx-change="search_supervisor_users"
                phx-submit="search_supervisor_users"
              >
                <.input
                  type="text"
                  name="supervisor_query"
                  value={@supervisor_search_query}
                  placeholder={gettext("Search by email or name…")}
                  phx-debounce="250"
                  autocomplete="off"
                  id="supervisor-search"
                />
              </form>
              <div
                :if={@supervisor_search_query != "" and @supervisor_search_results == []}
                class="text-xs text-base-content/40 mt-2"
              >
                {gettext("No matches.")}
              </div>
              <div
                :if={@supervisor_search_results != []}
                class="mt-2 max-h-48 overflow-y-auto border border-base-300 rounded-md"
              >
                <button
                  :for={user <- @supervisor_search_results}
                  type="button"
                  phx-click="add_supervisor"
                  phx-value-service-id={@detail_service_id}
                  phx-value-user-id={user.id}
                  class="w-full text-left px-3 py-2 text-sm hover:bg-base-100 border-b border-base-300 last:border-b-0"
                >
                  <div class="font-medium">{user.name || user.email}</div>
                  <div class="text-xs text-base-content/60">{user.email}</div>
                </button>
              </div>
            </div>
          </div>

          <:footer>
            <button
              type="button"
              phx-click="close_detail"
              class="btn btn-primary btn-sm"
              id="close-detail-btn"
            >
              {gettext("Close")}
            </button>
          </:footer>
        </.modal>

        <%!-- Delete confirmation modal --%>
        <.admin_delete_modal
          :if={@delete_target_id}
          id="delete-service-modal"
          on_close="cancel_delete"
          title={gettext("Delete service")}
          target_label={@delete_target_name}
          target_span_id="delete-service-name"
          confirm_event="delete_service"
          confirm_value={@delete_target_id}
          confirm_button_id="confirm-delete-service"
          cancel_button_id="cancel-delete-service"
          warning_intro={gettext("Will be permanently erased:")}
          warning_items={[
            gettext("Its API keys (all active and revoked)"),
            gettext("The models granted to the service"),
            gettext("The assigned supervisors"),
            gettext("Its credit top-ups"),
            gettext("All its request history (request_logs): the FK is ON DELETE CASCADE")
          ]}
        />

        <%!-- Services table: identidad → campos QUE COMPARTE con Usuarios
             (mismo orden en ambas tablas) → resto de campos propios → Creado
             → acciones. --%>
        <div class="overflow-x-auto card bg-base-100 border border-base-300 shadow-sm">
          <.table
            id="services"
            rows={@streams.services}
            row_item={fn {_id, service} -> service end}
            row_class="align-top"
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort_services"
            empty?={@services_empty?}
          >
            <:col :let={service} label={gettext("Service")} field={:name}>
              <.admin_identity
                icon="hero-wrench-screwdriver"
                title={service.name}
                subtitle={"#{service.concurrency_limit || 5} conc. · #{service.rpm_limit || 60} RPM"}
                truncate
              />
              <div class="flex items-center gap-1.5 mt-1 flex-wrap">
                <.router_badge id={"router-badge-#{service.id}"} enabled={service.router_enabled} />
              </div>
            </:col>
            <:col :let={service} label={gettext("Keys")}>
              <.keys_badge
                subject_id={service.id}
                count={Map.get(@keys_by_service, service.id, 0)}
                open_event="manage_keys"
              />
            </:col>
            <:col
              :let={service}
              label={gettext("Monthly cap (UTC month)")}
              field={:limit}
              align="right"
              tooltip={
                gettext(
                  "Credit consumed against the service's monthly cap — the same reading as the Users list."
                )
              }
            >
              <div class="min-w-[150px]" id={"credit-#{service.id}"}>
                <.budget_cell credit={Map.get(@service_credit, service.id)} />
              </div>
            </:col>
            <:col :let={service} label={gettext("Monthly spend")} field={:monthly_spend} align="right">
              <span class="text-xs font-mono" id={"monthly-spend-#{service.id}"}>
                ${format_usd(Map.get(@monthly_spend_by_service, service.id, Decimal.new(0)))}
              </span>
            </:col>
            <:col :let={service} label={gettext("Total spend")} field={:total_spend} align="right">
              <span class="text-xs font-mono" id={"total-spend-#{service.id}"}>
                ${format_usd(Map.get(@total_spend_by_service, service.id, Decimal.new(0)))}
              </span>
            </:col>
            <:col :let={service} label={gettext("Models")}>
              <button
                phx-click="edit_models"
                phx-value-id={service.id}
                class="badge badge-sm badge-outline gap-1 hover:badge-primary transition-colors cursor-pointer"
                id={"edit-models-#{service.id}"}
                title={gettext("Manage the service models")}
              >
                <.icon name="hero-rectangle-stack" class="w-3 h-3" />
                {gettext("%{count} models", count: length(Map.get(@granted_models, service.id, [])))}
              </button>
            </:col>
            <:col :let={service} label={gettext("Requests 30d")} field={:requests} align="right">
              <span class="text-xs font-mono">
                {Stats.format_number(stat_for(@service_stats, service.id, :total_requests))}
              </span>
            </:col>
            <:col :let={service} label={gettext("Created")} field={:inserted_at}>
              <span class="text-xs text-base-content/50">
                {format_date(service.inserted_at, @timezone)}
              </span>
            </:col>
            <:action :let={service}>
              <.link
                navigate={~p"/access/services/#{service.id}/members"}
                class="btn btn-xs btn-ghost gap-1"
                id={"members-link-#{service.id}"}
                title={gettext("Members")}
                aria-label={gettext("Members")}
              >
                <.icon name="hero-users" class="w-3 h-3" />
                <span>{length(Map.get(@supervisors_map, service.id, []))}</span>
              </.link>
              <.link
                navigate={~p"/budget/topups?owner_kind=service&owner_id=#{service.id}"}
                class="btn btn-xs btn-ghost"
                id={"topup-#{service.id}"}
                title={gettext("Grant top-up")}
                aria-label={gettext("Grant top-up")}
              >
                <.icon name="hero-arrow-up-circle" class="w-3 h-3" />
              </.link>
              <.link
                navigate={~p"/stats/services/#{service.id}"}
                class="btn btn-xs btn-ghost"
                id={"stats-#{service.id}"}
                title={gettext("View this service's consolidated stats")}
                aria-label={gettext("View the service's stats")}
              >
                <.icon name="hero-chart-bar" class="w-3 h-3" />
              </.link>
              <button
                phx-click="edit_service"
                phx-value-id={service.id}
                class="btn btn-xs btn-ghost"
                id={"edit-#{service.id}"}
                title={gettext("Edit service")}
                aria-label={gettext("Edit service")}
              >
                <.icon name="hero-pencil-square" class="w-3 h-3" />
              </button>
              <button
                phx-click="view_detail"
                phx-value-id={service.id}
                class="btn btn-xs btn-ghost"
                id={"detail-#{service.id}"}
                title={gettext("View detail: stats and supervisors")}
                aria-label={gettext("View the service detail")}
              >
                <.icon name="hero-eye" class="w-3 h-3" />
              </button>
              <button
                phx-click="open_delete_modal"
                phx-value-id={service.id}
                phx-value-name={service.name}
                class="btn btn-xs btn-ghost text-error"
                id={"delete-#{service.id}"}
                title={gettext("Delete service")}
                aria-label={gettext("Delete service")}
              >
                <.icon name="hero-trash" class="w-3 h-3" />
              </button>
            </:action>
            <:empty>
              <.icon name="hero-wrench-screwdriver" class="size-10 mx-auto mb-2 opacity-40" />
              <p class="text-sm font-medium text-base-content/60">{gettext("No services yet.")}</p>
            </:empty>
          </.table>
          <.admin_pagination
            id="services-pagination"
            page={@page}
            per_page={@per_page}
            total={@total_count}
            total_pages={@total_pages}
          />
        </div>
      </div>
    </Layouts.dashboard>
    """
  end

  ## Components ---------------------------------------------------------------

  defp stat_for(stats, service_id, key) do
    case Map.get(stats, service_id) do
      nil -> 0
      stat -> Map.get(stat, key) || 0
    end
  end
end
