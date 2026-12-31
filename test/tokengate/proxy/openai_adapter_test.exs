defmodule Tokengate.Proxy.OpenAIAdapterTest do
  @moduledoc """
  Integration tests for `Tokengate.Proxy.OpenAIAdapter` against a live
  Bandit server: passthrough fidelity, auth header, error classification,
  timeouts and SSE streaming.
  """

  use ExUnit.Case, async: false
  alias Tokengate.Proxy.OpenAIAdapter

  @boundary "tok-boundary-test"

  # A real multipart/form-data body: one form field plus a file part with
  # binary audio bytes (invalid UTF-8 on purpose — a byte-for-byte assertion
  # must not depend on the body being text).
  defp multipart_body do
    IO.iodata_to_binary([
      "--",
      @boundary,
      "\r\n",
      ~s(content-disposition: form-data; name="model"\r\n),
      "\r\n",
      "whisper-1\r\n",
      "--",
      @boundary,
      "\r\n",
      ~s(content-disposition: form-data; name="file"; filename="audio.wav"\r\n),
      "content-type: audio/wav\r\n",
      "\r\n",
      <<0x52, 0x49, 0xFF, 0x00, 0x46, 0x4D>>,
      "\r\n",
      "--",
      @boundary,
      "--\r\n"
    ])
  end

  defmodule TestPlug do
    @moduledoc false
    import Plug.Conn

    # The generic default paths of the six services the proxy routes by path
    # (the `ProviderPaths` vocabulary). The test server answers 200 on any of
    # them — and on the same path behind a `/custom` prefix, which is what the
    # path-override tests point at — so callers assert which path the wire saw.
    @service_paths ~w(/audio/transcriptions /audio/speech /images/generations)

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      if pid = :persistent_term.get({__MODULE__, :test_pid}, nil) do
        auth = get_req_header(conn, "authorization")

        send(
          pid,
          {:captured, %{method: conn.method, path: conn.request_path, body: body, auth: auth}}
        )

        send(pid, {:captured_headers, conn.req_headers})
      end

      route(conn, body)
    end

    defp route(conn, body) do
      cond do
        "slow" in conn.path_info ->
          Process.sleep(200)
          json(conn, 200, %{"ok" => true})

        "limited" in conn.path_info ->
          json(conn, 429, %{"error" => "slow down"})

        "broken" in conn.path_info ->
          json(conn, 500, %{"error" => "boom"})

        "bad" in conn.path_info ->
          json(conn, 400, %{"error" => "bad request"})

        conn.request_path == "/models" ->
          json(conn, 200, %{"data" => []})

        # TTS surface answering with real audio bytes instead of JSON — the
        # binary passthrough path of `service_post`.
        "binaryspeech" in conn.path_info ->
          conn
          |> put_resp_content_type("audio/mpeg")
          |> send_resp(200, <<0xFF, 0xFB, 0x90, 0x00>>)

        # A binary answer that ALSO reports its cost the LiteLLM way, so the
        # accounting fallback chain is exercised without a JSON body.
        "costlyspeech" in conn.path_info ->
          conn
          |> put_resp_content_type("audio/mpeg")
          |> put_resp_header("x-litellm-response-cost", "0.000420")
          |> send_resp(200, <<0xFF, 0xFB, 0x90, 0x01>>)

        # A 2xx with no body at all: the historical `%{}` must survive.
        "emptybody" in conn.path_info ->
          send_resp(conn, 200, "")

        # A transcript answered as `text/plain` whose bytes happen to be valid
        # JSON: it is text, not a number/boolean, and must cross verbatim.
        "jsontranscript" in conn.path_info ->
          conn
          |> put_resp_content_type("text/plain")
          |> send_resp(200, "123")

        # Scoped refusals the plan-level classification owns: `403
        # tier_restricted` (a model outside the plan) and `402` (no balance).
        "planrestricted" in conn.path_info ->
          json(conn, 403, %{
            "error" => %{
              "message" => "your plan does not include this model",
              "type" => "invalid_request_error",
              "code" => "tier_restricted"
            }
          })

        "nobalance" in conn.path_info ->
          json(conn, 402, %{
            "error" => %{"message" => "credits exhausted", "code" => "credits_exhausted"}
          })

        # A 403 that says nothing about a plan or a model: the credential itself
        # is what the upstream is refusing.
        "forbidden" in conn.path_info ->
          json(conn, 403, %{"error" => %{"message" => "invalid api key"}})

        # S10: an upstream that echoes the real key / provider-prefixed secrets
        # in its 401 envelope.
        "leaky401" in conn.path_info ->
          json(conn, 401, %{
            "error" => %{
              "message" =>
                "Invalid credentials: AIzaSyABCDEF1234567890abcdefXYZ for key fw_1234567890abcdefABCD"
            }
          })

        # S10 truncation edge: a real key with no known prefix starts near the
        # 500-char cut, so only the exact-key replacement can scrub it.
        "leakytrunc" in conn.path_info ->
          json(conn, 401, %{
            "error" => %{
              "message" =>
                String.duplicate("x", 495) <> "opaqueSecretValue1234567890XYZ" <> " tail"
            }
          })

        # S10: real key without a provider prefix.
        "leakyopaque" in conn.path_info ->
          json(conn, 401, %{
            "error" => %{
              "message" => "Bad key opaqueSecretValue1234567890XYZ rejected"
            }
          })

        # Only reachable through a provider path override: the generic surface
        # would book /chat/completions.
        conn.request_path == "/custom/chat/completions" ->
          chat(conn, body)

        conn.request_path == "/chat/completions" ->
          chat(conn, body)

        # The six path-routed services: any of their default paths — or the
        # same path behind the `/custom` prefix an operator override in the
        # test uses — answers 200, so the caller can assert which path the
        # wire actually saw.
        service_path?(conn.request_path) ->
          json(conn, 200, %{"object" => "service", "model" => "whatever"})

        true ->
          json(conn, 404, %{"error" => "not found"})
      end
    end

    # The generic defaults from `ProviderPaths`, the table the adapter
    # resolves against — the vocabulary is closed, so the test spells out the
    # same six segments the router exposes.
    defp service_path?(path), do: String.trim_leading(path, "/custom") in @service_paths

    defp chat(conn, body) do
      payload = Jason.decode!(body)

      if payload["stream"] == true do
        stream(conn)
      else
        json(conn, 200, %{
          "id" => "chatcmpl-1",
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "hola"}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 5}
        })
      end
    end

    defp stream(conn) do
      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> send_chunked(200)

      {:ok, conn} =
        chunk(conn, ~s(data: {"choices":[{"delta":{"content":"ho"}}]}\n\n))

      {:ok, conn} =
        chunk(conn, ~s(data: {"choices":[{"delta":{"content":"la"}}]}\n\n))

      {:ok, conn} =
        chunk(
          conn,
          ~s(data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2}}\n\n)
        )

      {:ok, conn} = chunk(conn, "data: [DONE]\n\n")
      conn
    end

    defp json(conn, status, map) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(map))
    end
  end

  setup do
    :persistent_term.put({TestPlug, :test_pid}, self())
    port = Tokengate.TestPort.free_port()
    :persistent_term.put({__MODULE__, :port}, port)
    start_supervised!({Bandit, plug: TestPlug, scheme: :http, ip: :loopback, port: port})

    provider = %{base_url: base_url()}
    credential = %{api_key_encrypted: "sk-test-key"}

    {:ok, provider: provider, credential: credential}
  end

  # Base URL of THIS test's listener: the setup binds an ephemeral port (never
  # a fixed one), and tests that build their own provider instead of taking the
  # `provider` context read it from here.
  defp base_url(marker \\ "") do
    "http://localhost:#{:persistent_term.get({__MODULE__, :port})}#{marker}"
  end

  defp provider_to(marker) do
    # The adapter appends /chat/completions (or /models) to base_url, so
    # special routes are triggered by marker segments in the path: the plug
    # matches on conn.path_info containing the marker.
    %{base_url: base_url(marker)}
  end

  describe "chat_completion/4" do
    test "returns decoded body and latency on success", %{
      provider: provider,
      credential: credential
    } do
      payload = %{"model" => "gpt-4o", "messages" => [%{"role" => "user", "content" => "hola"}]}

      assert {:ok, body, latency, _resp_headers} =
               OpenAIAdapter.chat_completion(provider, credential, payload)

      assert body["usage"]["prompt_tokens"] == 10
      assert is_integer(latency) and latency >= 0
    end

    test "payload passes through byte-for-byte (transparent proxy)", %{
      provider: provider,
      credential: credential
    } do
      payload = %{
        "model" => "gpt-4o",
        "messages" => [
          %{"role" => "system", "content" => "custom system prompt — must NOT be stripped"},
          %{"role" => "user", "content" => [%{"type" => "text", "text" => "hi"}]}
        ],
        "temperature" => 0.7,
        "stream_options" => %{"include_usage" => true},
        "metadata" => %{"custom_field" => "preserved"}
      }

      assert {:ok, _body, _latency, _resp_headers} =
               OpenAIAdapter.chat_completion(provider, credential, payload)

      assert_receive {:captured, %{body: raw, auth: ["Bearer sk-test-key"]}}
      assert Jason.decode!(raw) == payload
    end

    # Los SDK serializan como null explícito los knobs que no usan. Omitir el
    # campo es válido; mandarlo en null es un 400 en un upstream estricto,
    # así que el adapter los quita al codificar.
    test "top-level nulls never reach the wire", %{provider: provider, credential: credential} do
      payload = %{
        "model" => "gpt-4o",
        "messages" => [%{"role" => "user", "content" => "hola"}],
        "max_tokens" => nil,
        "temperature" => 0.7,
        "stream" => nil,
        "tools" => nil
      }

      assert {:ok, _body, _latency, _resp_headers} =
               OpenAIAdapter.chat_completion(provider, credential, payload)

      assert_receive {:captured, %{body: raw}}

      decoded = Jason.decode!(raw)
      refute Map.has_key?(decoded, "max_tokens")
      refute Map.has_key?(decoded, "stream")
      refute Map.has_key?(decoded, "tools")
      # Lo que sí venía con valor viaja intacto.
      assert decoded["temperature"] == 0.7
      assert decoded["messages"] == payload["messages"]
      refute raw =~ "null"
    end

    test "429 classifies as :rate_limited", %{credential: credential} do
      assert {:error, :rate_limited, 429, _} =
               OpenAIAdapter.chat_completion(provider_to("/limited"), credential, %{})
    end

    test "500 classifies as :server_error", %{credential: credential} do
      assert {:error, :server_error, 500, _} =
               OpenAIAdapter.chat_completion(provider_to("/broken"), credential, %{})
    end

    test "400 classifies as :bad_request", %{credential: credential} do
      assert {:error, :bad_request, 400, _} =
               OpenAIAdapter.chat_completion(provider_to("/bad"), credential, %{})
    end

    test "receive timeout classifies as :timeout", %{credential: credential} do
      # /slow sleeps 200ms; the adapter URL helper appends the path, so we
      # exercise timeout via a provider pointing at the slow route directly.
      # Transport errors are normalized to the 4-tuple shape (no status, no
      # upstream error message).
      assert {:error, :timeout, nil, nil} =
               OpenAIAdapter.chat_completion(
                 provider_to("/slow"),
                 credential,
                 %{},
                 receive_timeout: 50
               )
    end

    # The provider's own path override (Capacidades modal) is what the wire
    # sees: base_url + the override, not base_url + the adapter default.
    test "honours the provider's own path override", %{credential: credential} do
      provider = %{
        base_url: base_url(),
        path_overrides: %{"chat" => "/custom/chat/completions"}
      }

      assert {:ok, body, _latency, _resp_headers} =
               OpenAIAdapter.chat_completion(provider, credential, %{
                 "model" => "gpt-4o",
                 "messages" => []
               })

      assert body["id"] == "chatcmpl-1"
      assert_receive {:captured, %{path: "/custom/chat/completions", method: "POST"}}
    end

    test "an override of another capability leaves chat on the default path", %{
      provider: provider,
      credential: credential
    } do
      provider = Map.put(provider, :path_overrides, %{"embeddings" => "/embed"})

      assert {:ok, _body, _latency, _resp_headers} =
               OpenAIAdapter.chat_completion(provider, credential, %{
                 "model" => "gpt-4o",
                 "messages" => []
               })

      assert_receive {:captured, %{path: "/chat/completions"}}
    end
  end

  describe "stream_chat_completion/4" do
    test "forwards SSE chunks in order, then :sse_done, then the task exits", %{
      provider: provider,
      credential: credential
    } do
      payload = %{"model" => "gpt-4o", "messages" => [], "stream" => true}

      {:ok, pid} = OpenAIAdapter.stream_chat_completion(provider, credential, payload)
      ref = Process.monitor(pid)

      # Headers arrive before any data chunk — drain them.
      assert_receive {:sse_headers, _headers}

      assert_receive {:sse_chunk, chunk1}
      assert %{"choices" => [%{"delta" => %{"content" => "ho"}}]} = Jason.decode!(chunk1)

      assert_receive {:sse_chunk, chunk2}
      assert %{"choices" => [%{"delta" => %{"content" => "la"}}]} = Jason.decode!(chunk2)

      assert_receive {:sse_chunk, chunk3}
      assert %{"usage" => %{"prompt_tokens" => 10}} = Jason.decode!(chunk3)

      assert_receive {:sse_done}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "sets stream: true when the caller forgot", %{provider: provider, credential: credential} do
      {:ok, _pid} = OpenAIAdapter.stream_chat_completion(provider, credential, %{"model" => "x"})
      assert_receive {:captured, %{body: raw}}
      assert Jason.decode!(raw)["stream"] == true
      # Drain headers that arrive before sse_done.
      assert_receive {:sse_headers, _}
      assert_receive {:sse_done}
    end

    test "non-2xx stream reports classified error", %{credential: credential} do
      {:ok, pid} =
        OpenAIAdapter.stream_chat_completion(provider_to("/limited"), credential, %{
          "stream" => true
        })

      ref = Process.monitor(pid)
      assert_receive {:sse_error, {:rate_limited, 429, "slow down"}}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "non-2xx stream keeps the provider's error message", %{credential: credential} do
      {:ok, _pid} =
        OpenAIAdapter.stream_chat_completion(provider_to("/bad"), credential, %{
          "stream" => true
        })

      assert_receive {:sse_error, {:bad_request, 400, message}}
      assert message =~ "bad request"
    end
  end

  describe "service_post/5" do
    # One test per capability: the default path from the `ProviderPaths`
    # table, then the operator's override for the same service — the wire
    # must see `base_url` + each one, never the other.
    test "stt: /audio/transcriptions, and the operator's override wins", ctx do
      assert_service_path(:stt, "/audio/transcriptions", ctx)
    end

    test "tts: /audio/speech, and the operator's override wins", ctx do
      assert_service_path(:tts, "/audio/speech", ctx)
    end

    test "image: /images/generations, and the operator's override wins", ctx do
      assert_service_path(:image, "/images/generations", ctx)
    end

    test "the body travels untouched and the key is the credential's", %{
      provider: provider,
      credential: credential
    } do
      payload = %{"model" => "tts-1", "input" => "hola", "voice" => "alloy"}

      assert {:ok, body, _latency, _headers} =
               OpenAIAdapter.service_post(provider, credential, :tts, payload)

      assert body["object"] == "service"
      assert_receive {:captured, %{body: raw, auth: ["Bearer sk-test-key"]}}
      assert Jason.decode!(raw) == payload
    end

    test "a service outside the vocabulary books the root path instead of crashing", %{
      provider: provider,
      credential: credential
    } do
      # `service_post/5` is only called with the `ProviderPaths` vocabulary, but
      # an unknown key must not raise: the adapter books base_url + "/" and
      # lets the upstream's answer classify.
      assert {:error, :client_error, 404, _message} =
               OpenAIAdapter.service_post(provider, credential, :nonexistent, %{"model" => "x"})

      assert_receive {:captured, %{path: "/", method: "POST"}}
    end

    # Raw-body passthrough: the multipart stt body cannot be rebuilt from its
    # parsed fields, so the captured bytes travel untouched with the client's
    # own content-type — never a JSON re-encoding.
    test "a :raw_body is forwarded byte-for-byte with the client's content-type", %{
      provider: provider,
      credential: credential
    } do
      multipart = multipart_body()

      assert {:ok, _body, _latency, _headers} =
               OpenAIAdapter.service_post(
                 provider,
                 credential,
                 :stt,
                 %{"model" => "whisper-1"},
                 raw_body: multipart,
                 content_type: "multipart/form-data; boundary=#{@boundary}"
               )

      assert_receive {:captured, %{body: ^multipart, path: "/audio/transcriptions"}}

      # The same bytes on the wire, content-type included: same boundary, so
      # the upstream can parse them.
      assert_receive {:captured_headers, captured_headers}
      assert {"content-type", "multipart/form-data; boundary=#{@boundary}"} in captured_headers
    end

    test "without :raw_body the payload stays JSON", %{provider: provider, credential: credential} do
      payload = %{"model" => "whisper-1"}

      assert {:ok, _body, _latency, _headers} =
               OpenAIAdapter.service_post(provider, credential, :stt, payload)

      assert_receive {:captured, %{body: raw}}
      assert raw == Jason.encode!(payload)
    end

    # Binary 2xx: audio bytes must come back as a RawResponse carrying the
    # upstream's content-type, not as a decoded `%{}`.
    test "a non-JSON 2xx comes back as a RawResponse with its content-type", %{
      credential: credential
    } do
      provider = provider_to("/binaryspeech")

      assert {:ok, body, _latency, headers} =
               OpenAIAdapter.service_post(provider, credential, :tts, %{"model" => "tts-1"})

      assert %Tokengate.Proxy.RawResponse{body: <<0xFF, 0xFB, 0x90, 0x00>>, content_type: ct} =
               body

      # `put_resp_content_type` appends `; charset=utf-8`, so the assertion
      # checks the media type the upstream declared.
      assert ct =~ "audio/mpeg"
      assert {"content-type", "audio/mpeg; charset=utf-8"} in headers
    end

    test "an empty 2xx body keeps the historical empty map", %{credential: credential} do
      provider = provider_to("/emptybody")

      assert {:ok, body, _latency, _headers} =
               OpenAIAdapter.service_post(provider, credential, :image, %{"model" => "v"})

      assert body == %{}
    end

    # F27: a `text/plain` transcript that happens to be valid JSON ("123",
    # "true", "hola") is TEXT the client asked for — decoding it first turned it
    # into a number/boolean and `json/1` answered `123` instead of `"123"`.
    test "a text/plain body that is valid JSON stays raw bytes", %{credential: credential} do
      provider = provider_to("/jsontranscript")

      assert {:ok, body, _latency, headers} =
               OpenAIAdapter.service_post(provider, credential, :stt, %{"model" => "whisper-1"})

      assert %Tokengate.Proxy.RawResponse{body: "123", content_type: ct} = body
      assert ct =~ "text/plain"
      assert {"content-type", "text/plain; charset=utf-8"} in headers
    end

    # F14/F25: the adapter classifies with the upstream's own error envelope, so
    # a scoped refusal (model outside the plan, no balance) is not read as a dead
    # credential, and the documented 524 is a gateway timeout.
    test "a 403 tier_restricted is a scoped :model_not_available, not an :auth_error", %{
      credential: credential
    } do
      provider = provider_to("/planrestricted")

      assert {:error, :model_not_available, 403, message} =
               OpenAIAdapter.service_post(provider, credential, :stt, %{"model" => "whisper-1"})

      assert message =~ "plan"
    end

    test "a 402 is a :billing_error, never an :auth_error", %{credential: credential} do
      provider = provider_to("/nobalance")

      assert {:error, :billing_error, 402, message} =
               OpenAIAdapter.service_post(provider, credential, :image, %{"model" => "v"})

      assert message =~ "credits"
    end

    # NOTE: a 524 cannot be produced by an in-process Bandit server (Plug
    # refuses to send a non-RFC status code), so the 524 classification is
    # covered in `provider_adapter_test.exs` and its retry policy end-to-end in
    # `proxy_controller_test.exs` against a raw HTTP/1.1 socket.

    test "an unreadable 403 keeps the conservative :auth_error", %{credential: credential} do
      provider = provider_to("/forbidden")

      assert {:error, :auth_error, 403, _message} =
               OpenAIAdapter.service_post(provider, credential, :stt, %{"model" => "whisper-1"})
    end
  end

  # The default path first, then the same service with the provider's own
  # override (Capacidades modal) — which must win over the generic default.
  defp assert_service_path(service, default, %{provider: provider, credential: credential}) do
    assert {:ok, _body, _latency, _headers} =
             OpenAIAdapter.service_post(provider, credential, service, %{"model" => "x"})

    assert_receive {:captured, %{path: ^default, method: "POST"}}

    override = "/custom" <> default
    overridden = Map.put(provider, :path_overrides, %{to_string(service) => override})

    assert {:ok, _body, _latency, _headers} =
             OpenAIAdapter.service_post(overridden, credential, service, %{"model" => "x"})

    assert_receive {:captured, %{path: ^override, method: "POST"}}
  end

  describe "pre-encoded body (P2) and secret scrubbing (S10)" do
    test "chat_completion sends :encoded_body byte-for-byte without re-encoding", %{
      provider: provider,
      credential: credential
    } do
      # Spaces and key order would be lost by Jason.encode!/1; receiving the
      # exact bytes proves the adapter skipped strip_nulls + encode.
      encoded = ~s( { "custom_sentinel" : 1, "model" : "gpt-4o" } )

      assert {:ok, _body, _latency, _headers} =
               OpenAIAdapter.chat_completion(
                 provider,
                 credential,
                 %{"model" => "gpt-4o", "messages" => []},
                 encoded_body: encoded
               )

      assert_receive {:captured, %{body: ^encoded}}
    end

    test "stream_chat_completion sends :encoded_body byte-for-byte", %{
      provider: provider,
      credential: credential
    } do
      encoded =
        ~s( { "custom_sentinel" : 1, "stream" : true, "model" : "gpt-4o", "messages" : [] } )

      {:ok, pid} =
        OpenAIAdapter.stream_chat_completion(
          provider,
          credential,
          %{"model" => "gpt-4o", "messages" => []},
          encoded_body: encoded
        )

      ref = Process.monitor(pid)
      assert_receive {:captured, %{body: ^encoded}}
      assert_receive {:sse_headers, _}
      assert_receive {:sse_done}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "build_stream_body/1 matches what the legacy stream path encodes", %{
      provider: provider,
      credential: credential
    } do
      payload = %{
        "model" => "gpt-4o",
        "messages" => [%{"role" => "user", "content" => "hola"}],
        "stream" => nil,
        "temperature" => nil,
        "stream_options" => %{"include_usage" => true}
      }

      {:ok, pid} = OpenAIAdapter.stream_chat_completion(provider, credential, payload)
      ref = Process.monitor(pid)
      assert_receive {:captured, %{body: raw}}
      assert raw == OpenAIAdapter.build_stream_body(payload)
      assert_receive {:sse_headers, _}
      assert_receive {:sse_done}
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "401 scrubs the real api_key and provider-prefixed secrets", %{credential: credential} do
      leaky = Map.put(credential, :api_key_encrypted, "fw_1234567890abcdefABCD")

      assert {:error, :auth_error, 401, message} =
               OpenAIAdapter.chat_completion(provider_to("/leaky401"), leaky, %{})

      refute message =~ "fw_1234567890abcdefABCD"
      refute message =~ "AIzaSyABCDEF1234567890abcdefXYZ"
      assert message =~ "[REDACTED]"
      assert message =~ "Invalid credentials"
    end

    test "real api_key is redacted even when it matches no provider prefix", %{
      credential: credential
    } do
      opaque = "opaqueSecretValue1234567890XYZ"
      leaky = Map.put(credential, :api_key_encrypted, opaque)

      assert {:error, :auth_error, 401, message} =
               OpenAIAdapter.chat_completion(provider_to("/leakyopaque"), leaky, %{})

      refute message =~ opaque
      assert message =~ "[REDACTED]"
      assert message =~ "Bad key"
    end

    test "secret near the 500-char cut is redacted before truncation", %{
      credential: credential
    } do
      opaque = "opaqueSecretValue1234567890XYZ"
      leaky = Map.put(credential, :api_key_encrypted, opaque)

      assert {:error, :auth_error, 401, message} =
               OpenAIAdapter.chat_completion(provider_to("/leakytrunc"), leaky, %{})

      refute message =~ opaque
      refute message =~ "opaqueSecret"
      assert String.length(message) <= 501
    end

    test "normal error messages are not mutated (no false positives)" do
      msg = "Rate limit exceeded for model qwen-35b, retry after 2s"

      assert OpenAIAdapter.scrub_error_message(msg) == msg
      assert OpenAIAdapter.scrub_error_message(msg, "some-long-real-key-123") == msg
      assert OpenAIAdapter.scrub_error_message(msg, nil) == msg
      assert OpenAIAdapter.scrub_error_message(nil) == nil
    end
  end

  describe "health_check/2" do
    test "ok on 2xx", %{provider: provider, credential: credential} do
      assert :ok = OpenAIAdapter.health_check(provider, credential)
    end

    test "classified error on failure", %{credential: credential} do
      assert {:error, :rate_limited} =
               OpenAIAdapter.health_check(provider_to("/limited"), credential)
    end
  end
end
