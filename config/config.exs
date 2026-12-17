# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :tokengate,
  ecto_repos: [Tokengate.Repo],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

# Configure the endpoint
config :tokengate, TokengateWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: TokengateWeb.ErrorHTML, json: TokengateWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Tokengate.PubSub,
  live_view: [signing_salt: "cqUJx6pS"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure Gettext. Los mensajes se escriben en **inglés** (msgid, la fuente) y
# el español vive en priv/gettext/es/LC_MESSAGES/*.po; el idioma por defecto de
# la UI es inglés y cada usuario puede cambiarlo con el selector del sidebar
# (`users.locale`). Un msgid sin traducción sale tal cual (en inglés), así que
# todo string visible que se agregue debe traer su entrada en el .po.
config :tokengate, TokengateWeb.Gettext,
  default_locale: "en",
  locales: ~w(en es)

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :tokengate, Tokengate.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  tokengate: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  tokengate: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Configure Oban
config :tokengate, Oban,
  repo: Tokengate.Repo,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 60 * 60 * 24 * 7},
    # Rescata jobs que quedaron en `executing` porque el nodo murió a media
    # ejecución (deploy, OOM, kill -9): sin Lifeline quedan atorados para
    # siempre en esa cola. 30 min supera el timeout más largo de la app
    # (webhook 30s, stats 120s) con margen de sobra.
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(30)},
    {Oban.Plugins.Cron,
     crontab: [
       {"0 0 1 * *", Tokengate.Budgets.ResetWorker},
       # Daily request_logs partition maintenance: create upcoming daily
       # partitions, backfill stray days out of the default partition, drop
       # partitions past retention. (fixes.md C1)
       {"5 0 * * *", Tokengate.Logs.PartitionWorker},
       # Daily audit_logs monthly partition maintenance: create upcoming
       # months, backfill strays out of the default partition, drop months
       # past the ~90-day retention.
       {"10 0 * * *", Tokengate.Auditing.PartitionWorker},
       # Weekly refresh of the provider catalog from models.dev (provider-level
       # data only). The maintenance page can also enqueue it on demand.
       {"30 4 * * 1", Tokengate.Providers.CatalogRefreshWorker}
     ]}
  ],
  # La suma de límites se mantiene cerca del `pool_size: 10` del Repo: cada job
  # en vuelo retiene una conexión mientras corre, así que una suma muy por
  # encima del pool los pone a esperar checkout entre sí y estrella al proxy
  # (auth/budget) detrás de los workers. Antes sumaba 38 (default 10 + logs 8 +
  # webhooks 10 + budgets 5 + notifications 5) con pool 10: la cola `default`
  # sola podía acaparar el pool entero. 15 = default 3 + logs 4 + webhooks 4 +
  # budgets 2 + notifications 2 deja aire para las peticiones del proxy y para
  # ráfagas (un pico de logs dura lo que su insert, no lo que su backoff).
  queues: [default: 3, logs: [limit: 4], webhooks: 4, budgets: 2, notifications: 2]

# At-boot partition ensure (Tokengate.Logs.PartitionWorker.ensure_on_boot/0).
# Disabled in test.exs — fixtures insert arbitrary historical dates that must
# stay in the default partition.
config :tokengate, :partition_boot_ensure, true

# At-boot audit_logs monthly-partition ensure
# (Tokengate.Auditing.PartitionWorker.ensure_on_boot/0). Disabled in test.exs.
config :tokengate, :audit_partition_boot_ensure, true

# Un agregado de stats sin `:from` no significa "todo": significa "lo que
# sobrevivió a la retención" (90 días), y antes se presentaba como el total sin
# avisar. En dev/test levanta (`Logs.ensure_window!/2`) para que un caller nuevo
# falle mientras se escribe; en producción avisa y clampea al corte, porque
# tirar un dashboard es peor que un número parcial avisado.
config :tokengate, :strict_stats_windows, config_env() != :prod

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Filter sensitive parameters out of any request logging (Plug.Logger,
# error reporters, etc.) so secrets never land in logs in plaintext.
config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "token",
  "api_key",
  "client_secret",
  "authorization"
]

# Configure the time zone database for DateTime.shift_zone/3
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# ── Included credential wait + sticky TTL ──────────────────────────────

config :tokengate, :proxy,
  # Per-request cost ceiling (USD) held against the budget on reserve, before
  # the real cost is known.
  #
  # WARNING: this is a HOLD, not the actual cost — the counter is bumped by
  # this amount per in-flight request and settled down afterwards. With N
  # concurrent requests the global daily kill-switch sees ceiling×N, so an
  # oversized ceiling makes the cap fire on traffic alone: at $20, three
  # concurrent requests tripped a $50 daily cap having spent $0 (the falso
  # 402 "Out of credits"). Keep it near a realistic high-percentile request
  # cost, NOT orders of magnitude above it.
  max_request_cost_usd: 1,
  # Default sticky-routing TTL. An explicit
  # model_provider.sticky_ttl_ms overrides it. Routing no longer classifies
  # by billing surface, so there is a single default for every credential.
  sticky_default_ttl_ms: 3 * 60 * 1000,
  # Per-offer cooldown after a best-effort tier (flex/spot) answers 429/5xx:
  # the cascade skips that offer without trying it while the standard offer of
  # the same provider serves with the same credential. Override in runtime
  # with TIER_COOLDOWN_MS.
  tier_cooldown_ms: 30_000

# Conexiones simultáneas por proveedor (Finch llavea por origen: un pool por
# `base_url`). Es el techo de llamadas upstream en vuelo por proveedor.
# Override en runtime con FINCH_POOL_SIZE.
config :tokengate, :finch, pool_size: 150

# Escritura batcheada de `request_logs`. El proceso del request solo encola en
# ETS; el flusher inserta el lote en UN statement y reparte el fan-out (feed en
# vivo + webhooks) por lote, no por fila.
#
# `flush_ms: 0` desactiva el buffer y escribe en el proceso llamador (tests:
# el sandbox de SQL no permite que un GenServer use la conexión del test).
config :tokengate,
       :log_write_buffer,
       flush_ms: 200,
       max_batch: 500,
       max_retries: 3

# Cuánto espera el gateway el PRIMER chunk de un stream antes de dar por
# colgado al upstream y saltar al siguiente: lo fija `runtime.exs`
# (`FIRST_TOKEN_TIMEOUT_MS`, 10s por default). El timeout de lectura completa
# del path non-streaming es `:proxy, :receive_timeout_ms` (120s): cortar una
# completion legítima a los 10s rompería cualquier respuesta larga.

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
