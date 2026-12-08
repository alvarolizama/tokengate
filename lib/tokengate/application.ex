defmodule Tokengate.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  # The dashboard and /stats compare the current period against the one before
  # it; the widest selector ("30d") reaches ~60 days back through
  # `Periods.previous_period_bounds/2`. Below that, `request_logs` no longer
  # has the rows and the delta silently becomes "last N days vs whatever is
  # left" — correct-looking, wrong. Not enforced, only surfaced: an operator
  # may have a real reason to trim that far.
  @min_retention_days 60

  @impl true
  def start(_type, _args) do
    warn_on_short_retention()

    children = [
      TokengateWeb.Telemetry,
      Tokengate.Repo,
      {DNSCluster, query: Application.get_env(:tokengate, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Tokengate.PubSub},
      # Finch: UN POOL POR PROVEEDOR. Finch llavea sus pools por origen
      # (`scheme://host:port`), así que `:default` no es "un pool compartido":
      # es la config que se aplica a cada origen que no esté listado, y cada
      # proveedor del catálogo tiene su propio `base_url` → su propio origen →
      # su propio pool. Un proveedor saturado no le quita cupo a otro.
      #
      # 150 conexiones por proveedor: es el techo de llamadas upstream
      # SIMULTÁNEAS por proveedor (un SSE retiene su conexión toda la
      # duración del stream). Con 32×2=64 medido, el cliente #65 esperaba un
      # round trip completo del upstream (olas de 300/600/900 ms con un
      # upstream de 300 ms). Los pools se crean perezosamente: un proveedor
      # que nadie usa no abre sockets, y los idle mueren a los 60s.
      #
      # Pure HTTP/1.1 pools on purpose: SSE streams hold one connection for
      # their whole duration, and listing :http2 alongside :http1 does NOT
      # multiplex (Finch docs) — it only makes ALPN-negotiated h2 connections
      # misbehave in an HTTP1 pool (connection leak → "excess queuing" 500s
      # in prod).
      {Finch,
       name: Tokengate.Finch,
       pools: %{
         :default => [
           size: finch_pool_size(),
           # Un solo shard: con 1 el checkout no reparte entre procesos de
           # pool y el número de arriba ES el total por proveedor. Subir
           # `count` multiplica el cupo (size × count).
           count: 1,
           conn_max_idle_time: 60_000
         ]
       }},
      {Oban, Application.fetch_env!(:tokengate, Oban)},
      # Ensure upcoming request_logs partitions exist at boot so today's
      # inserts hit a real partition before the nightly cron runs. One-shot,
      # idempotent, never raises (no-op when :partition_boot_ensure is false).
      Supervisor.child_spec(
        {Task, fn -> Tokengate.Logs.PartitionWorker.ensure_on_boot() end},
        id: :partition_boot_ensure,
        restart: :temporary
      ),
      # Ensure upcoming audit_logs monthly partitions exist at boot. One-shot,
      # idempotent, never raises (no-op when :audit_partition_boot_ensure is false).
      Supervisor.child_spec(
        {Task, fn -> Tokengate.Auditing.PartitionWorker.ensure_on_boot() end},
        id: :audit_partition_boot_ensure,
        restart: :temporary
      ),
      # Materialize the builtin provider catalog (upsert by key, never
      # touches custom rows). One-shot, idempotent, failures logged not
      # raised — the app must boot.
      Tokengate.Providers.CatalogSync,
      Tokengate.Routing.Supervisor,
      Tokengate.Routing.Cache,
      Tokengate.Limits.Supervisor,
      Tokengate.Budgets.Supervisor,
      Tokengate.Metrics.Supervisor,
      Tokengate.Logs.Inflight,
      Tokengate.Logs.WriteBuffer,
      Tokengate.Accounts.ApiKeyCache,
      # Generic hot-path ETS cache (observability destinations, other small
      # hot-path sets). Owns its table; see Tokengate.Cache.
      Tokengate.Cache,
      # Cross-node propagation of cache invalidations over the PubSub above.
      # The caches are per-node ETS; a write on one node must drop the same
      # entry everywhere instead of waiting out each node's TTL.
      Tokengate.CacheInvalidation,
      # Telegram notifications: owner of the settings cache and the
      # anti-repetition table, plus the single emit funnel (`Notifications.emit/2`).
      Tokengate.Notifications,
      # Gateway-local response cache for identical non-streaming requests
      # (embeddings re-indexing, retries, dashboard refreshes). Zero-cost
      # hits on a short TTL; see Tokengate.Proxy.ResponseCache.
      Tokengate.Proxy.ResponseCache,
      TokengateWeb.Plugs.LoginRateLimit.TableKeeper,
      # MCP server: owns the session supervisor and registry for /mcp. The
      # HTTP surface is the plug the router forwards to; this is the process
      # that answers the protocol.
      #
      # `start: true` is explicit on purpose: anubis otherwise decides by
      # asking `:phoenix, :serve_endpoints`, which is false under `mix test` —
      # the server would stay `:ignore` and `/mcp` would crash on the missing
      # session config. Our surface is served by the Phoenix router, so the
      # decision is ours and not the endpoint's.
      {Tokengate.MCP.Server,
       transport: {:streamable_http, start: true}, session_idle_timeout: 600_000},
      TokengateWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Tokengate.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    TokengateWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Conexiones simultáneas por proveedor (por origen en Finch). Configurable
  # por `config :tokengate, :finch, pool_size:` — y en producción por la env
  # `FINCH_POOL_SIZE` (ver runtime.exs) para subirlo sin recompilar.
  defp finch_pool_size do
    :tokengate
    |> Application.get_env(:finch, [])
    |> Keyword.get(:pool_size, 150)
  end

  defp warn_on_short_retention do
    days = Tokengate.Logs.PartitionWorker.retention_days()

    if days < @min_retention_days do
      Logger.warning(
        "logs_retention_days is #{days}, below the #{@min_retention_days} days the " <>
          "dashboard's 30d deltas need (the previous 30-day window reaches ~60 days back). " <>
          "Period-over-period comparisons will silently under-report until it is raised."
      )
    else
      :ok
    end
  end
end
