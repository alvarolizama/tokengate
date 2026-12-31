defmodule Tokengate.Providers.ServiceModelsTest do
  @moduledoc """
  El marcado por tipo que models.dev no publica: clasificación por familia de id,
  alias de superficie (DashScope), semilla verificada y endpoints de
  descubrimiento por servicio.

  Los ids de ejemplo NO son inventados: salen de la documentación de cada
  proveedor (ver las fuentes citadas en `ServiceModels`).
  """
  use ExUnit.Case, async: true

  alias Tokengate.Providers.{Catalog, ServiceModels}

  doctest Tokengate.Providers.ServiceModels

  describe "vocabulary" do
    test "the three media types are exactly the ones models.dev cannot classify" do
      assert ServiceModels.media_types() == ~w(stt tts image)
    end

    test "media_type?/1 accepts the three and rejects the catalog-known ones" do
      for type <- ServiceModels.media_types() do
        assert ServiceModels.media_type?(type)
      end

      refute ServiceModels.media_type?("llm")
      refute ServiceModels.media_type?("embedding")
      refute ServiceModels.media_type?("decision")
      refute ServiceModels.media_type?(nil)
    end
  end

  describe "classify/2 — Alibaba / DashScope families" do
    test "stt" do
      assert ServiceModels.classify("alibaba", "qwen3-asr-flash") == "stt"
      assert ServiceModels.classify("alibaba", "qwen3-asr-flash-2026-02-10") == "stt"
      assert ServiceModels.classify("alibaba", "qwen-audio-3.0-asr-flash") == "stt"
      assert ServiceModels.classify("alibaba", "fun-asr-realtime-2026-02-28") == "stt"
      assert ServiceModels.classify("alibaba", "paraformer-realtime-v2") == "stt"
    end

    test "tts" do
      assert ServiceModels.classify("alibaba", "qwen3-tts") == "tts"
      assert ServiceModels.classify("alibaba", "qwen3-tts-flash-realtime-2025-11-27") == "tts"
      assert ServiceModels.classify("alibaba", "qwen-audio-3.0-tts-flash") == "tts"
      assert ServiceModels.classify("alibaba", "cosyvoice-v3.5-plus") == "tts"
    end

    test "image" do
      assert ServiceModels.classify("alibaba", "qwen-image-2.0-pro") == "image"
      assert ServiceModels.classify("alibaba", "wan2.7-image-pro") == "image"
      assert ServiceModels.classify("alibaba", "wan2.6-t2i") == "image"
      assert ServiceModels.classify("alibaba", "wan2.5-i2i-preview") == "image"
      assert ServiceModels.classify("alibaba", "wanx2.1-imageedit") == "image"
    end

    test "an llm id is NOT classified as a service" do
      assert ServiceModels.classify("alibaba", "qwen3-max") == nil
      assert ServiceModels.classify("alibaba", "qwen3-235b-a22b") == nil
    end
  end

  describe "classify/2 — OpenRouter families" do
    test "stt / tts (sin endpoint de listado)" do
      assert ServiceModels.classify("openrouter", "openai/whisper-1") == "stt"
      assert ServiceModels.classify("openrouter", "openai/gpt-4o-transcribe") == "stt"
      assert ServiceModels.classify("openrouter", "microsoft/mai-transcribe-2") == "stt"
      assert ServiceModels.classify("openrouter", "openai/gpt-4o-mini-tts-2025-12-15") == "tts"
      assert ServiceModels.classify("openrouter", "microsoft/mai-voice-2") == "tts"

      # Familias SIN token obvio, verificadas contra los listados en vivo de
      # OpenRouter (2026-12-28: 45 transcription y 56 speech): antes caían a
      # `llm` y se colaban en el picker de chat.
      for id <- ~w(
        elevenlabs/scribe-v3
        assemblyai/universal-3-6-pro
        nvidia/parakeet-tdt-0.6b-v3
        qwen/qwen3-asr-1.7b
        x-ai/grok-stt-2.0
        microsoft/azure-llm-speech
        mistralai/voxtral-mini-3b-2507
      ) do
        assert ServiceModels.classify("openrouter", id) == "stt",
               "expected #{id} to be stt"
      end

      for id <- ~w(
        resembleai/chatterbox-turbo
        bytedance-seed/seed-audio-1-5
        fish-audio/s2-pro
        elevenlabs/eleven-v4
        deepgram/aura-2
        canopylabs/orpheus-3b-0.1-ft
        sesame/csm-1b
        speechify/simba-3.5
      ) do
        assert ServiceModels.classify("openrouter", id) == "tts",
               "expected #{id} to be tts"
      end
    end

    test "image (verificado contra /images/models)" do
      assert ServiceModels.classify("openrouter", "qwen/qwen-image-3") == "image"
      assert ServiceModels.classify("openrouter", "black-forest-labs/flux.2-pro") == "image"
      assert ServiceModels.classify("openrouter", "openai/gpt-image-2") == "image"
      assert ServiceModels.classify("openrouter", "sourceful/riverflow-v2.7-pro") == "image"
      assert ServiceModels.classify("openrouter", "google/gemini-nano-banana-3") == "image"
      assert ServiceModels.classify("openrouter", "tencent/hy-world-2.1-panorama") == "image"
    end

    test "embedding gana sobre `image`: titan-embed-image-v1 es embedding" do
      assert ServiceModels.classify("openrouter", "amazon/titan-embed-image-v1") == "embedding"
      assert ServiceModels.type_of("openrouter", "amazon/titan-embed-image-v1") == "embedding"

      # Ramas sin token `embed`: voyage, e5/gte, bge y los sentence-transformers.
      for id <- ~w(
        mongodb/voyage-4-large
        mongodb/voyage-multimodal-3.5
        intfloat/multilingual-e5-large
        thenlper/gte-base
        baai/bge-m3
        sentence-transformers/all-minilm-l6-v2
        sentence-transformers/multi-qa-mpnet-base-dot-v1
      ) do
        assert ServiceModels.classify("openrouter", id) == "embedding",
               "expected #{id} to classify as embedding"
      end
    end

    test "el router auto de chat NO es image aunque salga en ?output_modalities=image" do
      assert ServiceModels.type_of("openrouter", "openrouter/auto") == "llm"
      assert ServiceModels.type_of("openrouter", "openrouter/auto-code") == "llm"
    end

    test "un modelo de chat con salida de audio NO es tts (es llm)" do
      assert ServiceModels.classify("openrouter", "openai/gpt-audio") == nil
      assert ServiceModels.type_of("openrouter", "openai/gpt-audio") == "llm"
    end

    # TypeSafe sólo sirve decisiones y sus ids son aliases de Jev: sin patrón,
    # el paso 3 no podría ofrecer nada para el tipo `decision`.
    test "los aliases de Jev son `decision`" do
      assert ServiceModels.classify("typesafe", "jev-latest") == "decision"
      assert ServiceModels.classify("typesafe", "jev-1.13.0") == "decision"
      assert ServiceModels.type_of("typesafe", "jev-latest") == "decision"

      # El router de chat de TypeSafe no es un alias de decision.
      assert ServiceModels.classify("typesafe", "jev-router") == nil
      assert ServiceModels.type_of("typesafe", "jev-router") == "llm"
    end

    # Decision models (System One) en OpenRouter: clef, clairic, decid/decis,
    # d1 y las familias propias. Verificado contra
    # ?output_modalities=decisions (54 ids, 2026-12-28) y el catálogo general
    # (491 filas): ningún id de chat casa.
    test "las familias de decision clasifican sin tocar los chat" do
      assert ServiceModels.classify("openrouter", "cloudflare/clef") == "decision"
      assert ServiceModels.classify("openrouter", "cloudflare/clef-flash") == "decision"
      assert ServiceModels.classify("openrouter", "cloudflare/clef-omni") == "decision"
      assert ServiceModels.classify("openrouter", "cloudflare/clairic") == "decision"
      assert ServiceModels.classify("openrouter", "liquid/d1-ultra") == "decision"
      assert ServiceModels.classify("openrouter", "liquid/d1.2") == "decision"
      assert ServiceModels.classify("openrouter", "openai/gpt-6-luna-decisions") == "decision"

      assert ServiceModels.classify("openrouter", "microsoft/microsoft-decision-1.1") ==
               "decision"

      assert ServiceModels.classify("openrouter", "perplexity/pplx-decider-v1.2") == "decision"
      assert ServiceModels.type_of("openrouter", "cloudflare/clef") == "decision"

      for id <- ~w(
        baseten/bison-1
        baseten/mammoth-1
        morph/prism
        morph/reflex
        respan/span-01-lite
        scaledown/classify-1
        subquadratic/subq-snap-1.3
        levanto/sage2
        nace-ai/drex-max-v2
        langchain/raven-1:free
        jaredpalmer/kev-4b
        typesafe/jev-1.14
        ~typesafe/jev-latest
      ) do
        assert ServiceModels.type_of("openrouter", id) == "decision",
               "expected #{id} to be decision, not llm"
      end

      # Los chats con el mismo namespace NO se arrastran:
      for id <- ~w(morph/morph-v3-large scaledown/toolcall-fast subquadratic/subq-savant-1.5) do
        assert ServiceModels.type_of("openrouter", id) == "llm", "expected #{id} to stay llm"
      end
    end

    test "el router de Jev es chat, no decision" do
      assert ServiceModels.classify("openrouter", "typesafe/jev-router") == nil
      assert ServiceModels.type_of("openrouter", "typesafe/jev-router") == "llm"
      assert ServiceModels.type_of("openrouter", "typesafe/jev-router:free") == "llm"
    end

    test "un chat cualquiera no se clasifica como servicio" do
      assert ServiceModels.classify("openrouter", "anthropic/claude-opus-4.7") == nil
      assert ServiceModels.type_of("openrouter", "anthropic/claude-opus-4.7") == "llm"
    end
  end

  describe "classify/2 — Fireworks families" do
    # Fireworks sirve decisiones System One en `/inference/v1/decisions` (y
    # `/systemone`); chat contra esos ids = 400. Sin patrón del proveedor caen a
    # `llm` (el hint sólo reconoce `typesafe/`): el picker de `decision` sale
    # vacío y el alta los tipa como chat. Ids verificados contra el Model
    # Library de fireworks.ai (367 ids, 2026-12-28).
    test "los modelos de decisión son `decision`, no `llm`" do
      for id <- ~w(
        accounts/fireworks/models/rune
        accounts/fireworks/models/drex
        accounts/fireworks/models/drex-v2-0
        accounts/fireworks/models/kalshi-glimmer-decision-v1
        rune
        drex-v2-0
      ) do
        assert ServiceModels.classify("fireworks-ai", id) == "decision",
               "expected #{id} to classify as decision"

        assert ServiceModels.type_of("fireworks-ai", id) == "decision",
               "expected #{id} to be typed decision, not llm"
      end
    end

    test "los embeddings son `embedding` y los rerankers no entran al picker de embedding" do
      for id <- ~w(
        accounts/fireworks/models/qwen3-embedding-8b
        accounts/fireworks/models/qwen3-embedding-4b
        accounts/fireworks/models/qwen3-embedding-0p6b
        accounts/fireworks/models/voyage-4
        accounts/fireworks/models/voyage-4-large
        accounts/fireworks/models/voyage-4-lite
        accounts/fireworks/models/voyage-4-nano
        accounts/fireworks/models/voyage-multimodal-3-5
        accounts/fireworks/models/bge-m3
        accounts/fireworks/models/nemotron-3-embed-8b-bf16
      ) do
        assert ServiceModels.classify("fireworks-ai", id) == "embedding",
               "expected #{id} to classify as embedding"

        assert ServiceModels.type_of("fireworks-ai", id) == "embedding",
               "expected #{id} to be typed embedding"
      end

      # Rerankers son `rerank` (su propia superficie `/v1/rerank`), nunca embedding.
      assert ServiceModels.type_of("fireworks-ai", "accounts/fireworks/models/qwen3-reranker-8b") ==
               "rerank"

      assert ServiceModels.type_of(
               "fireworks-ai",
               "accounts/fireworks/models/voyage-rerank-2-5"
             ) == "rerank"
    end

    test "los modelos de chat de Fireworks siguen siendo llm" do
      for id <- ~w(
        accounts/fireworks/models/glm-5p3
        accounts/fireworks/models/kimi-k3
        accounts/fireworks/models/deepseek-v4p1-flash-1017
        accounts/fireworks/routers/glm-5p3-flex
      ) do
        assert ServiceModels.classify("fireworks-ai", id) == nil
        assert ServiceModels.type_of("fireworks-ai", id) == "llm"
      end
    end
  end

  describe "classify/2 — NaN families" do
    # El catálogo REAL de api.nan.builders + su docs/models (27 ids,
    # verificado 2026-12-29). La API trae un campo `mode`, pero el listado del
    # gateway sólo extrae ids, así que lo que ata cada id a su tipo es el
    # patrón del proveedor: este mapa es el contrato.
    test "cada id del catálogo cae en su tipo" do
      catalogue = %{
        "whisper" => "stt",
        "kokoro" => "tts",
        "flux-2-klein" => "image",
        "qwen-image-2.1" => "image",
        "qwen3-embedding" => "embedding",
        # El único modelo de decisiones: /v1/decisions (OpenAI) y /v1/systemone.
        "qwen4-35b-a3b-decide" => "decision",
        # Los veinte de chat: ninguno casa con los patrones de media/decision.
        "glm5.3" => "llm",
        "glm5.3-flash" => "llm",
        "glm5.4" => "llm",
        "deepseek-v4-flash" => "llm",
        "deepseek-v4-pro" => "llm",
        "qwen3.8-flash" => "llm",
        "qwen3.8-max" => "llm",
        "qwen4-max" => "llm",
        "qwen4-35b-a3b" => "llm",
        "kimi-k3.1-pro" => "llm",
        "hy4" => "llm",
        "hy4-flash" => "llm",
        "gemma4" => "llm",
        "mimo-v2.6-flash" => "llm",
        "gpt-6.1-terra" => "llm",
        "gpt-6.1-sol" => "llm",
        "gpt-6-astra" => "llm",
        "claude-haiku-5-5" => "llm",
        "claude-sonnet-5-5" => "llm",
        "claude-opus-5-5" => "llm",
        # `rerank` (Qwen3-Reranker-8B): superficie `/v1/rerank` restaurada.
        "rerank" => "rerank"
      }

      for {id, type} <- catalogue do
        assert ServiceModels.type_of("nan", id) == type,
               "nan/#{id} debería ser #{type}, fue #{inspect(ServiceModels.type_of("nan", id))}"
      end
    end

    test "el embedding se declara en el patrón, no sólo por el hint" do
      assert ServiceModels.classify("nan", "qwen3-embedding") == "embedding"
    end

    test "el modelo de decisiones se declara en el patrón y su chat hermano sigue llm" do
      assert ServiceModels.classify("nan", "qwen4-35b-a3b-decide") == "decision"
      assert ServiceModels.classify("nan", "qwen4-35b-a3b") == nil
      assert ServiceModels.type_of("nan", "qwen4-35b-a3b") == "llm"
    end

    test "un chat omnimodal NO es tts: la entrada de audio no es el endpoint de voz" do
      assert ServiceModels.classify("nan", "mimo-v2.6-flash") == nil
    end

    test "un id sin superficie conocida no se inventa un tipo" do
      # `minimax-h3` viene en /models sin `mode`, no está en la doc del
      # proveedor y con la key del operador responde 403: no hay nada que
      # clasificar más allá del hint del id.
      assert ServiceModels.type_of("nan", "minimax-h3") == "llm"
    end

    test "la semilla es exactamente lo que el proveedor publica" do
      assert ServiceModels.known_ids("nan", "stt") == ~w(whisper)
      assert ServiceModels.known_ids("nan", "tts") == ~w(kokoro)
      assert ServiceModels.known_ids("nan", "image") == ~w(flux-2-klein qwen-image-2.1)
      assert ServiceModels.known_ids("nan", "embedding") == ~w(qwen3-embedding)
      assert ServiceModels.known_ids("nan", "decision") == ~w(qwen4-35b-a3b-decide)
      assert ServiceModels.known_ids("nan", "rerank") == ~w(rerank)
    end
  end

  describe "classify/2 — Helmcode" do
    # Mismo stack de modelos abiertos que NaN (`whisper`, `kokoro`,
    # `flux-2-klein`) en otro host: el tipo sale de la familia del id.
    test "las familias de media clasifican y los de chat no" do
      assert ServiceModels.classify("helmcode", "whisper") == "stt"
      assert ServiceModels.classify("helmcode", "kokoro") == "tts"
      assert ServiceModels.classify("helmcode", "flux-2-klein") == "image"
      assert ServiceModels.classify("helmcode", "qwen3-embedding") == "embedding"

      assert ServiceModels.classify("helmcode", "deepseek-v4-flash") == nil
      assert ServiceModels.classify("helmcode", "qwen3.6") == nil
      assert ServiceModels.classify("helmcode", "gemma4") == nil
    end

    test "la semilla es lo que su docs/models publica" do
      assert ServiceModels.known_ids("helmcode", "stt") == ~w(whisper)
      assert ServiceModels.known_ids("helmcode", "tts") == ~w(kokoro)
      assert ServiceModels.known_ids("helmcode", "image") == ~w(flux-2-klein)
      assert ServiceModels.known_ids("helmcode", "embedding") == ~w(qwen3-embedding)
      assert ServiceModels.known_ids("helmcode", "decision") == ~w(qwen4-35b-a3b-decide)
      assert ServiceModels.type_of("helmcode", "qwen4-35b-a3b-decide") == "decision"
      assert ServiceModels.known_ids("helmcode", "rerank") == ~w(rerank)
    end
  end

  describe "classify/2 — Alibaba Token Plan" do
    # El plan sirve un SUBCONJUNTO de Model Studio, con las mismas familias de
    # id: comparte los patrones de `alibaba` vía `@shared_surfaces`, pero su
    # semilla es propia.
    test "las familias de Model Studio clasifican igual" do
      assert ServiceModels.classify("alibaba-token-plan", "qwen-audio-3.0-asr-flash") == "stt"
      assert ServiceModels.classify("alibaba-token-plan", "qwen-audio-3.0-tts-plus") == "tts"
      assert ServiceModels.classify("alibaba-token-plan", "qwen-image-3.0-pro") == "image"
      assert ServiceModels.classify("alibaba-token-plan", "wan2.7-image-pro") == "image"
      assert ServiceModels.classify("alibaba-token-plan-cn", "qwen-audio-3.0-tts-plus") == "tts"
    end

    test "los modelos de chat del plan no se clasifican como servicio" do
      for id <- ~w(qwen3.7-max qwen3.8-flash qwen4-max glm-5.3 deepseek-v4.1-flash auto) do
        assert ServiceModels.type_of("alibaba-token-plan", id) == "llm"
      end
    end

    test "la semilla es la del PLAN, no la de DashScope entero" do
      assert ServiceModels.known_ids("alibaba-token-plan", "stt") ==
               ~w(qwen-audio-3.0-asr-flash)

      assert ServiceModels.known_ids("alibaba-token-plan", "tts") ==
               ~w(qwen-audio-3.0-tts-plus)

      assert ServiceModels.known_ids("alibaba-token-plan", "image") ==
               ~w(qwen-image-3.0-pro wan2.7-image wan2.7-image-pro)

      # CosyVoice y los wan*-t2i están en la semilla de `alibaba` pero el plan
      # NO los sirve: heredarlos ofrecería ids que el upstream rechaza.
      refute "cosyvoice-v3-plus" in ServiceModels.known_ids("alibaba-token-plan", "tts")
      refute "wan2.6-t2i" in ServiceModels.known_ids("alibaba-token-plan", "image")

      # El alias de la región comparte la tabla (mismo catálogo, otro host).
      assert ServiceModels.known_ids("alibaba-token-plan-cn", "stt") ==
               ServiceModels.known_ids("alibaba-token-plan", "stt")
    end
  end

  describe "superficies compartidas" do
    test "alibaba-cn resuelve a la tabla de alibaba" do
      for key <- ~w(alibaba alibaba-cn) do
        assert ServiceModels.classify(key, "qwen3-asr-flash") == "stt"
        assert ServiceModels.known_ids(key, "stt") == ServiceModels.known_ids("alibaba", "stt")
      end
    end
  end

  describe "type_of/2" do
    test "el patrón del proveedor gana sobre el hint del id" do
      # "qwen3-tts-flash" no lleva señal en el id — sólo la familia lo clasifica.
      assert ServiceModels.type_of("alibaba", "qwen3-tts-flash") == "tts"
    end

    test "cae al hint de models.dev cuando ningún patrón casa" do
      assert ServiceModels.type_of("openai", "google/gemini-embedding-001") == "embedding"
      assert ServiceModels.type_of("typesafe", "typesafe/jev") == "decision"
      assert ServiceModels.type_of("no-such-provider", "text-embedding-3-large") == "embedding"
    end

    test "un proveedor desconocido no rompe: hint del id" do
      assert ServiceModels.type_of(nil, "openai/gpt-5-nano") == "llm"
      assert ServiceModels.type_of("alibaba", nil) == "llm"
    end

    # El caso oMLX: una fila CUSTOM no tiene key de catálogo, así que no tiene
    # familias verificadas — no hereda las de ningún otro proveedor. Su tipo sale
    # SOLO del hint del id, que es lo único que el id delata.
    test "sin key de catálogo no se hereda ninguna familia (fila custom: oMLX)" do
      # Un id con familia de OTRO proveedor no se clasifica por esa familia.
      assert ServiceModels.classify(nil, "flux-2-klein") == nil
      assert ServiceModels.classify(nil, "qwen3-asr-flash") == nil
      # El hint del id sí aplica: un embedding local se lista como embedding.
      assert ServiceModels.type_of(nil, "mlx-community/Qwen3-Embedding-0.6B-4bit") == "embedding"
      # El hint global del id también reconoce rerankers locales como `rerank`.
      assert ServiceModels.type_of(nil, "bge-reranker-v2-m3") == "rerank"
    end
  end

  describe "semilla verificada (@known_ids)" do
    test "cada id de la semilla clasifica a SU propio tipo — invariante" do
      entries =
        for provider_key <- ServiceModels.provider_keys(),
            type <- ServiceModels.media_types(),
            model_id <- ServiceModels.known_ids(provider_key, type) do
          {provider_key, model_id, type}
        end

      assert entries != []

      for {provider_key, model_id, type} <- entries do
        assert ServiceModels.classify(provider_key, model_id) == type,
               "#{provider_key}/#{model_id} debería clasificar como #{type}, " <>
                 "clasificó como #{inspect(ServiceModels.classify(provider_key, model_id))}"
      end
    end

    test "seed_models_of_type/1 cruza proveedores" do
      assert {"alibaba", "qwen3-asr-flash"} in ServiceModels.seed_models_of_type("stt")

      assert {"openrouter", "openai/gpt-image-2"} in ServiceModels.seed_models_of_type("image")
    end

    # Invariante que ata la semilla con el paso 1 del wizard: cada fila tiene que
    # estar en un proveedor que DECLARE ese tipo. Si no, es INALCANZABLE — el paso
    # 1 filtra por capability, así que el proveedor no aparece para ese tipo y el
    # id sembrado jamás se ofrece.
    test "toda fila de la semilla está en un proveedor que DECLARA su tipo" do
      inalcanzables =
        for type <- ServiceModels.media_types(),
            {provider_key, id} <- ServiceModels.seed_models_of_type(type),
            not Tokengate.Providers.Catalog.declares?(provider_key, type) do
          {provider_key, type, id}
        end

      assert inalcanzables == []
    end

    test "la semilla de TypeSafe cubre `decision`, que su proveedor declara" do
      assert ServiceModels.known_ids("typesafe", "decision") == ~w(jev-latest jev-1.13.0)
      assert Tokengate.Providers.Catalog.declares?("typesafe", "decision")
    end

    test "la semilla de OpenRouter cubre `decision` con los ids verificados" do
      assert ServiceModels.known_ids("openrouter", "decision") ==
               ~w(cloudflare/clef cloudflare/clef-flash liquid/d1-ultra)

      assert Tokengate.Providers.Catalog.declares?("openrouter", "decision")
    end

    test "known_ids/2 vacío para un tipo o proveedor sin semilla" do
      # Alibaba `alibaba` ya tiene semilla `decision` (`decision-model` en System One);
      # se verifica un tipo sin semilla en proveedor con semilla y viceversa:
      assert ServiceModels.known_ids("openai", "decision") == []
      assert ServiceModels.known_ids("openai", "stt") == []
      assert ServiceModels.known_ids(nil, "stt") == []
      # Una fila custom (oMLX) no está ni debe estar en la semilla de código.
      assert ServiceModels.known_ids(nil, "embedding") == []
    end

    test "la semilla de alibaba cubre los modelos nuevos de image, tts y stt (2026-12-30)" do
      img = ServiceModels.known_ids("alibaba", "image")
      assert "qwen-image-3.5" in img
      assert "qwen-image-2.1-pro" in img
      assert "qwen-image-2.1-turbo" in img

      tts = ServiceModels.known_ids("alibaba", "tts")
      assert "qwen-audio-4-tts" in tts
      assert "qwen-audio-3.1-tts-plus" in tts
      assert "qwen-audio-3.1-tts-flash" in tts
      assert "cosyvoice-v3-flash" in tts

      stt = ServiceModels.known_ids("alibaba", "stt")
      assert "qwen-audio-4-asr" in stt
      assert "qwen-audio-3.1-asr-flash" in stt
      assert "qwen-audio-3.1-asr-flash-message" in stt

      for type <- ~w(image tts stt embedding decision) do
        assert ServiceModels.known_ids("alibaba-cn", type) ==
                 ServiceModels.known_ids("alibaba", type)
      end

      # Decision and embedding seeds (`Model Studio` OpenAI/System One docs 2026-12-31).
      assert ServiceModels.known_ids("alibaba", "decision") == ["decision-model"]
      assert ServiceModels.type_of("alibaba", "decision-model") == "decision"
      assert Catalog.declares?("alibaba", "decision")

      assert ServiceModels.known_ids("alibaba", "embedding") ==
               ~w(qwen3.7-text-embedding text-embedding-v4 text-embedding-v3)

      for id <- ~w(qwen3.7-text-embedding text-embedding-v4 text-embedding-v3) do
        assert ServiceModels.type_of("alibaba", id) == "embedding"
      end

      assert Catalog.declares?("alibaba", "embedding")

      # Token Plan keeps its own subset seed (no DashScope-only CosyVoice nor text embedding).
      refute "cosyvoice-v3-flash" in ServiceModels.known_ids("alibaba-token-plan", "tts")
      refute "qwen-audio-4-tts" in ServiceModels.known_ids("alibaba-token-plan", "tts")
      assert ServiceModels.known_ids("alibaba-token-plan", "embedding") == []
    end

    test "provider_keys/0 lista los proveedores con semilla" do
      keys = ServiceModels.provider_keys()
      assert "alibaba" in keys
      assert "openrouter" in keys
      assert "fireworks-ai" in keys
      assert "helmcode" in keys
      refute "alibaba-cn" in keys
    end
  end

  describe "descubrimiento por servicio (@discovery)" do
    test "OpenRouter publica catálogo por servicio para sus media types" do
      assert ServiceModels.discovery("openrouter", "stt") ==
               "/models?output_modalities=transcription"

      assert ServiceModels.discovery("openrouter", "tts") == "/models?output_modalities=speech"
      assert ServiceModels.discovery("openrouter", "image") == "/models?output_modalities=image"

      assert ServiceModels.discovery("openrouter", "embedding") ==
               "/models?output_modalities=embeddings"

      assert ServiceModels.discovery("openrouter", "decision") ==
               "/models?output_modalities=decisions"
    end

    test "un proveedor sin catálogo por servicio no tiene discovery" do
      assert ServiceModels.discovery("alibaba", "image") == nil
      assert ServiceModels.discovery("fireworks-ai", "image") == nil
      assert ServiceModels.discovery(nil, "image") == nil
    end

    test "discoverable_provider_keys/0" do
      assert ServiceModels.discoverable_provider_keys() == ["openrouter"]
    end
  end

  describe "classify/2 — Mistral y SteadyRouter" do
    test "mistral clasifica voxtral-mini-tts como tts, voxtral-mini como stt y deja voxtral-small en llm" do
      assert ServiceModels.classify("mistral", "voxtral-mini-tts-latest") == "tts"
      assert ServiceModels.classify("mistral", "voxtral-mini-latest") == "stt"
      assert ServiceModels.classify("mistral", "voxtral-small-latest") == nil
      assert ServiceModels.type_of("mistral", "voxtral-small-latest") == "llm"
    end

    test "steadyrouter clasifica modelos de imagen" do
      assert ServiceModels.classify("steadyrouter", "gpt-image-2-c") == "image"
      assert ServiceModels.type_of("steadyrouter", "gpt-6.1-sol") == "llm"
    end
  end

  describe "classify/2 — proveedores multimedia del catálogo" do
    test "openai, xai, vercel, nvidia, digitalocean, poe, kenari, stepfun y zenmux clasifican sus familias sin falsos positivos" do
      assert ServiceModels.classify("openai", "gpt-image-2") == "image"
      assert ServiceModels.classify("openai", "whisper-1") == "stt"
      assert ServiceModels.classify("openai", "tts-1-hd") == "tts"
      assert ServiceModels.classify("openai", "gpt-audio") == nil

      assert ServiceModels.classify("xai", "grok-imagine-image") == "image"
      assert ServiceModels.classify("xai", "grok-4") == nil

      assert ServiceModels.classify("vercel", "bytedance/seedream-5.0-pro") == "image"
      assert ServiceModels.classify("vercel", "fish-audio/s2-pro") == "tts"
      assert ServiceModels.classify("vercel", "spacexai/grok-stt") == "stt"
      assert ServiceModels.classify("vercel", "bfl/flux-3-video") == nil
      assert ServiceModels.classify("vercel", "meta/muse-wonder-1.0") == nil

      assert ServiceModels.classify("nvidia", "nvidia/magpie-tts-zeroshot") == "tts"
      assert ServiceModels.classify("nvidia", "nvidia/nemotron-voicechat") == nil
      assert ServiceModels.classify("nvidia", "nvidia/studiovoice") == nil

      assert ServiceModels.classify("poe", "elevenlabs/elevenlabs-v3") == "tts"
      assert ServiceModels.classify("poe", "elevenlabs/elevenlabs-music") == nil
      assert ServiceModels.classify("poe", "google/imagen-4") == "image"

      assert ServiceModels.classify("digitalocean", "fal-ai/stable-audio-25/text-to-audio") ==
               "tts"

      assert ServiceModels.classify("digitalocean", "fal-ai/fast-sdxl") == "image"
      assert ServiceModels.classify("kenari", "gemini-3-8-flash-lite-tts") == "tts"
      assert ServiceModels.classify("stepfun", "stepaudio-2.5-asr") == "stt"
      assert ServiceModels.classify("zenmux", "x-ai/grok-voice-tts-1.0") == "tts"
    end

    test "familias de embedding sin token `embed` clasifican como embedding y excluyen rerankers" do
      for id <- ~w(
        voyage/voyage-4
        BAAI/bge-m3
        bge_multilingual_gemma2
        intfloat/multilingual-e5-large-instruct
        gte-large-en-v1.5
        all-mini-lm-l6-v2
        multi-qa-mpnet-base-dot-v1
      ) do
        assert ServiceModels.type_of("stepping-stone", id) == "embedding",
               "expected #{id} to classify as embedding"
      end

      # El hint global del id también reconoce rerankers locales como `rerank`.
      assert ServiceModels.type_of(nil, "bge-reranker-v2-m3") == "rerank"
      assert ServiceModels.type_of("vercel", "voyage/rerank-3") == "rerank"
    end
  end
end
