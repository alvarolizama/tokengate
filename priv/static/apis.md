# TokenGate API

OpenAI-compatible gateway. Every endpoint below lives under `/v1` and
authenticates with a bearer API key:

```
Authorization: Bearer <API_KEY>
```

Base URL: `https://<your-tokengate-host>/v1`. Requests and responses are JSON
except where noted. Successful non-streaming service responses carry the
request cost in `X-Tokengate-Cost` (USD); `GET /v1/models` omits it and
streaming chat reports cost in a cost frame before `data: [DONE]`. A cache
hit reports `X-Tokengate-Cost: 0` and `X-Tokengate-Cache: hit`.

## GET /v1/models

Lists the models your grants allow.

```json
{"data": [{"id": "jev-latest", "object": "model", "model_type": "decision", "context_window": 128000}]}
```

## POST /v1/chat/completions

Standard OpenAI chat shape. Supports `stream: true` (SSE, with a cost frame
before `data: [DONE]`), tool calling, and reasoning knobs — the gateway
reshapes them to whatever the routed upstream documents.

## POST /v1/embeddings

Standard OpenAI embeddings shape: `{"model": "...", "input": "text"}`.

## POST /v1/decisions

Typed decisions in the OpenAI Decisions shape. Send `input` (a string, or an
ordered array of messages with `input_text` / `input_json` parts) and a
non-empty array of typed questions; answers come back in question order.

```json
{
  "model": "jev-latest",
  "input": "Customer message: I was charged twice for my order.",
  "questions": [
    {"type": "predicate", "name": "angry", "instructions": "Is the customer angry?"},
    {"type": "choice", "name": "route", "instructions": "Which team?",
     "choices": [{"value": "billing"}, {"value": "technical"}]},
    {"type": "score", "name": "urgency", "instructions": "How urgent?",
     "levels": [{"label": "low"}, {"label": "high"}]}
  ]
}
```

```json
{
  "answers": [
    {"type": "predicate", "name": "angry", "probability": 0.63},
    {"type": "choice", "name": "route", "choice": "billing",
     "probabilities": [{"value": "billing", "probability": 0.99}], "confidence": 0.99},
    {"type": "score", "name": "urgency", "score": 1.2,
     "probabilities": [{"value": "low", "probability": 0.8}], "confidence": 0.6}
  ],
  "usage": {"input_tokens": 239, "input_tokens_details": {"cached_tokens": 0, "cache_write_tokens": 0}}
}
```

- `predicate` answers with the probability that the statement is true.
- `choice` picks one `value` and returns per-option probabilities.
- `score` returns the probability-weighted level index plus per-level
  probabilities (the level index is 0-based, lowest level first).

The gateway routes to whichever configured provider serves the model and
translates the wire when the upstream speaks the TypeSafe System One shape
(`/systemone`) instead of the OpenAI shape — one request shape for OpenAI,
Fireworks, TypeSafe, OpenRouter and local engines alike. Only `decision`
models are reachable from this endpoint; image inputs (`input_image` parts)
are rejected for System One providers (TypeSafe's asset flow) and pass
through untouched for OpenAI-shape providers that support them.

## POST /v1/systemone

The same decisions surface in the TypeSafe System One shape: send `state` (a
string, an object, or an array of role/content items) and a non-empty
`questions` object keyed by question name. Answers come back keyed by the same
names.

```json
{
  "model": "jev-latest",
  "state": "Customer message: I was charged twice for my order.",
  "questions": {
    "angry": {"type": "noul", "instructions": "Is the customer angry?"},
    "route": {"type": "choice", "instructions": "Which team?",
              "criteria": {"billing": "Payments and refunds", "technical": null}},
    "urgency": {"type": "score", "instructions": "How urgent?",
                "criteria": ["low", "high"]}
  }
}
```

```json
{
  "answers": {
    "angry": {"type": "noul", "noul": 0.63},
    "route": {"type": "choice", "choice": "billing",
              "probabilities": {"billing": 0.99, "technical": 0.01}, "confidence": 0.99},
    "urgency": {"type": "score", "score": 1.2,
                "probabilities": {"0": 0.8, "1": 0.2}, "confidence": 0.6}
  },
  "usage": {"input_tokens": 239, "output_tokens": 0}
}
```

- `noul` answers with the probability that the statement is true.
- `choice` picks one option and returns per-option probabilities, keyed by
  option name.
- `score` returns the probability-weighted level index plus per-level
  probabilities keyed by level index (0-based, lowest level first).

`/v1/decisions` and `/v1/systemone` are the same service: whichever shape the
caller speaks, the gateway translates to the provider's wire and back. Both
endpoints reach every `decision` model, whatever the provider speaks.

## POST /v1/rerank

Document reranking, canonical on both sides. Only `model_type: "rerank"` models
are reachable. Send `query` (non-blank string), `documents` (non-empty array of
strings or `{"text": "..."}` objects) and optional `top_n` (positive integer).
Each result `index` is the position in the `documents` array you sent.

```json
{
  "model": "qwen3-rerank",
  "query": "What is the capital of France?",
  "documents": ["Berlin is the capital of Germany.", "Paris is the capital of France."],
  "top_n": 2
}
```

```json
{
  "results": [
    {"index": 1, "relevance_score": 0.98},
    {"index": 0, "relevance_score": 0.05}
  ],
  "usage": {"prompt_tokens": 36, "completion_tokens": 0, "total_tokens": 36}
}
```

## Path-routed services

`POST /v1/audio/transcriptions` (multipart audio → text),
`POST /v1/audio/speech` (text → audio bytes),
`POST /v1/images/generations` (OpenAI image shape). Each endpoint serves only
models registered with its type (`stt`, `tts`, `image`).

## Errors

Errors carry `{"error": {"code": ..., "message": ..., "type": ...}}`. Every
code is TokenGate's own: the upstream that served a request, the status it
answered with and its error text are never part of the response.

| HTTP | `code` |
| --- | --- |
| 401 | `missing_api_key`, `invalid_api_key` |
| 403 | `membership_inactive`, `router_access_disabled` |
| 400 | `invalid_request`, `model_type_mismatch`, `missing_audio`, `missing_voice`, `unsupported_response_format`, `invalid_image_parameter` |
| 402 | `budget_exceeded`, `no_credit` |
| 404 | `model_not_found` |
| 429 | `rate_limited`, `daily_limit_exhausted`, `concurrency_exceeded` |
| 503 | `service_unavailable`, `router_disabled` |
| 504 | `timeout` |
| 500 | `internal_error` |

When the failure was logged, the body also carries `request_id`: hand it to
support to get the full detail of what happened. A 429 for `rate_limited`
includes `Retry-After` (seconds) when a retry time is known.
