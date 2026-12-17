import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ---------------------------------------------------------------------------
# Retención de logs, en días. 60 es el PISO, no un gusto: el selector `30d` de
# /stats compara contra la ventana anterior, que llega a ~60 días atrás
# (`Periods.previous_period_bounds/2`), así que por debajo de eso el delta
# compara contra una ventana recortada y sale "correcto a la vista, equivocado"
# — lo avisa `@min_retention_days` en `application.ex`. El default bajó de 90 a
# 60: el rollup y las particiones diarias envejecen juntos con el MISMO corte
# (`PartitionWorker.retention_days/0`), y 90 días cargaban ~95 particiones para
# un delta que solo necesita 60.
# ---------------------------------------------------------------------------
config :tokengate,
       :logs_retention_days,
       String.to_integer(System.get_env("TOKENGATE_LOGS_RETENTION_DAYS", "60"))

# ---------------------------------------------------------------------------
# Circuit breaker (global — applies to all provider credentials)
# ---------------------------------------------------------------------------
config :tokengate, :circuit_breaker,
  threshold: String.to_integer(System.get_env("CIRCUIT_BREAKER_THRESHOLD", "3")),
  cooldown_ms: String.to_integer(System.get_env("CIRCUIT_BREAKER_COOLDOWN_MS", "30000")),
  rate_limit_cooldown_ms:
    String.to_integer(System.get_env("CIRCUIT_BREAKER_RATE_LIMIT_COOLDOWN_MS", "20000"))

# Streaming: max wait for the provider's first token before falling back.
# Nothing is sent to the client until the first chunk arrives, so this IS the
# client's perceived latency on a hung upstream: 10s by default. A timeout
# excludes that credential for THIS request and the cascade moves on (the
# credential is not deactivated; see `next_candidate/4`).
config :tokengate,
       :first_token_timeout_ms,
       String.to_integer(System.get_env("FIRST_TOKEN_TIMEOUT_MS", "10000"))

# ---------------------------------------------------------------------------
# Proxy upstream timeout — global fallback, applied to providers that set no
# `receive_timeout_ms` of their own (limits live on the provider).
# ---------------------------------------------------------------------------
config :tokengate, :proxy,
  receive_timeout_ms: String.to_integer(System.get_env("PROXY_RECEIVE_TIMEOUT_MS", "120000"))

# ---------------------------------------------------------------------------
# Ritmo de reintentos de la cascada del proxy (`next_candidate/4` en
# `ProxyController`): cada key se intenta hasta PROXY_MAX_ATTEMPTS_PER_KEY
# veces. Entre dos intentos de la MISMA key se espera una espera por
# reintento (ms, separadas por coma; la última se repite) y antes de probar la
# siguiente key de la misma oferta se espera PROXY_KEY_SWITCH_RETRY_WAIT_MS.
# Un "0" apaga la espera; pasar a la siguiente oferta nunca espera.
#
# Guardado por env con el mismo guard que Finch: `runtime.exs` se evalúa
# DESPUÉS de `config/test.exs`, que fija su propio ritmo (esperas en cero).
# ---------------------------------------------------------------------------

if config_env() != :test do
  config :tokengate, :proxy,
    max_attempts_per_key: String.to_integer(System.get_env("PROXY_MAX_ATTEMPTS_PER_KEY", "3")),
    same_key_retry_waits_ms:
      System.get_env("PROXY_SAME_KEY_RETRY_WAITS_MS", "1000,2000")
      |> String.split(",", trim: true)
      |> Enum.map(&String.to_integer(String.trim(&1))),
    key_switch_retry_wait_ms:
      String.to_integer(System.get_env("PROXY_KEY_SWITCH_RETRY_WAIT_MS", "2000")),
    tier_cooldown_ms: String.to_integer(System.get_env("TIER_COOLDOWN_MS", "30000"))
end

# ---------------------------------------------------------------------------
# Conexiones simultáneas por proveedor (un pool de Finch por origen). Es el
# techo de llamadas upstream en vuelo por proveedor; subirlo abre más sockets
# contra cada proveedor, no contra el gateway.
#
# Guardado por env: `runtime.exs` se evalúa DESPUÉS de `config/<env>.exs`, así
# que sin el guard pisaría el `flush_ms: 0` que los tests necesitan.
# ---------------------------------------------------------------------------
if config_env() != :test do
  config :tokengate,
         :finch,
         pool_size: String.to_integer(System.get_env("FINCH_POOL_SIZE", "150"))

  config :tokengate,
         :log_write_buffer,
         flush_ms: String.to_integer(System.get_env("LOG_WRITE_FLUSH_MS", "200")),
         max_batch: String.to_integer(System.get_env("LOG_WRITE_MAX_BATCH", "500")),
         max_retries: 3
end

# ---------------------------------------------------------------------------
# Idle timeout of a proxied SSE stream: the maximum gap between two chunks
# from the upstream before the request is cut off (the upstream process is
# killed and the client gets a terminal error frame). Unlike the provider's
# `receive_timeout_ms` — which is per socket read — this bounds a stream that
# stalls forever while holding the request's concurrency slot.
# ---------------------------------------------------------------------------
config :tokengate,
       :stream_idle_timeout_ms,
       String.to_integer(System.get_env("STREAM_IDLE_TIMEOUT_MS", "60000"))

# ---------------------------------------------------------------------------
# Routing health: a provider that answers but takes longer than
# slow_threshold_ms is "degraded" and sinks to the bottom of its tier for
# slow_penalty_ms. It recovers on its own on the next fast success.
# ---------------------------------------------------------------------------
config :tokengate, :routing,
  slow_threshold_ms: String.to_integer(System.get_env("ROUTING_SLOW_THRESHOLD_MS", "30000")),
  slow_penalty_ms: String.to_integer(System.get_env("ROUTING_SLOW_PENALTY_MS", "120000"))

# ---------------------------------------------------------------------------
# Reverse proxy
# ---------------------------------------------------------------------------
# Cuando la instancia vive detrás de un proxy (Traefik/Coolify), `remote_ip` es
# la IP del proxy: sin esto, el rate limit de login es un solo cubo compartido
# por todos y el `ip` del audit log es el del proxy. Solo se prende cuando hay
# un proxy que reescribe `X-Forwarded-For` en el camino: con el flag encendido y
# la app expuesta directo, el cliente se inventa su IP.
config :tokengate,
       :trust_proxy_headers,
       System.get_env("TRUST_PROXY_HEADERS") in ~w(true 1)

# ---------------------------------------------------------------------------
# Sesiones
# ---------------------------------------------------------------------------
# `max_age` deslizante: se renueva en cada request autenticado. El tope absoluto
# es otra cosa y vive en el endpoint (`SESSION_ABSOLUTE_MAX_AGE_SECONDS`): una
# cookie no puede vivir para siempre por mucho que se use.
config :tokengate,
       :session_absolute_max_age_seconds,
       String.to_integer(System.get_env("SESSION_ABSOLUTE_MAX_AGE_SECONDS", "2592000"))

# ---------------------------------------------------------------------------
# MCP (docs/mcp.md)
# ---------------------------------------------------------------------------
# `enabled_at_boot` is a CEILING, not a preference: when it is false, /mcp
# answers 503 regardless of what the database row says. The operator's switch
# can only lower it, never raise it, so a deployment where the MCP must not
# exist cannot be opened by a stray settings write.
#
# The env var, when present, wins. When absent, whatever config/<env>.exs set
# is kept — that is how the test suite enables the endpoint deterministically
# instead of depending on the shell it runs in.
mcp_config = Application.get_env(:tokengate, :mcp, [])

mcp_enabled_at_boot =
  case System.get_env("TOKENGATE_MCP_ENABLED") do
    nil -> Keyword.get(mcp_config, :enabled_at_boot, false)
    value -> value == "true"
  end

config :tokengate, :mcp,
  enabled_at_boot: mcp_enabled_at_boot,
  public_base_url:
    System.get_env("TOKENGATE_PUBLIC_URL") || Keyword.get(mcp_config, :public_base_url),
  bootstrap_key:
    System.get_env("TOKENGATE_MCP_BOOTSTRAP_KEY") || Keyword.get(mcp_config, :bootstrap_key)

# In prod the server is always enabled — PaaS start commands expect the
# endpoint to boot without depending on PHX_SERVER. In dev/test the
# PHX_SERVER gate is kept so `mix test` doesn't boot the endpoint.
if config_env() == :prod or System.get_env("PHX_SERVER") do
  config :tokengate, TokengateWeb.Endpoint, server: true
end

config :tokengate, TokengateWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # SSL on by default (AlloyDB/Cloud SQL require it) WITHOUT certificate
  # verification — prod databases use self-signed certs, so verifying against
  # the system CA bundle breaks the connection. Set ECTO_SSL=false to disable
  # SSL entirely for local dev or non-SSL databases, or ECTO_SSL_VERIFY=true
  # to opt back into strict verification against the system CA bundle.
  #
  # The TLS options go INSIDE `ssl:` (a keyword list). Postgrex >= 0.22
  # deprecated the old pair `ssl: true, ssl_opts: [...]` and logs
  # ":ssl_opts is deprecated, pass opts to :ssl instead" once per pool
  # connection, so the deprecated form fills the boot log of every deploy
  # (postgrex 0.22.3, deps/postgrex/lib/postgrex/protocol.ex).
  maybe_ssl =
    cond do
      System.get_env("ECTO_SSL") in ~w(false 0) ->
        []

      System.get_env("ECTO_SSL_VERIFY") in ~w(true 1) ->
        [ssl: [verify: :verify_peer, cacerts: :public_key.cacerts_get()]]

      true ->
        [ssl: [verify: :verify_none]]
    end

  config :tokengate,
         Tokengate.Repo,
         [
           url: database_url,
           pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
           # For machines with several cores, consider starting multiple pools of `pool_size`
           # pool_count: 4,
           socket_options: maybe_ipv6,
           # The /stats aggregates over 30-day windows sort up to ~1M rows per
           # statement; with Postgres' stock `work_mem` (4 MB) those sorts spill
           # to disk. Measured on ~1M request_logs: the same statements run
           # 2.3x-4.2x faster with 64 MB (memory is taken per sort, only while
           # it runs, so the proxy hot path — inserts and indexed lookups — is
           # unaffected). Override with TOKENGATE_DB_WORK_MEM=32MB on small hosts.
           parameters: [work_mem: System.get_env("TOKENGATE_DB_WORK_MEM") || "64MB"]
         ] ++ maybe_ssl

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host =
    System.get_env("PHX_HOST") ||
      raise """
      environment variable PHX_HOST is missing.
      Set it to the bare hostname the app is served from (no scheme, no port).
      """

  scheme = System.get_env("PHX_SCHEME", "https")
  url_port = String.to_integer(System.get_env("PHX_PORT", "443"))

  config :tokengate, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  # NOTE: force_ssl is compile-time in Phoenix (the endpoint marks it via
  # compile_env), so it cannot live in this file. It stays in prod.exs and
  # can only be disabled at BUILD time with DISABLE_FORCE_SSL=1
  # (see config/prod.exs and the Dockerfile ARG).
  # CHECK_ORIGINS: comma-separated list of allowed origins for CSRF/WS
  # checks, e.g. "https://tokengate.example.com,http://10.0.0.5:4000".
  # Needed when the app is served from more than one scheme/host/port
  # (e.g. HTTPS public + plain HTTP over VPN) — the CSRF origin check
  # rejects POSTs whose Origin doesn't match, returning 403 on /login.
  # Unset = key omitted entirely, Phoenix default (checks against the
  # configured url).
  check_origin_config =
    case System.get_env("CHECK_ORIGINS") do
      nil -> []
      "" -> []
      origins -> [check_origin: String.split(origins, ",", trim: true)]
    end

  config :tokengate,
         TokengateWeb.Endpoint,
         [
           url: [host: host, port: url_port, scheme: scheme],
           http: [
             # Enable IPv6 and bind on all interfaces.
             # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
             # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
             # for details about using IPv6 vs IPv4 and loopback vs public addresses.
             ip: {0, 0, 0, 0, 0, 0, 0, 0},
             # Gzip/deflate/zstd for clients that send accept-encoding (all
             # the major LLM SDKs do) — big JSON completions and embeddings
             # responses compress ~5-10x. compress is Bandit's default; we
             # pin it explicitly so a config sweep never turns it off.
             http_options: [compress: true],
             # Techo de conexiones: ThousandIsland abre 16384 por default, que en
             # un contenedor de 512 MB–1 GB es una invitación a agotar memoria
             # (cada conexión cuesta un proceso + buffers). 2048 deja aire para
             # un gateway de un equipo y se sube por env cuando haya carga real.
             #
             # La llave es `num_connections`, NO `max_connections`: en
             # ThousandIsland 1.6 el `ServerConfig` ya no expone `max_connections`
             # y Bandit 1.14 valida esta lista contra ese struct — con la llave
             # vieja el endpoint no arranca y la app no bootea ("Unsupported
             # key(s) in thousand_island_options config").
             thousand_island_options: [
               num_connections: String.to_integer(System.get_env("MAX_CONNECTIONS", "2048"))
             ]
           ],
           secret_key_base: secret_key_base
         ] ++ check_origin_config

  config :tokengate,
         :webhook_secret,
         System.get_env("WEBHOOK_SECRET") || raise("WEBHOOK_SECRET is missing")

  # Optional Telegram bot token. When unset the token is read (decrypted) from
  # `notification_settings`, so both an env-based and a UI-based setup work.
  if token = System.get_env("TELEGRAM_BOT_TOKEN") do
    config :tokengate, :telegram_bot_token, token
  end

  # Session cookie salts. endpoint.ex has dev-friendly fallbacks, but in prod
  # they MUST come from env vars — otherwise every deployment shares the
  # hardcoded salts committed to the repo and session cookies become
  # forgeable/decryptable by anyone who read the source.
  for var <- ["SESSION_SIGNING_SALT", "SESSION_ENCRYPTION_SALT"] do
    System.get_env(var) ||
      raise """
      environment variable #{var} is missing.
      Session cookie salts must not fall back to the repo defaults in prod.
      Generate one with: mix phx.gen.secret 32
      """
  end

  # Google OAuth (optional — leave env vars empty to disable Google login)
  config :tokengate, :google_oauth,
    client_id: System.get_env("GOOGLE_OAUTH_CLIENT_ID"),
    client_secret: System.get_env("GOOGLE_OAUTH_CLIENT_SECRET"),
    redirect_uri:
      System.get_env("GOOGLE_OAUTH_REDIRECT_URI") ||
        "#{scheme}://#{host}/auth/google/callback",
    allowed_domains:
      (System.get_env("GOOGLE_OAUTH_ALLOWED_DOMAINS") || "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :tokengate, TokengateWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :tokengate, TokengateWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :tokengate, Tokengate.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://swoosh.hexdocs.pm/Swoosh.html#module-installation for details.
end
