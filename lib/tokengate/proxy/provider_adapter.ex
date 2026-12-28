defmodule Tokengate.Proxy.ProviderAdapter do
  @moduledoc """
  Behaviour for upstream LLM provider adapters.

  TokenGate speaks the OpenAI-compatible API shape (`/chat/completions`,
  `/models`) as its lingua franca. Every provider — OpenAI itself or any
  OpenAI-compatible endpoint — is reached through an adapter implementing
  this behaviour. The provider's `base_url` must include the full API base
  path (e.g. `https://api.openai.com/v1`, `https://openrouter.ai/api/v1`);
  the adapter only appends the final endpoint segment. Today only `Tokengate.Proxy.OpenAIAdapter` exists; unknown
  adapter names fall back to it, because the OpenAI-compatible surface is
  the contract every upstream is expected to honour.

  Adapters are responsible for:

    * transparently forwarding the request payload to the upstream — no added
      system prompts, no modified messages, no stripped or injected fields;
    * classifying HTTP and transport errors into failure reasons so the
      circuit breaker and budget machinery can react uniformly;
    * exposing a non-streaming `chat_completion/4`, a streaming
      `stream_chat_completion/4` (SSE), and a `health_check/2`.

  ## Error classification

  The `failure_reason` type is the small set of atoms the rest of TokenGate
  reasons about. Adapters translate provider-specific status codes and
  transport errors into one of these via `classify_status/1` and
  `classify_error/1`.

  ## Shared classification helpers

  `classify_status/1` and `classify_error/1` are module-level functions
  (not callbacks) usable by any adapter implementation and directly testable.
  `dispatch/1` resolves the adapter module for a given provider.
  """

  @type failure_reason ::
          :timeout
          | :gateway_timeout
          | :server_error
          | :rate_limited
          | :client_error
          | :bad_request
          | :connection_error
          | :auth_error
          | :model_not_available
          | :billing_error

  @type chat_result ::
          {:ok, body :: map(), latency_ms :: non_neg_integer(),
           resp_headers :: [{String.t(), String.t()}]}
          | {:error, failure_reason(), status :: non_neg_integer() | nil}

  @doc """
  Sends a non-streaming chat completion request to the provider.

  Returns `{:ok, decoded_body, latency_ms, resp_headers}` on a 2xx response, or
  `{:error, failure_reason, status}` on any failure (non-2xx status,
  timeout, or transport error with `status` set to `nil`).
  """
  @callback chat_completion(
              provider :: map(),
              credential :: map(),
              payload :: map(),
              opts :: keyword()
            ) :: chat_result()

  @doc """
  Starts a streaming chat completion request against the provider.

  Returns `{:ok, pid}` where `pid` is a dedicated process that streams the
  upstream SSE response to the caller. The caller monitors `pid` and
  receives:

    * `{:sse_chunk, binary}` — a raw SSE data payload (the JSON string,
      without the `data: ` prefix). Heartbeats and comments are skipped.
    * `{:sse_done}` — the upstream sent `data: [DONE]`. The stream process
      exits `:normal` immediately after.
    * `{:sse_error, term}` — a transport or parsing failure occurred. The
      stream process ends shortly after.

  First-token and overall stream timeouts are the caller's responsibility,
  not the adapter's.
  """
  @callback stream_chat_completion(
              provider :: map(),
              credential :: map(),
              payload :: map(),
              opts :: keyword()
            ) :: {:ok, pid()} | {:error, failure_reason(), status :: non_neg_integer() | nil}

  @doc """
  Health-checks the provider by hitting its models endpoint.

  Returns `:ok` on a 2xx, or `{:error, failure_reason}` otherwise.
  """
  @callback health_check(provider :: map(), credential :: map()) ::
              :ok | {:error, failure_reason()}

  @doc """
  Generates embeddings via the provider's `/embeddings` endpoint
  (derived from the single `base_url`). The gateway's contract is the
  OpenAI embeddings shape — the adapter translates request and response
  when the provider's dialect needs it.

  Returns the same 4-tuple shape as `chat_completion/4`.
  """
  @callback embeddings(
              provider :: map(),
              credential :: map(),
              payload :: map(),
              opts :: keyword()
            ) ::
              {:ok, body :: map(), latency_ms :: non_neg_integer(),
               resp_headers :: [{String.t(), String.t()}]}
              | {:error, failure_reason(), status :: non_neg_integer() | nil,
                 error_message :: String.t() | nil}

  @doc """
  Posts a passthrough request to one of the provider's non-chat services —
  `:stt`, `:tts`, `:image`.

  The URL is `base_url` + the path the service resolves to (the
  `ProviderPaths` vocabulary: operator override, then catalog hardcode,
  then the generic OpenAI-compatible default). Payload and response are
  forwarded untouched, like `embeddings/4`; cost/usage normalization is
  the caller's, since the shapes differ per service.

  `opts` may carry `:raw_body` + `:content_type`: the request is then sent
  byte-for-byte with the client's own content-type instead of JSON-encoded
  (the multipart stt body cannot be rebuilt), and a non-JSON 2xx response
  is returned as a `Tokengate.Proxy.RawResponse` instead of a decoded map.

  Returns the same 4-tuple shape as `embeddings/4`.
  """
  @callback service_post(
              provider :: map(),
              credential :: map(),
              service :: atom(),
              payload :: map(),
              opts :: keyword()
            ) ::
              {:ok, body :: map() | Tokengate.Proxy.RawResponse.t(),
               latency_ms :: non_neg_integer(), resp_headers :: [{String.t(), String.t()}]}
              | {:error, failure_reason(), status :: non_neg_integer() | nil,
                 error_message :: String.t() | nil}

  @doc """
  Lists the model ids the provider exposes for embeddings. Dialects vary:
  OpenAI-compatible exposes them under `/models`, OpenRouter under
  `/embeddings/models`. Returns `{:ok, [model_id]}` or `{:error, reason}`.
  """
  @callback list_embedding_models(provider :: map(), credential :: map()) ::
              {:ok, [String.t()]} | {:error, failure_reason()}

  @doc """
  Lists the model ids a provider publishes for ONE service, at the endpoint
  `Tokengate.Providers.ServiceModels.discovery/2` names for it (a path, possibly
  with a query string — OpenRouter's is `/models?output_modalities=image`).

  A provider that publishes no per-service catalogue has no such endpoint, so
  this is only ever called when one exists. Returns `{:ok, [model_id]}` or
  `{:error, reason}`, like `list_embedding_models/2`.
  """
  @callback list_service_models(
              provider :: map(),
              credential :: map(),
              endpoint :: String.t()
            ) :: {:ok, [String.t()]} | {:error, failure_reason()}

  @doc """
  Classifies an HTTP status code into a failure reason.

  This is the **status-only** reading: it is what a caller uses when the
  upstream's error body is not available (health checks, model listings) and
  it assumes the worst of a credential-family status.

    * `400` -> `:bad_request` (the provider rejected *this* body for its own
      reasons: an unsupported field or parameter, a limit only that model
      enforces, a prefix over its context window…). The same body can be
      accepted by the next candidate, so the request falls back to it — and
      the rejection carries no consequence for the credential that issued it:
      the breaker never counts it and the credential is never deactivated.
    * `401`, `402`, `403` -> `:auth_error` (credential is bad — disable it
      permanently and fall back to the next provider). An adapter that HAS the
      upstream error body classifies through `classify_response/2` instead:
      a `403` naming a plan/tier/model, or a `402`, is scoped and must not
      disable the whole credential.
    * `429`, `529` -> `:rate_limited` (selects the short rate-limit cooldown
      of the circuit breaker, then falls back).
    * other `4xx` -> `:client_error` (the rejection is not credential-agnostic
      like a caller's `422`: a marketplace's `404` "no available sellers" is
      route-specific, so the cascade tries the next key — but the failure
      never counts against the breaker).
    * `524` -> `:gateway_timeout` (the upstream's own edge/gateway timed the
      request out — Helmcode/NaN document it for oversized audio: the
      provider itself is healthy, so it must not retry the same key nor count
      against the breaker).
    * `5xx` -> `:server_error` (selects the standard circuit-breaker cooldown,
      then falls back).

  `nil` (no status, e.g. transport failure) is not a status and is not
  classified here — see `classify_error/1`.
  """
  @spec classify_status(non_neg_integer()) :: failure_reason()
  def classify_status(400), do: :bad_request
  def classify_status(status) when status in [401, 402, 403], do: :auth_error
  def classify_status(status) when status in [429, 529], do: :rate_limited
  def classify_status(524), do: :gateway_timeout
  def classify_status(status) when status >= 400 and status < 500, do: :client_error
  def classify_status(status) when status >= 500 and status < 600, do: :server_error

  # The scoped-rejection signals an upstream uses when it refuses a MODEL or an
  # ENDPOINT for the credential's plan — not the credential itself. Verified
  # wording: Helmcode/NaN answer `403 tier_restricted` ("Your plan/tier can't
  # access this endpoint or model") and `402` for an exhausted balance
  # (`credits_exhausted`, `subscription_required`, `monthly_cap_reached`).
  @scoped_codes ~w(tier_restricted model_not_allowed model_not_available plan_required)
  @scoped_message ~r/\b(plan|tier|subscription|entitlement)\b|not (included|allowed|available)|does not have access|no access to/

  @doc """
  Classifies a real upstream error RESPONSE: the status plus the provider's
  own error envelope (decoded map, the raw body, or `nil`).

  Status-only (`classify_status/1`) cannot tell a dead key from a lane the
  plan does not include, and that difference decides whether the gateway
  disables a credential or just skips it for one model:

    * `402` -> `:billing_error`. The account is out of balance/quota: the key
      is fine, so the credential is never deactivated; the request falls back.
    * `401`/`403` whose envelope names a plan/tier/model restriction ->
      `:model_not_available`. Only the affected lane/model is out of reach
      (`whisper-1` outside the plan used to disable every lane of the
      provider). Never deactivates the credential.
    * any other `401`/`403` (invalid key, revoked key, IP not allowed) ->
      `:auth_error`, the credential-wide failure that disables it.
    * everything else -> `classify_status/1` unchanged.

  A body the gateway cannot read says nothing about the credential: an
  unreadable `403` is `:server_error` (the breaker counts it, notifies and
  recovers through its probes) instead of disabling a key over a refusal that
  may be model-, tier- or edge-specific. A `401` still disables.
  """
  @spec classify_response(non_neg_integer(), map() | String.t() | nil) :: failure_reason()
  def classify_response(402, _error), do: :billing_error

  def classify_response(status, error) when status in [401, 403] do
    cond do
      scoped_rejection?(error) -> :model_not_available
      status == 403 and waf_challenge?(error) -> :server_error
      # A 403 whose body the gateway could not decode into an envelope says
      # nothing about the credential: disabling the key on it takes every lane
      # of the provider out over a refusal that may be model-, tier- or
      # edge-specific. It counts as a server error instead, so the breaker —
      # which notifies and recovers through its probes — decides. A 401 is
      # unambiguous and still disables.
      status == 403 and not readable_error?(error) -> :server_error
      true -> classify_status(status)
    end
  end

  def classify_response(status, _error), do: classify_status(status)

  # `nil`, the raw string of a non-JSON body, or an empty map: the gateway has
  # no envelope to read.
  defp readable_error?(error) when is_map(error), do: map_size(error) > 0
  defp readable_error?(_error), do: false

  # Un HTML de CDN/WAF (Cloudflare "Just a moment…", nginx/edge 403) NO es una
  # API key revocada ni un fallo permanente del proveedor; tratarlo como
  # :server_error evita desactivar credenciales sanas en Postgres por un hipo
  # temporal del borde.
  defp waf_challenge?(body) when is_binary(body) do
    downcased = String.downcase(body)

    (String.contains?(downcased, "<html") or String.contains?(downcased, "<!doctype html")) and
      (String.contains?(downcased, "cloudflare") or
         String.contains?(downcased, "just a moment") or
         String.contains?(downcased, "attention required") or
         String.contains?(downcased, "access denied") or
         String.contains?(downcased, "cf-ray"))
  end

  defp waf_challenge?(_), do: false

  @doc """
  Extracts `Retry-After` from normalized lowercase response headers into
  milliseconds, or `nil` when absent / unparseable.
  Supports numeric delta-seconds (e.g. `"5"`, `"12.5"`).
  """
  @spec parse_retry_after_ms([{String.t(), String.t()}] | nil) :: pos_integer() | nil
  def parse_retry_after_ms(headers) when is_list(headers) do
    case List.keyfind(headers, "retry-after", 0) do
      {"retry-after", raw} when is_binary(raw) ->
        trimmed = String.trim(raw)

        cond do
          match?({secs, ""} when secs > 0, Float.parse(trimmed)) ->
            {secs, ""} = Float.parse(trimmed)
            max(round(secs * 1_000), 1_000)

          match?({secs, ""} when secs > 0, Integer.parse(trimmed)) ->
            {secs, ""} = Integer.parse(trimmed)
            secs * 1_000

          true ->
            nil
        end

      _ ->
        nil
    end
  end

  def parse_retry_after_ms(_), do: nil

  defp scoped_rejection?(%{} = error) do
    scoped_text?(Map.get(error, "code")) or scoped_text?(Map.get(error, "message"))
  end

  defp scoped_rejection?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = error}} -> scoped_rejection?(error)
      {:ok, %{} = other} -> scoped_rejection?(other)
      _ -> scoped_text?(body)
    end
  end

  defp scoped_rejection?(_error), do: false

  defp scoped_text?(text) when is_binary(text) do
    downcased = String.downcase(text)

    Enum.any?(@scoped_codes, &String.contains?(downcased, &1)) or
      Regex.match?(@scoped_message, downcased)
  end

  defp scoped_text?(_text), do: false

  @doc """
  Classifies a transport or Finch error into a failure reason.

  Timeout-related reasons map to `:timeout`; everything else (connection
  refused, DNS failure, TLS error, etc.) maps to `:connection_error`.
  Handles `Mint.TransportError`, `Finch.TransportError`, `Finch.Error`
  (whose `reason` may be `:request_timeout`), and bare atoms/tuples.
  """
  @spec classify_error(term()) :: failure_reason()
  def classify_error(%Mint.TransportError{reason: reason}), do: classify_reason(reason)
  def classify_error(%Finch.TransportError{reason: reason}), do: classify_reason(reason)
  def classify_error(%Finch.Error{reason: reason}), do: classify_reason(reason)

  def classify_error({:transport_error, reason}), do: classify_reason(reason)
  def classify_error(reason) when is_atom(reason), do: classify_reason(reason)
  def classify_error(_other), do: :connection_error

  @timeout_reasons [:timeout, :timeout_value, :connect_timeout, :handshake_timeout]

  defp classify_reason(reason) when reason in @timeout_reasons, do: :timeout
  defp classify_reason(:request_timeout), do: :timeout
  defp classify_reason(_reason), do: :connection_error

  @doc """
  The provider's ORIGIN plus an absolute path: `https://host/api/v1/...`.

  A provider's `base_url` carries the API base path (`…/compatible-mode/v1`),
  and a dialect whose services live on the SAME host under a different root
  (`/api/v1`) needs the host, not the base path. This keeps the configured
  scheme/host/port and swaps the path.

  Falls back to the path itself when `base_url` is not a URL, so a caller
  never builds `"#{nil}/api/v1"`.

      iex> Tokengate.Proxy.ProviderAdapter.origin_url(%{base_url: "https://h.example/compatible-mode/v1"}, "/api/v1/x")
      "https://h.example/api/v1/x"

      iex> Tokengate.Proxy.ProviderAdapter.origin_url(%{base_url: "http://localhost:8080/v1"}, "/api/v1/x")
      "http://localhost:8080/api/v1/x"

      iex> Tokengate.Proxy.ProviderAdapter.origin_url(%{}, "/api/v1/x")
      "/api/v1/x"
  """
  @spec origin_url(map() | nil, String.t()) :: String.t()
  def origin_url(provider, path) do
    base =
      Map.get(provider || %{}, :base_url) || Map.get(provider || %{}, "base_url") || ""

    case URI.parse(base) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        port_fragment = if port in [80, 443, nil], do: "", else: ":#{port}"
        "#{scheme}://#{host}#{port_fragment}#{path}"

      _ ->
        path
    end
  end

  @doc """
  Classifies an exception **raised** by `Finch.request/3` (as opposed to the
  `{:error, _}` it returns) into a failure reason, or `nil` when the exception
  is not Finch's and must keep propagating.

  `Finch.HTTP1.Pool` does not return an error for a pool-checkout timeout: it
  re-raises NimblePool's exit as a `RuntimeError` whose message is the only
  signal available ("Finch was unable to provide a connection within the
  timeout due to excess queuing for connections…"). `Finch` also *raises*
  `%Finch.Error{reason: :pool_not_available}` when the pool is not up. Both are
  ordinary transport failures from the gateway's point of view, so they are
  normalized here and the caller turns them into `{:error, reason}` like any
  other connection failure.

  Returning `nil` is the contract for "not mine": the caller re-raises, so a
  genuine bug in our own code is never swallowed as a provider error.
  """
  @spec classify_raise(Exception.t()) :: failure_reason() | nil
  def classify_raise(%Finch.Error{reason: reason}), do: classify_reason(reason)

  def classify_raise(%RuntimeError{message: message}) when is_binary(message) do
    if pool_checkout_timeout?(message), do: :connection_error, else: nil
  end

  def classify_raise(_exception), do: nil

  # El mensaje es la ÚNICA señal que Finch da de un checkout agotado (no hay
  # struct propio): se ancla en el texto estable del vendor
  # (`deps/finch/lib/finch/http1/pool.ex`, rama `{:timeout, {NimblePool,
  # :checkout, _}}`). Si Finch cambia la redacción, esto devuelve `nil` y el
  # raise vuelve a propagarse — preferimos un crash visible a tragarse un error
  # desconocido como si fuera del proveedor.
  defp pool_checkout_timeout?(message), do: String.contains?(message, "excess queuing")

  @doc """
  Resolves the adapter module for a provider.

  Resolution order: an explicit `:dialect` field on the provider map wins
  (`"openrouter"` → `OpenRouterAdapter`, `"openai"` → `OpenAIAdapter`);
  everything else — module atoms, `adapter`/`name` strings, nil — falls
  back through the legacy name-based resolution to `OpenAIAdapter`, the
  lingua franca.
  """
  @spec dispatch(atom() | String.t() | map() | nil) :: module()
  def dispatch(module) when is_atom(module) and not is_nil(module) do
    if Code.ensure_loaded?(module), do: module, else: resolve(nil)
  end

  def dispatch(%{dialect: "openrouter"}), do: Tokengate.Proxy.OpenRouterAdapter
  def dispatch(%{dialect: "dashscope"}), do: Tokengate.Proxy.DashScopeAdapter
  def dispatch(%{dialect: "token_plan"}), do: Tokengate.Proxy.TokenPlanAdapter
  def dispatch(%{dialect: "typesafe"}), do: Tokengate.Proxy.TypeSafeAdapter
  def dispatch(%{dialect: "openai"}), do: Tokengate.Proxy.OpenAIAdapter
  def dispatch(%{"dialect" => "openrouter"}), do: Tokengate.Proxy.OpenRouterAdapter
  def dispatch(%{"dialect" => "dashscope"}), do: Tokengate.Proxy.DashScopeAdapter
  def dispatch(%{"dialect" => "token_plan"}), do: Tokengate.Proxy.TokenPlanAdapter
  def dispatch(%{"dialect" => "typesafe"}), do: Tokengate.Proxy.TypeSafeAdapter
  def dispatch(%{"dialect" => "openai"}), do: Tokengate.Proxy.OpenAIAdapter

  def dispatch(%{adapter: adapter}) when is_binary(adapter), do: resolve(adapter)

  def dispatch(%{adapter: adapter}) when is_atom(adapter) and not is_nil(adapter),
    do: resolve(adapter)

  def dispatch(%{name: name}) when is_binary(name), do: resolve(name)
  def dispatch(name) when is_binary(name), do: resolve(name)
  def dispatch(_), do: Tokengate.Proxy.OpenAIAdapter

  defp resolve("openai"), do: Tokengate.Proxy.OpenAIAdapter
  defp resolve("openai-compatible"), do: Tokengate.Proxy.OpenAIAdapter
  defp resolve("OpenAI"), do: Tokengate.Proxy.OpenAIAdapter
  defp resolve(:openai), do: Tokengate.Proxy.OpenAIAdapter
  defp resolve(:openai_compatible), do: Tokengate.Proxy.OpenAIAdapter
  defp resolve(_), do: Tokengate.Proxy.OpenAIAdapter
end
