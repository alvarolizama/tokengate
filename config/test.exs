import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
# Pool size per OS-process partition. Defaults to schedulers*2 (baseline),
# overridable so N parallel partitions can share Postgres' max_connections:
# keep N * TEST_POOL_SIZE <= max_connections - headroom (~80 of 100 here).
pool_size =
  case System.get_env("TEST_POOL_SIZE") do
    nil ->
      System.schedulers_online() * 2

    "" ->
      System.schedulers_online() * 2

    value ->
      case Integer.parse(value) do
        {size, ""} when size > 0 ->
          size

        _ ->
          raise "TEST_POOL_SIZE must be a positive integer, got: #{inspect(value)}"
      end
  end

config :tokengate, Tokengate.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  database: "tokengate_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: pool_size

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :tokengate, TokengateWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "yVzYvfnKzK9A1r3e5cTI/JZ1FZVhN68rZe+32UPHwVb0TvC4FOWi60N4SMQEXzMt",
  server: false

# In test we don't send emails
config :tokengate, Tokengate.Mailer, adapter: Swoosh.Adapters.Test

# Oban in manual testing mode — jobs run only when drained explicitly
config :tokengate, Oban, testing: :manual

# Partition tests manage partitions explicitly with far-future dates;
# boot-time ensure would pollute the test DB with real-date partitions.
config :tokengate, :partition_boot_ensure, false

# Same for audit_logs partitions: tests create/backfill them explicitly.
config :tokengate, :audit_partition_boot_ensure, false

# Tests use fake/unroutable base URLs in fixtures; disable automatic background
# health-check probes in :test unless explicitly exercised by RecoveryProberTest.
config :tokengate, :circuit_breaker_auto_probe, false

# Tests populate the rollup explicitly via HourlyAggregate; the background
# refresh tick would fight the sandbox.
config :tokengate, Tokengate.Metrics.RollupWorker, enabled: false

# Stats reads answer from raw request_logs in tests: fixtures insert
# arbitrary historical dates without a matching rollup, so the hybrid
# split (rollup + fresh tail) would silently miss fixture rows.
config :tokengate, :stats_rollup, hybrid: false
# El cache del bundle estructural del Resumen se apaga en tests: los tests
# comparten la app y su ETS — dos tests de admin con el mismo período
# dentro del TTL se pasarían el bundle del otro (datos cruzados).
config :tokengate, :stats_structural_cache, enabled: false
# El prewarm de periodos canónicos tras una carga fría se apaga en tests: el
# ETS del cache se comparte y los visores de un mismo caso no deben disparar
# cálculos de otros periodos.
config :tokengate, :stats_period_prewarm, enabled: false

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Escritura de logs: sin buffer en tests. El flusher es un GenServer y el
# sandbox de SQL solo presta la conexión del test a su propio proceso; con
# `flush_ms: 0` la fila se escribe en el proceso llamador (mismo contrato que
# antes: la fila existe al volver del request).
config :tokengate, :log_write_buffer, flush_ms: 0, max_batch: 500, max_retries: 3

# El refresco anticipado del cache de auth corre en un proceso spawneado, que
# no tiene la conexión del sandbox de SQL: apagado en tests.
config :tokengate, :api_key_cache, refresh_ahead_ms: 0

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Webhook HMAC secret for tests
config :tokengate, :webhook_secret, "tokengate-test-secret"

# Google OAuth — dummy config for tests (no real requests)
config :tokengate, :google_oauth,
  client_id: "test-client-id",
  client_secret: "test-client-secret",
  redirect_uri: "http://localhost:4002/auth/google/callback",
  allowed_domains: []

# MCP: the boot ceiling is on and the bootstrap key is fixed, so the endpoint
# test never depends on the shell's environment. `runtime.exs` keeps these
# values unless TOKENGATE_MCP_ENABLED/TOKENGATE_MCP_BOOTSTRAP_KEY are exported.
config :tokengate, :mcp,
  enabled_at_boot: true,
  bootstrap_key: "tgmc_test_bootstrap_key"

# Retry pacing of the proxy cascade: the suite keeps the real policy (three
# attempts per key) but sleeps nothing. The waits themselves are covered by the
# pacing tests, which set them explicitly for one test and restore them.
config :tokengate, :proxy,
  max_attempts_per_key: 3,
  same_key_retry_waits_ms: [0, 0],
  key_switch_retry_wait_ms: 0
