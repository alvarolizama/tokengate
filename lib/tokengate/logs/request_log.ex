defmodule Tokengate.Logs.RequestLog do
  @moduledoc """
  A request log entry for an API request routed through TokenGate.

  This table is a native Postgres RANGE-partitioned table on `inserted_at`
  (daily granularity). It is **append-only** in normal operation: the
  context only inserts and queries — the single deliberate exception is
  `Tokengate.Logs.truncate_request_logs/0` (destructive maintenance
  TRUNCATE).

  ## Cost

  `provider_cost_usd` is the **only** cost field: the amount the upstream
  reported it charged for the request (typically `usage.cost` from
  OpenAI-compatible gateways). When the upstream doesn't report a cost and
  no manual pricing is configured, the value is `0` — honest fallback, no
  phantom costs derived from stale manual pricing tables.

  ### Cost provenance — `cost_source`

  A `$0` on its own is ambiguous, so every new row declares how its cost was
  obtained at INSERT time (append-only: the fact of the moment is written
  once and never corrected later). Four closed values, mirrored by
  `CostCalculator.resolve/2` and stamped by the proxy's write constructors:

    * `upstream`  — the upstream REPORTED the amount (an explicit `0`
      included). The upstream is the source of truth.
    * `manual`    — computed with the manual tariff, even when the amount
      comes out `0` (a zero tariff, or a non-token unit whose quantity is 0).
    * `unpriced`  — the full tariff is missing (or the reported cost arrived
      unparseable): amount `0` with no known price.
    * `none`      — no billable call happened (gateway cache hit, error,
      gate rejection, failed fallback): amount `0` because nothing was
      charged.

  Rows written before the column existed stay `NULL` and are NOT relabelled —
  the honest value for history is not knowing; the NULLs vanish with the
  90-day retention.

  ## Privacy

  This table **never** stores prompt or completion content — only metadata
  (token counts, costs, latency, status). No PII or request/response bodies
  are persisted here.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false

  schema "request_logs" do
    field :id, :binary_id, primary_key: true, autogenerate: true
    field :inserted_at, :utc_datetime, primary_key: true

    # Idempotencia de reintentos Oban (C2): el id del job que insertó la fila.
    # Junto con `inserted_at` (fijado en enqueue) forma la pareja única del
    # índice — NULL en filas históricas, y Postgres trata NULLs como
    # distintos, así que el índice no las toca.
    field :oban_job_id, :integer

    field :model_provider_id, :binary_id
    # La oferta upstream (`provider_models`) que sirvió la request. Sin FK:
    # es evidencia histórica y `model_routes` puede desaparecer.
    field :provider_model_id, :binary_id
    field :credential_id, :binary_id
    field :model_id, :binary_id
    # El usuario dueño de la fila, **en la fila**. Antes el sujeto solo se podía
    # reconstruir por `join` a `group_members`, que es una fila que el cambio de
    # sub borra en cascada; agregar por usuario era además más caro que agregar
    # por servicio (columna directa). Se puebla en la escritura (proxy →
    # `WriteWorker`) y en la DB (trigger + backfill de
    # `20260917033650_add_user_id_to_request_logs`). NULL en las filas de
    # servicio.
    field :user_id, :binary_id
    field :subject_type, :string, default: "user"
    field :model_requested, :string
    field :model_responded, :string
    field :agent_type, :string, default: "unknown"
    field :status_code, :integer
    field :provider_status_code, :integer
    field :error_reason, :string
    field :error_message, :string
    field :prompt_tokens, :integer, default: 0
    field :completion_tokens, :integer, default: 0
    field :cache_read_tokens, :integer, default: 0
    field :cache_creation_tokens, :integer, default: 0
    field :provider_cost_usd, :decimal
    # La procedencia del costo, declarada en la fila por quien la escribe
    # (`upstream`, `manual`, `unpriced`, `none`): separa un `$0` gratis de un
    # `$0` sin precio, un `$0` sin llamada facturable y la NULL histórica.
    field :cost_source, :string
    field :latency_ms, :integer
    field :ttft_ms, :integer
    field :streaming, :boolean, default: false
    # Served from the gateway-local response cache: nothing reached an
    # upstream for this row. `true` ONLY from the cache-hit paths — a default
    # `false` is honest for every row that predates the column.
    field :cache_hit, :boolean, default: false
    field :request_type, :string, default: "chat"
    field :think, :boolean, default: false
    field :effort, :string
    # What the WINNING attempt sent to the wire (nil = no effort on the wire);
    # `effort` keeps the client's intent. The pair makes the operator effort
    # policy's rewrite visible.
    field :effort_applied, :string
    field :api_key_prefix, :string
    # La key que autenticó el request (NULL en el histórico: se agrupa por
    # `api_key_prefix`, que es el puente).
    field :api_key_id, :binary_id
    # Conversation-level cache affinity key (client session_id / hashed
    # conversation opening). NULL when no session could be derived.
    field :session_id, :string

    # ---------------------------------------------------------------------
    # SmartRouter telemetry (S1). `model_id` keeps the model that ACTUALLY
    # served and `model_requested` keeps the alias the client sent ("router"),
    # so every existing aggregate stays correct; these columns are the extra
    # metadata that makes the router auditable.
    # ---------------------------------------------------------------------

    # Joined the router at all. It is the predicate of the ONLY index this wave
    # adds (`request_logs_routed_via_router_inserted_at_idx`, partial).
    field :routed_via_router, :boolean, default: false
    # Resolved logical model name (the alias only lives in `model_requested`).
    field :model_resolved, :string
    # The SmartRouter configuration VERSION that decided this request (the
    # serving Default, or a promoted version). Plain uuid, no FK — router
    # metadata must outlive the version row.
    field :router_config_id, :binary_id
    field :router_use_case_id, :binary_id
    field :router_use_case_key, :string
    field :router_use_case_model_id, :binary_id
    field :router_effort_tier, :string
    # session_pin | rule | fast_path | single_candidate | classifier |
    # fallback_timeout | fallback_error | default
    field :router_decision_source, :string
    # Cost/latency of the DECISION step, kept out of `provider_cost_usd`.
    field :router_decision_ms, :integer
    field :router_decision_cost_usd, :decimal
    # Counterfactual frozen at request time with the baseline lane's rates;
    # NULL when no price could be computed (a saving is never invented).
    field :router_baseline_model_id, :binary_id
    field :router_baseline_cost_usd, :decimal
    # false = the subject spent here only through the router (no direct ACL).
    field :router_direct_access, :boolean
    # Prompt tokens the prompt-saving knobs trimmed from this request.
    field :prompt_tokens_saved_est, :integer
    field :credential_name, :string
    field :client_agent, :string
    field :provider_key_prefix, :string

    belongs_to :group_member, Tokengate.Accounts.GroupMember,
      references: :id,
      foreign_key: :group_member_id,
      type: :binary_id

    belongs_to :service, Tokengate.Accounts.Service,
      references: :id,
      foreign_key: :service_id,
      type: :binary_id

    # La key del cliente que hizo la request. `define_field: false` porque la
    # columna (`api_key_id`) ya está declarada arriba y NO tiene FK: una key
    # borrada deja la fila histórica apuntando a la nada.
    belongs_to :api_key, Tokengate.Accounts.ApiKey,
      references: :id,
      foreign_key: :api_key_id,
      type: :binary_id,
      define_field: false

    # Nombre de esa key en el momento de la request, para pintarlo junto al
    # sujeto sin un preload por fila (las filas en vivo lo traen del payload).
    field :api_key_label, :string, virtual: true

    # `credit_subscription_id` se conserva como evidencia histórica del modelo
    # viejo (su tabla se dropeó), así que la columna se lee como binario crudo:
    # referenciarla como asociación apuntaría a un schema que ya no existe.
    field :credit_subscription_id, :binary_id

    # Qué top-up se debitó en este request (NULL = se debitó el límite del
    # sujeto, o no hubo débito). Convive con `credit_subscription_id`, que se
    # conserva como evidencia del modelo viejo.
    belongs_to :credit_topup, Tokengate.Credits.Topup,
      foreign_key: :credit_topup_id,
      type: :binary_id

    belongs_to :provider, Tokengate.Providers.Provider,
      references: :id,
      foreign_key: :provider_id,
      type: :binary_id
  end

  # `session_id` estaba en el schema y el `WriteWorker` ya lo poblaba, pero
  # faltaba aquí: `cast/3` lo descartaba en silencio en cada INSERT y la
  # analítica de cambio de sesión nunca pudo leerlo. Entra junto con las
  # columnas del router (S1) para que el escritor no tenga que conocer una
  # segunda lista.
  @permitted ~w(id group_member_id user_id service_id subject_type provider_id model_provider_id provider_model_id credential_id model_id
    model_requested model_responded agent_type status_code provider_status_code
    error_reason error_message prompt_tokens completion_tokens cache_read_tokens
    cache_creation_tokens provider_cost_usd cost_source credit_subscription_id credit_topup_id
    latency_ms ttft_ms streaming cache_hit request_type think effort effort_applied api_key_prefix
    credential_name client_agent provider_key_prefix api_key_id session_id inserted_at oban_job_id
    routed_via_router model_resolved router_config_id router_use_case_id router_use_case_key
    router_use_case_model_id router_effort_tier router_decision_source
    router_decision_ms router_decision_cost_usd router_baseline_model_id
    router_baseline_cost_usd router_direct_access prompt_tokens_saved_est)a

  @required ~w(model_requested inserted_at subject_type)a

  # `request_logs.error_message` es `varchar(255)` pero el adapter recorta el
  # mensaje del vendor a 500: cuando el vendor devuelve un texto largo (un
  # envelope de error propio puede rebasar los 380 chars), el INSERT fallaba
  # entero con Postgrex 22001 (`string_data_right_truncation`) y la fila se
  # perdía entre reintentos de Oban — el rechazo desaparecía del dashboard y de
  # la página de Logs. Se recorta en el borde de datos (no en la respuesta al
  # cliente: ahí el detalle largo sirve para diagnosticar) para que TODOS los
  # caminos — éxito con fallback, error final, gate — queden cubiertos igual.
  @error_message_max_bytes 255

  @doc false
  def changeset(request_log, attrs) do
    request_log
    |> cast(attrs, @permitted)
    # Accept legacy `:cost_usd`/`:savings_usd`/`:estimated_cost_usd` keys in
    # attrs (from test fixtures and any external callers written before the
    # 2026-07-30 refactor) and fold them onto the single surviving column
    # `provider_cost_usd`. The keys are applied in list order, so the last
    # non-nil value wins; explicit `provider_cost_usd` always takes precedence.
    |> merge_legacy_cost_keys(attrs)
    |> clamp_error_message()
    |> validate_required(@required)
    |> validate_inclusion(:subject_type, ["user", "service"])
    # El vocabulario cerrado de la procedencia (la DB lo refuerza con un
    # CHECK): nil pasa — es el valor honesto del histórico que no se
    # re-etiqueta.
    |> validate_inclusion(:cost_source, ~w(upstream manual unpriced none))
    |> validate_subject_id()
  end

  defp clamp_error_message(changeset) do
    update_change(changeset, :error_message, &clamp_bytes(&1, @error_message_max_bytes))
  end

  defp clamp_bytes(nil, _max), do: nil

  defp clamp_bytes(message, max) when is_binary(message) do
    if byte_size(message) <= max do
      message
    else
      # El marcador de recorte "…" ocupa 3 bytes en UTF-8: se descuentan del
      # presupuesto o el resultado vuelve a pasarse de la columna.
      truncate_to_bytes(message, max - byte_size("…")) <> "…"
    end
  end

  # Corta a `max` bytes y retrocede hasta el último límite de carácter válido:
  # `binary_part/3` a un offset crudo puede partir un multibyte y dejar UTF-8
  # inválido, que Postgres rechazaría igual (ahora por encoding).
  defp truncate_to_bytes(bin, max) do
    bin
    |> :binary.part(0, min(byte_size(bin), max))
    |> trim_invalid_tail()
  end

  defp trim_invalid_tail(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_invalid_tail(:binary.part(bin, 0, byte_size(bin) - 1))
    end
  end

  # A log must reference its subject: `group_member_id` for users, `service_id`
  # for services. `group_member_id` is nullable at the DB level only so that
  # service rows can store a null — the relevant id is enforced here instead.
  defp validate_subject_id(changeset) do
    case get_field(changeset, :subject_type) do
      "user" -> validate_required(changeset, [:group_member_id])
      "service" -> validate_required(changeset, [:service_id])
      _ -> changeset
    end
  end

  defp merge_legacy_cost_keys(%Ecto.Changeset{} = cs, attrs) do
    case cs.changes do
      %{provider_cost_usd: _} ->
        cs

      _ ->
        for key <- [:cost_usd, :savings_usd, :estimated_cost_usd],
            value = Map.get(attrs, key),
            not is_nil(value),
            reduce: cs do
          acc -> put_change(acc, :provider_cost_usd, value)
        end
    end
  end
end
