defmodule TokengateWeb.StatsExportController do
  @moduledoc """
  CSV export endpoint for stats data.

  Accepts query params:
    * `type`   — `models`, `groups`, `providers`, `services`, `users`, `agents`,
      `errors`, `logs`, `finops`, `router`, `overview` (Overview's dashboard
      for the period: totals, consumers, providers and requests), `model` /
      `provider` / `agent` (one detail row per entry of the screen's main
      breakdown)
    * `period` — a canonical period: `today`, `yesterday`, `week`, `30d`
      (default: `week`; any other value — an old `month`/`last_month`/`7d`
      bookmark — degrades to the default instead of 500ing)
    * `model_id` — filter by model (for the `models` and `model` types; the
      detail export carries the id of the model opened in the detail)
    * `group_id`  — filter by group (for groups type only)
    * `provider_id` — the provider detail export (`type=provider`); also the
      provider filter of the `models` export (invalid values just don't filter)
    * `agent_key` — the agent detail export (`type=agent`)
    * `view`     — `use_cases` (default) or `models` (for router type only);
      for the `models` type, `model_provider` selects the flat Model ×
      Provider cut
    * `sort` / `direction` — optional ordering of the exported rows, with the
      same field vocabulary the tables use (`requests`, `cost`, `tokens_in`,
      `latency`, …); direction is `desc` unless `asc`. The DB-cursor exports
      (logs/errors) keep their chronological order — they are never buffered
      in memory just to be sorted.

  An UNKNOWN `type` is a `400` with
  `{"error" => "tipo de exportación desconocido"}`, never a silent models CSV:
  a download that says `models` in the filename and in the columns is a wrong
  answer, not a fallback. An omitted (or empty) `type` still defaults to
  `models` — that default was the documented behaviour, not an accident.

  The filename carries the window and the day
  (`estadisticas_proveedores_<period>_<date>.csv`), so two exports of
  different periods no longer overwrite each other in the browser.

  ## Streaming

  The response is written with `send_chunked/2` as the rows are produced:

    * the log/error exports are walked in keyset batches
      (`Tokengate.Logs.ExportBatches`, built on `Logs.stream_logs_for_export/1`)
      — ONE shape of query with the member/group/provider identity resolved by
      joins, so a 30d window no longer materializes up to 50k rows (plus every
      preloaded association) in memory, and NO transaction or pool connection
      is held while the client receives the file;
    * the aggregate exports (models, groups, providers, services) are already
      one row per dimension, so they are chunked from the list the rollup
      returns — computed lazily, after the header is already on the wire.

  There is no row cap: a cap made the file LOOK complete while it silently
  dropped the tail. The window (`period`) is the bound, and each batch query
  carries an explicit budget (ten minutes) so a long window is not aborted
  mid-file by the default DBConnection timeout.

  Returns a CSV file download with `Content-Disposition: attachment`.
  """

  use TokengateWeb, :controller
  import Ecto.Query
  require Logger

  alias Tokengate.Accounts
  alias Tokengate.Accounts.ApiKey
  alias Tokengate.Logs
  alias Tokengate.Logs.ExportBatches
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Periods
  alias Tokengate.Repo
  alias Tokengate.SmartRouter.Analytics
  alias TokengateWeb.StatsHelpers
  alias TokengateWeb.StatsLive.Agents, as: AgentsStats
  alias TokengateWeb.TimezoneHelper

  # Rows per keyset batch query, and lines per socket chunk.
  @chunk_rows 500

  # The Overview CSV mirrors the screen's requests card: the cost ranking
  # looks at the newest 500 requests of the period and lists the top 10, and
  # the failed list is the newest 20 errors (`StatsLive.Index` and
  # `ActivityRequests` render exactly these windows).
  @overview_requests_limit 500
  @overview_failed_limit 20
  @overview_requests_shown 10

  # One header for the whole Overview CSV: every part travels in the same
  # file tagged by `seccion`, and a column that a part does not use stays
  # empty. Plain names, the same vocabulary of the other exports.
  @overview_columns ~w(seccion concepto nombre valor usuarios servicios requests
    tokens costo_usd anterior cambio_pct usuarios_pct servicios_pct
    tasa_error_pct latencia_ms fallbacks aperturas_breaker estado codigo_estado
    cuando modelo proveedor)a
  @overview_header Enum.map(@overview_columns, &Atom.to_string/1)

  # Explicit budget for one batch query of an export. The default 15s
  # DBConnection timeout aborts a long window halfway through the file; there
  # is no transaction left to hold open between batches.
  @export_timeout_ms 600_000

  # Query-param vocabulary for `sort`: the SAME names the tables expose as
  # sortable columns, mapped to the key each row map carries. A field that is
  # not here (or missing from a row) leaves the exported order untouched —
  # never a `String.to_atom/1` on user input.
  @sort_fields %{
    "requests" => :request_count,
    "request_count" => :request_count,
    "cost" => :cost_usd,
    "cost_usd" => :cost_usd,
    "share" => :share,
    "tokens_in" => :prompt_tokens,
    "prompt_tokens" => :prompt_tokens,
    "tokens_out" => :completion_tokens,
    "completion_tokens" => :completion_tokens,
    "tokens_total" => :total_tokens,
    "total_tokens" => :total_tokens,
    "tps" => :avg_tps,
    "avg_tps" => :avg_tps,
    "errors" => :error_count,
    "error_count" => :error_count,
    "failures" => :error_rate,
    "error_rate" => :error_rate,
    "latency" => :avg_latency_ms,
    "avg_latency_ms" => :avg_latency_ms,
    "p95" => :p95_latency_ms,
    "p95_latency_ms" => :p95_latency_ms,
    "ttft" => :avg_ttft_ms,
    "avg_ttft_ms" => :avg_ttft_ms,
    "score" => :score
  }

  def export(conn, params) do
    user = conn.assigns[:current_user]
    timezone = (user && user.timezone) || "Etc/UTC"

    period = parse_period(params["period"])
    %{from: from, to: to} = Periods.period_bounds(period, timezone)
    opts = [from: from, to: to]

    type = params["type"] || "models"

    # `?type=` (blank) is an omitted type, not a typo: the default is `models`.
    type = if type == "", do: "models", else: type

    case build_csv(user, type, params, opts, timezone, period) do
      {:ok, {filename, header, source}} ->
        stream_csv(conn, filename, header, source)

      {:error, :forbidden} ->
        json_error(conn, 403, "no autorizado")

      {:error, :unknown_type} ->
        json_error(conn, 400, "tipo de exportación desconocido")

      {:error, :missing_param} ->
        json_error(
          conn,
          400,
          "export de detalle requiere el id (?model_id=|provider_id|agent_key)"
        )
    end
  end

  defp json_error(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{"error" => message}))
  end

  ## Chunked CSV writer -----------------------------------------------------

  # Each export is `{:ok, {filename, header_cells, source}}` where source is
  # either a keyset batch walk over the log window (`{:batches, filters,
  # row_fun}`) or an in-memory list already bounded by its dimension
  # (`{:mem, rows_or_closure, row_fun}`). `row_fun` takes `(row, api_key_labels)`
  # and returns the CSV cells for that row.
  defp stream_csv(conn, filename, header, source) do
    conn =
      conn
      |> put_resp_content_type("text/csv", "utf-8")
      |> put_resp_header("content-disposition", "attachment; filename=\"#{filename}\"")
      |> send_chunked(200)

    conn = chunk_line(conn, header)

    case source do
      {:batches, filters, row_fun} ->
        write_batches(conn, filters, row_fun)

      {:mem, source, row_fun} ->
        case materialize(source) do
          {:ok, rows} ->
            write_rows(conn, rows, row_fun)

          {:error, message} ->
            # The status and the header are already on the wire, so this cannot
            # become an error page: it goes out as a CSV comment on the last
            # line. A file that says it is incomplete beats one that pretends to
            # be whole.
            Logger.error("stats export failed before writing rows: #{message}")
            chunk_line(conn, ["# export incompleto: " <> message])
        end
    end
  end

  # The log/error exports walk the window batch by batch, OUTSIDE any
  # transaction: every batch is a short `Repo.all/2`, so the pool connection is
  # back in the pool while the client receives the file and no snapshot stays
  # open for the whole download. `Tokengate.Logs.ExportBatches` builds each
  # batch from the SAME query the single cursor used, with the keyset cursor
  # `Logs.maybe_before/2` already provides — rows and their order are
  # unchanged.
  defp write_batches(conn, filters, row_fun) do
    try do
      {conn, _labels} =
        filters
        |> ExportBatches.batches(batch_rows: @chunk_rows, timeout: @export_timeout_ms)
        |> Enum.reduce_while({conn, %{}}, fn batch, {conn, labels} ->
          case write_batch(conn, batch, row_fun, labels) do
            {:ok, conn, labels} -> {:cont, {conn, labels}}
            {:error, conn, labels} -> {:halt, {conn, labels}}
          end
        end)

      conn
    rescue
      error ->
        # The status and the first rows are already on the wire: the file is
        # truncated and there is no way to turn it into an error page. Log it
        # loudly — a half CSV that nobody notices is the old silent truncation
        # in a new dress.
        Logger.error("stats export failed mid-stream: #{inspect(error)}")
        conn
    catch
      kind, reason ->
        Logger.error("stats export failed mid-stream: #{inspect({kind, reason})}")
        conn
    end
  end

  # A source is either the rows themselves or a closure that produces them.
  # Closures are what lets the heavy reads start AFTER the response is open.
  defp materialize(rows) when is_list(rows), do: {:ok, rows}

  defp materialize(fun) when is_function(fun, 0) do
    {:ok, fun.()}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp write_rows(conn, rows, row_fun) do
    {conn, _labels} =
      rows
      |> Stream.chunk_every(@chunk_rows)
      |> Enum.reduce_while({conn, %{}}, fn batch, {conn, labels} ->
        case write_batch(conn, batch, row_fun, labels) do
          {:ok, conn, labels} -> {:cont, {conn, labels}}
          {:error, conn, labels} -> {:halt, {conn, labels}}
        end
      end)

    conn
  end

  # One chunk per batch: the cells of the batch joined by newlines, with the
  # api_key labels cache carried from batch to batch.
  defp write_batch(conn, batch, row_fun, labels) do
    labels = merge_api_key_labels(batch, labels)

    chunk =
      batch
      |> Enum.map(fn row -> row_fun.(row, labels) end)
      |> Enum.map_join("\n", &Enum.join(&1, ","))

    case Plug.Conn.chunk(conn, chunk <> "\n") do
      {:ok, conn} -> {:ok, conn, labels}
      {:error, _reason} -> {:error, conn, labels}
    end
  end

  defp chunk_line(conn, cells) do
    case Plug.Conn.chunk(conn, Enum.join(cells, ",") <> "\n") do
      {:ok, conn} -> conn
      {:error, _reason} -> conn
    end
  end

  # The `api_key` column names the key that authenticated the request: the live
  # key's label when `api_key_id` is set, and the historical prefix when the log
  # predates the id column. ONE query per batch of new ids — never one per row,
  # and the cache survives the cursor's batches.
  defp merge_api_key_labels(rows, labels) do
    ids =
      rows
      |> Enum.map(&Map.get(&1, :api_key_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.reject(&Map.has_key?(labels, &1))

    case ids do
      [] -> labels
      ids -> Map.merge(labels, api_key_labels_by_id(ids))
    end
  end

  defp api_key_labels_by_id(ids) do
    Repo.all(from ak in ApiKey, where: ak.id in ^ids, select: {ak.id, ak.label, ak.key_prefix})
    |> Map.new(fn {id, label, prefix} -> {id, label || prefix || id} end)
  end

  defp csv_api_key(%{api_key_id: id} = row, key_labels) do
    label = id && Map.get(key_labels, id)
    csv_escape(label || Map.get(row, :api_key_prefix))
  end

  defp csv_api_key(row, _key_labels), do: csv_escape(Map.get(row, :api_key_prefix))

  defp build_csv(user, "groups", params, opts, timezone, period) do
    group_id = params["group_id"]

    cond do
      group_id && not group_export_allowed?(user, group_id) ->
        {:error, :forbidden}

      is_nil(group_id) && not org_reader?(user) ->
        # Sin `group_id` el export es la tabla completa
        # (`StatsQueries.breakdown_by_group/1`), que agrega org-wide sin filtrar por
        # `member_ids` — la MISMA razón por la que el hub no le pinta el
        # desglose de perfiles a un no-admin.
        {:error, :forbidden}

      true ->
        {:ok, build_groups_csv(user, group_id, timezone, opts, period, params)}
    end
  end

  # La tabla de proveedores es la única sección admin-only del hub (la ruta vive
  # en la live_session :admin) y su ranking NO admite scoping por miembro —
  # `Rollup.provider_ranking/2` agrega por proveedor sin filtrar por
  # `member_ids`. Un manager exportaría, entonces, el tráfico de la
  # organización entera; el mismo criterio que el drill-down de perfiles de límites: si no
  # eres admin, no baja.
  defp build_csv(user, "providers", params, opts, timezone, period) do
    if org_reader?(user) do
      {:ok, build_providers_csv(opts, timezone, period, params)}
    else
      {:error, :forbidden}
    end
  end

  defp build_csv(user, "errors", params, opts, timezone, period) do
    {:ok, build_errors_csv(user, params, opts, timezone, period)}
  end

  # La tabla de servicios es admin-only en el hub (la ruta vive en la
  # live_session :admin) y su agregado (`Rollup.breakdown_by_service/1`)
  # rankea por servicio sin filtrar por `member_ids`: un manager exportaría
  # el tráfico de servicios de la organización entera. Mismo criterio que el
  # ranking de proveedores: si no eres admin, no baja.
  defp build_csv(user, "services", params, opts, timezone, period) do
    if org_reader?(user) do
      {:ok, build_services_csv(opts, timezone, period, params)}
    else
      {:error, :forbidden}
    end
  end

  # La tabla de usuarios es admin-only en el hub (live_session :admin) y
  # `StatsQueries.breakdown_by_user/1` agrega org-wide sin filtrar por
  # `member_ids`: si no eres admin, no baja.
  defp build_csv(user, "users", params, opts, timezone, period) do
    if org_reader?(user) do
      {:ok, build_users_csv(opts, timezone, period, params)}
    else
      {:error, :forbidden}
    end
  end

  defp build_csv(user, "agents", params, opts, timezone, period) do
    {:ok, build_agents_csv(user, opts, timezone, period, params)}
  end

  defp build_csv(user, "logs", params, opts, timezone, period) do
    {:ok, build_logs_csv(user, params, opts, timezone, period)}
  end

  # FinOps: la economía por sujeto (usuario/servicio) del período. El agregado
  # es org-wide (`Rollup.finops_subject_scatter/1`), así que sólo admin.
  defp build_csv(user, "finops", params, opts, timezone, period) do
    if org_reader?(user) do
      {:ok, build_finops_csv(finops_filter_opts(params, opts), timezone, period, params)}
    else
      {:error, :forbidden}
    end
  end

  # Router: el desglose de `SmartRouter.Analytics` sobre la misma ventana. Es
  # org-wide (no conoce scoping por miembro), así que sólo admin.
  defp build_csv(user, "router", params, opts, timezone, period) do
    if org_reader?(user) do
      {:ok, build_router_csv(params, opts, timezone, period)}
    else
      {:error, :forbidden}
    end
  end

  defp build_csv(user, "models", params, opts, timezone, period) do
    {:ok, build_models_csv(user, params["model_id"], timezone, opts, period, params)}
  end

  # Overview: lo que la pantalla muestra para el periodo. Los totales y su
  # reparto salen del MISMO paquete que pinta la banda (`Activity.period/1`),
  # los consumidores de las MISMAS cuatro llamadas de `Activity.consumers/2`
  # que llenan las pestañas, los proveedores de las filas del paquete y la
  # tabla de requests de la MISMA consulta de `Logs.list_logs/1` que usa la
  # pantalla. Va todo en un solo CSV con una columna `seccion`.
  defp build_csv(user, "overview", params, opts, timezone, period) do
    opts = Keyword.put(opts, :member_ids, Accounts.scope_member_ids(user))
    {:ok, build_overview_csv(params, opts, timezone, period)}
  end

  # Detalle de un modelo: los proveedores que lo sirven (la MISMA tabla del
  # hub, `Rollup.breakdown_by_provider_for_model/2`), con el mismo scoping
  # de miembro que el export de la tabla de modelos.
  defp build_csv(user, "model", params, opts, timezone, period) do
    with {:ok, model_id} <- detail_uuid_param(params["model_id"]) do
      opts = Keyword.put(opts, :member_ids, Accounts.scope_member_ids(user))
      {:ok, build_model_detail_csv(model_id, opts, timezone, period)}
    else
      _ -> {:error, :missing_param}
    end
  end

  # Detalle de un proveedor: los modelos que sirve (`StatsQueries.breakdown_by_model/1`
  # filtrado por proveedor — la misma tabla del hub). La sección es
  # admin-only en el hub; el export no baja el resto.
  defp build_csv(user, "provider", params, opts, timezone, period) do
    if org_reader?(user) do
      with {:ok, provider_id} <- detail_uuid_param(params["provider_id"]) do
        {:ok, build_provider_detail_csv(provider_id, opts, timezone, period)}
      else
        _ -> {:error, :missing_param}
      end
    else
      {:error, :forbidden}
    end
  end

  # Detalle de un agente: los modelos que el agente usó en el período
  # (`Rollup.agent_detail/2`, la misma tabla del hub), con el mismo scope
  # de miembro que el export del ranking de agentes.
  defp build_csv(user, "agent", params, opts, timezone, period) do
    case params["agent_key"] do
      key when is_binary(key) and key != "" ->
        opts = Keyword.put(opts, :member_ids, Accounts.scope_member_ids(user))
        {:ok, build_agent_detail_csv(key, opts, timezone, period)}

      _ ->
        {:error, :missing_param}
    end
  end

  # Cualquier otro `type` (typo, bookmark viejo, param forjado) es un 400
  # explícito: el fallback silencioso a `models` devolvía un archivo que decía
  # `models` en el nombre y en las columnas — una respuesta equivocada
  # presentada como correcta.
  defp build_csv(_user, _type, _params, _opts, _timezone, _period), do: {:error, :unknown_type}

  # ---------------------------------------------------------------------
  # Cuerpos de los nuevos exports: helper coverage below the clause list
  # keeps every `build_csv/6` clause contiguous (no grouping warnings).
  # ---------------------------------------------------------------------

  # Overview: the dashboard of the period and its filters, exported as the
  # screen shows it. The totals and their split come from the SAME package the
  # band renders (`Activity.period/1`), the consumer rows from the same four
  # `Activity.consumers/2` calls that fill the tabs, the provider rows from the
  # package's period providers (error rate, average latency, fallbacks and
  # breaker opens) and the requests from the same `Logs.list_logs/1` read the
  # requests card uses. Nothing here aggregates on its own.
  # The rows are computed LAZILY: the status, the filename and the header row go
  # out before the first query runs. The Overview bundle is the heaviest read of
  # the app — building it first meant the socket said nothing for as long as it
  # took (the browser showed no download, and a gateway in front gave up first).
  defp build_overview_csv(_params, opts, timezone, period) do
    rows = fn ->
      activity = Activity.period(opts)
      consumers = overview_consumers(opts)
      requests = overview_requests(opts)

      overview_total_rows(activity) ++
        overview_consumer_rows(consumers) ++
        overview_provider_rows(activity.providers) ++
        overview_request_rows(requests)
    end

    {export_filename("estadisticas_resumen", period, timezone), @overview_header,
     {:mem, rows, &row_to_csv_overview/2}}
  end

  defp row_to_csv_overview(row, _labels) do
    Enum.map(@overview_columns, &Map.get(row, &1, ""))
  end

  # Overview totals: one row per metric of the band with its users/services
  # split and its change, plus the period error rate, average latency and
  # breaker opens.
  defp overview_total_rows(activity) do
    totals = activity.totals
    previous = activity.previous
    deltas = activity.deltas

    [
      overview_metric_row("costo", :cost_usd, totals, previous, deltas[:cost_usd]),
      overview_metric_row("tokens", :tokens, totals, previous, deltas[:tokens]),
      overview_metric_row("requests", :requests, totals, previous, deltas[:requests]),
      %{
        seccion: "totales",
        concepto: "tasa_error",
        tasa_error_pct: overview_number(totals.error_rate)
      },
      %{
        seccion: "totales",
        concepto: "latencia_promedio",
        latencia_ms: overview_ms(totals.avg_latency_ms)
      },
      %{
        seccion: "totales",
        concepto: "aperturas_breaker",
        aperturas_breaker: overview_number(overview_opens(activity.providers))
      }
    ]
  end

  defp overview_metric_row(concept, metric, totals, previous, delta) do
    {total, users, services} = overview_split(totals, metric)

    %{
      seccion: "totales",
      concepto: concept,
      valor: overview_number(total),
      usuarios: overview_number(users),
      servicios: overview_number(services),
      anterior: overview_number(overview_metric(previous, metric)),
      cambio_pct: overview_number(delta),
      usuarios_pct: overview_number(overview_share(users, total)),
      servicios_pct: overview_number(overview_share(services, total))
    }
  end

  defp overview_split(totals, metric) do
    users = overview_metric(Map.get(totals.by_subject, :user), metric)
    services = overview_metric(Map.get(totals.by_subject, :service), metric)

    {overview_metric(totals, metric), users, services}
  end

  # A subject with no traffic is a zero of its own (the band paints it 0%),
  # not a missing column: only a missing total has nothing to split.
  defp overview_metric(nil, :requests), do: 0
  defp overview_metric(nil, :tokens), do: 0
  defp overview_metric(nil, :cost_usd), do: Decimal.new(0)

  defp overview_metric(totals, :requests), do: Map.get(totals, :requests) || 0
  defp overview_metric(totals, :cost_usd), do: Map.get(totals, :cost_usd) || Decimal.new(0)

  defp overview_metric(totals, :tokens) do
    (Map.get(totals, :prompt_tokens) || 0) + (Map.get(totals, :completion_tokens) || 0)
  end

  # The share is a percentage of the metric (the band paints it as `%`), and
  # an empty total has no split to show: the cell stays empty, never a 0%.
  defp overview_share(value, total) do
    case overview_float(total) do
      total when total > 0 -> Float.round(overview_float(value) / total * 100, 1)
      _total -> nil
    end
  end

  defp overview_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp overview_float(value) when is_number(value), do: value * 1.0
  defp overview_float(_value), do: 0.0

  # The four consumer tabs of the screen, each ranking over the same window
  # and with its previous period attached (`Activity.consumers/2`). They fan
  # out with the bundle's concurrency budget.
  defp overview_consumers(opts) do
    run_parts([:users, :services, :models, :providers], &Activity.consumers(&1, opts))
  end

  defp overview_consumer_rows(consumers) do
    for dimension <- [:users, :services, :models, :providers],
        row <- Map.get(consumers, dimension, []) do
      %{
        seccion: "consumidores",
        concepto: overview_dimension(dimension),
        nombre: csv_escape(row.label || row.sublabel),
        requests: overview_number(row.requests),
        costo_usd: overview_number(row.cost_usd),
        anterior: overview_number(overview_previous_cost(row)),
        cambio_pct: overview_number(row.deltas && row.deltas[:cost_usd]),
        tasa_error_pct: overview_number(row.error_rate)
      }
    end
  end

  defp overview_previous_cost(%{previous: %{cost_usd: cost_usd}}), do: cost_usd
  defp overview_previous_cost(_row), do: nil

  defp overview_dimension(:users), do: "usuarios"
  defp overview_dimension(:services), do: "servicios"
  defp overview_dimension(:models), do: "modelos"
  defp overview_dimension(:providers), do: "proveedores"

  # The providers table of the period: error rate, average latency, rescued
  # fallbacks and the breaker opens the period's outage history counted, plus
  # the provider spend of the period (the same column the total and the
  # consumer rows already carry).
  defp overview_provider_rows(providers) do
    Enum.map(providers, fn provider ->
      %{
        seccion: "proveedores",
        concepto: "proveedor",
        nombre: csv_escape(provider.name || provider.key),
        requests: overview_number(provider.requests),
        costo_usd: overview_number(provider.cost_usd),
        tasa_error_pct: overview_number(provider.error_rate),
        latencia_ms: overview_ms(provider.avg_latency_ms),
        fallbacks: overview_number(provider.fallbacks || 0),
        aperturas_breaker: overview_number(provider_opens(provider)),
        estado: csv_escape(overview_state(provider.state))
      }
    end)
  end

  defp overview_opens(providers), do: Enum.reduce(providers, 0, &(provider_opens(&1) + &2))

  defp provider_opens(%{outages: %{opens: opens}}) when is_integer(opens), do: opens
  defp provider_opens(_provider), do: 0

  defp overview_state(:up), do: "arriba"
  defp overview_state(:degraded), do: "degradado"
  defp overview_state(:down), do: "caido"
  defp overview_state(_state), do: ""

  # The requests card: the newest window of the period, ranked by cost, and
  # the newest failed ones, with the classifier's own calls left out.
  defp overview_requests(opts) do
    filters = %{from: opts[:from], to: opts[:to]}

    run_parts(
      [
        {:cost, fn -> Logs.list_logs(Map.put(filters, :limit, @overview_requests_limit)) end},
        {:errors,
         fn ->
           Logs.list_logs(
             Map.merge(filters, %{status_class: "errors", limit: @overview_failed_limit})
           )
         end}
      ],
      fn {_key, read} -> read.() end
    )
  end

  # Runs one read per part and keeps what came back.
  #
  # A part that raises inside its task used to surface as `{:exit, reason}` and
  # blow up the `Map.new/2` that collected the results — the same crash the 30d
  # load had on the screen. Here it turned the whole CSV into a 500 in the
  # controller. The failing part is logged and left out; the rest of the file
  # still ships, and `stream_csv/4` says so in the last line.
  @doc false
  def run_parts(parts, fun, opts \\ []) do
    parts
    |> Task.async_stream(
      fn part ->
        try do
          {:ok, part, fun.(part)}
        catch
          kind, reason -> {:part_failed, part, kind, reason}
        end
      end,
      max_concurrency: Keyword.get(opts, :max_concurrency, 3),
      timeout: :infinity,
      on_timeout: :kill_task
    )
    |> Enum.reduce(%{}, fn
      {:ok, {:ok, part, value}}, acc ->
        Map.put(acc, part_key(part), value)

      {:ok, {:part_failed, part, kind, reason}}, acc ->
        Logger.error(
          "stats export: part #{inspect(part_key(part))} failed (#{kind}): #{inspect(reason)}"
        )

        acc

      {:exit, reason}, acc ->
        Logger.error("stats export: a part exited: #{inspect(reason)}")
        acc
    end)
  end

  # A part is either its own key (`:users`) or `{key, work}`, for the reads whose
  # argument is a closure the key does not carry (`{:cost, fn -> ... end}`). The
  # map is always keyed by the KEY: keying it by the tuple silently produced a
  # map that `overview_request_rows/1` could not read.
  defp part_key({key, _work}), do: key
  defp part_key(part), do: part

  defp overview_request_rows(%{cost: cost_rows, errors: error_rows}) do
    cost =
      cost_rows
      |> served_requests()
      |> Enum.sort(&overview_expensive?/2)
      |> Enum.take(@overview_requests_shown)

    errors = error_rows |> served_requests() |> Enum.take(@overview_failed_limit)

    Enum.map(cost, &overview_request_row(&1, "mas_caro")) ++
      Enum.map(errors, &overview_request_row(&1, "con_error"))
  end

  defp overview_expensive?(left, right) do
    Decimal.compare(overview_cost(left), overview_cost(right)) != :lt
  end

  defp overview_cost(log), do: log.provider_cost_usd || Decimal.new(0)

  defp served_requests(rows), do: Enum.reject(rows, &(&1.request_type == "router_decision"))

  defp overview_request_row(log, concept) do
    %{
      seccion: "requests",
      concepto: concept,
      nombre: csv_escape(overview_subject(log)),
      cuando: csv_escape(overview_when(log.inserted_at)),
      modelo: csv_escape(log.model_requested || log.model_responded),
      proveedor: csv_escape(log.provider && log.provider.name),
      codigo_estado: overview_number(log.status_code),
      latencia_ms: overview_ms(log.latency_ms),
      costo_usd: overview_number(log.provider_cost_usd)
    }
  end

  defp overview_subject(%{service: %{name: name}}) when is_binary(name), do: "servicio " <> name

  defp overview_subject(%{group_member: %{user: %{email: email}}}) when is_binary(email),
    do: email

  defp overview_subject(_log), do: ""

  defp overview_when(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
  defp overview_when(%NaiveDateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")
  defp overview_when(_at), do: ""

  defp overview_number(nil), do: ""
  defp overview_number(%Decimal{} = value), do: Decimal.to_string(value)
  defp overview_number(value) when is_integer(value), do: Integer.to_string(value)
  defp overview_number(value) when is_float(value), do: Float.to_string(Float.round(value, 2))

  defp overview_ms(nil), do: ""
  defp overview_ms(value) when is_number(value), do: Integer.to_string(round(value))

  defp build_model_detail_csv(model_id, opts, timezone, period) do
    rows =
      Rollup.breakdown_by_provider_for_model(model_id, opts)
      |> StatsHelpers.with_total_tokens()

    header =
      ~w(proveedor modelo_desplegado requests costo_usd tokens_in tokens_out latencia_ms errores) ++
        ~w(tokens_total tokens_pagados tokens_gratis tokens_sin_precio)

    {export_filename("estadisticas_modelo", period, timezone), header,
     {:mem, rows, &row_to_csv_model_detail/2}}
  end

  defp row_to_csv_model_detail(row, _labels) do
    # La misma definición de tokens que el export de la tabla de modelos:
    # total (in+out+cache writes), pagados, gratis y sin precio, cuadrando
    # los cubos con `model_token_breakdown/1` — la MISMA aritmética del spine.
    breakdown = StatsHelpers.model_token_breakdown(row)

    [
      csv_escape(Map.get(row, :provider_name) || "—"),
      csv_escape(Map.get(row, :provider_model) || ""),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      csv_ms(Map.get(row, :avg_latency_ms)),
      csv_percent(Map.get(row, :error_rate)),
      breakdown.total,
      breakdown.paid,
      breakdown.free,
      breakdown.unpriced
    ]
  end

  defp build_provider_detail_csv(provider_id, opts, timezone, period) do
    rows = StatsQueries.breakdown_by_model(nil, Keyword.put(opts, :provider_id, provider_id))

    header = ~w(modelo requests costo_usd tokens_in tokens_out tps)

    {export_filename("estadisticas_proveedor", period, timezone), header,
     {:mem, rows, &row_to_csv_provider_detail/2}}
  end

  defp row_to_csv_provider_detail(row, _labels) do
    [
      csv_escape(Map.get(row, :model_name) || "—"),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      tps_to_csv(Map.get(row, :avg_tps))
    ]
  end

  defp build_agent_detail_csv(agent_key, opts, timezone, period) do
    rows =
      case Rollup.agent_detail(agent_key, opts) do
        %{models: rows} -> rows
        _ -> []
      end

    header = ~w(modelo requests costo_usd tokens_in tokens_out errores)

    {export_filename("estadisticas_agente", period, timezone), header,
     {:mem, rows, &row_to_csv_agent_detail/2}}
  end

  defp row_to_csv_agent_detail(row, _labels) do
    [
      csv_escape(Map.get(row, :model_name) || "—"),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      Map.get(row, :error_count, 0)
    ]
  end

  # Los detalles exportan SIEMPRE con el id en la URL: sin él no hay
  # pantalla que reflejar, y un CSV silencioso de otra cosa sería
  # información equivocada.
  defp detail_uuid_param(nil), do: :error

  defp detail_uuid_param(value) when is_binary(value), do: Ecto.UUID.cast(value)
  defp detail_uuid_param(_), do: :error

  # The FinOps page filters travel in the CSV link; the aggregate honours the
  # same four scopes the page uses.
  defp finops_filter_opts(params, opts) do
    params
    |> Map.take(~w(model_id provider_id user_id service_id))
    |> Enum.reduce(opts, fn {key, value}, opts ->
      case Ecto.UUID.cast(value) do
        {:ok, id} -> Keyword.put(opts, String.to_existing_atom(key), id)
        :error -> opts
      end
    end)
  end

  # A group drill-down exposes every member's email and consumption, so only
  # org-wide readers may export it (admins y operadores de solo lectura: la
  # página /stats/profiles les muestra lo mismo, exportarlo no agrega acceso).
  defp group_export_allowed?(user, _group_id), do: Accounts.org_reader?(user)

  # El export sigue el MISMO alcance que la pantalla de /stats que lo alimenta:
  # si el CSV dijera menos que la página (o más), uno de los dos miente.
  defp org_reader?(user), do: Accounts.org_reader?(user)

  ## Providers CSV ---------------------------------------------------------

  # Mismo desglose que la tabla de proveedores: una fila por proveedor con su
  # tier/score y su información básica del período. Sale del MISMO agregado que
  # pinta la tabla (`Rollup.provider_ranking/2`), así el CSV y la pantalla no
  # pueden decir cosas distintas — igual que el detalle de un proveedor.
  # The read is lazy: the closure runs after the status, the filename and the
  # header row are already on the wire.
  defp build_providers_csv(opts, timezone, period, params) do
    rows = fn ->
      Rollup.provider_ranking(nil, opts)
      |> StatsHelpers.with_total_tokens()
      |> maybe_sort(params)
    end

    header =
      ~w(proveedor tier score requests fallos latencia_ms p95_ms ttft_ms tokens_in tokens_out tokens_cache_read tokens_total)

    {export_filename("estadisticas_proveedores", period, timezone), header,
     {:mem, rows, &row_to_csv_provider/2}}
  end

  defp row_to_csv_provider(row, _labels) do
    [
      csv_escape(row.provider_name),
      csv_escape(Map.get(row, :tier, "—")),
      csv_score(Map.get(row, :score)),
      row.request_count,
      csv_percent(Map.get(row, :error_rate)),
      csv_ms(Map.get(row, :avg_latency_ms)),
      csv_ms(Map.get(row, :p95_latency_ms)),
      csv_ms(Map.get(row, :avg_ttft_ms)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      Map.get(row, :cache_read_tokens, 0),
      Map.get(row, :total_tokens, 0)
    ]
  end

  # Menos de 10 requests no tiene tier ni score (misma regla que la tabla):
  # se exporta vacío, no un cero que se leería como "pésimo".
  defp csv_score(nil), do: ""
  defp csv_score(score), do: to_string(score)

  defp csv_percent(nil), do: ""
  defp csv_percent(rate), do: Float.to_string(Float.round(rate * 100, 1))

  defp csv_ms(nil), do: ""
  defp csv_ms(ms), do: to_string(round(ms))

  ## Services CSV ---------------------------------------------------------

  # Una fila por servicio, del MISMO agregado que pinta la tabla del hub
  # (`Rollup.breakdown_by_service/1`): el CSV y la pantalla no pueden decir
  # cosas distintas — igual que proveedores.
  defp build_services_csv(opts, timezone, period, params) do
    rows = fn ->
      Rollup.breakdown_by_service(opts)
      |> StatsHelpers.with_total_tokens()
      |> maybe_sort(params)
    end

    header = ~w(servicio requests costo tokens_in tokens_out tps latencia_ms tokens_total)

    {export_filename("estadisticas_servicios", period, timezone), header,
     {:mem, rows, &row_to_csv_service/2}}
  end

  defp row_to_csv_service(row, _labels) do
    [
      csv_escape(row.service_name),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      tps_to_csv(Map.get(row, :avg_tps)),
      latency_to_csv(Map.get(row, :avg_latency_ms)),
      Map.get(row, :total_tokens, 0)
    ]
  end

  # Sin muestras de latencia la celda va vacía, no un 0 que se leería como
  # "instantáneo" (misma regla que el score de proveedores).
  defp latency_to_csv(nil), do: ""
  defp latency_to_csv(%Decimal{} = d), do: d |> Decimal.round(0) |> Decimal.to_string()

  defp latency_to_csv(n) when is_float(n),
    do: n |> Float.round(0) |> trunc() |> Integer.to_string()

  defp latency_to_csv(n) when is_integer(n), do: Integer.to_string(n)

  ## Users CSV ------------------------------------------------------------

  defp build_users_csv(opts, timezone, period, params) do
    rows = fn ->
      StatsQueries.breakdown_by_user(opts)
      |> StatsHelpers.with_total_tokens()
      |> maybe_sort(params)
    end

    header = ~w(usuario nombre perfiles requests costo tokens_in tokens_out tps tokens_total)

    {export_filename("estadisticas_usuarios", period, timezone), header,
     {:mem, rows, &row_to_csv_user/2}}
  end

  defp row_to_csv_user(row, _labels) do
    groups =
      row
      |> Map.get(:groups, [])
      |> Enum.map_join("; ", & &1.name)

    [
      csv_escape(row.user_email),
      csv_escape(Map.get(row, :user_name) || ""),
      csv_escape(groups),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      tps_to_csv(Map.get(row, :avg_tps)),
      Map.get(row, :total_tokens, 0)
    ]
  end

  ## Agents CSV -----------------------------------------------------------

  defp build_agents_csv(user, opts, timezone, period, params) do
    rows = fn ->
      opts
      |> Keyword.put(:member_ids, Accounts.scope_member_ids(user))
      |> AgentsStats.build_ranking()
      |> StatsHelpers.with_total_tokens()
      |> maybe_sort(params)
    end

    header =
      ~w(agente familia requests costo share_pct tokens_in tokens_out latencia_ms errores error_pct tokens_total)

    {export_filename("estadisticas_agentes", period, timezone), header,
     {:mem, rows, &row_to_csv_agent/2}}
  end

  defp row_to_csv_agent(row, _labels) do
    [
      csv_escape(row.label),
      csv_escape(row.family),
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      csv_percent(Map.get(row, :share)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      csv_ms(Map.get(row, :avg_latency_ms)),
      Map.get(row, :error_count, 0),
      csv_percent(Map.get(row, :error_rate)),
      Map.get(row, :total_tokens, 0)
    ]
  end

  ## Models CSV ------------------------------------------------------------

  defp build_models_csv(user, model_id, timezone, opts, period, params) do
    # Scoping: non-admin users only export consumption of their own scope
    # (managed groups for managers, own memberships for regular users). Resolved
    # inside the closure so it does not delay the first byte either.
    scoped_opts = fn -> Keyword.put(opts, :member_ids, Accounts.scope_member_ids(user)) end

    # `provider_id` viaja por la query (el filtro de proveedor de
    # `/stats/models`); un valor forjado o inválido simplemente no filtra.
    provider_id = csv_provider_id(params)

    {rows, row_fun, header, suffix} =
      cond do
        model_id ->
          # Drill-down: per-provider breakdown for this model
          rows = fn ->
            model_id
            |> Rollup.breakdown_by_provider_for_model(scoped_opts.())
            |> StatsHelpers.with_total_tokens()
            |> maybe_sort(params)
          end

          {rows, &model_row_to_csv/2,
           ~w(proveedor_modelo requests costo tokens_in tokens_out tps tokens_total pagadas gratis sin_precio) ++
             ~w(tokens_pagados tokens_gratis tokens_sin_precio), "_modelo"}

        params["view"] == "model_provider" ->
          # Corte plano Model × Provider (el mismo `group_by` que pinta la
          # vista de proveedor de `/stats/models`).
          rows = fn ->
            opts = scoped_opts.() |> Keyword.put(:group_by, :model_provider)

            StatsQueries.breakdown_by_model(nil, opts)
            |> StatsHelpers.filter_models_by_provider(provider_id)
            |> StatsHelpers.with_total_tokens()
            |> maybe_sort(params)
          end

          {rows, &model_provider_row_to_csv/2,
           ~w(modelo proveedor requests costo tokens_in tokens_out tps tokens_total pagadas gratis sin_precio) ++
             ~w(tokens_pagados tokens_gratis tokens_sin_precio), ""}

        true ->
          # Full table: all models, with the per-provider summary attached so
          # the CSV can fill the `proveedores` column the screen renders.
          rows = fn ->
            scoped_opts = scoped_opts.()

            if provider_id do
              {_models, model_provider_rows} =
                StatsQueries.breakdown_by_model_and_providers(nil, scoped_opts)

              model_provider_rows
              |> StatsHelpers.filter_models_by_provider(provider_id)
              |> StatsQueries.aggregate_models_from_provider_rows()
            else
              StatsQueries.breakdown_by_model(
                nil,
                Keyword.put(scoped_opts, :include_providers, true)
              )
            end
            |> StatsHelpers.with_total_tokens()
            |> maybe_sort(params)
          end

          {rows, &model_row_providers_to_csv/2,
           ~w(modelo requests costo tokens_in tokens_out tps tokens_total pagadas gratis sin_precio) ++
             ~w(proveedores tokens_pagados tokens_gratis tokens_sin_precio), ""}
      end

    {export_filename("estadisticas_models", period, timezone, suffix), header,
     {:mem, rows, row_fun}}
  end

  ## Groups CSV ------------------------------------------------------------

  defp build_groups_csv(user, group_id, timezone, opts, period, params) do
    rows = fn ->
      group_rows =
        if group_id do
          # Drill-down: members of this group. Same reader as the screen
          # (`/stats/profiles/:group_id`): the profile is translated to its LIVE
          # memberships and the hybrid reader answers the closed hours from the
          # rollup (the raw full-window aggregate was ~3x the screen's read).
          member_ids = Accounts.list_member_ids_for_group(group_id)
          StatsQueries.breakdown_by_member(nil, Keyword.put(opts, :member_ids, member_ids))
        else
          # Full table: all groups the user can see
          load_group_breakdown(user, opts)
        end

      group_rows |> StatsHelpers.with_total_tokens() |> maybe_sort(params)
    end

    header =
      if group_id do
        ~w(usuario perfil requests costo tokens_in tokens_out tps tokens_total)
      else
        ~w(perfil requests costo tokens_in tokens_out tps tokens_total)
      end

    suffix = if group_id, do: "_perfil_limites", else: ""

    {export_filename("estadisticas_perfiles", period, timezone, suffix), header,
     {:mem, rows, &row_to_csv_group/2}}
  end

  ## FinOps CSV ------------------------------------------------------------

  # Una fila por SUJETO activo del período (usuario o servicio) con su economía
  # unitaria: costo por request, cache hit, gasto desperdiciado en errores y el
  # sobrecosto de thinking/topups. Sale del MISMO agregado que la pestaña
  # FinOps (`Rollup.finops_subject_scatter/1`), así el archivo y la pantalla no
  # pueden contar dos historias.
  defp build_finops_csv(opts, timezone, period, params) do
    rows = fn -> Rollup.finops_subject_scatter(opts) |> maybe_sort(params) end

    header =
      ~w(tipo sujeto requests costo_usd cost_per_req tokens_in tokens_out cache_pct errores error_waste_usd thinking_cost_usd topup_cost_usd)

    {export_filename("estadisticas_finops", period, timezone), header,
     {:mem, rows, &row_to_csv_finops/2}}
  end

  defp row_to_csv_finops(row, _labels) do
    request_count = Map.get(row, :request_count, 0)

    [
      csv_escape(row.subject_type),
      csv_escape(Map.get(row, :label)),
      request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      unit_cost_csv(Map.get(row, :cost_usd), request_count),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      csv_pct(cache_hit_pct(row)),
      Map.get(row, :error_count, 0),
      decimal_to_csv(Map.get(row, :error_cost_usd)),
      decimal_to_csv(Map.get(row, :think_cost_usd)),
      decimal_to_csv(Map.get(row, :topup_cost_usd))
    ]
  end

  # Costo por request a la resolución del dinero (6 decimales, la misma de
  # `provider_cost_usd`). Sin requests no hay unidad que dividir: celda vacía,
  # no un 0 que se leería como "gratis".
  defp unit_cost_csv(_cost, count) when count in [0, nil], do: ""

  defp unit_cost_csv(%Decimal{} = cost, count) do
    cost
    |> Decimal.div(Decimal.new(count))
    |> Decimal.round(6)
    |> Decimal.to_string(:normal)
  end

  defp unit_cost_csv(cost, count) when is_number(cost),
    do: unit_cost_csv(Decimal.from_float(cost * 1.0), count)

  defp unit_cost_csv(_cost, _count), do: ""

  defp cache_hit_pct(%{prompt_tokens: prompt, cache_read_tokens: hit})
       when is_integer(prompt) and prompt > 0 and is_integer(hit) and hit >= 0 do
    hit / prompt * 100
  end

  defp cache_hit_pct(_row), do: nil

  # Porcentaje YA en escala 0..100 (las columnas de `SmartRouter.Analytics` y el
  # cache hit de FinOps vienen así: `percent/2` multiplica por 100). `nil` es
  # «no hay denominador», y se exporta vacío — no un 0 falso.
  defp csv_pct(nil), do: ""
  defp csv_pct(%Decimal{} = d), do: d |> Decimal.round(2) |> Decimal.to_string(:normal)
  defp csv_pct(n) when is_float(n), do: Float.to_string(Float.round(n, 2))
  defp csv_pct(n) when is_integer(n), do: Integer.to_string(n)
  defp csv_pct(_), do: ""

  # Número suelto (throughput, tokens/request, ms de decisión): sin redondear a
  # entero, que en `tokens/seg` borraría la diferencia entre 3 y 3.9.
  defp csv_number(nil), do: ""
  defp csv_number(%Decimal{} = d), do: Decimal.to_string(d)
  defp csv_number(n) when is_float(n), do: Float.to_string(Float.round(n, 2))
  defp csv_number(n) when is_integer(n), do: Integer.to_string(n)
  defp csv_number(_), do: ""

  ## Router CSV ------------------------------------------------------------

  # `SmartRouter.Analytics` sobre la MISMA ventana del selector: el desglose por
  # caso de uso × effort tier (`use_case_breakdown/1`) o el rendimiento por
  # modelo (`model_performance/1`). Ambos son org-wide — de ahí el admin-only.
  defp build_router_csv(params, opts, timezone, period) do
    case router_view(params["view"]) do
      :models -> router_models_csv(opts, timezone, period)
      :use_cases -> router_use_cases_csv(opts, timezone, period)
    end
  end

  defp router_view(view) when view in ["models", "model_perf", "modelos"], do: :models
  defp router_view(_), do: :use_cases

  defp router_use_cases_csv(opts, timezone, period) do
    rows = fn -> Analytics.use_case_breakdown(opts) end

    header =
      ~w(caso_uso effort_tier requests share_pct costo_usd costo_decision_usd baseline_usd ahorro_usd ahorro_pct cache_pct error_pct fallback_pct escalation_pct prompt_tokens completion_tokens decision_ms)

    {export_filename("estadisticas_router", period, timezone), header,
     {:mem, rows, &row_to_csv_router_use_case/2}}
  end

  defp row_to_csv_router_use_case(row, _labels) do
    [
      csv_escape(Map.get(row, :use_case_key)),
      csv_escape(Map.get(row, :effort_tier)),
      Map.get(row, :request_count, 0),
      csv_pct(Map.get(row, :share_pct)),
      decimal_to_csv(Map.get(row, :total_cost_usd)),
      decimal_to_csv(Map.get(row, :decision_cost_usd)),
      decimal_to_csv(Map.get(row, :baseline_cost_usd)),
      decimal_to_csv(Map.get(row, :net_savings_usd)),
      csv_pct(Map.get(row, :savings_pct)),
      csv_pct(Map.get(row, :cache_read_pct)),
      csv_pct(Map.get(row, :error_rate_pct)),
      csv_pct(Map.get(row, :fallback_rate_pct)),
      csv_pct(Map.get(row, :escalation_pct)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      csv_number(Map.get(row, :avg_decision_ms))
    ]
  end

  defp router_models_csv(opts, timezone, period) do
    rows = fn -> Analytics.model_performance(opts) end

    header =
      ~w(modelo requests costo_usd decision_usd ahorro_usd tokens_por_segundo ttft_p50_ms ttft_p95_ms latencia_p50_ms latencia_p95_ms tokens_por_request cache_pct error_pct fallback_pct)

    {export_filename("estadisticas_router", period, timezone, "_modelos"), header,
     {:mem, rows, &row_to_csv_router_model/2}}
  end

  defp row_to_csv_router_model(row, _labels) do
    [
      csv_escape(Map.get(row, :model_name)),
      Map.get(row, :request_count, 0),
      decimal_to_csv(Map.get(row, :total_cost_usd)),
      decimal_to_csv(Map.get(row, :decision_cost_usd)),
      decimal_to_csv(Map.get(row, :net_savings_usd)),
      csv_number(Map.get(row, :tokens_per_sec)),
      csv_number(Map.get(row, :ttft_p50_ms)),
      csv_number(Map.get(row, :ttft_p95_ms)),
      csv_number(Map.get(row, :latency_p50_ms)),
      csv_number(Map.get(row, :latency_p95_ms)),
      csv_number(Map.get(row, :tokens_per_request)),
      csv_pct(Map.get(row, :cache_read_pct)),
      csv_pct(Map.get(row, :error_rate_pct)),
      csv_pct(Map.get(row, :fallback_rate_pct))
    ]
  end

  ## Export naming / ordering ----------------------------------------------

  # `estadisticas_<tipo>[_<sufijo>]_<period>_<día>.csv`: la ventana va en el
  # nombre, así dos exports de períodos distintos no se pisan en Descargas (el
  # nombre anterior sólo llevaba el día).
  defp export_filename(base, period, timezone, suffix \\ "") do
    "#{base}#{suffix}_#{period}_#{Periods.local_today(timezone)}.csv"
  end

  # Ordena las filas EN MEMORIA con el mismo vocabulario (y el mismo helper)
  # de las tablas, para que el CSV pueda salir en el orden que el usuario ve.
  # Sin `sort` válido el orden del agregado queda intacto — nunca se ordena
  # "en silencio" por otra columna.
  defp maybe_sort(rows, params) do
    case sort_field(params) do
      nil -> rows
      field -> StatsHelpers.sort_rows(rows, field, sort_direction(params))
    end
  end

  defp sort_field(params) do
    case Map.get(params, "sort") do
      field when is_binary(field) -> Map.get(@sort_fields, String.downcase(field))
      _ -> nil
    end
  end

  defp sort_direction(params) do
    case Map.get(params, "direction") do
      "asc" -> :asc
      _ -> :desc
    end
  end

  ## Errors CSV -----------------------------------------------------------

  defp build_errors_csv(user, params, opts, timezone, period) do
    filters =
      opts
      |> Map.new()
      |> apply_export_log_filters(params, timezone)
      |> Map.put(:status_class, "errors")
      |> Map.put(:group_member_ids, Accounts.scope_member_ids(user))

    header =
      ~w(fecha estado modelo proveedor usuario perfil api_key error_reason prov_status latencia_ms costo_usd)

    {export_filename("errores", period, timezone), header,
     {:batches, filters, &row_to_csv_error/2}}
  end

  ## Logs CSV (full export) -----------------------------------------------

  defp build_logs_csv(user, params, opts, timezone, period) do
    filters =
      opts
      |> Map.new()
      |> apply_export_log_filters(params, timezone)
      |> Map.put(:group_member_ids, Accounts.scope_member_ids(user))

    header =
      ~w(fecha estado modelo usuario perfil agente api_key proveedor prov_key prov_status error_reason error_message streaming think effort effort_applied tokens_in tokens_out cache_read cache_creation latencia_ms ttft_ms costo_usd)

    {"logs_#{period}_#{Periods.local_today(timezone)}.csv", header,
     {:batches, filters, &row_to_csv_log/2}}
  end

  defp apply_export_log_filters(base, params, timezone) do
    base
    |> put_param(params, "status_class", :status_class)
    |> put_param(params, "model_search", :model_search)
    |> put_param(params, "subject_type", :subject_type)
    |> put_param(params, "error_reason", :error_reason)
    |> put_param(params, "agent_type", :agent_type)
    |> put_bool_param(params, "streaming", :streaming)
    |> put_uuid_param(params, "group_id", :group_id)
    |> put_uuid_param(params, "api_key_id", :api_key_id)
    |> put_date_param(params, "from", :from, timezone, :start_of_day)
    |> put_date_param(params, "to", :to, timezone, :end_of_day)
  end

  defp put_param(acc, params, key, field) do
    case Map.get(params, key) do
      v when is_binary(v) and v != "" -> Map.put(acc, field, v)
      _ -> acc
    end
  end

  defp put_bool_param(acc, params, key, field) do
    case Map.get(params, key) do
      "true" -> Map.put(acc, field, true)
      "false" -> Map.put(acc, field, false)
      _ -> acc
    end
  end

  defp put_uuid_param(acc, params, key, field) do
    with v when is_binary(v) and v != "" <- Map.get(params, key),
         {:ok, uuid} <- Ecto.UUID.cast(v) do
      Map.put(acc, field, uuid)
    else
      _ -> acc
    end
  end

  defp put_date_param(acc, params, key, field, timezone, mode) do
    with v when is_binary(v) and v != "" <- Map.get(params, key),
         %DateTime{} = dt <- TimezoneHelper.parse_local_date(v, timezone, mode) do
      Map.put(acc, field, dt)
    else
      _ -> acc
    end
  end

  defp row_to_csv_log(log, key_labels) do
    [
      csv_escape(format_datetime_csv(log.inserted_at)),
      log.status_code,
      csv_escape(model_display_csv(log.model_requested, log.model_responded)),
      csv_escape(log.user_email),
      csv_escape(log.group_name),
      csv_escape(log.client_agent),
      csv_api_key(log, key_labels),
      csv_escape(log.provider_name),
      csv_escape(log.provider_key_prefix),
      log.provider_status_code,
      csv_escape(log.error_reason),
      csv_escape(log.error_message),
      if(log.streaming, do: "true", else: "false"),
      if(log.think, do: "true", else: "false"),
      csv_escape(log.effort),
      csv_escape(log.effort_applied),
      log.prompt_tokens,
      log.completion_tokens,
      log.cache_read_tokens,
      log.cache_creation_tokens,
      log.latency_ms,
      log.ttft_ms,
      decimal_to_csv(log.provider_cost_usd)
    ]
  end

  defp model_display_csv(requested, nil), do: requested || ""
  defp model_display_csv(requested, responded) when requested == responded, do: requested
  defp model_display_csv(requested, responded), do: "#{requested} → #{responded}"

  defp row_to_csv_error(log, key_labels) do
    [
      csv_escape(format_datetime_csv(log.inserted_at)),
      log.status_code,
      csv_escape(log.model_requested),
      csv_escape(log.provider_name),
      csv_escape(log.user_email),
      csv_escape(log.group_name),
      csv_api_key(log, key_labels),
      csv_escape(log.error_reason),
      log.provider_status_code,
      log.latency_ms,
      decimal_to_csv(log.provider_cost_usd)
    ]
  end

  defp format_datetime_csv(%DateTime{} = dt) do
    Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S UTC")
  end

  defp format_datetime_csv(%NaiveDateTime{} = ndt) do
    ndt |> DateTime.from_naive!("Etc/UTC") |> format_datetime_csv()
  end

  ## Row serialization ----------------------------------------------------

  # Ya no hay un `row_to_csv/2` genérico: cada export de modelos usa sus
  # helpers dedicados (`model_row_to_csv/2`, `model_row_providers_to_csv/2`,
  # `model_provider_row_to_csv/2`); los otros tipos conservan los suyos.

  defp coverage_cell(row, key) do
    case Map.fetch(row, key) do
      {:ok, value} when is_integer(value) -> value
      _ -> ""
    end
  end

  # La fila no publica el resto $0 ('none'/NULL legada) como cubeta: entra
  # en `gratis`. Si la fila trae los tres cubos enteros, se suma el resto;
  # si no, celda vacía como los otros cubos.
  defp free_cell(row) do
    billable = Map.get(row, :billable_request_count)
    zero_cost = Map.get(row, :zero_cost_request_count)
    unpriced = Map.get(row, :unpriced_request_count)
    requests = Map.get(row, :request_count)

    cond do
      is_integer(requests) and is_integer(billable) and is_integer(zero_cost) and
          is_integer(unpriced) ->
        zero_cost + max(requests - billable - zero_cost - unpriced, 0)

      true ->
        ""
    end
  end

  # Drill-down rows carry provider_name + provider_model ("OpenAI · gpt-4o");
  # full-table rows carry model_name.
  defp row_label(%{provider_name: name, provider_model: model})
       when is_binary(name) and is_binary(model),
       do: "#{name} · #{model}"

  defp row_label(row),
    do: Map.get(row, :provider_name) || Map.get(row, :model_name) || "—"

  # Filas del export de modelos (`type=models`). Las tres formas comparten
  # las celdas métricas (`model_row_metric_cells/1`) y añaden los tokens
  # del desglose (`tokens_pagados/tokens_gratis/tokens_sin_precio`):
  #   * `model_row_to_csv/2` — drill-down con `model_id`
  #   * `model_row_providers_to_csv/2` — tabla completa, con la columna
  #     `proveedores` ("OpenAI | Anthropic") después de los cubos
  #   * `model_provider_row_to_csv/2` — corte `view=model_provider`, con
  #     `proveedor` junto a `modelo`
  defp model_row_to_csv(row, _labels),
    do: [csv_escape(row_label(row)) | model_row_metric_cells(row)] ++ model_row_token_cells(row)

  defp model_row_providers_to_csv(row, _labels) do
    ([csv_escape(row_label(row)) | model_row_metric_cells(row)] ++ [model_providers_cell(row)]) ++
      model_row_token_cells(row)
  end

  defp model_provider_row_to_csv(row, _labels) do
    [
      csv_escape(Map.get(row, :model_name) || "—"),
      csv_escape(Map.get(row, :provider_name) || "")
      | model_row_metric_cells(row)
    ] ++ model_row_token_cells(row)
  end

  defp model_row_metric_cells(row) do
    [
      row.request_count,
      decimal_to_csv(Map.get(row, :cost_usd)),
      Map.get(row, :prompt_tokens, 0),
      Map.get(row, :completion_tokens, 0),
      tps_to_csv(Map.get(row, :avg_tps)),
      Map.get(row, :total_tokens, 0),
      # Cobertura por costo del modelo (los tres cubos del desglose): la
      # identidad request_count = pagadas + gratis + sin_precio cuadra fila
      # a fila con la MISMA columna `requests`. El resto $0 ('none'/NULL
      # legada) entra en `gratis`. Como los cubos viven en Map (las filas del
      # desglose por modelo los cargan ambas mitades del híbrido), una fila
      # que no los lleve (otra ruta) exporta celdas vacías, no ceros que se
      # leerían como conocidos.
      coverage_cell(row, :billable_request_count),
      free_cell(row),
      coverage_cell(row, :unpriced_request_count)
    ]
  end

  # Tokens del mismo desglose que la tabla (`model_token_breakdown/1`): los
  # `tokens_pagados/tokens_gratis/tokens_sin_precio` anclados al `model_id`
  # seleccionado.
  defp model_row_token_cells(row) do
    breakdown = StatsHelpers.model_token_breakdown(row)
    [breakdown.paid, breakdown.free, breakdown.unpriced]
  end

  defp model_providers_cell(row) do
    csv_escape(Enum.map_join(Map.get(row, :providers) || [], " | ", & &1.provider_name))
  end

  # El filtro de proveedor del export de modelos; un valor que no castea a
  # UUID se ignora en vez de 500 (degrada a la tabla sin filtro).
  defp csv_provider_id(params) do
    case Map.get(params, "provider_id") do
      value when is_binary(value) ->
        case Ecto.UUID.cast(value) do
          {:ok, uuid} -> uuid
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp row_to_csv_group(row, _labels) do
    # When group_id is set, rows are members (have user_email).
    # When group_id is nil, rows are groups (have group_name).
    has_email = Map.has_key?(row, :user_email)

    if has_email do
      [
        csv_escape(row.user_email),
        csv_escape(Map.get(row, :group_name, "")),
        row.request_count,
        decimal_to_csv(Map.get(row, :cost_usd)),
        Map.get(row, :prompt_tokens, 0),
        Map.get(row, :completion_tokens, 0),
        tps_to_csv(Map.get(row, :avg_tps)),
        Map.get(row, :total_tokens, 0)
      ]
    else
      [
        csv_escape(Map.get(row, :group_name, "—")),
        row.request_count,
        decimal_to_csv(Map.get(row, :cost_usd)),
        Map.get(row, :prompt_tokens, 0),
        Map.get(row, :completion_tokens, 0),
        tps_to_csv(Map.get(row, :avg_tps)),
        Map.get(row, :total_tokens, 0)
      ]
    end
  end

  # El escape vive en `TokengateWeb.CSV`: UNA implementación para los dos
  # exports. Aquí solo se delega (el export de auditoría era la copia que se
  # quedó sin el guard de fórmula — hallazgo Medio 6 de la auditoría).
  defp csv_escape(value), do: TokengateWeb.CSV.escape(value)

  defp decimal_to_csv(nil), do: "0"
  defp decimal_to_csv(%Decimal{} = d), do: Decimal.to_string(d)
  defp decimal_to_csv(n), do: to_string(n)

  defp tps_to_csv(nil), do: ""
  defp tps_to_csv(n) when is_float(n), do: Float.to_string(Float.round(n, 1))
  defp tps_to_csv(n) when is_integer(n), do: Integer.to_string(n)

  ## Scoping helpers (mirror StatsLive) ----------------------------------

  defp load_group_breakdown(user, opts) do
    if Accounts.org_reader?(user), do: StatsQueries.breakdown_by_group(opts), else: []
  end

  # The period vocabulary lives in `Tokengate.Periods` (the one source): a
  # canonical value passes through and anything else — an old `?period=month`
  # bookmark, a forged non-binary param — degrades to the default, which is
  # itself in the set. Default `week` keeps the old "a week of data" intent of
  # the previous `7d` default.
  defp parse_period(period), do: Periods.normalize_period(period)
end
