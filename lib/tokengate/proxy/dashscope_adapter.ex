defmodule Tokengate.Proxy.DashScopeAdapter do
  @moduledoc """
  DashScope (Alibaba Model Studio / Qwen Cloud) dialect adapter.

  DashScope exposes a SPLIT surface:

    * **compatible-mode/v1** — OpenAI-compatible chat, models and embeddings.
      Delegated to `OpenAIAdapter` untouched (default paths).
    * **NATIVE `/api/v1` services** translated here (paths fixed on the same
      host as `base_url`):
        * **image** → `POST /api/v1/services/aigc/multimodal-generation/generation`
          with `input.messages` and `parameters.size` (`W*H`). Qwen-Image
          (3.5/3.0/2.1), Wan 2.7/2.6 and z-image share this sync native endpoint;
          `/compatible-mode/v1/images/generations` is absent (404) on the
          legacy `dashscope-intl`/`dashscope` domains and Wan/z-image have no
          OpenAI-compatible wire per Model Studio docs (2026-12-30).
          Response is translated to OpenAI images (`data[].url`).
        * **stt** — two sync wires chosen by model family:
            - `qwen-audio-*-asr*` (e.g. `qwen-audio-4-asr`, non-realtime) →
              native `multimodal-generation` with `X-DashScope-SSE: disable`,
              `input_audio.data` and `parameters.format`; answers `output.text`.
            - `qwen3-asr-flash` → `/chat/completions` with an `input_audio`
              content block (previous behavior, unchanged).
        * **tts** — two sync wires chosen by model family:
            - `qwen-audio-*-tts*` and `cosyvoice-*` →
              `POST /api/v1/services/audio/tts/SpeechSynthesizer` with
              `input.text/voice/format`; answers `output.audio.url`.
            - `qwen3-tts*` / `qwen-tts` → native `multimodal-generation`
              (previous behavior, unchanged; voice default `Cherry`).

  The native services live under `/api/v1` of the same host as `base_url`, so
  their URLs are derived with `ProviderAdapter.origin_url/2`.
  """

  @behaviour Tokengate.Proxy.ProviderAdapter

  alias Tokengate.Proxy.{OpenAIAdapter, TokenPlanAdapter}

  @native_base_path "/api/v1"
  @generation_path @native_base_path <> "/services/aigc/multimodal-generation/generation"
  @tts_synth_path @native_base_path <> "/services/audio/tts/SpeechSynthesizer"

  # Documented system-voice defaults per TTS family (`non-realtime-tts-user-guide`).
  @default_speech_voice_qwen_audio "longanhuan_v4"
  @default_speech_voice_cosyvoice "longanyang"
  @default_tts3_voice "Cherry"

  @speech_formats ~w(wav mp3 ogg opus flac mp4 pcm aac)

  @impl true
  defdelegate chat_completion(provider, credential, payload, opts \\ []),
    to: OpenAIAdapter

  @impl true
  defdelegate stream_chat_completion(provider, credential, payload, opts \\ []),
    to: OpenAIAdapter

  @impl true
  defdelegate health_check(provider, credential), to: OpenAIAdapter

  @impl true
  defdelegate embeddings(provider, credential, payload, opts \\ []), to: OpenAIAdapter

  @impl true
  defdelegate list_embedding_models(provider, credential), to: OpenAIAdapter

  # DashScope has no per-service model catalog endpoint: `ServiceModels.discovery/2`
  # has no entry for it, so this is only delegated to satisfy the behaviour.
  @impl true
  defdelegate list_service_models(provider, credential, endpoint), to: OpenAIAdapter

  ## Media dispatch ############################################################

  # STT: qwen-audio ASR sync models ride native multimodal-generation with
  # X-DashScope-SSE: disable; qwen3-asr-flash rides OpenAI chat with input_audio.
  @impl true
  def service_post(provider, credential, :stt, payload, opts) do
    if native_stt_model?(payload["model"]) do
      case stt_native_payload(payload, opts) do
        {:ok, native} ->
          with {:ok, body, latency, headers} <-
                 OpenAIAdapter.post_json_with_headers(
                   provider,
                   credential,
                   native_url(provider, @generation_path),
                   native,
                   [{"X-DashScope-SSE", "disable"}],
                   opts
                 ) do
            {:ok, stt_native_response(body), latency, headers}
          end

        {:error, message} ->
          {:error, :bad_request, 400, message}
      end
    else
      chat_payload = stt_chat_payload(payload)

      with {:ok, body, latency, headers} <-
             OpenAIAdapter.chat_completion(provider, credential, chat_payload, opts) do
        {:ok, translate_stt_response(body), latency, headers}
      end
    end
  end

  # TTS: qwen-audio-*-tts and cosyvoice ride SpeechSynthesizer; qwen3-tts stays on
  # native multimodal-generation.
  @impl true
  def service_post(provider, credential, :tts, payload, opts) do
    if speech_synthesizer_model?(payload["model"]) do
      with {:ok, body, latency, headers} <-
             OpenAIAdapter.post_json_with_headers(
               provider,
               credential,
               native_url(provider, @tts_synth_path),
               tts_speech_payload(payload),
               [],
               opts
             ) do
        {:ok, translate_tts_response(body), latency, headers}
      end
    else
      with {:ok, body, latency, headers} <-
             OpenAIAdapter.post_json_with_headers(
               provider,
               credential,
               native_url(provider, @generation_path),
               tts_native_payload(payload),
               [],
               opts
             ) do
        {:ok, translate_tts_response(body), latency, headers}
      end
    end
  end

  # Image: Qwen-Image, Wan and z-image ride native multimodal-generation on the
  # DashScope domain and answer output.choices[].message.content[].image.
  @impl true
  def service_post(provider, credential, :image, payload, opts) do
    with {:ok, body, latency, headers} <-
           OpenAIAdapter.post_json_with_headers(
             provider,
             credential,
             native_url(provider, @generation_path),
             image_payload(payload),
             [],
             opts
           ) do
      {:ok, image_response(body), latency, headers}
    end
  end

  # Everything else (chat-routed services): OpenAI-compatible defaults.
  @impl true
  def service_post(provider, credential, service, payload, opts) do
    OpenAIAdapter.service_post(provider, credential, service, payload, opts)
  end

  ## Family predicates #########################################################

  @doc """
  True for models that synthesize speech through native `SpeechSynthesizer`
  (`qwen-audio-*-tts*` and `cosyvoice-*`). `qwen3-tts*` / `qwen-tts` return false.
  Public: unit-testable.

      iex> Tokengate.Proxy.DashScopeAdapter.speech_synthesizer_model?("qwen-audio-4-tts")
      true

      iex> Tokengate.Proxy.DashScopeAdapter.speech_synthesizer_model?("cosyvoice-v3-flash")
      true

      iex> Tokengate.Proxy.DashScopeAdapter.speech_synthesizer_model?("qwen3-tts-flash")
      false
  """
  @spec speech_synthesizer_model?(term()) :: boolean()
  def speech_synthesizer_model?(model) when is_binary(model) do
    (String.starts_with?(model, "qwen-audio-") and String.contains?(model, "-tts")) or
      String.starts_with?(model, "cosyvoice")
  end

  def speech_synthesizer_model?(_model), do: false

  @doc """
  True for synchronous non-realtime `qwen-audio-*-asr*` models that call native
  `multimodal-generation` (`qwen-audio-4-asr`, `qwen-audio-3.1-asr-flash`, …).
  Excludes async file-transcription and realtime streaming ids. Public:
  unit-testable.

      iex> Tokengate.Proxy.DashScopeAdapter.native_stt_model?("qwen-audio-4-asr")
      true

      iex> Tokengate.Proxy.DashScopeAdapter.native_stt_model?("qwen-audio-3.1-asr-flash-filetrans")
      false

      iex> Tokengate.Proxy.DashScopeAdapter.native_stt_model?("qwen3-asr-flash")
      false
  """
  @spec native_stt_model?(term()) :: boolean()
  def native_stt_model?(model) when is_binary(model) do
    String.starts_with?(model, "qwen-audio-") and
      String.contains?(model, "-asr") and
      not String.contains?(model, "filetrans") and
      not String.contains?(model, "streaming")
  end

  def native_stt_model?(_model), do: false

  ## Image translation #########################################################

  @doc """
  Native `multimodal-generation` image body. Accepts the OpenAI shape
  (`prompt`, `size` in `WxH`, `n`) and optional reference images (`image` or
  `images` as URL/Base64 string or list), or an already-native `input` map.
  Public: unit-testable.

      iex> Tokengate.Proxy.DashScopeAdapter.image_payload(%{"model" => "qwen-image-3.5", "prompt" => "luna", "size" => "1024x1024"})
      %{
        "model" => "qwen-image-3.5",
        "input" => %{"messages" => [%{"role" => "user", "content" => [%{"text" => "luna"}]}]},
        "parameters" => %{"size" => "1024*1024"}
      }
  """
  @spec image_payload(map()) :: map()
  def image_payload(%{"input" => %{} = input} = payload) do
    %{
      "model" => payload["model"],
      "input" => input,
      "parameters" => Map.get(payload, "parameters", %{})
    }
  end

  def image_payload(payload) when is_map(payload) do
    content =
      payload
      |> reference_images()
      |> Enum.map(&%{"image" => &1})
      |> Kernel.++([%{"text" => to_string(payload["prompt"] || "")}])

    %{
      "model" => payload["model"],
      "input" => %{"messages" => [%{"role" => "user", "content" => content}]},
      "parameters" => image_parameters(payload)
    }
  end

  @doc """
  Translates a native `multimodal-generation` image response to OpenAI images
  (`data[].url`), reading `output.choices[].message.content[].image` and
  falling back to `output.results[].url` when present. Public: unit-testable.
  """
  @spec image_response(map()) :: map()
  def image_response(body) when is_map(body) do
    result = TokenPlanAdapter.image_response(body)
    data = result["data"] || []

    data =
      if data == [] do
        body
        |> results_urls()
        |> Enum.map(&%{"url" => &1})
      else
        data
      end

    case body["usage"] do
      %{} = usage -> %{"data" => data, "usage" => usage}
      _ -> %{"data" => data}
    end
  end

  ## TTS translation (SpeechSynthesizer) #######################################

  @doc """
  Native `SpeechSynthesizer` body for `qwen-audio-*-tts` and `cosyvoice-*`
  (`input.text/voice/format`). When no `voice` is given, uses the family default
  (`longanhuan_v4` for qwen-audio, `longanyang` for cosyvoice). Public:
  unit-testable.

      iex> Tokengate.Proxy.DashScopeAdapter.tts_speech_payload(%{"model" => "qwen-audio-4-tts", "input" => "hola"})
      %{
        "model" => "qwen-audio-4-tts",
        "input" => %{"text" => "hola", "voice" => "longanhuan_v4", "format" => "wav"}
      }
  """
  @spec tts_speech_payload(map()) :: map()
  def tts_speech_payload(%{"input" => %{} = input} = payload) do
    %{"model" => payload["model"], "input" => input}
  end

  def tts_speech_payload(payload) when is_map(payload) do
    input = %{
      "text" => to_string(payload["input"] || ""),
      "voice" => present(payload["voice"]) || default_speech_voice(payload["model"]),
      "format" => speech_format(payload["response_format"] || payload["format"])
    }

    input =
      case payload["sample_rate"] do
        sr when is_integer(sr) and sr > 0 -> Map.put(input, "sample_rate", sr)
        _ -> input
      end

    %{"model" => payload["model"], "input" => input}
  end

  ## STT translation (legacy qwen3-asr chat wire + native qwen-audio wire) #####

  @doc """
  The chat body a transcription request maps to. Accepts the OpenAI field
  names (`input_audio.data`, `file` as data URL) and DashScope's URL form
  (`audio_url` / `url`). Public: unit-testable.
  """
  def stt_chat_payload(payload) do
    %{
      "model" => Map.get(payload, "model"),
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "input_audio", "input_audio" => %{"data" => audio_input(payload)}}
          ]
        }
      ]
    }
  end

  @doc """
  Native `multimodal-generation` STT body (`input_audio.data` + required
  `parameters.format`), or `{:error, message}` when the request carries no
  audio. Multipart bytes from `opts[:raw_body]` become a base64 data URI.
  Public: unit-testable.
  """
  @spec stt_native_payload(map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def stt_native_payload(payload, opts \\ []) when is_map(payload) do
    TokenPlanAdapter.stt_payload(payload, opts)
  end

  @doc """
  Extracts the transcribed text from a native `multimodal-generation` STT
  response (`output.text`, or `output.choices` message text blocks) into the
  OpenAI `/audio/transcriptions` shape `{"text": …}` plus `usage`.
  Public: unit-testable.
  """
  @spec stt_native_response(map()) :: map()
  def stt_native_response(body) when is_map(body) do
    text =
      case get_in(body, ["output", "text"]) do
        t when is_binary(t) -> t
        _ -> top_or_choice_text(body)
      end

    result = %{"text" => text || ""}

    case body["usage"] do
      %{} = usage -> Map.put(result, "usage", usage)
      _ -> result
    end
  end

  @doc """
  Extracts the transcribed text into the shape OpenAI's
  `/audio/transcriptions` returns: `{"text": …}` plus the upstream usage.
  Public: unit-testable.
  """
  def translate_stt_response(%{"choices" => [%{"message" => %{"content" => content}} | _]} = body)
      when is_binary(content) do
    %{"text" => content, "usage" => Map.get(body, "usage")}
  end

  def translate_stt_response(%{"choices" => [%{"message" => %{"content" => content}} | _]} = body)
      when is_list(content) do
    text =
      content
      |> Enum.map_join(&(Map.get(&1, "text") || ""))
      |> String.trim()

    %{"text" => text, "usage" => Map.get(body, "usage")}
  end

  def translate_stt_response(body), do: body

  ## TTS translation (qwen3-tts multimodal-generation wire) ####################

  @doc """
  The native body a speech request maps to: `input.text` + `input.voice`
  (DashScope's MultiModalConversation TTS surface). Public: unit-testable.
  """
  def tts_native_payload(payload) do
    voice =
      case Map.get(payload, "voice") do
        v when is_binary(v) and v != "" -> v
        _ -> @default_tts3_voice
      end

    %{
      "model" => Map.get(payload, "model"),
      "input" => %{"text" => Map.get(payload, "input") || "", "voice" => voice}
    }
  end

  @doc """
  Extracts the generated audio out of the native response: the upstream
  answers with a URL (`output.audio.url`) valid 24h — returned as `{"url": …}`
  so the client can fetch it. Public: unit-testable.
  """
  def translate_tts_response(%{"output" => %{"audio" => audio}} = body) when is_map(audio) do
    %{
      "url" => Map.get(audio, "url"),
      "data" => Map.get(audio, "data"),
      "usage" => Map.get(body, "usage")
    }
  end

  def translate_tts_response(body), do: body

  ## Internals #################################################################

  defp native_url(provider, path), do: Tokengate.Proxy.ProviderAdapter.origin_url(provider, path)

  defp default_speech_voice(model) when is_binary(model) do
    if String.starts_with?(model, "cosyvoice"),
      do: @default_speech_voice_cosyvoice,
      else: @default_speech_voice_qwen_audio
  end

  defp default_speech_voice(_), do: @default_speech_voice_qwen_audio

  defp speech_format(value) when is_binary(value) do
    normalized = value |> String.trim() |> String.downcase()
    if normalized in @speech_formats, do: normalized, else: "wav"
  end

  defp speech_format(_value), do: "wav"

  defp image_parameters(payload) do
    %{}
    |> put_present("size", dash_size(payload["size"]))
    |> put_present("n", int(payload["n"]))
  end

  defp dash_size(size) when is_binary(size) do
    case String.split(size, "x") do
      [w, h] when w != "" and h != "" -> "#{w}*#{h}"
      _ -> present(size)
    end
  end

  defp dash_size(_size), do: nil

  defp reference_images(payload) do
    imgs =
      case payload["images"] do
        list when is_list(list) -> list
        _ -> List.wrap(payload["image"])
      end

    Enum.filter(imgs, &(is_binary(&1) and &1 != ""))
  end

  defp results_urls(body) do
    case get_in(body, ["output", "results"]) do
      results when is_list(results) ->
        for item <- results,
            is_map(item),
            url <- [item["url"] || item["image"]],
            is_binary(url) and url != "" do
          url
        end

      _ ->
        []
    end
  end

  defp top_or_choice_text(body) do
    case body["text"] do
      t when is_binary(t) ->
        t

      _ ->
        case get_in(body, ["output", "choices"]) do
          choices when is_list(choices) and choices != [] ->
            choices
            |> Enum.flat_map(fn
              %{"message" => %{"content" => content}} when is_list(content) -> content
              _ -> []
            end)
            |> Enum.map_join(&if(is_map(&1), do: Map.get(&1, "text", ""), else: ""))
            |> String.trim()
            |> case do
              "" -> nil
              txt -> txt
            end

          _ ->
            nil
        end
    end
  end

  defp audio_input(payload) do
    cond do
      is_map(payload["input_audio"]) ->
        Map.get(payload["input_audio"], "data") || ""

      is_binary(payload["file"]) ->
        payload["file"]

      is_binary(payload["audio_url"]) ->
        payload["audio_url"]

      is_binary(payload["url"]) ->
        payload["url"]

      true ->
        ""
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_value), do: nil

  defp int(value) when is_integer(value), do: value

  defp int(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp int(_value), do: nil
end
