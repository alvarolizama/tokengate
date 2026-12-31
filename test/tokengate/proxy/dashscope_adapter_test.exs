defmodule Tokengate.Proxy.DashScopeAdapterTest do
  @moduledoc """
  Unit and HTTP-mock tests of the DashScope adapter's media translations:
  image via native multimodal-generation, TTS split between SpeechSynthesizer
  and multimodal-generation, and STT split between native multimodal-generation
  and chat with `input_audio`.
  """
  use Tokengate.DataCase, async: true

  import Plug.Conn

  alias Tokengate.Proxy.DashScopeAdapter

  doctest Tokengate.Proxy.DashScopeAdapter

  describe "family predicates" do
    test "speech_synthesizer_model? covers qwen-audio TTS and cosyvoice, not qwen3-tts" do
      for id <-
            ~w(qwen-audio-4-tts qwen-audio-3.1-tts-plus qwen-audio-3.1-tts-flash qwen-audio-3.0-tts-plus cosyvoice-v3-flash cosyvoice-v3.5-plus) do
        assert DashScopeAdapter.speech_synthesizer_model?(id), "#{id} expected SpeechSynthesizer"
      end

      for id <- ~w(qwen3-tts qwen3-tts-flash qwen-tts) do
        refute DashScopeAdapter.speech_synthesizer_model?(id),
               "#{id} expected multimodal-generation"
      end
    end

    test "native_stt_model? covers sync qwen-audio ASR and excludes chat/filetrans/streaming" do
      for id <-
            ~w(qwen-audio-4-asr qwen-audio-3.1-asr-flash qwen-audio-3.1-asr-flash-message qwen-audio-3.0-asr-flash) do
        assert DashScopeAdapter.native_stt_model?(id), "#{id} expected native sync STT"
      end

      for id <- ~w(qwen3-asr-flash qwen-audio-4-asr-streaming qwen-audio-3.1-asr-flash-filetrans) do
        refute DashScopeAdapter.native_stt_model?(id), "#{id} must not use native sync STT"
      end
    end
  end

  describe "image_payload/1 and image_response/1" do
    test "maps OpenAI prompt/size/n onto native multimodal-generation body" do
      assert DashScopeAdapter.image_payload(%{
               "model" => "qwen-image-3.5",
               "prompt" => "un faro",
               "size" => "1024x768",
               "n" => 2
             }) == %{
               "model" => "qwen-image-3.5",
               "input" => %{
                 "messages" => [%{"role" => "user", "content" => [%{"text" => "un faro"}]}]
               },
               "parameters" => %{"size" => "1024*768", "n" => 2}
             }
    end

    test "includes reference images (I2I) before the text block" do
      out =
        DashScopeAdapter.image_payload(%{
          "model" => "wan2.7-image",
          "prompt" => "editar",
          "image" => ["https://a/1.png", "https://a/2.png"]
        })

      assert get_in(out, ["input", "messages", Access.at(0), "content"]) == [
               %{"image" => "https://a/1.png"},
               %{"image" => "https://a/2.png"},
               %{"text" => "editar"}
             ]
    end

    test "keeps an already-native input map untouched" do
      native = %{
        "model" => "z-image-turbo",
        "input" => %{"messages" => [%{"role" => "user", "content" => [%{"text" => "x"}]}]},
        "parameters" => %{"size" => "832*1248"}
      }

      assert DashScopeAdapter.image_payload(native) == native
    end

    test "image_response extracts choices image URLs and falls back to results urls" do
      body = %{
        "output" => %{
          "choices" => [
            %{
              "message" => %{
                "content" => [
                  %{"type" => "image", "image" => "https://oss/1.png"},
                  %{"type" => "image", "image" => "https://oss/2.png"}
                ]
              }
            }
          ]
        },
        "usage" => %{"output_image_count" => 2}
      }

      assert DashScopeAdapter.image_response(body) == %{
               "data" => [%{"url" => "https://oss/1.png"}, %{"url" => "https://oss/2.png"}],
               "usage" => %{"output_image_count" => 2}
             }

      assert DashScopeAdapter.image_response(%{
               "output" => %{"results" => [%{"url" => "https://oss/legacy.png"}]}
             }) == %{"data" => [%{"url" => "https://oss/legacy.png"}]}

      assert DashScopeAdapter.image_response(%{}) == %{"data" => []}
    end
  end

  describe "tts_speech_payload/1 (SpeechSynthesizer)" do
    test "defaults qwen-audio voice to longanhuan_v4 and format to wav" do
      assert DashScopeAdapter.tts_speech_payload(%{
               "model" => "qwen-audio-4-tts",
               "input" => "hola"
             }) == %{
               "model" => "qwen-audio-4-tts",
               "input" => %{"text" => "hola", "voice" => "longanhuan_v4", "format" => "wav"}
             }
    end

    test "defaults cosyvoice voice to longanyang and respects explicit voice and format" do
      assert DashScopeAdapter.tts_speech_payload(%{
               "model" => "cosyvoice-v3-flash",
               "input" => "hola"
             })["input"]["voice"] ==
               "longanyang"

      explicit =
        DashScopeAdapter.tts_speech_payload(%{
          "model" => "qwen-audio-3.1-tts-plus",
          "input" => "hola",
          "voice" => "Cherry",
          "response_format" => "mp3"
        })

      assert explicit["input"] == %{"text" => "hola", "voice" => "Cherry", "format" => "mp3"}
    end
  end

  describe "stt_native_payload/2 and stt_native_response/1" do
    test "builds input_audio data + required parameters.format from URL/data URI" do
      assert {:ok, native} =
               DashScopeAdapter.stt_native_payload(
                 %{
                   "model" => "qwen-audio-4-asr",
                   "input_audio" => %{"data" => "https://a/v.mp3"}
                 },
                 []
               )

      assert get_in(native, ["parameters", "format"]) == "mp3"

      assert get_in(native, [
               "input",
               "messages",
               Access.at(0),
               "content",
               Access.at(0),
               "input_audio",
               "data"
             ]) ==
               "https://a/v.mp3"
    end

    test "extracts multipart audio bytes into a base64 data URI with matching format" do
      boundary = "TG-BOUND"

      raw =
        "--#{boundary}\r\n" <>
          "Content-Disposition: form-data; name=\"file\"; filename=\"voz.wav\"\r\n" <>
          "Content-Type: audio/wav\r\n\r\n" <>
          <<1, 2, 3, 4>> <>
          "\r\n--#{boundary}--\r\n"

      assert {:ok, native} =
               DashScopeAdapter.stt_native_payload(
                 %{"model" => "qwen-audio-4-asr"},
                 raw_body: raw,
                 content_type: "multipart/form-data; boundary=#{boundary}"
               )

      assert get_in(native, ["parameters", "format"]) == "wav"

      data =
        get_in(native, [
          "input",
          "messages",
          Access.at(0),
          "content",
          Access.at(0),
          "input_audio",
          "data"
        ])

      assert data == "data:audio/wav;base64," <> Base.encode64(<<1, 2, 3, 4>>)
    end

    test "returns an error tuple without audio instead of calling upstream" do
      assert {:error, msg} =
               DashScopeAdapter.stt_native_payload(%{"model" => "qwen-audio-4-asr"}, [])

      assert is_binary(msg)
    end

    test "stt_native_response reads output.text (and choice blocks as fallback)" do
      assert DashScopeAdapter.stt_native_response(%{
               "output" => %{"text" => "transcripción"},
               "usage" => %{"duration" => 3}
             }) == %{"text" => "transcripción", "usage" => %{"duration" => 3}}

      assert DashScopeAdapter.stt_native_response(%{
               "output" => %{"choices" => [%{"message" => %{"content" => [%{"text" => "hola"}]}}]}
             }) == %{"text" => "hola"}
    end
  end

  describe "stt_chat_payload/1 (legacy qwen3-asr wire, unchanged)" do
    test "maps input_audio.data (OpenAI JSON form) onto the chat body" do
      payload = %{
        "model" => "qwen3-asr-flash",
        "input_audio" => %{"data" => "data:audio/wav;base64,QUJD", "format" => "wav"}
      }

      assert DashScopeAdapter.stt_chat_payload(payload) == %{
               "model" => "qwen3-asr-flash",
               "messages" => [
                 %{
                   "role" => "user",
                   "content" => [
                     %{
                       "type" => "input_audio",
                       "input_audio" => %{"data" => "data:audio/wav;base64,QUJD"}
                     }
                   ]
                 }
               ]
             }
    end
  end

  describe "translate_stt_response/1 and translate_tts_response/1" do
    test "extracts the assistant text as the transcription" do
      chat = %{
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "hola mundo"}}],
        "usage" => %{"total_tokens" => 9}
      }

      assert DashScopeAdapter.translate_stt_response(chat) == %{
               "text" => "hola mundo",
               "usage" => %{"total_tokens" => 9}
             }

      body = %{"error" => %{"message" => "boom"}}
      assert DashScopeAdapter.translate_stt_response(body) == body
    end

    test "lifts output.audio into the url/data envelope" do
      native = %{
        "output" => %{"audio" => %{"url" => "https://oss/x.wav", "data" => ""}},
        "usage" => %{"characters" => 12}
      }

      assert DashScopeAdapter.translate_tts_response(native) == %{
               "url" => "https://oss/x.wav",
               "data" => "",
               "usage" => %{"characters" => 12}
             }
    end
  end

  ## Real HTTP routing against a local mock upstream ###########################

  describe "service_post HTTP wire routing" do
    test "qwen-audio-4-tts hits native SpeechSynthesizer and returns gateway audio url" do
      {provider, credential} =
        mock_upstream(fn path, _body ->
          assert path == "/api/v1/services/audio/tts/SpeechSynthesizer"

          %{
            status: 200,
            json: %{
              "output" => %{"audio" => %{"url" => "https://oss/tts4.wav"}},
              "usage" => %{"characters" => 4}
            }
          }
        end)

      assert {:ok, body, _latency, _headers} =
               DashScopeAdapter.service_post(
                 provider,
                 credential,
                 :tts,
                 %{"model" => "qwen-audio-4-tts", "input" => "hola"},
                 []
               )

      assert body["url"] == "https://oss/tts4.wav"
    end

    test "cosyvoice-v3-flash hits SpeechSynthesizer with longanyang default voice" do
      {provider, credential} =
        mock_upstream(fn path, body ->
          assert path == "/api/v1/services/audio/tts/SpeechSynthesizer"
          assert get_in(body, ["input", "voice"]) == "longanyang"
          %{status: 200, json: %{"output" => %{"audio" => %{"url" => "https://oss/cosy.wav"}}}}
        end)

      assert {:ok, body, _lat, _hdrs} =
               DashScopeAdapter.service_post(
                 provider,
                 credential,
                 :tts,
                 %{"model" => "cosyvoice-v3-flash", "input" => "hey"},
                 []
               )

      assert body["url"] == "https://oss/cosy.wav"
    end

    test "qwen3-tts-flash keeps hitting multimodal-generation (regression guard)" do
      {provider, credential} =
        mock_upstream(fn path, body ->
          assert path == "/api/v1/services/aigc/multimodal-generation/generation"
          assert get_in(body, ["input", "voice"]) == "Cherry"
          %{status: 200, json: %{"output" => %{"audio" => %{"url" => "https://oss/q3tts.mp3"}}}}
        end)

      assert {:ok, body, _lat, _hdrs} =
               DashScopeAdapter.service_post(
                 provider,
                 credential,
                 :tts,
                 %{"model" => "qwen3-tts-flash", "input" => "hola"},
                 []
               )

      assert body["url"] == "https://oss/q3tts.mp3"
    end

    test "qwen-audio-4-asr hits native multimodal-generation with X-DashScope-SSE disable" do
      {provider, credential} =
        mock_upstream(fn path, body, headers ->
          assert path == "/api/v1/services/aigc/multimodal-generation/generation"
          assert List.keyfind(headers, "x-dashscope-sse", 0) == {"x-dashscope-sse", "disable"}
          assert get_in(body, ["parameters", "format"]) == "wav"

          %{
            status: 200,
            json: %{"output" => %{"text" => "texto transcrito"}, "usage" => %{"duration" => 2}}
          }
        end)

      assert {:ok, out, _lat, _hdrs} =
               DashScopeAdapter.service_post(
                 provider,
                 credential,
                 :stt,
                 %{
                   "model" => "qwen-audio-4-asr",
                   "input_audio" => %{"data" => "data:audio/wav;base64,QQ=="}
                 },
                 []
               )

      assert out == %{"text" => "texto transcrito", "usage" => %{"duration" => 2}}
    end

    test "qwen3-asr-flash keeps riding chat completions (regression guard)" do
      {provider, credential} =
        mock_upstream(fn path, body ->
          assert path == "/compatible-mode/v1/chat/completions"
          assert body["model"] == "qwen3-asr-flash"
          %{status: 200, json: %{"choices" => [%{"message" => %{"content" => "ok chat"}}]}}
        end)

      assert {:ok, out, _lat, _hdrs} =
               DashScopeAdapter.service_post(
                 provider,
                 credential,
                 :stt,
                 %{"model" => "qwen3-asr-flash", "input_audio" => %{"data" => "https://a/x.wav"}},
                 []
               )

      assert out["text"] == "ok chat"
    end

    test "image models (qwen-image-3.5 and wan2.7-image) hit native multimodal-generation, not /images/generations" do
      for model <- ["qwen-image-3.5", "wan2.7-image"] do
        {provider, credential} =
          mock_upstream(fn path, body ->
            assert path == "/api/v1/services/aigc/multimodal-generation/generation"
            assert get_in(body, ["parameters", "size"]) == "1024*1024"

            %{
              status: 200,
              json: %{
                "output" => %{
                  "choices" => [
                    %{"message" => %{"content" => [%{"image" => "https://oss/img.png"}]}}
                  ]
                }
              }
            }
          end)

        assert {:ok, out, _lat, _hdrs} =
                 DashScopeAdapter.service_post(
                   provider,
                   credential,
                   :image,
                   %{"model" => model, "prompt" => "un gato", "size" => "1024x1024"},
                   []
                 )

        assert out == %{"data" => [%{"url" => "https://oss/img.png"}]}
      end
    end
  end

  describe "embeddings OpenAI-compatible wire" do
    test "qwen3.7-text-embedding posts to {base_url}/embeddings and returns the OpenAI vectors" do
      port = Tokengate.TestPort.free_port()
      test_pid = self()

      plug = fn conn, _opts ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:embedding_req, conn.request_path, Jason.decode!(raw)})

        body = %{
          "data" => [%{"index" => 0, "object" => "embedding", "embedding" => [0.1, 0.2]}],
          "model" => "qwen3.7-text-embedding",
          "object" => "list",
          "usage" => %{"prompt_tokens" => 3, "total_tokens" => 3}
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(body))
      end

      start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})

      provider = %{
        key: "alibaba",
        dialect: "dashscope",
        base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
        path_overrides: %{}
      }

      credential = %{api_key_encrypted: "sk-dashscope-mock"}

      assert {:ok, out, _lat, _hdrs} =
               DashScopeAdapter.embeddings(
                 provider,
                 credential,
                 %{"model" => "qwen3.7-text-embedding", "input" => "hola"},
                 []
               )

      assert_receive {:embedding_req, "/compatible-mode/v1/embeddings",
                      %{"model" => "qwen3.7-text-embedding"}}

      assert get_in(out, ["data", Access.at(0), "embedding"]) == [0.1, 0.2]
    end
  end

  defp mock_upstream(handler) do
    port = Tokengate.TestPort.free_port()

    plug = fn conn, _opts ->
      {:ok, raw, conn} = read_body(conn)
      headers = conn.req_headers
      body = Jason.decode!(raw)

      resp =
        case :erlang.fun_info(handler, :arity) do
          {:arity, 3} -> handler.(conn.request_path, body, headers)
          _ -> handler.(conn.request_path, body)
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(resp.status, Jason.encode!(resp.json))
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})

    provider = %{
      key: "alibaba",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      dialect: "dashscope",
      path_overrides: %{}
    }

    credential = %{api_key_encrypted: "sk-ds-mock-key"}
    {provider, credential}
  end
end
