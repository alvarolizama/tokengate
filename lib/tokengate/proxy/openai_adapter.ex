defmodule Tokengate.Proxy.OpenAIAdapter do
  @moduledoc """
  OpenAI-compatible provider adapter.

  Talks to any endpoint exposing the OpenAI Chat Completions surface:
  `POST /chat/completions` and `GET /models`. The provider's `base_url`
  must include the full API base path (e.g. `https://api.openai.com/v1`,
  `https://openrouter.ai/api/v1`) — the adapter only appends the final
  endpoint segment. The adapter is a thin transport layer — the request
  payload is encoded and forwarded **exactly
  as received**. No system prompts are injected, no messages are modified,
  no fields are stripped or added. Two mutations are sanctioned:

    * enforcing `stream: true` on the streaming path, because that flag is
      what activates the SSE transport — the caller already sets it, and the
      adapter only ensures it is present so a misconfigured caller still gets
      a stream rather than a buffered body;
    * `Tokengate.Proxy.RequestPayload.strip_nulls/1`, which drops top-level
      keys whose value is an explicit `null`: SDKs serialise unused knobs as
      null and a strict upstream answers 400 for them.
      Nested nulls are left alone — `messages` uses them meaningfully.

  Embeddings follow the passthrough rule: the payload is
  forwarded exactly as received and the upstream response is returned
  untouched. TokenGate only authenticates with the provider's API key — it
  never translates request or response shapes.

  Uses `Tokengate.Finch` for all HTTP. Streaming needs raw chunk control
  (SSE framing), so the adapter calls `Finch.stream_while/5` directly rather
  than going through `Finch.request/3`.
  """

  @behaviour Tokengate.Proxy.ProviderAdapter
  alias Tokengate.Proxy.ProviderAdapter
  alias Tokengate.Proxy.RawResponse
  alias Tokengate.Proxy.RequestPayload

  @default_receive_timeout 180_000

  ## Public API ###############################################################

  @doc """
  Scrubs secrets from a provider error message and truncates it to the size
  the gateway persists.

  This is the exact transform the adapter applies to upstream error envelopes
  before they reach a request log; exposing it keeps every persisted error
  message (logs and breaker events alike) in one vocabulary.

  Pass the real `api_key` used for the call to redact its exact value too
  (not only prefix-shaped tokens); `/1` keeps the prefix-pattern-only contract.
  """
  @spec scrub_error_message(String.t() | nil) :: String.t() | nil
  def scrub_error_message(message), do: scrub_error_message(message, nil)

  @spec scrub_error_message(String.t() | nil, String.t() | nil) :: String.t() | nil
  def scrub_error_message(message, api_key) when is_binary(message),
    do: sanitize_msg(message, api_key)

  def scrub_error_message(nil, _api_key), do: nil

  @doc """
  The exact JSON body the adapter sends for `payload`: top-level `null`s
  dropped, then encoded once. Callers that retry the same route can compute it
  once and pass it as `:encoded_body` to avoid re-encoding per attempt.
  """
  @spec encode_body(map()) :: binary()
  def encode_body(payload) when is_map(payload), do: encode(payload)

  @doc """
  The exact JSON body the streaming path sends for `payload`: enforces
  `stream: true`, drops top-level `null`s, then encodes once. Byte-identical
  to what `stream_chat_completion/4` builds when `:encoded_body` is omitted.
  """
  @spec build_stream_body(map()) :: binary()
  def build_stream_body(payload) when is_map(payload) do
    payload |> prepare_stream_body() |> Jason.encode!()
  end

  # The map the streaming path encodes: `stream: true` enforced, top-level
  # nulls dropped. Shared by `build_stream_body/1` and the legacy path so both
  # always encode the same bytes.
  defp prepare_stream_body(payload) do
    payload |> Map.put("stream", true) |> RequestPayload.strip_nulls()
  end

  @impl true
  def chat_completion(provider, credential, payload, opts \\ []) do
    post_json(
      provider,
      credential,
      service_path(provider, :chat),
      payload,
      opts
    )
  end

  @doc """
  Generates embeddings via the provider's `/embeddings` endpoint — always
  derived from the single `base_url`; per-endpoint URL overrides are gone.
  The payload is forwarded exactly as received — input may be a string,
  list of strings, or provider-specific multimodal blocks — and the
  upstream response is returned untouched. TokenGate only authenticates
  with the provider's API key.
  """
  @impl true
  def embeddings(provider, credential, payload, opts \\ []) do
    post_json(
      provider,
      credential,
      service_path(provider, :embeddings),
      payload,
      opts
    )
  end

  @doc """
  Lists the provider's embedding model ids from the default OpenAI
  surface (`/models`). Dialects with a separate embedding catalogue
  (OpenRouter) override this in their adapter.
  """
  @impl true
  def list_embedding_models(provider, credential) do
    list_models_at(provider, credential, "/models")
  end

  @doc """
  Lists the model ids this provider publishes for ONE service.

  `endpoint` is the one `Tokengate.Providers.ServiceModels.discovery/2` names
  (OpenRouter's services live behind `/models?output_modalities=…`); a dialect
  with no such endpoint never reaches here. Same engine as `list_models_at/3`,
  which already tolerates a query string in the path.
  """
  @impl true
  def list_service_models(provider, credential, endpoint) do
    list_models_at(provider, credential, endpoint)
  end

  @doc """
  Posts a passthrough request to one of the provider's non-chat services:
  `:stt` (`/audio/transcriptions`), `:tts` (`/audio/speech`) or
  `:image` (`/images/generations`).

  Same rule as embeddings: the payload is forwarded exactly as received and
  the upstream response is returned untouched. The only thing this adapter
  contributes is the URL — `base_url` + the path `ProviderPaths` resolves
  for that service (operator override → catalog hardcode → generic
  OpenAI-compatible default), or an absolute URL from any of those tiers,
  used as-is.

  `opts` may carry `:raw_body` (a binary) plus `:content_type` (the client's
  own header): the request is then forwarded byte-for-byte with that
  content-type instead of being JSON-encoded — the canonical
  `/audio/transcriptions` body is `multipart/form-data` and cannot be
  rebuilt from its parsed fields. A non-JSON 2xx response (audio bytes, an
  asset) comes back as a `Tokengate.Proxy.RawResponse` carrying the
  upstream's own content-type; JSON responses keep being decoded to a map.
  """
  @impl true
  def service_post(provider, credential, service, payload, opts \\ []) do
    post_payload(provider, credential, service_path(provider, service), payload, opts)
  end

  @doc """
  Lists model ids from an arbitrary path segment under the provider's
  base_url — the shared engine behind `list_models/2` and the dialect
  adapters' `list_embedding_models/2`.
  """
  def list_models_at(provider, credential, path) do
    url = build_url(provider, path)
    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    request = Finch.build(:get, url, headers(api_key))

    case checked_request(request, @default_receive_timeout) do
      {:ok, %Finch.Response{status: status, body: resp_body}} when status in 200..299 ->
        decoded = decode!(resp_body)
        {:ok, extract_model_ids(decoded)}

      {:ok, %Finch.Response{status: status}} ->
        {:error, ProviderAdapter.classify_status(status)}

      {:error, error} ->
        {:error, ProviderAdapter.classify_error(error)}
    end
  end

  # Shared non-streaming POST transport: identical headers, timeout and
  # error classification regardless of the endpoint segment. The URL is
  # base_url + the service path (see service_path/3).
  defp post_json(provider, credential, path, payload, opts) do
    url = build_url(provider, path)

    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    receive_timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
    forwarded_headers = Keyword.get(opts, :forwarded_headers, %{})
    body = encoded_body(opts) || encode(payload)

    request =
      Finch.build(:post, url, headers(api_key, forwarded_headers), body)

    start = System.monotonic_time(:millisecond)

    case checked_request(request, receive_timeout) do
      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}}
      when status in 200..299 ->
        latency = System.monotonic_time(:millisecond) - start
        decoded = decode!(resp_body)
        {:ok, decoded, latency, normalize_headers(resp_headers)}

      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}} ->
        maybe_stash_retry_after(normalize_headers(resp_headers))

        {:error,
         ProviderAdapter.classify_response(status, error_envelope(resp_body) || resp_body),
         status, extract_error_message(resp_body, api_key)}

      {:error, error} ->
        # Transport failures (timeouts, refused connections, DNS…) have no
        # upstream status and no body. Normalize to the same 4-tuple shape
        # as status-based errors so callers' case clauses don't miss them.
        {:error, ProviderAdapter.classify_error(error), nil, nil}
    end
  end

  # Non-streaming POST for the path-routed services (`service_post/5`).
  # Same transport as `post_json/5` with the two differences real media
  # passthrough needs:
  #
  #   * a `:raw_body` in `opts` is forwarded byte-for-byte with the client's
  #     own content-type — the multipart stt body cannot be rebuilt from its
  #     parsed fields, so it is never JSON-encoded;
  #   * a 2xx response that is not JSON (audio bytes, an asset) is returned
  #     as a `RawResponse` with the upstream's own content-type, instead of
  #     being degraded to `%{}` by `decode!/1`.
  defp post_payload(provider, credential, path, payload, opts) do
    url = build_url(provider, path)

    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    receive_timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
    forwarded_headers = Keyword.get(opts, :forwarded_headers, %{})
    {body, content_type} = request_body(payload, opts)

    request =
      Finch.build(:post, url, headers(api_key, forwarded_headers, content_type), body)

    start = System.monotonic_time(:millisecond)

    case checked_request(request, receive_timeout) do
      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}}
      when status in 200..299 ->
        latency = System.monotonic_time(:millisecond) - start
        resp_headers = normalize_headers(resp_headers)
        {:ok, decode_service_body(resp_body, resp_headers), latency, resp_headers}

      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}} ->
        maybe_stash_retry_after(normalize_headers(resp_headers))

        {:error,
         ProviderAdapter.classify_response(status, error_envelope(resp_body) || resp_body),
         status, extract_error_message(resp_body, api_key)}

      {:error, error} ->
        {:error, ProviderAdapter.classify_error(error), nil, nil}
    end
  end

  @doc """
  Authenticated JSON POST with EXTRA request headers — for upstreams whose
  native services need protocol headers (DashScope async: `X-DashScope-Async`).
  Same 4-tuple contract as `service_post/5`.
  """
  def post_json_with_headers(provider, credential, path, payload, extra_headers, opts \\ []) do
    url = build_url(provider, path)

    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    receive_timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
    forwarded_headers = Keyword.get(opts, :forwarded_headers, %{})
    body = encoded_body(opts) || encode(payload)

    base = headers(api_key, forwarded_headers, "application/json")

    request = Finch.build(:post, url, base ++ extra_headers, body)

    start = System.monotonic_time(:millisecond)

    case checked_request(request, receive_timeout) do
      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}}
      when status in 200..299 ->
        latency = System.monotonic_time(:millisecond) - start
        {:ok, decode!(resp_body), latency, normalize_headers(resp_headers)}

      {:ok, %Finch.Response{status: status, body: resp_body, headers: resp_headers}} ->
        maybe_stash_retry_after(normalize_headers(resp_headers))

        {:error,
         ProviderAdapter.classify_response(status, error_envelope(resp_body) || resp_body),
         status, extract_error_message(resp_body, api_key)}

      {:error, error} ->
        {:error, ProviderAdapter.classify_error(error), nil, nil}
    end
  end

  # A raw body wins: those bytes and that content-type are the client's own,
  # forwarded as received. Without one the payload is JSON as always.
  defp request_body(payload, opts) do
    case Keyword.get(opts, :raw_body) do
      raw when is_binary(raw) ->
        {raw, Keyword.get(opts, :content_type) || "application/octet-stream"}

      _ ->
        {encoded_body(opts) || encode(payload), "application/json"}
    end
  end

  # An already-encoded JSON body (computed once per route by the proxy) wins
  # over re-encoding the payload on every retry.
  defp encoded_body(opts) do
    case Keyword.get(opts, :encoded_body) do
      body when is_binary(body) -> body
      _ -> nil
    end
  end

  # Encodes the outbound payload, dropping top-level `null`s first: SDKs
  # serialise the knobs they do not use as null and strict upstreams 400 on
  # them (see `Tokengate.Proxy.RequestPayload`). A raw body never reaches
  # here — those bytes go upstream untouched.
  defp encode(payload) do
    payload
    |> RequestPayload.strip_nulls()
    |> Jason.encode!()
  end

  # `Finch.request/3` RAISES in two cases that the `{:error, error}` clause of
  # every caller below would otherwise miss entirely, and the request died as an
  # unclassified 500 (Plug's HTML error page in dev) with NO request_logs row —
  # the failure vanished from the dashboard:
  #
  #   * pool checkout timeout under saturation: `Finch.HTTP1.Pool` re-raises
  #     NimblePool's exit as a generic `%RuntimeError{}` ("unable to provide a
  #     connection within the timeout due to excess queuing…");
  #   * `%Finch.Error{reason: :pool_not_available}` when the pool is not up.
  #
  # Both are transport failures, so they are normalized to the same
  # `{:error, reason}` shape and the normal matrix takes over (breaker,
  # per-provider retries, fallback, log row). Anything else keeps raising:
  # `classify_raise/1` returns nil for exceptions it does not own.
  defp checked_request(request, receive_timeout) do
    Finch.request(request, finch_name(), receive_timeout: receive_timeout)
  rescue
    e in [Finch.Error, RuntimeError] ->
      case ProviderAdapter.classify_raise(e) do
        nil -> reraise e, __STACKTRACE__
        reason -> {:error, reason}
      end
  end

  # 2xx response of a service: JSON decodes to a map as always; anything else
  # (audio bytes, an image asset) is kept byte-for-byte together with
  # the upstream's content-type so the controller can hand it to the client.
  # An empty body keeps the historical `%{}`.
  #
  # Only a JSON OBJECT/ARRAY is a decoded body. A `text/plain` transcript that
  # happens to be valid JSON (`"123"`, `"true"`, `"hola"`) stays raw bytes: it
  # is text the client asked to receive verbatim, and decoding it used to answer
  # a number/boolean (or a JSON-encoded string) in its place.
  defp decode_service_body("", _resp_headers), do: %{}

  defp decode_service_body(resp_body, resp_headers) do
    case Jason.decode(resp_body) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) ->
        decoded

      _ ->
        %RawResponse{body: resp_body, content_type: response_content_type(resp_headers)}
    end
  end

  defp response_content_type(resp_headers) do
    case List.keyfind(resp_headers, "content-type", 0) do
      {"content-type", value} -> value
      _ -> nil
    end
  end

  @impl true
  def stream_chat_completion(provider, credential, payload, opts \\ []) do
    url = chat_completions_url(provider)
    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    receive_timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
    forwarded_headers = Keyword.get(opts, :forwarded_headers, %{})

    # Enforce stream: true. The caller is expected to set it (passthrough),
    # but a missing flag would silently produce a buffered body instead of an
    # SSE stream, so we make sure it is present. A pre-encoded body (computed
    # once per route by the proxy from `build_stream_body/1`) is sent as-is.
    body = encoded_body(opts) || Jason.encode!(prepare_stream_body(payload))

    request =
      Finch.build(:post, url, headers(api_key, forwarded_headers), body)

    caller = self()

    {:ok, pid} =
      Task.start(fn ->
        acc = %{
          caller: caller,
          buffer: "",
          done: false,
          status: nil,
          headers: [],
          error_status: nil,
          error_body: ""
        }

        result =
          try do
            Finch.stream_while(
              request,
              finch_name(),
              acc,
              fn entry, acc ->
                case entry do
                  {:status, status} when status in 200..299 ->
                    {:cont, %{acc | status: status}}

                  # Non-2xx: the body is a JSON error envelope. Do NOT halt on
                  # the status — keep reading so the provider's message can be
                  # extracted (Fireworks names the offending field there).
                  # Halting at the status used to discard it, leaving every
                  # upstream 4xx logged with a NULL error_message.
                  {:status, status} ->
                    {:cont, %{acc | status: status, error_status: status}}

                  {:headers, headers} ->
                    normalized = normalize_headers(headers)
                    send(caller, {:sse_headers, normalized})
                    {:cont, %{acc | headers: normalized}}

                  {:data, data} ->
                    if acc.error_status do
                      # Cap error body at 8 KB so giant CDN/502 HTML pages don't
                      # bloat RAM before extract_error_message truncates to 500B.
                      next_body =
                        if byte_size(acc.error_body) < 8_192 do
                          acc.error_body <>
                            binary_part(
                              data,
                              0,
                              min(byte_size(data), 8_192 - byte_size(acc.error_body))
                            )
                        else
                          acc.error_body
                        end

                      {:cont, %{acc | error_body: next_body}}
                    else
                      case forward_sse(acc, data) do
                        {:cont, acc} -> {:cont, acc}
                        {:halt, acc} -> {:halt, acc}
                      end
                    end

                  {:trailers, _trailers} ->
                    {:cont, acc}
                end
              end,
              receive_timeout: receive_timeout
            )
          rescue
            # El checkout del pool también revienta en el path de streaming
            # (mismo raise de Finch: ver `checked_request/2`). Sin este rescue el
            # Task moría y el `{:DOWN, _, _, _, {excepción, stack}}` viajaba como
            # `reason` hasta `error_details/1`, que hace `to_string/1` sobre él:
            # 500 sin fila en logs. Aquí vuelve como el mismo tuple que ya
            # manejan los callers (`{:error, reason, acc}`).
            e in [Finch.Error, RuntimeError] ->
              case ProviderAdapter.classify_raise(e) do
                nil -> reraise e, __STACKTRACE__
                reason -> {:error, reason, acc}
              end
          end

        case result do
          {:ok, %{error_status: status} = acc} when is_integer(status) ->
            send(
              caller,
              {:sse_error,
               {ProviderAdapter.classify_response(status, acc.error_body), status,
                extract_error_message(acc.error_body, api_key)}}
            )

          {:ok, acc} ->
            flush_remaining(acc)

          {:error, error, _acc} ->
            send(caller, {:sse_error, ProviderAdapter.classify_error(error)})
        end
      end)

    {:ok, pid}
  end

  @impl true
  def health_check(provider, credential) do
    url = models_url(provider)
    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    request = Finch.build(:get, url, headers(api_key))

    case checked_request(request, @default_receive_timeout) do
      {:ok, %Finch.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Finch.Response{status: status}} ->
        {:error, ProviderAdapter.classify_status(status)}

      {:error, error} ->
        {:error, ProviderAdapter.classify_error(error)}
    end
  end

  @doc """
  Fetches the list of available model IDs from the provider's `/models`
  endpoint. Returns `{:ok, [model_id, ...]}` on success or
  `{:error, reason}` on failure.
  """
  def list_models(provider, credential) do
    url = models_url(provider)
    api_key = Map.get(credential, :api_key_encrypted) || Map.get(credential, "api_key_encrypted")
    request = Finch.build(:get, url, headers(api_key))

    case checked_request(request, @default_receive_timeout) do
      {:ok, %Finch.Response{status: status, body: resp_body}} when status in 200..299 ->
        decoded = decode!(resp_body)
        models = extract_model_ids(decoded)
        {:ok, models}

      {:ok, %Finch.Response{status: status}} ->
        {:error, ProviderAdapter.classify_status(status)}

      {:error, error} ->
        {:error, ProviderAdapter.classify_error(error)}
    end
  end

  defp extract_model_ids(%{"data" => models}) when is_list(models) do
    models
    |> Enum.map(fn m -> Map.get(m, "id") end)
    |> Enum.filter(&is_binary/1)
    |> Enum.sort()
  end

  defp extract_model_ids(_), do: []

  ## SSE helpers ##############################################################

  # Forwards accumulated SSE data lines to the caller, handling the framing
  # where events are separated by blank lines ("\n\n"). Returns {:cont, acc}
  # to keep streaming or {:halt, acc} when [DONE] is seen.
  defp forward_sse(acc, data) do
    buffer = acc.buffer <> data
    # Split on the SSE event delimiter. Keep any trailing partial event in
    # the buffer for the next chunk.
    {events, rest} = split_events(buffer)

    acc = %{acc | buffer: rest}

    case Enum.reduce_while(events, acc, fn event, acc ->
           case handle_event(event, acc) do
             {:cont, acc} -> {:cont, acc}
             {:halt, acc} -> {:halt, acc}
           end
         end) do
      {:halt, acc} -> {:halt, acc}
      acc -> {:cont, acc}
    end
  end

  # Splits the buffer on "\n\n", returning complete events and the trailing
  # remainder. Handles both "\n\n" and "\r\n\r\n" delimiters.
  defp split_events(buffer) do
    normalized = String.replace(buffer, "\r\n", "\n")
    parts = String.split(normalized, "\n\n", parts: :infinity)
    {events, rest} = Enum.split(parts, -1)
    {events, List.first(rest) || ""}
  end

  # Processes a single SSE event (one or more lines). Data lines start with
  # "data: ". Comment/heartbeat lines start with ":" and are skipped.
  defp handle_event(event, acc) do
    data_lines =
      event
      |> String.split("\n", trim: true)
      |> Enum.filter(&data_line?/1)
      |> Enum.map(&extract_data/1)

    case data_lines do
      [] ->
        {:cont, acc}

      lines ->
        data = Enum.join(lines, "\n")

        cond do
          String.trim(data) == "[DONE]" ->
            send(acc.caller, {:sse_done})
            {:halt, %{acc | done: true}}

          String.trim(data) == "" ->
            {:cont, acc}

          true ->
            send(acc.caller, {:sse_chunk, data})
            {:cont, acc}
        end
    end
  end

  defp data_line?("data:" <> _rest), do: true
  defp data_line?("data: " <> _rest), do: true
  defp data_line?(": " <> _), do: false
  defp data_line?(":" <> _), do: false
  defp data_line?(_), do: false

  defp extract_data("data:" <> rest), do: String.trim_leading(rest, " ")
  defp extract_data("data: " <> rest), do: rest
  defp extract_data(line), do: line

  # Flushes any remaining buffered SSE data when the stream completes
  # normally.
  defp flush_remaining(acc) do
    if acc.done do
      :ok
    else
      case String.trim(acc.buffer) do
        "" ->
          send(acc.caller, {:sse_done})

        data ->
          # Try to forward any trailing event that didn't end with \n\n.
          handle_event(data, acc)
          send(acc.caller, {:sse_done})
      end
    end
  end

  ## URL & header helpers #####################################################

  defp chat_completions_url(provider) do
    build_url(provider, service_path(provider, :chat))
  end

  defp models_url(provider) do
    build_url(provider, service_path(provider, :models))
  end

  # Per-service path, resolved in three tiers (`ProviderPaths`): the
  # provider's own override, the catalog code override, then the generic
  # OpenAI-compatible default. Identity is code, not row data, so an exotic
  # endpoint travels with the release while the operator can still point a
  # service at a different path without one.
  defp service_path(provider, service) do
    Tokengate.Providers.ProviderPaths.resolve(provider, service) || default_service_path(service)
  end

  # Last resort for a service outside the `ProviderPaths` vocabulary: the
  # adapter still books a sane URL instead of crashing on nil.
  defp default_service_path(:chat), do: "/chat/completions"
  defp default_service_path(:models), do: "/models"
  defp default_service_path(:embeddings), do: "/embeddings"
  defp default_service_path(:rerank), do: "/rerank"
  defp default_service_path(_service), do: "/"

  defp base_url(provider) do
    (Map.get(provider, :base_url) || Map.get(provider, "base_url") || "")
    |> String.trim_trailing("/")
  end

  # Builds a URL from a provider and a path segment. If the path is already
  # an absolute URL (https://...), returns it directly — a provider whose
  # service lives on another host declares it that way in
  # `Catalog.@customizations` (`:paths`).
  defp build_url(_provider, "http://" <> _ = url), do: url
  defp build_url(_provider, "https://" <> _ = url), do: url
  defp build_url(provider, path), do: base_url(provider) <> path

  # Includes "idempotency-key": the gateway generates one per client request
  # (see ProxyController) and reuses it across retries/fallbacks. Includes
  # "x-session-id" (OpenRouter sticky routing) and "x-session-affinity"
  # (a stable key hint) so providers running prefix caching group a
  # conversation's requests onto the replica that already holds their
  # cached prefix.
  @forwarded_header_keys ~w(user-agent http-referer x-title idempotency-key x-session-id x-session-affinity)

  defp headers(api_key) do
    headers(api_key, %{}, "application/json")
  end

  defp headers(api_key, forwarded_headers) when is_map(forwarded_headers) do
    headers(api_key, forwarded_headers, "application/json")
  end

  # The content-type is a parameter because the raw passthrough of the path
  # services must forward the client's OWN header (e.g. the multipart
  # boundary of an audio upload), never a guessed JSON one. `authorization`
  # and `content-type` are always resolved here, inside the adapter.
  defp headers(api_key, forwarded_headers, content_type) when is_map(forwarded_headers) do
    base = [
      {"content-type", content_type},
      {"authorization", "Bearer #{api_key}"}
    ]

    forwarded =
      @forwarded_header_keys
      |> Enum.reduce([], fn key, acc ->
        case Map.get(forwarded_headers, key) do
          nil -> acc
          value -> [{key, value} | acc]
        end
      end)

    base ++ forwarded
  end

  defp finch_name, do: Tokengate.Finch

  # Normalizes Finch's header format (which may return charlists or binaries
  # depending on HTTP version) into a list of lowercase {binary, binary} tuples.
  # This ensures consistent header lookups downstream (e.g. cost extraction
  # from x-litellm-response-cost).
  defp normalize_headers(headers) do
    Enum.map(headers, fn
      {k, v} when is_list(k) -> {String.downcase(to_string(k)), to_string(v)}
      {k, v} when is_binary(k) -> {String.downcase(k), to_string(v)}
      other -> other
    end)
  end

  defp decode!(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> %{}
    end
  end

  # Extract a human-readable error message from the provider's error body.
  # Providers return different shapes; we try the most common ones.
  # The message is scrubbed before returning: some providers (notably
  # OpenAI) echo a fragment of the offending API key in their 401 error
  # envelope, and this message is persisted to request_logs and surfaced in
  # the logs page.
  defp extract_error_message(body, api_key) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"message" => msg}}} when is_binary(msg) -> sanitize_msg(msg, api_key)
      {:ok, %{"error" => msg}} when is_binary(msg) -> sanitize_msg(msg, api_key)
      {:ok, %{"message" => msg}} when is_binary(msg) -> sanitize_msg(msg, api_key)
      {:ok, %{"detail" => msg}} when is_binary(msg) -> sanitize_msg(msg, api_key)
      _ -> nil
    end
  end

  defp extract_error_message(_body, _api_key), do: nil

  # The provider's error envelope as a map, which is what
  # `ProviderAdapter.classify_response/2` reads: `error.code` / `error.message`
  # decide whether a 401/403 is scoped to a model or plan (do not disable the
  # credential) or means the key itself is dead. An unreadable body is nil and
  # the classifier stays conservative.
  defp error_envelope(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{} = error}} -> error
      {:ok, %{} = other} -> other
      _ -> nil
    end
  end

  defp error_envelope(_body), do: nil

  # Redact BEFORE truncating: a key starting near the 500-char cut must be
  # replaced whole (otherwise its visible fragment would survive the slice).
  defp sanitize_msg(msg, api_key), do: msg |> scrub_secrets(api_key) |> truncate_msg()

  # Legacy prefix shapes keep their historical minimum length; the newer
  # provider prefixes require 16+ chars after the prefix so a readable phrase
  # like "key-rotation" is never mistaken for a credential.
  @api_key_pattern ~r/\b(?:sk-proj-|sk-ant-|sk_live_|sk-|gsk_|rk-)[A-Za-z0-9_-]{6,}|\b(?:key-|AIza|xai-|fw_|nvapi-|pplx-)[A-Za-z0-9_-]{16,}/

  defp scrub_secrets(msg, api_key) when is_binary(msg) do
    msg =
      if is_binary(api_key) and byte_size(api_key) >= 4 do
        String.replace(msg, api_key, "[REDACTED]")
      else
        msg
      end

    String.replace(msg, @api_key_pattern, "[REDACTED]")
  end

  defp truncate_msg(msg) when byte_size(msg) > 500, do: String.slice(msg, 0, 500) <> "…"
  defp truncate_msg(msg), do: msg

  # Captures upstream Retry-After (when present) into process state without
  # breaking the adapter's 4-tuple error contract. ProxyController clears it
  # before each call and forwards it to the circuit breaker on 429/503.
  defp maybe_stash_retry_after(headers) do
    case ProviderAdapter.parse_retry_after_ms(headers) do
      nil -> :ok
      ms -> Process.put(:tg_upstream_retry_after_ms, ms)
    end
  end
end
