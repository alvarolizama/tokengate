# MCP — servidor de herramientas para agentes

Plan de implementación del servidor MCP de TokenGate y de la pantalla
`/operations/mcp` que lo gobierna.

Estado: **diseño, nada implementado**. Este documento es la especificación a
ejecutar por fases (ver §9).

---

## 1. Qué es y qué no es

**Es:** una superficie de solo-lectura mayoritaria donde un agente (Claude,
Cursor, un bot propio, ChatGPT con conector remoto) consulta la economía de la
instalación —costos por período, consumo por servicio/usuario/modelo/proveedor,
salud del pool de credenciales— y, con scope explícito, ejecuta un puñado de
cambios de configuración y mantenimiento.

**No es:**

* no es otro camino de tráfico de inferencia (ese es `/v1`, con `ApiAuth`);
* no es una puerta trasera al dashboard: todo lo que un tool devuelve ya lo
  devuelve una LiveView admin hoy, y toda escritura pasa por el mismo contexto
  que la UI y deja rastro en `audit_logs` con `origin: "mcp"`;
* no expone PII por defecto: `request_logs` no guarda prompts ni respuestas, y
  los emails de usuarios solo salen con scope `pii`;
* no devuelve secretos nunca — ni `provider_api_keys.key`, ni los `tg-…`, ni el
  bot token. Solo prefijo, estado y salud.

El principio de diseño: **todo tool es una llamada a un módulo que ya existe**.
No hay lógica nueva de agregación; el catálogo de abajo cita el módulo real que
responde cada tool. Si un tool necesita un agregado que no existe, primero se
construye en `Tokengate.Metrics`, no dentro del tool.

---

## 2. Arquitectura

### 2.1 Transporte y endpoint

| Pieza | Valor |
|---|---|
| Endpoint | `POST /mcp` (Streamable HTTP), `GET /mcp` para el stream SSE |
| Transporte | `Anubis.Server.Transport.StreamableHTTP.Plug`, montado con `forward` |
| Versión | anubis_mcp 2.2.0 (LGPL-3.0; proyecto MIT, enlace dinámico en BEAM: sin conflicto) |
| Dependencias nuevas | `anubis_mcp` + `peri` (polyfill de schema). `finch 0.25` y `plug 1.20.4` ya cumplen |
| Servidor MCP | `Tokengate.MCP.Server` en el árbol de supervisión, `transport: :streamable_http`, `session_idle_timeout: 10 min` |

Por qué anubis y no un JSON-RPC propio: mantiene el versionado del protocolo
(handshake 2025-xx + era sin sesión 2026-07-28), las notificaciones
`tools/list_changed`, y el plug SSE ya resuelto. Escribirlo a mano son unas 400
líneas que hay que mantener contra una spec que se mueve. El precio es un dep
LGPL-3.0 —aceptable— y una superficie de configuración más ancha que
controlamos con nuestro propio registro de tools (§2.4).

Detalle de integración a verificar en F0: `Plug.Parsers` del endpoint corre
antes del router, así que el plug de MCP recibe `body_params` ya decodificados.
Anubis lo soporta, pero pierde el límite de literales enteros de 64 caracteres.
Si el smoke test del protocolo falla, la salida es mover el `forward` a un
pipeline que no parsee JSON (`Plug.Parsers` con `pass: ["*/*"]` para `/mcp`).

### 2.2 Autenticación — llaves propias, no las del proxy

**Decisión: el MCP tiene sus propias API keys, con prefijo `tgmc_`.** Reusar las
`tg-…` del proxy mezclaría dos radios de explosión: una key de servicio creada
para un script de producción tendría, sin querer, permiso de leer la economía
completa de la instalación.

* Hash `sha256` en `mcp_api_keys.key_hash`, mismo `Accounts.hash_api_key/1`.
* Comparación en tiempo constante; el token en claro se muestra **una sola vez**
  al crearla.
* Cache ETS con TTL, mismo patrón que `Accounts.ApiKeyCache` (una fila por key,
  invalidada al revocar/editar).
* Rate limit por key en el ETS de `LoginRateLimit.TableKeeper`
  (`{:mcp_key, key_id}`), default 120 req/min configurable.
* IP allowlist opcional en `mcp_settings.allowed_cidrs`; vacía = cualquiera.

### 2.3 Scopes y tags de tool

Cada tool declara **tags**; cada key declara **scope**. El scope concede tags:

| Scope | Tags concedidos | Para quién |
|---|---|---|
| `read` | `:read` | consulta pura: costos, requests, catálogo, salud |
| `write` | `:read`, `:write` | ajustes de límites, toggles de credenciales, rollover de keys |
| `admin` | `:read`, `:write`, `:destructive`, `:pii` | mantenimiento destructivo, emails de usuarios |
| `pii` | ortogonal: se suma a `read` | quien necesita emails (soporte, finanzas) |

Un tool con tag `:destructive` **además** exige `confirm: "<frase>"` en sus
argumentos — la misma frase que pide `MaintenanceLive`. Si la frase no coincide,
el tool responde error de dominio y no ejecuta nada.

Segunda capa, en el otro eje: `mcp_api_keys.tool_allowlist` (array de nombres, o
`null` = todos los habilitados globalmente). Sirve para keys de un solo
propósito (`["tokengate_analytics__period_summary","tokengate_analytics__cost_by_dimension"]`) que
no pueden tocar nada más aunque el admin habilite tools después.

### 2.4 Registro y gating — el interruptor de verdad

Un módulo `Tokengate.MCP.Registry` es la única fuente de verdad de qué tools
existen, con qué tags y qué familia:

```elixir
%Tool{
  name: "tokengate_analytics__period_summary",
  module: Tokengate.MCP.Tools.Analytics.PeriodSummary,
  family: :analytics,
  tags: [:read],
  title: "Resumen de costos del período",
  params: ~w(period from to timezone service_id user_ids model_id provider_id)a,
  est_cost_ms: 400
}
```

El filtrado se aplica **en dos puntos**, no en uno:

1. `tools/list` → solo devuelve los tools que pasan `enabled?(tool) and
   permitted?(key, tool)`. El agente ni siquiera sabe que existen los demás.
2. `tools/call` → vuelve a validar lo mismo antes de despachar. Un cliente que
   invoque un tool que nunca vio recibe `-32602 unknown tool`, no un 403 que
   revele el catálogo.

`enabled?/1` consulta `MCP.Settings` (kill switch global +
`mcp_tool_settings.enabled`) con cache de 5 s en ETS. **El kill switch global se
evalúa por request**: apagar el MCP no espera a que expiren sesiones — las
sesiones vivas siguen abiertas por SSE pero todo `tools/call` responde
`MCP disabled by operator` y el cliente se desconecta solo.

### 2.5 Auditoría y observabilidad de las llamadas

* Toda escritura (tag `:write` o `:destructive`) llama a
  `Tokengate.Auditing.log/6` con `origin: "mcp"`, `actor_email: "mcp:<key name>"`,
  `ip` del request y `changes` con el diff. El campo `origin` ya existe en
  `audit_logs`; solo hay que sumar `"mcp"` a los valores conocidos.
* Toda llamada (lectura incluida) inserta una fila en `mcp_call_logs`:
  `tool_name`, `api_key_id`, `duration_ms`, `status`, `error_code`,
  `params_digest` (sha256 de los params, **nunca los params**: pueden llevar
  emails), `payload_bytes`. Retención 30 días vía el patrón de
  `Logs.Retention`; sirve para el contador "llamadas 24 h" del catálogo y para
  detectar un agente en bucle.
* OpenTelemetry: emitir `[:tokengate, :mcp, :call]` con `tool` y `duration` para
  que los destinos de `Observability` lo reciban sin tocar nada.

---

## 3. Modelo de datos

Cuatro tablas, tres migraciones (la cuarta se puede diferir a F5).

### 3.1 `mcp_settings` (singleton, `id = 1`)

Mismo patrón que `notification_settings` y `smart_router` config.

| Columna | Tipo | Notas |
|---|---|---|
| `enabled` | boolean, default `false` | kill switch global |
| `mode` | string, default `"read_only"` | `read_only` \| `read_write`; `read_only` degrada cualquier tool `:write`/`:destructive` a error, aunque la key tenga scope |
| `rate_limit_per_min` | integer, default 120 | por key |
| `allowed_cidrs` | `{:array, :string}`, default `[]` | vacía = sin restricción |
| `session_idle_minutes` | integer, default 10 | |
| `public_base_url` | string | para pintar el snippet de conexión |
| `tool_default_enabled` | boolean, default `true` | default de tools nuevos al migrar |
| `updated_by_user_id` | binary_id | |

Cambiar `enabled` o `mode` es escritura auditada. `mode` existe para el día que
quieras dar acceso a un agente sin darle manos: activas MCP, todas las tools de
lectura, y `read_write` apagado.

### 3.2 `mcp_api_keys`

| Columna | Tipo | Notas |
|---|---|---|
| `name` | string | "Claude Desktop — Álvaro" |
| `key_hash` | string, unique | sha256 hex |
| `key_prefix` | string | `tgmc_ab12…` para identificar en la tabla |
| `scope` | string | `read` \| `write` \| `admin` |
| `tool_allowlist` | `{:array, :string}`, nullable | `null` = todos los habilitados |
| `status` | string | `active` \| `revoked` |
| `last_used_at` | utc_datetime | se actualiza con throttle (1/min) para no escribir en cada request |
| `expires_at` | utc_datetime, nullable | default sugerido: +90 días |
| `hidden_at` | utc_datetime, nullable | borrar = soft-hide, igual que `ApiKey` |
| `created_by_user_id` | binary_id | FK `users`, `on_delete: :nilify_all` |

Revocar = `status: "revoked"` + invalidar cache ETS. No se reemplaza por otra
fila (a diferencia de `ApiKey` del proxy) porque aquí no hay "el token que el
cliente ya tiene configurado": si se revoca, el cliente se reconfigura con una
key nueva, que es una acción explícita del admin.

### 3.3 `mcp_tool_settings`

| Columna | Notas |
|---|---|
| `tool_name` | PK con `settings_id` fijo 1; FK lógica al registro |
| `enabled` | boolean |
| `updated_by_user_id`, `updated_at` | |

Fila ausente = la política de familia de `MCP.tool_enabled?/1` (§4.6): `maintenance`
apagada, el resto prendido, y todo capado por `tool_default_enabled`. Tabla en vez
de un `map` en settings porque el catálogo se edita tool por tool y queremos el
`updated_by` de cada uno (y el `changes` diff en el audit log sale limpio).

### 3.4 `mcp_call_logs` (F5, opcional)

`id`, `inserted_at`, `tool_name`, `api_key_id`, `duration_ms`, `status`
(`ok`/`error`/`denied`), `error_code`, `params_digest`, `payload_bytes`.
Particionada por mes como `audit_logs`, retención 30 días. Si el volumen no
justifica, esta tabla se puede sustituir por telemetría + un contador ETS
volátil; el catálogo sigue funcionando con el contador en memoria.

---

## 4. Catálogo de tools

Convención de nombre: `tokengate_familia__accion` en snake_case (compatible con
`[a-zA-Z0-9_-]{1,64}` de OpenAI/Anthropic). El prefijo agrupa en la UI y en el
listado del cliente.

Entradas comunes a casi todos los tools de análisis:

```json
{
  "period": "today|24h|7d|30d|mtd|last_month|prev_week|custom",
  "from": "2026-11-01T00:00:00Z",
  "to":   "2026-11-08T00:00:00Z",
  "timezone": "America/Merida",
  "service_id": "…", "user_ids": ["…"], "group_id": "…",
  "model_id": "…", "provider_id": "…"
}
```

`period` se resuelve con `Tokengate.Periods.period_bounds/3`; `custom` exige
`from`/`to`. Todos los tools de análisis devuelven además `period_resolved`
(`from`/`to`/`timezone` en claro) para que el agente no tenga que adivinar qué
ventana respondió, y `cost_coverage` cuando la cifra depende de precios: un
`$0` sin cobertura declarada es la mentira más fácil de contar.

### 4.1 Análisis de costos y consumo (el foco)

| Tool | Qué responde | Entradas | Fuente real | Tag |
|---|---|---|---|---|
| `tokengate_analytics__period_summary` | KPIs del período: requests, costo, tokens, errores, latencia media, TTFT, TPS, y el delta contra el período anterior | comunes | `StatsQueries.summary/1` + `Periods.previous_period_bounds/3` | read |
| `tokengate_analytics__period_bundle` | El paquete completo del Overview: totales usuarios vs servicios, qué cambió más, serie del chart, consumidores, tabla de proveedores, requests más caras/fallidas | comunes + `consumer_tab` | `Activity.period/1` (cacheado; ~800 ms) | read |
| `tokengate_analytics__cost_by_dimension` | Breakdown del costo por **una** dimensión: `service`, `user`, `group`, `member`, `model`, `provider`, `agent` | `dimension` (req), comunes, `limit` | `StatsQueries.breakdown_by_*`, `Rollup.breakdown_by_service/1`, `Rollup.agent_breakdown/1` | read |
| `tokengate_analytics__cost_series` | Serie temporal (hora o día) del costo/requests/tokens, opcionalmente apilada por proveedor | `granularity`, `stack_by` (`nil`\|`provider`\|`model`), comunes | `Rollup.hourly_series/2`, `StatsQueries.daily_series_by_provider/1`, `StatsQueries.usage_by_model_provider_stacked/1` | read |
| `tokengate_analytics__compare_periods` | A/B explícito entre dos ventanas arbitrarias, por dimensión | `period_a`, `period_b`, `dimension` | dos `tokengate_analytics__period_summary` + breakdown | read |
| `tokengate_analytics__finops` | Anatomía del dólar: útil vs impuesto de pensamiento vs desperdicio por error vs overhead del router; scatter de sujetos; tipos de request | comunes | `Rollup.finops_overview/1`, `finops_subject_series/1`, `finops_request_type_breakdown/1` | read |
| `tokengate_analytics__cost_coverage` | Qué porcentaje del gasto tiene precio conocido (`upstream`/`manual`) vs `unpriced`, por proveedor y modelo | comunes | `Rollup.cost_coverage/1` | read |
| `tokengate_analytics__top_spenders` | Top N por dimensión con % del total del período y variación contra el anterior | `dimension`, `limit`, comunes | `Rollup.provider_ranking/2`, `model_ranking/2`, `top_consumers/2`, `Logs.total_spend_by_user/0` | read |
| `tokengate_analytics__budget_risk` | Quién está por toparse con su límite: consumo del mes, límite, % usado, top-ups disponibles, `has_path?` (si le queda algún camino de gasto) | `timezone`, `min_pct` | `Budgets.list_member_budgets/1`, `list_service_budgets/0`, `list_group_budgets/1`, `Credits.summary/2`, `Credits.has_path?/3` | read |
| `tokengate_analytics__load_profile` | Concurrencia pico, horas y minutos más cargados, requests por minuto | comunes | `Rollup.peak_concurrency/2`, `busiest_hours/2`, `busiest_minutes/2`, `Logs.requests_per_minute/1` | read |
| `tokengate_analytics__errors` | Top errores con costo desperdiciado, tasa de error por dimensión, fallbacks y aperturas de breaker | comunes, `limit` | `Rollup.top_errors/2`, `ActivityProviders` data | read |
| `tokengate_analytics__latency` | p50/p95 de latencia, TTFT y tokens/s por modelo y proveedor | comunes | `Logs.today_p95_latency_ms/1`, `Rollup.breakdown_by_model/2` | read |
| `tokengate_analytics__efficiency` | Costo por 1k tokens, tokens por request, y tiers de consumo por miembro (pesados/medios/ligeros) | comunes | `Rollup.member_usage_tiers/2`, `member_usage_tiers` | read |
| `tokengate_analytics__agent_usage` | Quién consume: por agente/cliente (`Client-Agent`, `X-Agent-Type`) | comunes | `Rollup.agent_breakdown/1`, `StatsLive.agents` data | read |

Nota sobre `tokengate_analytics__period_bundle`: es el tool más caro del catálogo. Vale la
pena porque responde de una sola llamada lo que al agente le tomaría ocho, pero
su descripción debe advertir "usar primero para una vista general; para
preguntas puntuales preferir los tools específicos" — si no, el modelo lo llama
para todo y cada mensaje cuesta 800 ms de DB.

### 4.2 Requests (la evidencia)

| Tool | Qué responde | Entradas | Fuente | Tag |
|---|---|---|---|---|
| `tokengate_requests__list` | Lista filtrada de requests: modelo pedido/respondido, proveedor, estado, costo, latencia, tokens, agente | comunes + `status_code`, `min_cost_usd`, `search`, `cursor`, `limit` (max 200) | `Logs.list_logs/1`, `list_logs_compact/1` | read |
| `tokengate_requests__get` | Detalle de una request por `id` (+`inserted_at`) | `id`, `inserted_at` | `Logs.get_log/2` | read |
| `tokengate_requests__top` | Las más caras o las fallidas de la ventana | `mode` (`cost`\|`failed`), comunes, `limit` | `ActivityPeriods.activity_requests`, `Rollup.top_errors/2` | read |
| `tokengate_requests__live` | Últimos N minutos: resumen en vivo, drivers de costo, inflight | `minutes` (default 15) | `Logs.realtime_summary/2`, `live_cost_drivers/2`, `Limits.Manager.total_inflight/0` | read |
| `tokengate_requests__compare_yesterday` | Mismo tramo del día de ayer vs hoy (para "¿vamos bien?") | `timezone` | `Logs.yesterday_same_elapsed_summary/1`, `today_summary/1` | read |

Tope duro de 200 filas por llamada: el MCP no es un exportador. Para volumen
está `StatsExportController` y el CSV del dashboard.

La ventana personalizada (los `from`/`to` comunes) tiene su propio tope: un
`from` anterior al corte de retención (`Logs.retention_cutoff/0`) no se recorta
en silencio — la llamada recibe un error explícito que nombra el instante más
antiguo disponible. Las etiquetas de período no cambian: sus límites ya viven
dentro de la retención.

### 4.3 Sujetos, límites y créditos

| Tool | Qué responde | Entradas | Fuente | Tag |
|---|---|---|---|---|
| `tokengate_subjects__list` | Servicios o usuarios con gasto del período, límite mensual, % usado, rpm/conc, router on/off, número de keys | `kind` (`service`\|`user`), comunes | `Budgets.list_service_budgets/0`, `spend_by_user/1`, `Accounts.list_*_page/2` | read |
| `tokengate_subjects__get` | Un sujeto por id con sus membresías, límites efectivos y keys (prefijo, estado) | `kind`, `id` | `Accounts.get_service/1`, `get_user/1`, `Accounts.effective_limits/1` | read |
| `tokengate_subjects__set_limit` | **Escritura**: fija `monthly_spend_limit_usd` / `unlimited_spend` de service, user o group | `kind`, `id`, `monthly_spend_limit_usd`, `unlimited_spend` | `Accounts.update_service/2`, `admin_update_user/2`, `update_group/2` | write |
| `tokengate_topups__list` | Top-ups del período con saldo y consumo | `service_id`/`user_id`, comunes | `Credits` (`list_*`), `Topup` | read |
| `tokengate_apikeys__list` | Keys del proxy de un sujeto, con último uso y estado | `kind`, `id` | `Accounts.list_api_keys_for_user_all/1`, `list_api_keys_for_service_all/1` | read |
| `tokengate_apikeys__revoke` | **Escritura**: revoca la key activa (sin emitir reemplazo; no devuelve secretos — las llaves nuevas se emiten desde la UI web) | `api_key_id` | `Accounts.revoke_api_key/1` | write |

### 4.4 Configuración (catálogo y routing)

| Tool | Qué responde | Entradas | Fuente | Tag |
|---|---|---|---|---|
| `tokengate_providers__list` | Proveedores con capabilities, estado del catálogo, nº de credenciales sanas/en error, límites efectivos | `capability` | `Providers.list_providers/0`, `count_error_api_keys/0`, `ProviderLimits.effective_limits/2` | read |
| `tokengate_providers__get` | Un proveedor: modelos, rutas, credenciales (prefijo y estado), breaker y salud por credencial | `id` | `Providers.get_provider/1`, `list_api_keys_for_provider/1`, `CircuitBreakerManager.details/1`, `CredentialHealth` | read |
| `tokengate_providers__toggle_key` | **Escritura**: habilita/deshabilita una credencial con motivo | `credential_id`, `enabled`, `reason` | `Providers` + `CredentialHealth` | write |
| `tokengate_models__list` | Modelos con precio de mercado, proveedores que lo sirven, si está accesible | `search`, `limit` | `Providers.list_models/0`, `MarketPrices` | read |
| `tokengate_models__get` | Un modelo: rutas por scope, targets, prioridad, breakdown por proveedor del período | `id`, comunes | `Providers.get_model/1`, `Rollup.breakdown_by_provider_for_model/2` | read |
| `tokengate_router__status` | SmartRouter: config activa, versión, presets, baseline, shadow | — | `SmartRouter.Config.get/0`, `Versions` | read |
| `tokengate_router__analytics` | Ahorro del router vs directo, por caso de uso y por sujeto; señales de falso ahorro | comunes | `SmartRouter.Analytics.summary/1`, `who_spent_on_what/1`, `false_savings_signals/1` | read |
| `tokengate_catalog__state` | Última sincronización del catálogo, proveedores activos/stale, modelos cargados | — | `Providers.catalog_sync_state/0`, `count_catalog_providers/1` | read |

### 4.5 Mantenimiento

| Tool | Qué hace | Entradas | Fuente | Tag |
|---|---|---|---|---|
| `tokengate_maintenance__status` | Cobertura del rollup (¿hasta qué hora es confiable?), retención vigente, tamaño de particiones, backlog de Oban | — | `Rollup.cost_coverage/1`, `Logs.retention_cutoff/0`, `Oban.check_queue/2` | read |
| `tokengate_maintenance__refresh_catalog` | Dispara el refresco del catálogo de proveedores/modelos | — | `Providers.request_catalog_refresh/0` | write |
| `tokengate_maintenance__rebuild_rollup` | Re-agrega a mano una ventana del rollup (reparación tras incidente) | `from`, `to` | `Rollup.HourlyAggregate.backfill/3`, `backfill_gap/1` | destructive |
| `tokengate_maintenance__purge_logs` | Purga la retención vencida (borra particiones) | `confirm: "PURGE"` | `Logs.Retention` | destructive |
| `tokengate_maintenance__reset_counters` | Reinicia contadores mensuales de presupuesto | `confirm: "RESET"` | `Budgets.Manager.reset_monthly_counters/0` | destructive |
| `tokengate_maintenance__reset_sticky` | Limpia sesiones sticky del router | `confirm: "RESET"` | `StickyTracker` | destructive |
| `tokengate_maintenance__flush_cache` | Invalida `DashboardCache` / `ApiKeyCache` | `target` | `CacheInvalidation` | write |

Cada `destructive` replica la confirmación por frase de `MaintenanceLive` —
misma frase, mismo texto en el error. Un agente no debe poder purgar logs con
una llamada que "parecía inofensiva".

### 4.6 Monitoreo y salud

| Tool | Qué responde | Fuente | Tag |
|---|---|---|---|
| `tokengate_health__status` | DB, Oban, workers, versión, uptime, MCP habilitado, modo | `Tokengate.Release`, `Oban`, `Application.spec` | read |
| `tokengate_health__providers` | Credenciales degradadas, breakers abiertos, última falla por proveedor | `CredentialHealth`, `CircuitBreakerManager`, `credential_health` events | read |
| `tokengate_health__queues` | Colas de Oban: ejecutando, pendientes, fallidas, reintentos | `Oban.Job` queries | read |
| `tokengate_health__traffic` | Requests/min, error rate, inflight ahora, 5 min y 1 h | `Logs.requests_per_minute/1`, `realtime_summary/2` | read |
| `tokengate_alerts__list` | Notificaciones recientes con severidad, estado de entrega y fallos de delivery | `Notifications.list_notifications/1`, `Observability.destination_delivery_stats/1` | read |
| `tokengate_audit__list` | Quién cambió qué (incluye `origin: "mcp"`) | `Auditing.list_audit_logs/1` | read |

**Total: 46 tools** — 37 de lectura, 5 de escritura y 4 destructivas. El
catálogo completo abierto a la vez son ~40 definiciones de schema en el
`tools/list`, lo que son unos 4-6k tokens de contexto por sesión de agente. Eso
es aceptable pero no gratis, y de ahí la política de `tool_enabled?/1`:

1. una fila explícita en `mcp_tool_settings` manda (la decisión del operador);
2. sin fila, **`maintenance` nace apagada** — purgar logs, re-agregar el rollup y
   reiniciar contadores se prenden a conciencia, aunque el tool sea de lectura;
3. el resto nace prendido, con `tool_default_enabled` como techo global: mientras
   esté en `false`, ningún tool sin fila explícita se enciende.

Ojo: el modo (`read_only` de fábrica) es otro techo independiente. Ninguna de las
cuatro destructivas es alcanzable sin la frase de confirmación, ni siquiera con
`read_write` y el tool prendido.

### 4.7 Resources

Tres recursos estáticos, baratos y muy útiles para que el agente se oriente sin
gastar un tool call:

* `tg://glossary/metrics` — el diccionario: qué es `cost_source`, `unpriced`,
  `billable_tokens`, cobertura de costo, por qué un `$0` puede ser honesto.
  Fuente: el moduledoc de `RequestLog` y `Rollup`.
* `tg://catalog/models` — snapshot legible de modelos y precios de mercado.
* `tg://config/limits` — límites vigentes por service/user/group.

### 4.8 Prompts

Cuatro plantillas que empaquetan el flujo correcto de tools (evitan que el
agente improvise el orden y llame `tokengate_requests__list` para preguntar "cuánto
gastamos"):

* `weekly_cost_report` — resumen del período, top spenders, cobertura, budget
  risk, y un párrafo de conclusiones.
* `budget_risk_review` — quién se topa esta semana y qué hacer.
* `incident_triage` — error rate, breakers, credenciales degradadas, requests
  fallidas del incidente.
* `provider_optimization` — costo por proveedor/modelo, calidad vs precio,
  oportunidades de routing.

---

## 5. Pantalla `/operations/mcp`

Una LiveView admin (`TokengateWeb.MCPLive`), tres secciones en tabs, entrada
nueva en el sidebar de Operations (junto a Monitoring/Observability/
Notifications/Audit/Maintenance, `layouts.ex:435+`).

### 5.1 Tab Estado

* **Kill switch** grande, con el estado real leído de `mcp_settings`, y texto de
  consecuencia: "12 tools activas · 3 keys activas · última llamada hace 4 min".
  Apagarlo pide confirmación inline (no modal: es reversible y barato).
* **Modo**: `read_only` / `read_write`, con la advertencia de qué se habilita.
* **Endpoint + snippet de conexión**: la URL pública y un bloque copiable con el
  JSON para Claude Desktop / Cursor / `claude mcp add --transport http`, ya con
  la key enmascarada (`tgmc_ab12…`). Un botón "crear key para este snippet".
* **Salud del MCP**: llamadas 24 h, errores 24 h, p95 de duración por tool (top
  5 más lentos), keys sin uso en 30 días (candidatas a revocar).
* **Rate limit** por key, editable.

### 5.2 Tab API keys

Tabla: nombre · prefijo · scope · tools (todas / N) · último uso · expira ·
estado · acciones (renombrar, editar allowlist, revocar, borrar).

Crear key = modal con: nombre, scope (radios con la tabla de §2.3 explicada en
una línea cada uno), allowlist opcional (multi-select por familia con "todo
analytics", "solo lectura"), expiración (default 90 días, opción "sin
expiración" marcada como riesgo). Al crear, el token aparece **una vez** en un
bloque con botón copiar y un aviso explícito de que no se vuelve a mostrar; el
modal no se puede cerrar sin marcar "la guardé".

Revocar pide confirmación y muestra qué cliente la usó por última vez (de
`mcp_call_logs`, o "sin uso" si no hay fila). Una key revocada desaparece de la
tabla salvo que se active "mostrar revocadas".

### 5.3 Tab Tools

Catálogo agrupado por familia, con:

* switch por tool (escribe `mcp_tool_settings`);
* badge de tag: `read` (gris), `write` (ámbar), `destructive` (rojo),
  `pii` (violeta);
* descripción de una línea (la misma que ve el agente);
* llamadas 24 h y p95, para detectar qué tools se usan de verdad;
* filtros: familia, tag, "solo habilitadas", búsqueda;
* acciones masivas: "activar todo read", "apagar todo write", "restaurar
  defaults".

Un tool deshabilitado se ve en gris con la nota "el agente no la ve" — porque
eso es exactamente lo que pasa: no aparece en `tools/list`.

### 5.4 Reglas de la pantalla

* Admin-only, con el mismo patrón que `ObservabilityLive`: chequeo en `mount` +
  `attach_hook(:require_admin, :handle_event, ...)` para los eventos del socket.
* Toda acción escribe `Auditing.log/6` con `origin: "web"` (el admin de la UI) —
  y las llamadas del agente escriben `origin: "mcp"`. Así el audit log distingue
  "lo hice yo" de "lo hizo el agente con mi key".
* Nada de secretos en la UI: la key del proxy y las credenciales de proveedor no
  se muestran ni enmascaradas completas. Solo prefijo.

---

## 6. Ruteo y protección

En `router.ex`, fuera de los scopes existentes:

```elixir
# MCP: superficie propia, auth propia (bearer tgmc_…), sin CSRF y sin sesión.
scope "/mcp", TokengateWeb do
  forward "/", Anubis.Server.Transport.StreamableHTTP.Plug,
    server: Tokengate.MCP.Server
end
```

`Plug.init/1` solo lee `:server`, `:session_header`, `:request_timeout` y
`:subscriber_metadata`: el timeout de sesión **no** va en el forward. Vive en el
hijo supervisado — `{Tokengate.MCP.Server, transport: :streamable_http,
session_idle_timeout: 600_000}` en `application.ex` — que lo guarda en
`:persistent_term`, y es lo que el plug lee al abrir sesión.

El plug `TokengateWeb.Plugs.MCPAuth` corre **antes** del forward (un
`pipe_through` propio), resuelve la key, valida scope/enabled/IP, y deja en el
`conn` el `mcp_key` que el `Registry` necesita para filtrar. Si no hay key:
`401` con JSON-RPC error, nunca un redirect a `/login`.

Config por entorno en `config/runtime.exs`:

```elixir
config :tokengate, :mcp,
  enabled_at_boot: System.get_env("TOKENGATE_MCP_ENABLED", "false") == "true",
  public_base_url: System.get_env("TOKENGATE_PUBLIC_URL")
```

`enabled_at_boot` es un techo: si es `false`, el endpoint responde 503 aunque la
DB diga `enabled: true`. El interruptor de la UI solo puede bajar el techo, no
subirlo. Así un despliegue en un entorno donde el MCP no debe existir no se
abre por un clic.

---

## 7. Riesgos y cómo se mitigan

| Riesgo | Mitigación |
|---|---|
| Un agente en bucle machaca la DB con `tokengate_analytics__period_bundle` | rate limit por key (120/min), `mcp_call_logs` para detectarlo, y cache compartida (`DashboardCache`) en los agregados caros |
| Una key `read` filtrada expone la economía de la instalación | keys con expiración default de 90 días, allowlist por tool, IP allowlist opcional, revocación de un clic con "último uso" visible |
| El agente "arregla" algo con `tokengate_subjects__set_limit` | `write` es scope separado; `mode: read_only` global lo apaga todo; toda escritura auditada con actor `mcp:<key>`; `destructive` exige frase |
| El `$0` honesto se lee como "gratis" | `cost_coverage` viaja en cada respuesta de costo; el glossary es un resource obligatorio en el prompt del sistema |
| Anubis cambia de versión mayor y rompe | versión pinneada; el protocolo se prueba con un smoke test propio (§8) |
| Carga extra de la pantalla (contar llamadas 24 h) | contador en `mcp_call_logs` con índice `(tool_name, inserted_at)`; si duele, contador ETS en memoria |

---

## 8. Plan de implementación

### F0 — Esqueleto y protocolo (0.5 día)

* `mix.exs`: `{:anubis_mcp, "~> 2.2"}`.
* `Tokengate.MCP.Server` con **un** tool: `tokengate_health__status`.
* `forward "/mcp"` + `MCPAuth` aceptando una key fija de `runtime.exs`
  (`TOKENGATE_MCP_BOOTSTRAP_KEY`, solo para dev).
* Smoke test: `curl` de `initialize`, `tools/list`, `tools/call` contra el
  endpoint en test env, y resolución del detalle de `Plug.Parsers`.
* **Criterio de cierre:** un `curl` real devuelve la lista con un tool y el
  resultado de `tokengate_health__status` con datos de la DB de test.

### F1 — Gobierno (1 día)

* Migraciones: `mcp_settings`, `mcp_api_keys`, `mcp_tool_settings`.
* `Tokengate.MCP` (contexto), `MCP.Settings`, `MCP.ApiKey`, `MCP.Registry`,
  `MCP.Auth`, `MCP.Cache`.
* `MCPAuth` completo: hash, cache ETS, rate limit, IP allowlist, scope.
* Gating en `tools/list` y `tools/call`.
* Auditing con `origin: "mcp"`.
* Tests: key inválida, key revocada, tool deshabilitado, scope insuficiente,
  kill switch, rate limit.

### F2 — Tools de análisis (2 días) ← el valor

* Familia `analytics` completa (13 tools) + familia `requests` (5).
* Recursos `tg://glossary/metrics` y `tg://catalog/models`.
* Tests de contrato por tool: params mínimos → respuesta con las claves
  esperadas, y `period` inválido → error de dominio (no 500).
* **Criterio de cierre:** con datos de `ecto.demo`, un agente responde "¿cuánto
  gastó cada servicio esta semana y cuál va a topar su límite?" usando solo
  tools.

### F3 — Pantalla (1.5 días)

* `TokengateWeb.MCPLive` + `.html.heex` con las tres secciones.
* Entrada de sidebar en `layouts.ex`.
* Ruta `live "/operations/mcp"` en el `live_session :admin`.
* Tests de LiveView: crear key (token visible una vez), revocar, toggle de tool,
  kill switch, no-admin rechazado.

### F4 — Configuración, mantenimiento y monitoreo (1.5 días)

* Familias `subjects`, `providers`, `models`, `router`, `catalog`,
  `maintenance`, `health`, `alerts`, `audit` (26 tools).
* Frases de confirmación en los `destructive`, replicando `MaintenanceLive`.
* Prompts (4).

### F5 — Operación real (0.5 día)

* `mcp_call_logs` + retención + contadores en la UI.
* Telemetría `[:tokengate, :mcp, :call]`.
* `docs/mcp.md` final + sección en README.

**Total estimado: 7 días de trabajo.** El orden importa: F1 antes de F2 (sin
gating, los tools de análisis son un problema de seguridad esperando a pasar),
y F3 después de F2 (la pantalla se prueba contra tools reales, no contra
stubs).

---

## 9. Decisiones abiertas

1. **Nombre del endpoint**: `/mcp` (recomendado, es lo que esperan los clientes)
   vs `/v1/mcp` (consistente con el proxy). Recomiendo `/mcp` para que el
   snippet de conexión sea el estándar de la industria.
2. **`tool_default_enabled`**: RESUELTO — `true` como techo global, con
   `maintenance` apagada por política de familia (§4.6) y el resto prendido. La
   alternativa —todo apagado y el admin prende— es más segura pero deja la
   pantalla inútil el primer día.
3. **Tokens de salida**: los tools devuelven JSON plano con `Decimal` como
   string y fechas ISO-8601 UTC. Sin gráficas, sin markdown: el agente formatea.
4. **Scope `pii`**: hoy no hay ningún tool que lo use. Si no quieres emails de
   usuarios expuestos a agentes, se deja el scope declarado y sin tools, y el
   día que haga falta se agrega a `tokengate_subjects__list` como campo opcional.
5. **LGPL-3.0 de anubis**: el proyecto es MIT y el enlace en BEAM es dinámico,
   así que no hay obligación de abrir TokenGate. Si en algún momento se
   distribuye un binario cerrado, se revisa entonces.
