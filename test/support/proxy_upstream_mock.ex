defmodule Tokengate.ProxyUpstreamMock do
  @moduledoc """
  The fake "OpenAI-compatible" upstream that the proxy controller end-to-end
  tests run against: a Plug served by a real Bandit listener, branching on
  path segments (`down`, `notfound`, `binary-speech`, ...) and on the decoded
  body shape (chat vs. decisions), replying to the test process with

      {:provider_request, payload}, {:provider_request_path, path},
      {:provider_request_headers, headers}, {:provider_raw_body, body, headers}

  Runtime behaviour lives in `:persistent_term`, keyed by this module:

    * `{__MODULE__, :test_pid}` — process the messages above are sent to
      (set to `self()` in the test `setup`)
    * `{__MODULE__, :reject_body_fields}` — fields that make the mock
      answer a strictly-validating-upstream 400 (Fireworks-style)
    * `{__MODULE__, :key_fail}` — `{status, bearer_key}`: fail only the
      requests carrying that key with that status (per-key cascade tests)
    * `{__MODULE__, :hits, path}` — first-hit counter for flaky paths

  Opt-in, as in `proxy_controller_test.exs`:

      :persistent_term.put({Tokengate.ProxyUpstreamMock, :test_pid}, self())
      start_supervised!({Bandit, plug: Tokengate.ProxyUpstreamMock,
        scheme: :http, ip: :loopback, port: Tokengate.TestPort.free_port()})
  """

  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    {:ok, body, conn} = read_body(conn)
    # JSON only: a multipart body has no JSON to decode, so it is captured
    # raw instead. `{:provider_request, payload}` keeps its historical shape
    # for the JSON tests; the raw body rides its own message.
    payload = decode_json(body)

    if pid = :persistent_term.get({__MODULE__, :test_pid}, nil) do
      send(pid, {:provider_raw_body, body, conn.req_headers})
      if payload != nil, do: send(pid, {:provider_request, payload})
      send(pid, {:provider_request_headers, conn.req_headers})
      send(pid, {:provider_request_path, conn.request_path})
    end

    route(conn, body, payload || %{})
  end

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> nil
    end
  end

  defp route(conn, body, payload) do
    cond do
      # Simulates a strictly-validating upstream (Fireworks): any of the
      # configured fields present in the body is a hard 400.
      rejected = rejected_fields(payload) ->
        json(conn, 400, %{
          "error" => %{
            "message" => "Extra inputs are not permitted, field: '#{rejected}'",
            "code" => 400
          }
        })

      "down" in conn.path_info ->
        json(conn, 500, %{"error" => %{"message" => "provider exploded"}})

      # Simulates a provider that rejects the request body for its own
      # reasons (400) while the next candidate would accept it.
      "badrequest" in conn.path_info ->
        json(conn, 400, %{
          "error" => %{"message" => "Invalid parameter: unsupported field", "code" => 400}
        })

      # Simulates an upstream answering a 4xx other than 400 (the caller's
      # payload at fault, not a provider-specific rejection).
      "notfound" in conn.path_info ->
        json(conn, 404, %{"error" => %{"message" => "model not found upstream"}})

      # A `403 tier_restricted` from the OpenAI-compatible media cluster
      # (Helmcode/NaN): the MODEL is outside the credential's plan. It must
      # not disable the credential — every other lane keeps working.
      "tierrestricted" in conn.path_info ->
        json(conn, 403, %{
          "error" => %{
            "message" => "your plan does not include this model",
            "type" => "invalid_request_error",
            "code" => "tier_restricted"
          }
        })

      # A `403` about the key itself: this one DOES disable the credential.
      "keyforbidden" in conn.path_info ->
        json(conn, 403, %{"error" => %{"message" => "invalid api key", "code" => nil}})

      # A tts surface that answers with real audio bytes instead of JSON —
      # the binary passthrough the client must receive untouched.
      "costly-binary-speech" in conn.path_info ->
        conn
        |> put_resp_content_type("audio/mpeg")
        |> put_resp_header("x-litellm-response-cost", "0.000420")
        |> send_resp(200, <<0xFF, 0xFB, 0x90, 0x01>>)

      "binary-speech" in conn.path_info ->
        conn
        |> put_resp_content_type("audio/mpeg")
        |> send_resp(200, <<0xFF, 0xFB, 0x90, 0x00>>)

      # Decisiones: el mock responde en el shape que RECIBIÓ — System One
      # (state + questions map) para los proveedores traducidos, OpenAI
      # Decisions (input + questions list) para los verbatim.
      is_map_key(payload, "state") and is_map(payload["questions"]) ->
        json(conn, 200, %{
          "model" => payload["model"],
          "answers" => %{
            "angry" => %{"type" => "noul", "noul" => 0.6328},
            "route" => %{
              "type" => "choice",
              "choice" => "billing",
              "probabilities" => %{"billing" => 0.9, "technical" => 0.1},
              "confidence" => 0.8
            },
            "urgency" => %{
              "type" => "score",
              "score" => 1.2,
              "legend" => %{"0" => "low", "1" => "high"},
              "probabilities" => %{"0" => 0.8, "1" => 0.2},
              "confidence" => 0.6
            }
          },
          "usage" => %{"input_tokens" => 239, "output_tokens" => 0}
        })

      is_map_key(payload, "input") and is_list(payload["questions"]) ->
        json(conn, 200, %{
          "answers" => [
            %{"type" => "predicate", "name" => "angry", "probability" => 0.99},
            %{
              "type" => "choice",
              "name" => "route",
              "choice" => "billing",
              "probabilities" => [%{"value" => "billing", "probability" => 0.9}],
              "confidence" => 0.8
            }
          ],
          "usage" => %{
            "input_tokens" => 120,
            "input_tokens_details" => %{"cached_tokens" => 0, "cache_write_tokens" => 0}
          }
        })

      # Embeddings cuyo split de cache viaja SOLO en header, como Fireworks
      # Serverless: el body trae el `usage` plano y el header el subconjunto
      # cacheado. Sin leer los headers el request se cobraba a tasa de input
      # completa.
      "cached-embeddings" in conn.path_info ->
        payload = Jason.decode!(body)
        count = payload["input"] |> List.wrap() |> length()

        data =
          for idx <- 0..(count - 1) do
            %{"object" => "embedding", "index" => idx, "embedding" => [0.1, 0.2, 0.3]}
          end

        conn
        |> put_resp_header("fireworks-cached-prompt-tokens", "80")
        |> json(200, %{
          "object" => "list",
          "model" => payload["model"],
          "data" => data,
          "usage" => %{"prompt_tokens" => 100, "total_tokens" => 100}
        })

      "embeddings" in conn.path_info ->
        payload = Jason.decode!(body)
        count = payload["input"] |> List.wrap() |> length()

        data =
          for idx <- 0..(count - 1) do
            %{"object" => "embedding", "index" => idx, "embedding" => [0.1, 0.2, 0.3]}
          end

        json(conn, 200, %{
          "object" => "list",
          "model" => payload["model"],
          "data" => data,
          "usage" => %{"prompt_tokens" => 11, "total_tokens" => 11, "cost" => 0.000011}
        })

      # The three non-chat services, each answered with a shape of its own.
      # Each one is matched by its own marker — an operator override that
      # keeps the segment (as in the override test) still lands here.
      "transcriptions" in conn.path_info ->
        json(conn, 200, %{"text" => "hola mundo"})

      "speech" in conn.path_info ->
        json(conn, 200, %{"audio" => "SUQzBAAAAAA"})

      "images" in conn.path_info ->
        json(conn, 200, %{
          "created" => 1,
          "data" => [%{"b64_json" => "aW1n"}],
          "usage" => %{"input_tokens" => 100, "output_tokens" => 200, "total_tokens" => 300}
        })

      # Un upstream que IGNORA `stream_options.include_usage`: manda su
      # contenido y cierra, sin ningún frame de usage. El costo tiene que
      # llegar igual al cliente (lo emite TokenGate antes del [DONE]).
      "nousagestream" in conn.path_info ->
        usage_less_stream(conn, [])

      # Lo mismo, pero con el costo reportado por el upstream SOLO en header
      # (así lo hace LiteLLM en un stream): el frame de cierre tiene que
      # llevar ese costo, no un $0.
      "headercoststream" in conn.path_info ->
        usage_less_stream(conn, [{"x-litellm-response-cost", "0.000420"}])

      # SurplusIntelligence-shape non-streaming: cost in `usage.buyer_cost_micro`
      # and `x-si-buyer-cost-micro` header, with NO `usage.cost`.
      "simicro" in conn.path_info ->
        conn
        |> put_resp_header("x-si-buyer-cost-micro", "17")
        |> json(200, %{
          "id" => "chatcmpl-si-1",
          "object" => "chat.completion",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok"}}
          ],
          "usage" => %{
            "prompt_tokens" => 36,
            "completion_tokens" => 0,
            "total_tokens" => 36,
            "buyer_cost_micro" => 17
          }
        })

      # SurplusIntelligence-shape streaming: `x-si-buyer-cost-micro` header +
      # usage chunk carrying `buyer_cost_micro` (no `cost`).
      "simicrostream" in conn.path_info ->
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("x-si-buyer-cost-micro", "82")
          |> send_chunked(200)

        chunks = [
          ~s({"id":"chatcmpl-si-s","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":null}]}),
          ~s({"id":"chatcmpl-si-s","object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":33,"completion_tokens":104,"total_tokens":137,"buyer_cost_micro":82,"cost":0.0000389865}})
        ]

        Enum.reduce(chunks, conn, fn chunk, c ->
          {:ok, c} = Plug.Conn.chunk(c, "data: #{chunk}\n\n")
          c
        end)
        |> then(fn c ->
          {:ok, c} = Plug.Conn.chunk(c, "data: [DONE]\n\n")
          c
        end)

      "slowstream" in conn.path_info ->
        Process.sleep(300)
        stream(conn)

      # Un upstream que manda el primer chunk y después se queda mudo con la
      # conexión abierta: sin `after` en `stream_loop` el cliente quedaría
      # colgado para siempre. El gateway debe cortarlo por inactividad.
      "stallstream" in conn.path_info ->
        stall_stream(conn)

      # A chat answer with NO reported cost: forces the manual-pricing
      # fallback path (usage tokens, but no `cost` anywhere).
      "nocost" in conn.path_info ->
        json(conn, 200, %{
          "id" => "chatcmpl-nocost",
          "object" => "chat.completion",
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "qué onda"}}
          ],
          "usage" => %{"prompt_tokens" => 20, "completion_tokens" => 10, "total_tokens" => 30}
        })

      "hang" in conn.path_info ->
        # Simulates a hung/saturated provider: never answers within any
        # reasonable receive_timeout. The caller must configure a short
        # receive_timeout_ms on the credential so the test stays fast. The
        # sleep is longer than any test in this file but bounded, so the
        # handler does not outlive its (private) hang upstream by much.
        Process.sleep(5_000)
        json(conn, 500, %{"error" => %{"message" => "eventually"}})

      # Falla SÓLO las requests que llevan la key indicada, con el status
      # indicado (`:persistent_term` {ProxyUpstreamMock, :key_fail}). Es la única
      # forma de manejar la cascada key por key: 401 desactiva la key; 429 y 5xx
      # agotan en la misma key sus intentos antes de excluirla.
      path_prefixed?(conn, "keyfail") ->
        case :persistent_term.get({__MODULE__, :key_fail}, nil) do
          {status, rejected} ->
            if auth_bearer(conn) == rejected do
              json(conn, status, %{"error" => %{"message" => "key scoped failure"}})
            else
              chat_ok(conn)
            end

          nil ->
            chat_ok(conn)
        end

      # Un upstream que se cae UNA vez (5xx) y después contesta bien. El
      # reintento contra la MISMA key también acabaría en 200, así que un 200
      # servido por OTRA key sólo puede venir de que la cascada excluyó la key
      # que falló — y de que lo intentó una sola vez.
      path_prefixed?(conn, "flaky") ->
        if first_hit?(conn.request_path) do
          json(conn, 500, %{"error" => %{"message" => "provider exploded once"}})
        else
          chat_ok(conn)
        end

      # Lo mismo con un 429: el primer intento falla y el reintento en la
      # MISMA key ya contesta bien (el camino de "429 que no cede" es
      # `keyfail` con `reject_api_key/2`).
      path_prefixed?(conn, "ratelimited") ->
        if first_hit?(conn.request_path) do
          json(conn, 429, %{"error" => %{"message" => "rate limited once"}})
        else
          chat_ok(conn)
        end

      true ->
        if payload["stream"] == true do
          stream(conn)
        else
          chat_ok(conn)
        end
    end
  end

  # Respuesta estándar de chat: la misma que recibe todo test que no pide
  # nada especial del upstream.
  defp chat_ok(conn) do
    json(conn, 200, %{
      "id" => "chatcmpl-e2e",
      "object" => "chat.completion",
      "choices" => [
        %{"index" => 0, "message" => %{"role" => "assistant", "content" => "qué onda"}}
      ],
      "usage" => %{
        "prompt_tokens" => 20,
        "completion_tokens" => 10,
        "total_tokens" => 30,
        "cost" => 0.00015
      }
    })
  end

  # El primer segmento del path empieza con `prefix`. Los tests que necesitan
  # estado propio usan un segmento único (p. ej. "flaky-1234").
  defp path_prefixed?(conn, prefix) do
    case conn.path_info do
      [segment | _] -> String.starts_with?(segment, prefix)
      [] -> false
    end
  end

  # La key que el cliente mandó como Bearer (la que el gateway reescribió por
  # la key del proveedor que sirvió el intento).
  defp auth_bearer(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> key] -> key
      [key] -> key
      _ -> nil
    end
  end

  # ¿Es la PRIMERA llamada a este path? El plug corre en el proceso de Bandit,
  # no en el del test, así que el contador vive en `:persistent_term`.
  defp first_hit?(path) do
    hits = :persistent_term.get({__MODULE__, :hits, path}, 0)
    :persistent_term.put({__MODULE__, :hits, path}, hits + 1)
    hits == 0
  end

  defp stream(conn) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    frames = [
      ~s(data: {"choices":[{"delta":{"content":"qué"}}]}\n\n),
      ~s(data: {"choices":[{"delta":{"content":" onda"}}]}\n\n),
      ~s(data: {"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":2,"total_tokens":22,"cost":0.00007}}\n\n),
      "data: [DONE]\n\n"
    ]

    Enum.reduce_while(frames, conn, fn frame, conn ->
      case chunk(conn, frame) do
        {:ok, conn} -> {:cont, conn}
        # Client closed the connection after the terminal frame — nothing
        # more to write, don't raise a MatchError.
        {:error, :closed} -> {:halt, conn}
      end
    end)
  end

  # Manda UN frame y deja la conexión abierta pero muda: el caso que el
  # timeout de inactividad de `stream_loop` tiene que cortar.
  defp stall_stream(conn) do
    conn =
      conn
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, ~s(data: {"choices":[{"delta":{"content":"qué"}}]}\n\n))
    Process.sleep(30_000)
    conn
  end

  # SSE con contenido y NINGÚN frame de usage — así contesta un upstream que
  # ignora `stream_options.include_usage`. `headers` permite que la ruta
  # reporte su costo sólo en headers, como hacen los proxies LiteLLM.
  defp usage_less_stream(conn, headers) do
    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn ->
        put_resp_header(conn, key, value)
      end)
      |> put_resp_content_type("text/event-stream")
      |> send_chunked(200)

    frames = [
      ~s(data: {"choices":[{"delta":{"content":"qué"}}]}\n\n),
      ~s(data: {"choices":[{"delta":{"content":" onda"}}]}\n\n),
      "data: [DONE]\n\n"
    ]

    Enum.reduce_while(frames, conn, fn frame, conn ->
      case chunk(conn, frame) do
        {:ok, conn} -> {:cont, conn}
        {:error, :closed} -> {:halt, conn}
      end
    end)
  end

  defp json(conn, status, map) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(map))
  end

  # Strict-upstream simulation (Fireworks): 400s on any field listed in
  # :persistent_term under {ProxyUpstreamMock, :reject_body_fields}.
  defp rejected_fields(payload) do
    reject = :persistent_term.get({__MODULE__, :reject_body_fields}, [])

    Enum.find(reject, &Map.has_key?(payload, &1))
  end
end
