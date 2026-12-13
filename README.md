<div align="center">

<img src="docs/headers/tokengate-logo.png" width="96" height="96" alt="TokenGate" />

# TokenGate

**Self-hosted, OpenAI-compatible LLM API gateway built with Elixir, Phoenix LiveView and PostgreSQL.**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Version](https://img.shields.io/badge/version-0.2.0-9FE88D.svg)](./mix.exs)
[![Elixir](https://img.shields.io/badge/Elixir-1.15+-4B275F?logo=elixir&logoColor=white)](https://elixir.org)
[![Phoenix](https://img.shields.io/badge/Phoenix-1.8_LiveView-FD4F00?logo=phoenixframework&logoColor=white)](https://www.phoenixframework.org)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-partitioned-336791?logo=postgresql&logoColor=white)](https://www.postgresql.org)

</div>

TokenGate sits between your applications or agents and your model providers. Clients talk to it with any OpenAI SDK (`base_url` plus a TokenGate API key); it chooses the provider and the credential, enforces budgets, caches responses, records every request and shows cost and health in one web console. The console ships in English and Spanish.

## How a request flows

1. A client sends an OpenAI-format request to `/v1` with a TokenGate API key.
2. TokenGate authenticates the key and checks budgets and limits. Both run in memory, so the proxy does not wait for the database.
3. It resolves the model: a model alias points to one or more provider routes, or the client sends `"model": "router"` and the SmartRouter picks one.
4. Routes are ranked by health first and priority second. Credentials can be single keys or reusable pools, and every credential has a circuit breaker: after repeated failures the breaker opens and traffic moves to the next route.
5. The request goes upstream. Identical non-streaming requests are served from an in-process response cache at no cost, and a client `x-session-id` keeps a session on the same route so upstream prompt caches keep hitting.
6. Every request is recorded with its metadata and cost. Writes to PostgreSQL run asynchronously through Oban queues, and an hourly rollup feeds the statistics.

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

- **Use cases and rules.** Each use case lists the models that can serve it and the rules that match a request to it: profile, service, user, token range, agent, regular expressions. Thirteen presets ship built in (`Tokengate.SmartRouter.Presets`).
- **Session pins.** A conversation keeps its model while the pin still satisfies the request, so caches stay warm.
- **Classifier.** When two or more use cases still match, a classifier model decides. Classifier calls are billed separately and appear in the statistics as the router's own traffic.
- **Cost ranking.** Among the candidates the router picks the cheapest healthy model, or the strongest one when the use case is marked as accuracy-critical.
- **Versions and Shadow mode.** Router configurations have versions that can be cloned, compared and promoted. A candidate version can run in Shadow mode at a sample rate without changing what clients receive.

## Cost control and reliability

- **Limit profiles.** Monthly spend limits applied to users or services.
- **Top-ups.** One-off credit in USD for a user or a service, with optional expiry. Top-ups drain soonest-expiring first; the ones that never expire go last.
- **Cost per request.** The cost of every request comes from the usage the provider returns, falling back to the route's pricing.
- **Circuit breakers.** Each credential's breaker opens, half-opens to probe and closes again. Every state change is stored, so the statistics can show how many times a provider's breaker opened in a period.
- **Throttling.** Timeouts and first-token timeouts fall back to the next route.

## Console

| Section | What it holds |
|---|---|
| **Dashboard** (`/dashboard`) | Your own consumption, API key, credits, the model catalogue you can reach and the services you supervise |
| **Stats** (`/stats`) | Live and Overview (the same dashboard over a period, compared with the previous one), FinOps, rankings by model, agent, service, profile, provider and user, router analytics, CSV exports |
| **Catalog** (`/catalog`) | Providers and their keys, models and health, the model catalogue, the SmartRouter configuration, labs (who builds each model) |
| **Access** (`/access`) | Users, services and their members |
| **Budget** (`/budget`) | Limit profiles and top-ups |
| **Operations** (`/operations`) | Monitoring of live requests, observability, notifications (Telegram and webhooks), the append-only audit log, maintenance and the MCP keys |
| **Calculator** (`/calculator`) | Real spend against a price-based estimate, per route and key, for a period |

## MCP server

The same data is exposed to agents over the Model Context Protocol at `/mcp` (Streamable HTTP), behind its own bearer key: an MCP key starts with `tgmc_` and only its SHA-256 hash is stored. Forty-six tools cover the read surface of the console plus the operations that are safe to automate — period summaries, cost series, FinOps, latency, top spenders, budget risk, request logs, subjects and their limits, top-ups, API keys, providers and credentials, the model catalogue, the router, maintenance jobs, alerts and the audit log — with four prompt templates and three resources for context. Keys are issued in the console at `/operations/mcp`. Full tool reference: [`docs/mcp.md`](docs/mcp.md).

## Data and security

- **Hot path in memory.** Authentication, routing, circuit breakers, limits, budgets and the response cache read from in-memory tables. PostgreSQL writes go through job queues, so a slow database does not slow the proxy.
- **Partitioned storage.** `request_logs` is partitioned by day and `audit_logs` by month. Raw logs are kept 60 days by default (`TOKENGATE_LOGS_RETENTION_DAYS`; the 30-day statistics window compares against a previous window that reaches ~60 days back, so 60 is the floor). `request_logs` stores request metadata only — token counts, cost, latency, time to first token, model, provider, user and routing decision — never prompt or response bodies.
- **Hourly rollup.** `request_metrics_hourly` aggregates the logs by hour; the statistics read it when it is complete for the window and fall back to the raw logs otherwise.
- **Authentication.** Login uses bcrypt, with optional Google sign-in restricted to chosen domains. API keys are stored as SHA-256 hashes and only a prefix is ever shown again. Responses carry a strict Content Security Policy.

## Installation

Requirements: **Elixir 1.15 or newer** and **PostgreSQL**. This checkout pins Elixir 1.20.1 on OTP 29 in `.tool-versions`.

### Local

```bash
git clone https://github.com/alvarolizama/tokengate.git
cd tokengate
mix setup          # dependencies, database, seeds, assets
mix phx.server
```

Open <http://localhost:4000>. The seeded admin is `admin@tokengate.local` with password `tokengate-admin-secret-1`; set `TOKENGATE_ADMIN_EMAIL` and `TOKENGATE_ADMIN_PASSWORD` before `mix setup` to change them. `mix ecto.reset` drops and rebuilds the database.

To try the console with data, load the demo dataset (31 days of synthetic traffic):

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

Copy `.env.example` for the full list. In production these are required:

| Variable | Purpose |
|---|---|
| `DATABASE_URL` | PostgreSQL connection |
| `SECRET_KEY_BASE` | Secret for signing and encrypting |
| `PHX_HOST` | Public host name |
| `WEBHOOK_SECRET` | Secret that signs outgoing webhooks |
| `SESSION_SIGNING_SALT` | Session cookie signing salt |
| `SESSION_ENCRYPTION_SALT` | Session cookie encryption salt |

- Health check: `GET /health` returns `200` without touching the database or the session.
- Plain HTTP behind a VPN or LAN: build with `--build-arg DISABLE_FORCE_SSL=1` and set `PHX_SCHEME=http`.

### Maintenance

| Command | Purpose |
|---|---|
| `mix tokengate.rollup.backfill` | Rebuild the hourly rollup from the request logs. Safe to re-run |
| `mix tokengate.counters` | Backfill or reconcile the usage counters |
| `mix tokengate.labs.snapshot` | Refresh the built-in labs catalogue |
| `mix tokengate.db.engine` | Report which PostgreSQL is in use and whether the AlloyDB columnar engine is serving reads |
| `mix tokengate.offer.cap <model>` | Explain a model's daily offer cap: who serves it and why |

In a release, the rollup can be rebuilt without Mix:

```bash
bin/tokengate eval 'Tokengate.Release.rollup_backfill(days: 60)'
```

## Development

```bash
mix precommit       # compile with warnings as errors, audit deps, format, gettext and tests
mix test.parallel   # the full test suite in parallel partitions
```

The console uses Tailwind CSS v4 with the daisyUI `forest` theme; `DESIGN.md` documents the UI system.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 Álvaro Lizama.
