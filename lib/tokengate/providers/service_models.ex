defmodule Tokengate.Providers.ServiceModels do
  @moduledoc """
  De qué TIPO es un modelo de un proveedor — en código, no en models.dev.

  ## Por qué existe

  `models.dev` sólo publica parte de la superficie del gateway: sus ids son
  sobre todo de chat (y algo de embeddings). Los **tres servicios de media**
  (`stt`, `tts`, `image`) y los modelos de `rerank` / `decision` de clústeres
  propios no existen o no se distinguen ahí, así que el único marcado que había
  —`ModelIds.model_type_hint/1`, un regex sobre el id— no puede clasificarlos:
  un `qwen3-tts-flash`, un `rerank` pelado o un `gpt-image-2` caen a `"llm"`.

  Este módulo es la mitad que falta. Es DATA code-owned, como
  `Catalog.@code_providers` o `ModelIds.@code_models`: viaja con el release,
  no es una fila que el operador edite.

  ## Por qué PATRONES y no una lista exhaustiva

  Una lista de ids envejece mal: los proveedores publican variantes con fecha
  (`wan2.7-t2v-2026-04-25`, `qwen3-tts-flash-2025-11-27`) y dejan fuera ids que
  sí existen. Una lista incompleta clasifica mal en silencio, que es peor que no
  clasificar.

  Lo que sí es estable es la **familia** del id, y las familias están
  verificadas contra la documentación de cada proveedor (ver `@patterns`). Por
  eso el marcado es un patrón ordenado por proveedor —mismo criterio que
  `ModelIds.model_type_hint/1`, que ya clasifica por regex— y el operador
  confirma el tipo en el formulario, igual que hace hoy con llm/embedding.

  ## Tres fuentes, en este orden

    1. `@patterns` — la familia del id (los tres servicios).
    2. `ModelIds.model_type_hint/1` — el hint de models.dev
       (`embedding`, `decision`, `llm`).
    3. `@discovery` — un proveedor que publica un catálogo POR SERVICIO
       (`{base}/images/models`) se lista en vivo desde ahí; es la fuente más
       fiable cuando existe.

  `@known_ids` es sólo la semilla verificada (los ids que la doc del proveedor
  confirma literalmente): sirve para poblar el selector cuando no hay catálogo
  en vivo, nunca como vocabulario cerrado.

  ## Superficies compartidas

  Varios `provider_key` hablan la MISMA superficie y sirven los MISMOS ids,
  cambiando sólo host y API keys: `alibaba` y `alibaba-cn` (DashScope intl/cn).
  Se declaran una vez bajo `alibaba` y se resuelven por alias
  (`@shared_surfaces`), en vez de duplicar la tabla.
  """

  alias Tokengate.Providers.ModelIds

  @media_types ~w(stt tts image)

  @shared_surfaces %{
    "alibaba-cn" => "alibaba",
    # El Token Plan comparte las FAMILIAS de id de DashScope (mismos modelos,
    # mismo host de Model Studio) pero su plan sirve un subconjunto: comparte
    # `@patterns` y declara su propia semilla (ver `@known_ids`).
    "alibaba-token-plan" => "alibaba",
    "alibaba-token-plan-cn" => "alibaba"
  }

  # Patrones ordenados por proveedor: el PRIMERO que casa gana. El orden importa
  # dentro de cada lista.
  #
  # Familia                  Fuente verificada
  # -----------------------  -----------------------------------------------
  # qwen3-asr-*, fun-asr*,   help/en/model-studio/asr-model
  #   qwen-audio-*-asr-*,
  #   paraformer-*
  # qwen3-tts-*, qwen-tts*,  help/en/model-studio/tts-model
  #   qwen-audio-*-tts-*, 
  #   cosyvoice-*
  # qwen-image-*, wan*-t2i/  help/en/model-studio/image-model
  #   i2i, *-imageedit
  # whisper, kokoro,         api.nan.builders/v1/models (`mode`) + nan.builders/docs/models
  #   flux-*, qwen-image-*
  @patterns %{
    "alibaba" => [
      # `rerank` first (`qwen3-rerank`, `qwen3.7-text-rerank`, `gte-rerank-v2`),
      # then `embed` (`qwen3.7-text-embedding`) and `decision-model`.
      {~r/rerank/i, "rerank"},
      {~r/embed/i, "embedding"},
      {~r/^decision-model/i, "decision"},
      {~r/asr|paraformer/i, "stt"},
      {~r/tts|cosyvoice/i, "tts"},
      {~r/image|t2i|i2i/i, "image"}
    ],
    # OpenRouter expone cada servicio de media con su propia superficie:
    #   * image  → POST /api/v1/images/generations   (descubrible: /images/models)
    #   * stt    → POST /api/v1/audio/transcriptions (SIN endpoint de listado)
    #   * tts    → POST /api/v1/audio/speech         (SIN endpoint de listado)
    # Familias verificadas contra los listados en vivo de OpenRouter
    # (2026-12-28: 491 del catálogo general, 45 transcription, 56 speech,
    # 79 image, 47 embeddings, 54 decisions — 759 ids únicos): con estos
    # patrones la clasificación clava el listado en vivo, 0 falsos positivos
    # sobre los ids de chat. Lo que antes caía a `llm` (el hint sólo ve
    # `embed`/`typesafe/`) son las familias sin token obvio: `scribe`,
    # `parakeet`, `asr`, `stt`, `assemblyai/universal`, `azure-llm-speech`,
    # `voxtral-mini-3b` (stt); `chatterbox`, `seed-audio`,
    # `fish-audio/(sN|drama)`, `elevenlabs/eleven`, `deepgram/aura`,
    # `orpheus`, `sesame/csm`, `simba` (tts); `riverflow`, `nano-banana`,
    # `hy-world` (image); `clairic`, `baseten/`, `morph/(prism|reflex)`,
    # `respan/`, `scaledown/classify`, `subq-snap`, `levanto/`,
    # `nace-ai/drex`, `drex`, `langchain/raven`, `kev-4b` (decision).
    # `gpt-audio` (chat con salida de audio) NO casa con
    # `tts|speech|voice|kokoro` a propósito — es un llm, no el endpoint de voz.
    # `embedding` va ANTES de `image`: `amazon/titan-embed-image-v1` lleva
    # `image` en el nombre y es un embedding.
    # `openrouter/auto*` aparece en el listado `?output_modalities=image`
    # (output `text+image`) pero es el router de chat: queda en `llm`.
    # Los alias `~<id>` (p. ej. `~typesafe/jev-latest`) los resuelve el
    # hint en `ModelIds.model_type_hint/1`, que recorta el `~`.
    "openrouter" => [
      {~r/rerank/i, "rerank"},
      {~r/whisper|transcribe|deepgram\/nova|chirp|scribe|parakeet|(^|[-_\/])asr([-_.\/]|$)|assemblyai\/universal|azure-llm-speech|voxtral-mini-3b|(^|[-_\/])stt([-_.\/]|$)/i,
       "stt"},
      {~r/kokoro|tts|speech|voice|chatterbox|seed-audio|fish-audio\/(s\d|drama)|elevenlabs\/eleven|deepgram\/aura|orpheus|sesame\/csm|simba/i,
       "tts"},
      {~r/(^|[-_\/])embed|(^|[-_\/])voyage[-_\/](?!.*rerank)|(^|[-_\/])(e5|gte)[-_]|(^|[-_\/])bge[-_](?!.*rerank)|mini[-_]?lm|mpnet/i,
       "embedding"},
      {~r/image|flux|seedream|recraft|krea|mai-image|muse-image|riverflow|nano-banana|hy-world/i,
       "image"},
      # Decision models (System One): las familias con señal en el id —
      # `clef` (Cloudflare), `clairic` (Cloudflare), `decid`/`decis`
      # (decide, decider, decision, decisions: OpenAI, Microsoft, Google,
      # HeyGen, Perplexity, Parallel) y `d1` anclado a un segmento (Liquid).
      # El resto son familias propias verificadas contra
      # `?output_modalities=decisions` (54 ids, 2026-12-28): baseten/* (hoy
      # sólo decisiones en OR), morph/{prism,reflex}, respan/span-*,
      # scaledown/classify-1, subquadratic/subq-snap-*, levanto/sage2,
      # nace-ai/drex-max-v2, langchain/raven-1, jaredpalmer/kev-4b.
      # `typesafe/jev-*` y su alias `~typesafe/jev-latest` los resuelve el
      # hint de prefijo; el `typesafe/jev-router` es CHAT y el hint lo
      # excluye.
      {~r/clef|clairic|decid|decis|(^|[-_\/])d1([-_.\/:]|$)|baseten\/|morph\/(prism|reflex)|respan\/span|scaledown\/classify|subq-snap|levanto\/sage|(^|[-_\/])drex([-_.\/]|$)|langchain\/raven|(^|[-_\/])kev([-_.\/]|$)/i,
       "decision"}
    ],
    # TypeSafe publica SÓLO el endpoint de decisiones (`/v1/systemone`); sus ids
    # son aliases de Jev (`jev-latest`, `jev-1.13.0`), que sin este patrón
    # caerían a `llm` y el paso 2 no los ofrecería para el tipo `decision`.
    # `jev-router` (y su variante con `:` tipo `jev-router:free`) es el router
    # de CHAT de TypeSafe: queda fuera del patrón.
    "typesafe" => [
      {~r/jev(?!-router)/i, "decision"}
    ],
    # Fireworks sirve modelos de decisión System One en `/inference/v1/decisions`
    # y `/inference/v1/systemone` (chat contra ellos = 400): `rune` (Surogate),
    # los `drex` de Nace (`drex`, `drex-v2-0`) y `kalshi-glimmer-decision-v1`.
    # Sin este patrón caen a `llm`: el hint del id (`ModelIds.model_type_hint/1`)
    # sólo reconoce el prefijo `typesafe/`, así que el picker de `decision` sale
    # vacío y el alta los tipa como chat.
    # Familias verificadas contra el Model Library de fireworks.ai (367 ids,
    # 2026-12-28): ningún id de chat lleva `rune`/`drex` ni el segmento `decision`.
    # Embeddings: Qwen3 Embedding, Voyage 4/multimodal, BERT (`bge-m3`) y
    # Nemotron Embed (el hint del id ya los cubre; la cláusula los declara a
    # nivel proveedor). Rerankers (`qwen3-reranker-*`, `voyage-rerank-2-5`,
    # `bge-reranker-*`) son `rerank` (superficie `/v1/rerank` restaurada en
    # 2026-12-31), nunca embeddings de retrieval.
    "fireworks-ai" => [
      {~r/rerank/i, "rerank"},
      {~r/(^|[-_\/])(rune|drex)([-_.\/]|$)|(^|[-_\/])decision([-_.\/]|$)/i, "decision"},
      {~r/(^|[-_\/])embed|(^|[-_\/])voyage[-_\/](?!.*rerank)|(^|[-_\/])bge[-_](?!.*rerank)/i,
       "embedding"}
    ],
    # NaN publica UN solo catálogo (`/models`) con un campo `mode` que el
    # listado no lee —sólo extrae ids—, así que el tipo sale de la familia.
    # Verificado contra https://nan.builders/docs/models y
    # /docs/api#tag/decisions (27 ids, 2026-12-29): `whisper`, `kokoro`,
    # `flux-2-klein`, `qwen-image-2.1`, `qwen3-embedding`,
    # `qwen4-35b-a3b-decide` (decision, `mode: "decision"`, served on
    # POST /v1/decisions OpenAI shape and POST /v1/systemone Clef shape) y
    # NINGÚN id de chat (glm5.3, glm5.4, deepseek-v4-*, qwen3.8-flash,
    # qwen4-max, qwen4-35b-a3b, hy4*, kimi-k3.1-pro, mimo-v2.6-flash, gemma4,
    # gpt-6*, claude-*) lleva esas palabras. `mimo-v2.6-flash` es omnimodal con
    # entrada de audio y aun así es un `llm`: el patrón de tts no lo toca.
    # El id `rerank` (Qwen3-Reranker-8B) es el modelo de `rerank` del cluster.
    # `decide` anclado a segmento: `qwen4-35b-a3b` (chat) no casa; sólo su
    # variante `-decide` es el modelo de decisiones.
    "nan" => [
      {~r/rerank/i, "rerank"},
      {~r/(^|[-_\/])(decide|decision)([-_.\/]|$)/i, "decision"},
      {~r/whisper|transcri/i, "stt"},
      {~r/kokoro|tts/i, "tts"},
      {~r/embed/i, "embedding"},
      {~r/flux|qwen-image|image/i, "image"}
    ],
    # Helmcode sirve el MISMO stack de modelos abiertos que NaN (whisper,
    # kokoro, flux-2-klein, qwen3-embedding, `rerank`, `qwen4-35b-a3b-decide`)
    # en su propio host, así que hereda las mismas familias: el tipo sale del
    # id y ningún modelo de chat casa con ellas (`deepseek-v4-flash`,
    # `qwen3.6`, `gemma4`).
    "helmcode" => [
      {~r/rerank/i, "rerank"},
      {~r/(^|[-_\/])(decide|decision)([-_.\/]|$)/i, "decision"},
      {~r/whisper|transcri/i, "stt"},
      {~r/kokoro|tts/i, "tts"},
      {~r/embed/i, "embedding"},
      {~r/flux|qwen-image|image/i, "image"}
    ],
    # Mistral: voxtral-mini-tts-* es TTS (va antes de voxtral-mini), mientras
    # voxtral-mini-* / *transcribe* son STT; voxtral-small-* es chat multimodal
    # y queda como llm.
    "mistral" => [
      {~r/tts/i, "tts"},
      {~r/voxtral-mini|transcribe/i, "stt"}
    ],
    # SteadyRouter publica generación de imágenes (`gpt-image-*`, etc.).
    "steadyrouter" => [
      {~r/image|flux|seedream|recraft/i, "image"}
    ],
    # OpenAI: whisper/transcribe para STT, tts/mini-tts para TTS, gpt-image/
    # chatgpt-image/dall-e para imagen. `gpt-audio` y `gpt-realtime` quedan en llm.
    "openai" => [
      {~r/tts/i, "tts"},
      {~r/whisper|transcribe/i, "stt"},
      {~r/gpt-image|chatgpt-image|dall-e/i, "image"}
    ],
    # xAI: grok-imagine-image / grok-2-image.
    "xai" => [
      {~r/image/i, "image"}
    ],
    # Vercel AI Gateway: sirve todo el espectro multimodal. `topaz\/wonder` y
    # `flux(?!.*video)` evitan falsos positivos con `meta/muse-wonder-1.0` y
    # `bfl/flux-3-video`.
    "vercel" => [
      {~r/(^|\/)(tts-|.*-tts|mai-voice|grok-tts|fish-audio\/(s\d|drama))/i, "tts"},
      {~r/whisper|transcribe|grok-stt/i, "stt"},
      {~r/image|flux(?!.*video)|seedream|recraft|nano-banana|topaz\/wonder/i, "image"}
    ],
    # NVIDIA NIM: magpie-tts para voz (`nemotron-voicechat` y `studiovoice` son
    # chat/audio), whisper para STT, flux/qwen-image para imagen.
    "nvidia" => [
      {~r/magpie-tts|tts/i, "tts"},
      {~r/whisper|transcribe/i, "stt"},
      {~r/flux|qwen-image|image/i, "image"}
    ],
    # DigitalOcean GenAI: fal-ai TTS/audio + imagen (flux, sdxl, sd3.5, gpt-image).
    "digitalocean" => [
      {~r/tts|text-to-audio|stable-audio/i, "tts"},
      {~r/image|flux|sdxl|stable-diffusion/i, "image"}
    ],
    # Poe: elevenlabs v2.5/v3 para TTS (excluye `elevenlabs-music`), imagen
    # (imagen-*, nano-banana, ideogram, dall-e, gpt-image, stablediffusionxl, topaz).
    "poe" => [
      {~r/elevenlabs(?!.*music)|tts|speech/i, "tts"},
      {~r/image|imagen|nano-banana|ideogram|dall-e|stablediffusion|topaz/i, "image"}
    ],
    # Kenari: gemini-tts, whisper/gpt-transcribe, gpt-image/grok-imagine-image/nano-banana.
    "kenari" => [
      {~r/tts/i, "tts"},
      {~r/whisper|transcribe/i, "stt"},
      {~r/image|nano-banana/i, "image"}
    ],
    # StepFun (global y alias .ai): step-tts / stepaudio-*-tts y stepaudio-*-asr.
    "stepfun" => [
      {~r/tts/i, "tts"},
      {~r/asr|transcribe/i, "stt"}
    ],
    "stepfun-ai" => [
      {~r/tts/i, "tts"},
      {~r/asr|transcribe/i, "stt"}
    ],
    # ZenMux: grok-voice-stt/tts y grok-imagine-image / glm-image.
    "zenmux" => [
      {~r/tts/i, "tts"},
      {~r/stt|whisper|transcribe/i, "stt"},
      {~r/image|flux/i, "image"}
    ],
    # Resto de agregadores y proveedores especializados del catálogo con media
    # declarada en `Catalog.@customizations` (verificado contra models.dev).
    "302ai" => [{~r/image|flux|dall-e/i, "image"}],
    "abacus" => [{~r/image|flux|dall-e/i, "image"}],
    "aimlapi" => [{~r/image|flux|dall-e/i, "image"}],
    "edenai" => [{~r/image|nano-banana|flux|dall-e/i, "image"}],
    "evroc" => [{~r/whisper|voxtral-small|transcribe/i, "stt"}],
    "fastrouter" => [{~r/image|lucid|flux/i, "image"}],
    "greenpt" => [{~r/^green-s|whisper|transcribe/i, "stt"}],
    "kilo" => [{~r/image|nano-banana|flux/i, "image"}],
    "llmgateway" => [{~r/transcribe|whisper/i, "stt"}],
    "llmgateway-providers" => [{~r/transcribe|whisper/i, "stt"}],
    "nearai" => [
      {~r/whisper|transcribe/i, "stt"},
      {~r/flux|image/i, "image"}
    ],
    "privatemode-ai" => [{~r/whisper|voxtral-mini|transcribe/i, "stt"}],
    "qiniu-ai" => [{~r/image|flux/i, "image"}],
    "regolo-ai" => [
      {~r/whisper|transcribe/i, "stt"},
      {~r/image|flux/i, "image"}
    ],
    "requesty" => [{~r/image|flux/i, "image"}],
    "scaleway" => [{~r/whisper|transcribe/i, "stt"}]
  }

  # Catálogos POR SERVICIO que el proveedor publica y el gateway puede listar en
  # vivo: `{base_url}{endpoint}` → `[model_id]`. Es la fuente autoritativa cuando
  # existe (mejor que cualquier semilla).
  #
  # OpenRouter expone cada servicio con SU propia consulta sobre `/models`
  # (`?output_modalities=`), verificado 2026-12-28: transcription 45,
  # speech 56, image 79, embeddings 47 y decisions 54.
  #
  # Un proveedor sin entrada aquí (Alibaba/DashScope, que no publica catálogo por
  # servicio) se apoya en la semilla + el texto libre del paso 2.
  @discovery %{
    "openrouter" => %{
      "stt" => "/models?output_modalities=transcription",
      "tts" => "/models?output_modalities=speech",
      "image" => "/models?output_modalities=image",
      "embedding" => "/models?output_modalities=embeddings",
      "decision" => "/models?output_modalities=decisions",
      "rerank" => "/models?output_modalities=rerank"
    }
  }

  # Semilla verificada: ids que la documentación del proveedor (o su API) confirma
  # LITERALMENTE. No es el vocabulario — es lo que se ofrece cuando el proveedor
  # no publica catálogo en vivo.
  #
  # Fuentes, por bloque:
  #   * alibaba  → help/en/model-studio/{asr-model, tts-model, image-model}. Sólo
  #                las formas CANÓNICAS: las variantes con fecha
  #                (`…-2025-11-27`) se omiten a propósito, son ruido en un
  #                selector.
  #   * openrouter → docs/guides/overview/multimodal/{stt,tts} y su catálogo en
  #                vivo `?output_modalities=decisions`. Es un FALLBACK:
  #                stt/tts/image/embedding/decision se descubren en vivo
  #                (`@discovery`).
  @known_ids %{
    "alibaba" => %{
      # Sync HTTP wires served by `DashScopeAdapter` (Model Studio docs, 2026-12-30):
      # `qwen-audio-4-asr` + `qwen-audio-3.1` sync ride native multimodal-generation;
      # `qwen3-asr-flash` rides chat with `input_audio`. WebSocket realtime,
      # `*-streaming` and async `*-filetrans`/`paraformer`/`fun-asr` URL jobs stay
      # out of the picker seed (still classified `stt` by `@patterns` if typed).
      "stt" => ~w(qwen-audio-4-asr qwen-audio-3.1-asr-flash qwen-audio-3.1-asr-flash-message
           qwen-audio-3.0-asr-flash qwen3-asr-flash),
      # Exact non-realtime HTTP `Supported models` table of Model Studio TTS
      # (`non-realtime-tts-user-guide`, 2026-12-30): Qwen-Audio-TTS and CosyVoice
      # go through SpeechSynthesizer; `qwen3-tts-flash` through
      # multimodal-generation. Realtime websocket TTS ids stay out of the seed.
      "tts" => ~w(qwen-audio-4-tts qwen-audio-3.1-tts-plus qwen-audio-3.1-tts-flash
           qwen-audio-3.0-tts-plus qwen-audio-3.0-tts-flash
           cosyvoice-v3.5-plus cosyvoice-v3.5-flash cosyvoice-v3-plus
           cosyvoice-v3-flash cosyvoice-v2 qwen3-tts-flash),
      "image" => ~w(qwen-image-3.5 qwen-image-3.0-pro qwen-image-3.0
           qwen-image-2.1-pro qwen-image-2.1-turbo
           qwen-image-2.0 qwen-image-2.0-pro qwen-image
           qwen-image-edit qwen-image-edit-max qwen-image-edit-plus
           qwen-image-max qwen-image-plus
           wan2.7-image wan2.7-image-pro wan2.6-image wan2.6-t2i
           wan2.5-t2i-preview wan2.5-i2i-preview wan2.2-t2i-plus wan2.2-t2i-flash
           wan2.1-t2i-plus wan2.1-t2i-turbo z-image-turbo),
      # Exact OpenAI-compatible Embedding `Supported models` table of Model Studio
      # (`embedding-interfaces-compatible-with-openai`, 2026-12-31): served by
      # `POST /compatible-mode/v1/embeddings`. Multimodal vision embeddings stay
      # out because Alibaba excludes them from the OpenAI-compatible API.
      "embedding" => ~w(qwen3.7-text-embedding text-embedding-v4 text-embedding-v3),
      # `decision-model` speaks System One at `/systemone` on Model Studio
      # workspace hosts (`decision-model-api`, 2026-12-28).
      "decision" => ~w(decision-model),
      # Text rerankers on `/compatible-api/v1/reranks` (`text-rerank-api`,
      # 2026-12-31; `gte-rerank` discontinued 2026-05-30, omitted).
      "rerank" => ~w(qwen3-rerank qwen3.7-text-rerank)
    },
    "openrouter" => %{
      "stt" => ~w(openai/whisper-1 openai/gpt-4o-transcribe),
      "tts" => ~w(openai/gpt-4o-mini-tts-2025-12-15 microsoft/mai-voice-2),
      "image" => ~w(openai/gpt-image-2 black-forest-labs/flux.2-pro),
      # Los tres verificados contra el catálogo en vivo
      # `?output_modalities=decisions` (2026-12-11). El resto de los 48 ids de
      # decisiones se descubre en vivo (`@discovery`), no se siembran.
      "decision" => ~w(cloudflare/clef cloudflare/clef-flash liquid/d1-ultra),
      # Rest of the live `?output_modalities=rerank` catalog comes via
      # `@discovery` (13 ids verified live 2026-12-31).
      "rerank" => ~w(cohere/rerank-v3.5 cohere/rerank-4-pro qwen/qwen3-reranker-8b)
    },
    # TypeSafe: el alias `jev-latest` es el default de sus SDKs y `jev-1.13.0`
    # la versión pinnable. `decision` es el ÚNICO tipo que sirve, así que su
    # proveedor necesita esta semilla cuando `/v1/models` no está disponible
    # (sin key todavía).
    "typesafe" => %{
      "decision" => ~w(jev-latest jev-1.13.0)
    },
    # NaN: su `/models` sí lista las cinco superficies, así que la semilla es
    # el suelo del paso 3 sin key. Los ids son EXACTAMENTE los que publica
    # (no hay variantes con fecha en este proveedor) y `qwen3-embedding` entra
    # porque el id no lleva prefijo de lab y el hint lo clasifica solo.
    # `qwen4-35b-a3b-decide` es el único decision (docs/models + docs/api
    # #tag/decisions, 2026-12-29): se sirve en /v1/decisions (shape OpenAI)
    # y /v1/systemone (Clef).
    "fireworks-ai" => %{
      "rerank" => ~w(accounts/fireworks/models/qwen3-reranker-8b)
    },
    "nan" => %{
      "stt" => ~w(whisper),
      "tts" => ~w(kokoro),
      "image" => ~w(flux-2-klein qwen-image-2.1),
      "embedding" => ~w(qwen3-embedding),
      "decision" => ~w(qwen4-35b-a3b-decide),
      "rerank" => ~w(rerank)
    },
    # Helmcode: los ids que publica su documentación (OpenAPI
    # https://helmcode.com/docs/api, verificado 2026-12-31), sin variantes con
    # fecha: `qwen4-35b-a3b-decide` en `/v1/decisions` (OpenAI) y `rerank` en
    # `/v1/rerank`.
    "helmcode" => %{
      "stt" => ~w(whisper),
      "tts" => ~w(kokoro),
      "image" => ~w(flux-2-klein),
      "embedding" => ~w(qwen3-embedding),
      "decision" => ~w(qwen4-35b-a3b-decide),
      "rerank" => ~w(rerank)
    },
    # Alibaba Token Plan: el plan sirve un SUBCONJUNTO de Model Studio, así que
    # no hereda la semilla de `alibaba` (que incluye cosyvoice, wan*-t2i y
    # qwen3-asr, fuera del plan). Estos son los ids que su `/models` publica
    # HOY, verificados con una key sk-sp- (22 ids, 2026-11-16).
    # `qwen-audio-3.0-realtime-plus` se omite a propósito: es voz en tiempo
    # real (websocket), no el `/audio/speech` del gateway.
    "alibaba-token-plan" => %{
      "stt" => ~w(qwen-audio-3.0-asr-flash),
      "tts" => ~w(qwen-audio-3.0-tts-plus),
      "image" => ~w(qwen-image-3.0-pro wan2.7-image wan2.7-image-pro),
      # El plan sirve su modelo de decisiones en compatible-mode con el
      # protocolo TypeSafe System One y el id EXACTO `decision-model`
      # (docs de Model Studio); el sync lo materializa como oferta
      # (`CatalogSync.materialize/0`), no hay que darlo de alta a mano.
      "decision" => ~w(decision-model)
    },
    # El plan de la región de China sirve el mismo catálogo en su host.
    "alibaba-token-plan-cn" => %{
      "stt" => ~w(qwen-audio-3.0-asr-flash),
      "tts" => ~w(qwen-audio-3.0-tts-plus),
      "image" => ~w(qwen-image-3.0-pro wan2.7-image wan2.7-image-pro),
      "decision" => ~w(decision-model)
    }
  }

  @doc "Los tres tipos de servicio que models.dev no publica."
  @spec media_types() :: [String.t()]
  def media_types, do: @media_types

  @doc "True when `type` is one of the three media services."
  @spec media_type?(String.t() | nil) :: boolean()
  def media_type?(type), do: type in @media_types

  @doc """
  El tipo de un modelo de un proveedor.

  Patrón del proveedor primero (los tres servicios), luego el hint de models.dev
  (`embedding`, `decision`, `llm`).

      iex> Tokengate.Providers.ServiceModels.type_of("alibaba", "qwen-image-2.0")
      "image"

      iex> Tokengate.Providers.ServiceModels.type_of("openai", "google/gemini-embedding-001")
      "embedding"

      iex> Tokengate.Providers.ServiceModels.type_of("openrouter", "anthropic/claude-opus-4.7")
      "llm"
  """
  @spec type_of(String.t() | nil, String.t() | nil) :: String.t()
  def type_of(provider_key, model_id) do
    case classify(provider_key, model_id) do
      nil -> ModelIds.model_type_hint(model_id)
      type -> type
    end
  end

  @doc """
  El tipo que la FAMILIA del id declara para ese proveedor, o `nil` cuando
  ningún patrón casa (el caller cae entonces al hint de models.dev).

      iex> Tokengate.Providers.ServiceModels.classify("alibaba", "qwen3-tts-flash-2025-11-27")
      "tts"

      iex> Tokengate.Providers.ServiceModels.classify("alibaba", "qwen3-max")
      nil
  """
  @spec classify(String.t() | nil, String.t() | nil) :: String.t() | nil
  # Un proveedor SIN key de catálogo — una fila custom, como un host oMLX local o
  # un relay propio — no tiene familias verificadas: no hereda las de ningún
  # otro proveedor. Su tipo sale solo del hint del id (`type_of/2`), que es lo
  # único que un id delata honestamente; inventarle una familia ofrecería un
  # tipo que nadie comprobó contra ESE upstream.
  def classify(nil, _model_id), do: nil

  def classify(provider_key, model_id) when is_binary(model_id) do
    provider_key
    |> patterns_for()
    |> List.wrap()
    |> Enum.find_value(fn {regex, type} ->
      if Regex.match?(regex, model_id), do: type
    end)
  end

  def classify(_provider_key, _model_id), do: nil

  @doc """
  The per-service model-listing endpoint of a provider, or `nil` when it does
  not publish one: `"/images/models"` for OpenRouter images.

  The caller prefixes the provider's `base_url`. A provider with an entry here
  can be listed LIVE for that type, which beats any curated seed.
  """
  @spec discovery(String.t() | nil, String.t()) :: String.t() | nil
  def discovery(provider_key, type) do
    case Map.get(@discovery, surface(provider_key)) do
      %{} = services -> Map.get(services, type)
      _ -> nil
    end
  end

  @doc """
  The verified seed ids of one type for one provider (empty when none).

  Seeds the picker when there is no live catalogue; never a closed vocabulary.
  La tabla PROPIA de la key gana; si no la hay, un `provider_key` de
  `@shared_surfaces` resuelve a la que comparte: `alibaba-cn` lee la de
  `alibaba` (misma superficie DashScope, distinto host y claves). El Token Plan
  es el caso en que NO puede heredarla: comparte las familias de id pero sirve
  un subconjunto, así que declara la suya.
  """
  @spec known_ids(String.t() | nil, String.t()) :: [String.t()]
  # Sin key de catálogo no hay semilla: la semilla es DATA verificada POR
  # proveedor y un custom (un host oMLX, un relay propio) no está en esa tabla —
  # ni debe estarlo (F70: la fila de oMLX es custom + seed de dev, nunca builtin
  # ni dato de código). Lo que su upstream publique se lista EN VIVO con su key.
  def known_ids(nil, _type), do: []

  def known_ids(provider_key, type) when is_binary(type) and is_binary(provider_key) do
    # La tabla PROPIA de la key gana sobre la del alias de superficie: el Token
    # Plan comparte las familias de id con `alibaba` pero sirve un subconjunto,
    # así que su semilla no puede ser la de DashScope entero.
    case Map.get(@known_ids, provider_key) do
      %{} = by_type -> Map.get(by_type, type, [])
      _ -> shared_known_ids(provider_key, type)
    end
  end

  def known_ids(_provider_key, _type), do: []

  defp shared_known_ids(provider_key, type) do
    case Map.get(@known_ids, surface(provider_key)) do
      %{} = by_type -> Map.get(by_type, type, [])
      _ -> []
    end
  end

  @doc """
  Every verified seed id of one type across providers, as
  `[{provider_key, model_id}]`.
  """
  @spec seed_models_of_type(String.t()) :: [{String.t(), String.t()}]
  def seed_models_of_type(type) do
    @known_ids
    |> Enum.flat_map(fn {provider_key, by_type} ->
      by_type |> Map.get(type, []) |> Enum.map(&{provider_key, &1})
    end)
    |> Enum.sort()
  end

  @doc "Provider keys the curated seed knows, sorted."
  @spec provider_keys() :: [String.t()]
  def provider_keys, do: @known_ids |> Map.keys() |> Enum.sort()

  @doc "Provider keys that publish a per-service catalogue the gateway can list."
  @spec discoverable_provider_keys() :: [String.t()]
  def discoverable_provider_keys, do: @discovery |> Map.keys() |> Enum.sort()

  # La clave de superficie: un alias resuelve a la tabla que comparte.
  defp surface(provider_key) when is_binary(provider_key) do
    Map.get(@shared_surfaces, provider_key, provider_key)
  end

  defp surface(_provider_key), do: nil

  defp patterns_for(provider_key), do: Map.get(@patterns, surface(provider_key))
end
