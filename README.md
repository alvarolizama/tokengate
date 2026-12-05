<div align="center">

<img src="docs/headers/tokengate-logo.png" width="96" height="96" alt="TokenGate" />

# TokenGate

**Self-hosted, OpenAI-compatible LLM API gateway built with Elixir, Phoenix LiveView and PostgreSQL.**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-0.1.0-9FE88D.svg)](./mix.exs)
[![Elixir](https://img.shields.io/badge/Elixir-1.15+-4B275F?logo=elixir&logoColor=white)](https://elixir.org)
[![Phoenix](https://img.shields.io/badge/Phoenix-1.8_LiveView-FD4F00?logo=phoenixframework&logoColor=white)](https://www.phoenixframework.org)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-partitioned-336791?logo=postgresql&logoColor=white)](https://www.postgresql.org)

</div>

TokenGate sits between your applications or agents and your model providers. Clients talk to it with any OpenAI SDK (`base_url` plus a TokenGate API key). TokenGate chooses the provider and the key, enforces budgets, caches responses, records every request and shows cost and health in one web console. The console is available in English and Spanish.

## How it works

1. A client sends an OpenAI-format request to `/v1` with a TokenGate API key.
2. TokenGate authenticates the key and checks budgets and limits. Both run in memory, so the proxy does not wait for the database.
3. It resolves the model. A model alias points to one or more provider routes, or the client asks for `"model": "router"` and the SmartRouter picks the model.
4. Routes are ranked by health first and priority second. Keys can be single credentials or reusable pools, and every credential has a circuit breaker: after repeated failures the breaker opens and traffic moves to the next route.
5. The request goes upstream. Identical non-streaming requests are served from an in-process response cache at no cost, and a client `x-session-id` keeps a session on the same route so upstream prompt caches keep hitting.
6. Every request is recorded with its metadata and cost. Writes to PostgreSQL run asynchronously, and an hourly rollup feeds the statistics.

## API (`/v1`)

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/v1/models` | Models available to the key |
| `POST` | `/v1/chat/completions` | Chat, streaming or not |
| `POST` | `/v1/embeddings` | Embeddings |
| `POST` | `/v1/audio/transcriptions` | Speech to text |
| `POST` | `/v1/audio/speech` | Text to speech |
| `POST` | `/v1/images/generations` | Image generation |
| `POST` | `/v1/decisions` | Structured classification |
| `POST` | `/v1/systemone` | Decisions in the SystemOne payload format |

Providers connect through adapters for OpenAI, OpenRouter, DashScope, TypeSafe and TokenPlan, each with configurable paths per capability.

```python
from openai import OpenAI

client = OpenAI(base_url="http://localhost:4000/v1", api_key="tg-...")
resp = client.chat.completions.create(
    model="router",  # or any model alias configured in TokenGate
    messages=[{"role": "user", "content": "Hello"}],
)
```

## SmartRouter

With `"model": "router"` the request is routed by use case instead of by a fixed model:

- **Use cases and rules.** Each use case lists the models that can serve it and the rules that match a request to it: profile, service, user, token range, agent, regular expressions. Thirteen presets come built in.
- **Session pins.** A conversation keeps its model while the pin still satisfies the request, so caches stay warm.
- **Classifier.** When two or more use cases still match, a classifier model decides. Classifier calls are billed separately and appear in the statistics as the router's own traffic.
- **Cost ranking.** Among the candidates, the router picks the cheapest healthy model, or the strongest one when the use case is marked as accuracy-critical.
- **Versions and Shadow mode.** Router configurations have versions that can be cloned, compared and promoted. A candidate version can run in Shadow mode at a sample rate without changing what clients receive.

## Cost control and reliability

- **Limit profiles.** Monthly spend limits applied to users or services.
- **Top-ups.** One-off credit in USD for a user or a service, with optional expiry. Top-ups are drained soonest-expiring first; the ones that never expire go last.
- **Cost per request.** TokenGate reports the cost of every request from the usage the provider returns, falling back to the route's pricing.
- **Circuit breakers.** Each credential's breaker opens, half-opens to probe and closes again. Every state change is stored, so the statistics can show how many times a provider's breaker opened in a period.
- **Throttling.** Timeouts and first-token timeouts fall back to the next route.

## Console

| Section | What it holds |
|---|---|
| **Dashboard** | Your own consumption, API keys, credits, the cost calculator and the services you supervise |
| **Stats** | Live and Overview (the same dashboard over a period, compared with the previous one), FinOps, rankings by model, provider, agent, service, profile and user, router analytics, CSV exports |
| **Catalog** | Models, providers and their keys, provider models and health, the SmartRouter configuration, labs (who builds each model) |
| **Access** | Users, services and access groups |
| **Budget** | Limit profiles and top-ups |
| **Operations** | Monitoring of live requests, the append-only audit log, notifications (Telegram and webhooks), observability and maintenance |

## Data and security

- **Hot path in memory.** Authentication, routing, circuit breakers, limits, budgets and the response cache read from in-memory tables. PostgreSQL writes go through job queues, so a slow database does not slow the proxy.
- **Partitioned storage.** `request_logs` is partitioned by day and keeps about 90 days. It stores request metadata only: token counts, cost, latency, model, provider, user and routing decision, never prompt or response bodies. `audit_logs` is partitioned and append-only.
- **Hourly rollup.** `request_metrics_hourly` aggregates the logs by hour; the statistics read it when it is complete for the window and fall back to the raw logs otherwise.
- **Authentication.** Login uses bcrypt, with optional Google sign-in restricted to chosen domains. API keys are stored as SHA-256 hashes and only a prefix is ever shown again. Responses carry a strict Content Security Policy.

## Installation

Requirements: **Elixir 1.15 or newer** and **PostgreSQL**.

### Local

```bash
git clone https://github.com/alvarolizama/tokengate.git
cd tokengate
mix setup          # dependencies, database, assets and the first admin user
mix phx.server
```

Open <http://localhost:4000>. The first admin user is `admin@tokengate.local` with password `tokengate-admin-secret-1`. Set `TOKENGATE_ADMIN_EMAIL` and `TOKENGATE_ADMIN_PASSWORD` before `mix setup` to change them.

To try the console with data, load the demo dataset (31 days of synthetic requests):

```bash
mix ecto.demo
```

### Docker

```bash
docker build -t tokengate .
docker run -p 4000:4000 --env-file .env tokengate
```

The container creates the database if it is missing, runs the migrations and seeds the admin user before starting.

### Configuration

Copy `.env.example` for the full list of variables. In production these are required:

| Variable | Purpose |
|---|---|
| `DATABASE_URL` | PostgreSQL connection |
| `SECRET_KEY_BASE` | Secret for signing and encrypting |
| `PHX_HOST` | Public host name |
| `WEBHOOK_SECRET` | Secret that signs outgoing webhooks |
| `SESSION_SIGNING_SALT` | Session cookie signing salt |
| `SESSION_ENCRYPTION_SALT` | Session cookie encryption salt |

- Health check: `GET /health` returns `200` without touching the database.
- Plain HTTP behind a VPN or LAN: build with `--build-arg DISABLE_FORCE_SSL=1` and set `PHX_SCHEME=http`.

### Maintenance

| Command | Purpose |
|---|---|
| `mix tokengate.rollup.backfill` | Rebuild the hourly rollup from the request logs. Safe to re-run |
| `mix tokengate.counters` | Backfill or reconcile the usage counters |
| `mix tokengate.labs.snapshot` | Refresh the built-in labs catalog |

In a release, the rollup can be rebuilt without Mix:

```bash
bin/tokengate eval 'Tokengate.Release.rollup_backfill(days: 90)'
```

## Development

```bash
mix precommit       # compile with warnings as errors, audit deps, format, gettext and tests
mix test.parallel   # the full test suite in parallel partitions
```

The console uses Tailwind CSS v4 with the daisyUI `forest` theme. `DESIGN.md` documents the UI system.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 Álvaro Lizama.
