# MCP — mapa de lectores reales

Qué función del código respalda a cada tool del catálogo de `docs/mcp.md`
(§4.2 – §4.6), verificada firma por firma sobre el árbol en `HEAD = 6154f95`.

Objetivo: que quien escriba un tool no tenga que adivinar un módulo, una
aridad ni un `limit`. Todo lo de abajo se leyó del código; donde el doc y el
código no coinciden, manda el código y la discrepancia está anotada.

Fuera de alcance: las 14 tools de `analytics` (§4.1), los resources (§4.7) y
los prompts (§4.8).

---

## Resumen

| Métrica | Valor |
|---|---|
| Tools listadas en `docs/mcp.md` (todas las familias) | **46** (el doc dice "44" al pie de §4.6) |
| Tools en las familias de este documento (requests, subjects+topups+apikeys, config, maintenance, health+alerts+audit) | **32** |
| Con lector listo, sin código nuevo | **18** |
| Con lector listo pero compuesto o condicionado (hay que combinar/acotar, no construir) | **9** |
| Necesitan lector nuevo (total o parcial) | **5** |
| De escritura no destructiva (`:write`) | **5** |
| Destructivas (`:destructive`) | **4** |
| Ya implementadas | **1** (`tokengate_health__status`) |

Desglose (32 = 18 + 9 + 5):

* **Lector listo (18)** — `tokengate_requests__get`, `tokengate_requests__live`, `tokengate_requests__compare_yesterday`,
  `tokengate_subjects__set_limit`*, `tokengate_apikeys__revoke`*, `tokengate_providers__toggle_key`*, `tokengate_models__get`,
  `tokengate_router__status`, `tokengate_router__analytics`, `tokengate_maintenance__refresh_catalog`*, `tokengate_maintenance__rebuild_rollup`†,
  `tokengate_maintenance__purge_logs`†, `tokengate_maintenance__reset_counters`†, `tokengate_maintenance__reset_sticky`†,
  `tokengate_maintenance__flush_cache`*, `tokengate_health__status`, `tokengate_health__traffic`, `tokengate_audit__list`.
* **Compuesto o condicionado (9)** — `tokengate_requests__list` (cap propio de 200), `tokengate_subjects__list`,
  `tokengate_subjects__get`, `tokengate_topups__list`, `tokengate_apikeys__list` (sin último uso), `tokengate_providers__list` (N+1),
  `tokengate_models__list` (sin accesibilidad global), `tokengate_catalog__state` (sin conteo de modelos),
  `tokengate_alerts__list` (sin filtro de fecha).
* **Falta lector (5)** — `tokengate_requests__top` (`mode: cost`), `tokengate_providers__get` (dato inexistente),
  `tokengate_maintenance__status` (tamaños + backlog), `tokengate_health__providers` (CredentialHealth),
  `tokengate_health__queues` (no hay ninguno).

`*` = escritura; `†` = destructiva. Las 9 de escritura/destructiva están todas en el grupo
"lector listo": su respaldo existe, lo que falta es la capa de confirmación y auditoría.

Conteo por familia (filas del doc):

| Familia | Tools |
|---|---|
| `requests` (§4.2) | 5 |
| `subjects` (§4.3) | 3 |
| `topups` (§4.3) | 1 |
| `apikeys` (§4.3) | 2 |
| `providers` (§4.4) | 3 |
| `models` (§4.4) | 2 |
| `router` (§4.4) | 2 |
| `catalog` (§4.4) | 1 |
| `maintenance` (§4.5) | 7 |
| `health` (§4.6) | 4 |
| `alerts` (§4.6) | 1 |
| `audit` (§4.6) | 1 |
| **Total restante** | **32** |

Lectura de las tablas:

* **Respaldo** — `Módulo.función/aridad` — `archivo:línea` de la definición.
* **Entradas** — qué acepta de verdad esa función (no lo que el doc promete).
* **Devuelve** — forma del map/lista y campos que importan.
* **Tipo** — `read` / `write` / `destructive` (según §2.3 del doc).
* **Trampas** — caps, timeouts, PII, datos que no existen.

Patrón de implementación ya presente en el repo: `Tokengate.MCP.Tools.HealthStatus`
(`lib/tokengate/mcp/tools/health_status.ex:1`), `use Anubis.Server.Component, type: :tool`,
`schema do end`, `execute/2` (`:30`) devolviendo `{:reply, Response.json(Response.tool(), payload), frame}`,
y registro por nombre en `lib/tokengate/mcp/server.ex:27`.

---

## 1. `requests`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_requests__list` | `Logs.list_logs/1` — `lib/tokengate/logs.ex:214`; variante ligera `Logs.list_logs_compact/1` — `:260` | `from`/`to` (DateTime, Date o ISO-8601; se ignoran valores no parseables), `limit` (default 50, cap 500), `status_code`, `status_class` (`2xx`/`4xx`/`5xx`/`errors`), `model_search`, `before` (tupla `{inserted_at, id}` o DateTime), `after`, `group_member_id`, `group_member_ids`, `user_id`/`user_ids`, `group_id`, `service_id`, `subject_id` (= `group_member_id` o `service_id`), `subject_type`, `api_key_id`, `provider_id`, `credential_id`, `model_id`, `model_provider_id`, `provider_model_id`, `agent_type`, `streaming`, `error_reason`, `exclude_router_decision` | `[%RequestLog{}]` con preloads `group_member{user, group}`, `service`, `provider` y `api_key_label` virtual. Campos: `id`, `inserted_at`, `status_code`, `provider_status_code`, `model_requested`/`model_responded`, `provider_cost_usd` (Decimal), `cost_source`, `prompt_tokens`/`completion_tokens`/`cache_read_tokens`/`cache_creation_tokens`, `latency_ms`, `ttft_ms`, `streaming`, `client_agent`, `agent_type`, `api_key_prefix`, `provider_key_prefix` | read | El cap del lector es **500**, no 200 (`@max_limit 500` en `logs.ex:26`, `clamp_limit/1` en `:793`). El tope de 200 del contrato lo debe imponer el tool (`min(limit, 200)`) antes de llamar. **No existe filtro `min_cost_usd`** (0 ocurrencias en `lib/`): o se filtra en memoria sobre la página o se construye un lector. El `search` del doc se llama `model_search` y solo hace `ILIKE` sobre `model_requested`/`model_responded` (`:496`). No hay orden por costo: siempre `inserted_at DESC, id DESC`. PII: los preloads traen `user.email`. No debe existir tool de exportación: `stream_logs_for_export/1` (`:336`) es el camino de volumen (cursor sin cap) y se queda fuera del MCP. |
| `tokengate_requests__get` | `Logs.get_log/2` — `lib/tokengate/logs.ex:156` | `id` (UUID; se castea con `Ecto.UUID.cast/1` y un id inválido devuelve `nil`, no error), `inserted_at` opcional (partition key) | `%RequestLog{}` con los mismos preloads que `list_logs/1`, o `nil` | read | Sin `inserted_at` la query sondea **todas** las particiones retenidas (`where_partition/2` solo fija el día cuando se lo pasan, `:170`). El tool debería reusar el `inserted_at` que devolvió el listado. PII en el preload de usuario. |
| `tokengate_requests__top` | **Parcial.** `mode: "failed"` → `Rollup.top_errors/2` — `lib/tokengate/metrics/rollup.ex:2341` (opts `:from`, `:to`, `:limit`, `:member_ids`; primer arg `group_id` o `nil`). `mode: "cost"` → **no existe lector** | `mode` (`cost`/`failed`), `from`/`to`, `limit` (default 5 en `top_errors`) | `failed`: `[%{status_code, error_count}]` ordenado por cantidad desc. `cost`: hoy solo existe el recorte del componente `TokengateWeb.ActivityRequests.activity_requests/1` — `lib/tokengate_web/components/activity_requests.ex:47`, que ordena **en memoria** las 500 más recientes (`cost_limit`, `:40-43`) y su propio doc avisa que no es "la más cara del período" | read | `ActivityPeriods.activity_requests` citado en el doc **no existe** como módulo: es `TokengateWeb.ActivityRequests`, un function component, no un lector. `top_errors/2` no devuelve costo desperdiciado, solo código + conteo. Para `cost` de verdad hay que construir `Logs.top_by_cost/1` en `Tokengate.Metrics` (ORDER BY `provider_cost_usd DESC` con filtros). |
| `tokengate_requests__live` | `Logs.realtime_summary/2` — `:993`; `Logs.live_cost_drivers/2` — `:1377`; `Limits.Manager.total_inflight/0` — `lib/tokengate/limits/manager.ex:177` | `realtime_summary`: filtros de `list_logs/1` + `window_seconds` (default 300). `live_cost_drivers`: `minutes` (default 15) + `limit` (default 5) | `realtime_summary` → `%{request_count, req_per_min, avg_latency_ms, error_count, error_rate}` (tasa en %, 1 decimal, `:1589`). `live_cost_drivers` → `%{window_minutes, top_models: [%{model_id, model_name, request_count, error_count, cost_usd, prompt_tokens, cache_read_tokens}], top_consumers: [%{subject_type, subject_id, label, sublabel, request_count, error_count, cost_usd}], top_agents: [...]}`. `total_inflight/0` → entero (fold sobre ETS, fail-open a 0) | read | `live_cost_drivers/2` **no aplica filtros** (su `base` es `RequestLog` sin `apply_log_filters/2`) ni ventana de retención. **PII**: `sublabel` es el email del usuario (`:1533`); enriquecerlo con `name`/`email` es decisión del serializer. `req_per_min` divide por la ventana completa, no por el tiempo transcurrido. `error_rate` ya viene en 0-100. |
| `tokengate_requests__compare_yesterday` | `Logs.today_summary/1` — `:1115`; `Logs.yesterday_same_elapsed_summary/1` — `:1573` | `timezone` (IANA) para `today_summary/1`; `yesterday_same_elapsed_summary/1` acepta `now` (DateTime o `nil`) | `today_summary` → `%{requests_total, cost_usd (Decimal), prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, avg_latency_ms}`. `yesterday_same_elapsed_summary` → `%{cost_usd, request_count, elapsed_seconds}` | read | "Hoy" es **siempre el día UTC** (`Periods.start_of_day_utc/1` con `"Etc/UTC"`, comentario en `periods.ex:108-112`): la `timezone` no mueve la ventana. El ayer-comparado lee vía `StatsQueries.summary/1` (`yesterday…` → `rollup` híbrido), así que puede tocar `request_metrics_hourly` además de `request_logs`. El delta lo calcula el tool: ninguna de las dos funciones lo devuelve. |

---

## 2. `subjects` (límites, créditos y membresías)

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_subjects__list` | Composición (no hay ensamblador): `Budgets.list_service_budgets/0` — `lib/tokengate/budgets.ex:124`; `Budgets.spend_by_user/1` — `:340`; `Budgets.list_member_budgets/1` — `:86`; `Accounts.list_users_page/1` — `lib/tokengate/accounts.ex:282`; `Accounts.list_services_page/1` — `:1818`; `Accounts.effective_limits/1` — `:2418` (miembro) y `:2435` (servicio); `Accounts.router_enabled?/1` — `:2465`; `Accounts.count_active_api_keys_by_user/1` — `:1641`; `Accounts.count_active_api_keys_by_service/1` — `:1663` | `kind` (`service`/`user`); filtros de página (`:search`, `:page`, `:per_page`, `:sort_field`, `:sort_direction`, `:spent_since`) de `list_users_page/1`; `timezone` solo para la ventana diaria de `list_member_budgets/1` | Servicios: `[%{service: %Service{}, monthly_spend_usd, monthly_limit_usd, monthly_pct, exhausted?, real_monthly_spend_usd, has_credit?, credit_remaining_usd, unlimited?, remaining_topup_usd}]` (ordenado por gasto desc). Usuarios: `%{user_id => %{monthly_usd, exhausted?}}` desde `spend_by_user/1`; la tabla paginada sale de `list_users_page/1` → `%{entries, total, page, total_pages, per_page}` | read | `list_member_budgets/1` agrega **todos** los miembros (2 queries + `Credits.summaries/1`) y no pagina: con muchos usuarios es caro; para `kind: "user"` conviene `list_users_page/1` + `spend_by_user/1`. `monthly_spend_usd` de un servicio es el gasto **debitado al límite** (`summary.limit_spend_usd`), no el gasto real — el real es `real_monthly_spend_usd` (`budgets.ex:139-146`). Nada de esto acepta un período arbitrario: los budgets son **mes UTC**; el `period` del doc no aplica. |
| `tokengate_subjects__get` | `Accounts.get_service/1` — `:1766`; `Accounts.get_user/1` — `:452`; `Accounts.list_group_members_for_user/1` — `:974` (preload `:group`, `:api_key`); `Accounts.effective_limits/1` — `:2418`/`:2435`; `Credits.user_limit/2` — `lib/tokengate/credits.ex:74`; `Credits.service_limit/1` — `:95`; `Credits.group_for_user/1` — `:651`; `Credits.summary/2` — `:502`; `Accounts.list_api_keys_for_user_all/1` — `:1580`; `Accounts.list_api_keys_for_service_all/1` — `:1606` | `kind` (`service`/`user`), `id` | `%Service{}` / `%User{}`; membresías `[%GroupMember{}]` con `group` y `api_key`; `effective_limits` → `%{concurrency_limit, rpm_limit}`; `Credits.summary/2` → `%{subject, limit_usd, unlimited?, spend_usd, limit_spend_usd, remaining_limit_usd, topups: [...], remaining_topup_usd, has_path?}`; keys `[%ApiKey{}]` con `key_prefix`, `label`, `status`, `hidden_at` | read | Son 5-6 queries: no hay un `get_*` con preloads de memberships/keys. Los límites viven en **dos** planos que hay que devolver juntos: concurrencia/rpm (`Accounts.effective_limits/1`) y gasto (`Credits.*`). `ApiKey` no tiene fecha de último uso (ver `tokengate_apikeys__list`). `user.email` es PII. |
| `tokengate_subjects__set_limit` | `Accounts.update_service/2` — `:1953`; `Accounts.admin_update_user/2` — `:631`; `Accounts.update_group/2` — `:50` | `kind` (`service`/`user`/`group`), `id`, `monthly_spend_limit_usd` (Decimal ≥ 0), `unlimited_spend` (boolean) | `{:ok, struct}` o `{:error, %Ecto.Changeset{}}` (los tres delegan en `Repo.update/1`) | write | Campos permitidos: `Service` changeset `@permitted` incluye `monthly_spend_limit_usd` y `unlimited_spend` (`service.ex:52`), `Group` igual (`group.ex:39`), y `User.admin_update_changeset/2` castea `@spend_fields` (`user.ex:69`, `:106-108`). El `@doc` de `admin_update_user/2` (`accounts.ex:627`) está **desactualizado**: dice "name, global_role, status" y no menciona los límites — el changeset sí los acepta. Pasar Decimal o string, nunca float (`validate_number/3` con `greater_than_or_equal_to: 0`). Auditar con `Auditing.log/6` (`auditing.ex:56`) y `origin: "mcp"`; las tres funciones ya invalidan `ApiKeyCache`. |

### 2.1 `topups`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_topups__list` | `Topups.list_for_user/1` — `lib/tokengate/credits/topups.ex:33`; `Topups.list_for_service/1` — `:42`; `Topups.list_all/0` — `:51`; consumo en lote `Topups.consumed_by_topup_ids/1` — `:272`; o el resumen ya armado `Topups.summary/1` — `:191` / `Topups.summaries/1` — `:219` | `service_id` o `user_id` (o ninguno → `list_all/0`) | `[%Topup{}]` con preloads `user`/`service` (campos: `amount_usd`, `granted_at`/`inserted_at`, `expires_at`, `status`, `user_id`/`service_id`). Consumo: `%{topup_id => Decimal}`. `summary/1` → `%{topups: [%{topup, consumed_usd, remaining_usd}], remaining_topup_usd, has_grant?}` | read | El doc pide "top-ups del período": eso **no existe**. El consumo se mide desde `inserted_at` del top-up (`consumption_floor/1`, `:157`) hasta hoy; acotar por ventana es una decisión nueva del tool. `remaining_usd/1` (`:171`) recalcula por fila con `consumed_usd/1` (que consulta logs) → N+1; usar `consumed_by_topup_ids/1`. `row/3` (`:336`) es **privado**: no llamarlo. |

### 2.2 `apikeys`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_apikeys__list` | `Accounts.list_api_keys_for_user_all/1` — `lib/tokengate/accounts.ex:1580`; `Accounts.list_api_keys_for_service_all/1` — `:1606` | `kind` (`user`/`service`), `id` | `[%ApiKey{key_prefix, label, status, subject_type, group_member_id, user_id, service_id, inserted_at, hidden_at}]` ordenadas por `inserted_at` desc; las `hidden_at` no aparecen | read | **No hay "último uso"**: la tabla `api_keys` no tiene `last_used_at` (campos en `lib/tokengate/accounts/api_key.ex:32-40`; `grep last_used lib/` = 0 resultados). Lo único disponible es el rastro del proxy (`request_logs.api_key_id` / `api_key_prefix`, `request_log.ex:107-110`), y no existe lector de `max(inserted_at)` por key: habría que construirlo. `Accounts.spend_by_api_key/2` (`:1691`) da gasto, no fecha. `key_prefix` sí se puede devolver; `key_hash` jamás. |
| `tokengate_apikeys__revoke` | `Accounts.revoke_and_replace_api_key/1` — `:1363` (resuelve la fila con `Accounts.get_api_key/1` — `:1172`) | `api_key_id` | `{:ok, %ApiKey{} = nueva, token_en_claro}` o `{:error, :not_found \| :not_active \| changeset}`, en una transacción con `FOR UPDATE` | write | El token en claro se genera ahí y **no se guarda**: devolverlo una vez y advertirlo en la descripción del tool (queda en el historial del cliente MCP). No es "toggle": `replace_api_key/1` (`:1270`) está deprecado, el camino es este. Auditar con el diff **sin** el token. No es destructivo (la key vieja queda `revoked`, su hash sigue atribuyendo `request_logs`). |

---

## 3. `config` — proveedores, modelos, router y catálogo

### 3.1 `providers`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_providers__list` | `Providers.list_providers/0` — `lib/tokengate/providers.ex:53`; `Providers.effective_capabilities/1` — `:68`; `Providers.ProviderLimits.effective_limits/2` — `lib/tokengate/providers/provider_limits.ex:46`; `Providers.count_error_api_keys/0` — `:1102`; `Providers.list_api_keys_for_provider/1` — `:1112` (para el conteo por proveedor); `Providers.catalog_sync_state/0` — `:361`; `Providers.count_catalog_providers/1` — `:356` | `capability` (filtro en memoria con `effective_capabilities/1`) | `[%Provider{name, key, source, capability, dialect, capabilities, status, max_rpm, max_concurrent, max_concurrent_per_user, receive_timeout_ms}]`; límites efectivos `%{max_rpm, max_concurrent, max_concurrent_per_user, receive_timeout_ms}` (timeout nunca `nil`); sanas/en error por proveedor contando `list_api_keys_for_provider/1` por `status` | read | No hay `list_providers/1`: el filtro por capability se hace con `Enum.filter` sobre `effective_capabilities/1` (que nunca devuelve `[]`). El conteo de credenciales "sanas/en error" **por proveedor** es un N+1 (una query por proveedor): aceptable con decenas, documentarlo. `count_error_api_keys/0` es global. `providers_declaring/1` (`:94`) es la alternativa que ya filtra activos por capability y preloadea `:api_keys`. |
| `tokengate_providers__get` | `Providers.get_provider/1` — `:159`; `Providers.list_api_keys_for_provider/1` — `:1112`; `CircuitBreakerManager.details/1` — `lib/tokengate/routing/circuit_breaker_manager.ex:189`; `CredentialHealth.degraded?/1` — `lib/tokengate/routing/credential_health.ex:66`; `Providers.models_by_ids/1` — `:821`; `Providers.list_routes/1` — `:1692` | `id` | `%Provider{}`; keys `[%ProviderApiKey{name, status, position, error_reason, error_message, error_at}]` + `api_key_encrypted` (¡no serializar!); breaker `%{state, failures, open_streak, probe_in_flight?, last_reason, last_error_message, opened_at, next_probe_at}`; `degraded?` booleano por credencial | read | **Hueco de dato**: `ProviderApiKey` **no tiene prefijo** — campos en `lib/tokengate/providers/provider_api_key.ex:57-65` (`name`, `api_key_encrypted`, `status`, `position`, `error_*`). El único "prefijo" del sistema es `request_logs.provider_key_prefix`, que en realidad guarda los **últimos 4 caracteres** del secreto (`proxy_controller.ex:4537-4541`). Mostrar `name` + `status` y decir explícitamente que no hay prefijo. `degraded?/1` es una lectura ETS por credencial (barata, pero N llamadas). |
| `tokengate_providers__toggle_key` | `Providers.update_api_key/2` — `:1170` (con `%{status: "disabled"}` / `%{status: "active"}`); para una key en `error`, `Providers.reactivate_api_key/1` — `:1182` | `credential_id`, `enabled` (boolean), `reason` (string) | `{:ok, %ProviderApiKey{}}` o `{:error, changeset}` | write | La UI hace exactamente esto: `provider_keys_section.ex:392` (`update_api_key(key, %{status: new_status})`) y `:384` rechaza togglear una key en `error` ("Use Reactivate"). Estados válidos: `active`, `disabled`, `error` (`provider_api_key.ex:47`). El `reason` entra por `put_state/2`, que solo aplica **atom-keyed** (`:116-124`): pasar `%{status: "disabled", error_reason: "..."}`, nunca params string-keyed. Auditar (`credential.toggle_status` en la UI). No destructivo. |

### 3.2 `models`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_models__list` | `Providers.list_models/0` — `:482`; `Providers.list_routes/1` — `:1692` (quién lo sirve); `Providers.list_provider_models/1` — `:1495`; precios en `%Model{}` (`lib/tokengate/providers/model.ex:80-84`) | `search`, `limit` (ambos en memoria: no hay `list_models/1`) | `[%Model{name, model_type, context_window, market_input_price_per_1m, market_output_price_per_1m, market_cache_price_per_1m, market_price_source, market_price_synced_at, pinned, lab_key}]` | read | `list_models/0` es `Repo.all(Model)` **sin cap**: el tool debe acotar. `MarketPrices` (`lib/tokengate/providers/market_prices.ex`) es solo el índice en `:persistent_term` para *lookup* de precio (`:103`, `:118`), **no** un listado — los precios que se muestran ya están en la fila del modelo. **Hueco**: "si está accesible" no existe como lectura global; la accesibilidad es por sujeto (`list_accessible_models/1`, `:854`). Definirla (¿ruta `enabled` + key activa?) y construirla antes del tool. |
| `tokengate_models__get` | `Providers.get_model/1` — `:485`; `Providers.list_all_routes/1` — `:1702` (enabled y disabled, orden `priority`); `Rollup.breakdown_by_provider_for_model/2` — `lib/tokengate/metrics/rollup.ex:1014` | `id`; `from`/`to` (+ `member_ids`) para el breakdown | `%Model{}`; rutas `[%ModelRoute{}]` con preload `provider_model: :provider` y `targets`; breakdown `[%{model_provider_id, provider_model_id, provider_name, provider_model, credential_name, request_count, cost_usd, prompt_tokens, completion_tokens, avg_tps}]` | read | El breakdown lee `request_logs` crudo y exige ventana: sin `:from` el resultado no es "todo", es lo que sobrevivió a la retención (ver `Logs.ensure_window!/2`, `logs.ex:591`). Devuelve `credential_name` (nombre de la key, no el secreto): es dato interno, no PII pero tampoco para un scope `read` genérico — recortarlo o marcarlo. `avg_tps` puede ser `nil`. |

### 3.3 `router`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_router__status` | `SmartRouter.Config.get/0` — `lib/tokengate/smart_router/config.ex:139`; `SmartRouter.Versions.list_versions/1` — `lib/tokengate/smart_router/versions.ex:137`; `SmartRouter.shadow_configs/0` — `lib/tokengate/smart_router.ex:198`; `SmartRouter.snapshot/1` — `:180`; `SmartRouter.enabled?/0` — `:82`; `SmartRouter.Presets.all/0` — `lib/tokengate/smart_router/presets.ex:292` | ninguno (`Versions.list_versions/1` acepta `:include_archived`) | `%Config{name, is_default, enabled, policy, decision_timeout_ms, decision_context_chars, fast_path_max_tokens, sticky_ttl_seconds, lock_tool_loops, charge_decision_to_subject, shadow_enabled, shadow_sample_pct, decision_model_id, default_model_id, baseline_model_id}`; `[%Config{}]` versiones; `[%Config{}]` shadows; snapshot `%{config, use_cases, rules, models, decision_model}`; presets `[%{key, name, description, tags, requires_*, priority, ...}]` (estático) | read | `Config.get/0` cae al id centinela si `is_default` falta (`config.ex:139-146`): `nil` es el único "no configurado". `snapshot/1` sale de `Tokengate.Cache` con TTL 1 min (`@cache_ttl_ms`, `smart_router.ex:67`) — para "config activa" usar `Config.get/0`, no el snapshot. `list_versions/1` oculta archivadas por default. |
| `tokengate_router__analytics` | `SmartRouter.Analytics.summary/1` — `lib/tokengate/smart_router/analytics.ex:137`; `router_vs_direct_by_subject/1` — `:653`; `who_spent_on_what/1` — `:763`; `false_savings_signals/1` — `:1189`; `use_case_breakdown/1` — `:362`; `decision_source_breakdown/1` — `:265` | ventana obligatoria (`from`/`to`), más las llaves de `@filter_keys` (`analytics.ex:~95-110`: `model_id`, `model_resolved`, `service_id`, `user_id(s)`, `group_member_id`, `member_ids`, `group_id`, `router_use_case_key`, `router_effort_tier`, `router_decision_source`, `shadow_config_id`, `default_config_id`) | `summary/1` → 30+ llaves (`request_count`, `served_cost_usd`, `decision_cost_usd`, `served_plus_decision_usd`, `baseline_cost_usd`, `baseline_coverage_pct`, `net_savings_usd`, `savings_pct`, `savings_usd_per_1m_tokens`, `classifier_request_count`, `classifier_cost_share_pct`, `fallback_rate_pct`, `cache_read_pct`, ...); `false_savings_signals/1` → métricas + `signals: [%{key, level, value, warn_at, critical_at, direction, message}]` + `status` (`:ok` / `:warning` / `:critical`); `who_spent_on_what/1` → filas sujeto×modelo con `direct_access` | read | **Todas** exigen ventana: `window!/2` (`analytics.ex:1684`) revienta sin `from`/`to`, así que el tool debe resolver `period` antes con `Periods.period_bounds/3` (`lib/tokengate/periods.ex:99`). Filtros desconocidos se ignoran en silencio. Devuelven `Decimal` y floats: serializar `Decimal` a string (decisión §9.3 del doc). Ventanas largas = scan sobre `request_logs` (timeout propio `query_timeout/0`, `:1679`). |

### 3.4 `catalog`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_catalog__state` | `Providers.catalog_sync_state/0` — `:361`; `Providers.count_catalog_providers/1` — `:356`; `Providers.list_catalog_providers/0` — `:351`; `Providers.catalog_refresh_in_flight?/0` — `:374`; `Providers.count_labs/1` — `:426` | ninguno | `%CatalogSyncState{synced_at, source, inserted, updated, unchanged, stale, labs_inserted, labs_updated, labs_stale, error, warnings}` (o `nil` antes del primer sync); conteos `active`/`stale`; filas del mirror; booleano de refresh en vuelo | read | `count_catalog_providers/1` solo acepta `"active"` o `"stale"` (`when status in ~w(active stale)`) → `FunctionClauseError` con otro valor. **Hueco**: "modelos cargados" no tiene contador; o `length(Providers.list_models/0)` (carga todas las filas) o un `Providers.count_models/0` nuevo. `catalog_sync_state/0` puede ser `nil`: el tool debe responder "nunca sincronizado". |

---

## 4. `maintenance`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_maintenance__status` | **Parcial.** `Rollup.coverage/0` — `lib/tokengate/metrics/rollup.ex:2819`; `StatsQueries.rollup_trusted?/4` — `lib/tokengate/metrics/stats_queries.ex:1272`; `HourlyAggregate.gap_hours/0` — `lib/tokengate/metrics/rollup/hourly_aggregate.ex:403`; `HourlyAggregate.newest_raw_hour/0` — `:382`; `Logs.retention_cutoff/0` — `lib/tokengate/logs.ex:571`; `PartitionWorker.retention_days/0` — `lib/tokengate/logs/partition_worker.ex:123`; `Logs.Retention.preview/1` — `lib/tokengate/logs/retention.ex:70`; `PartitionWorker.list_partition_names/0` — `:477` | ninguno | `coverage/0` → `%{last_hour_utc, buckets}`; `gap_hours/0` → float o `:empty`; `preview/1` → `%{retention_days, cutoff_day, partitions: [%{name, day, rows_estimate}], partition_count, rows_estimate, default_expired_rows, rollup_rows, oldest_visible_day}`; `retention_cutoff/0` → `DateTime` | read | **Dos huecos**: (a) *tamaño de particiones*: nadie calcula bytes (`pg_total_relation_size` no aparece; `preview/1` solo da `reltuples`); (b) *backlog de Oban*: **`Oban.check_queue/2` no existe** — ni es API de Oban ni se usa en el repo (grep = 0); lo único parecido es la query ad-hoc dentro de `health_status.ex:80`. Hay que construir un lector en `Tokengate.Metrics` (p. ej. `QueueBacklog.by_queue/0`). `rollup_trusted?/4` es `@doc false` pero público: si el tool lo usa, cubrirlo con test. `preview/1` consulta el catálogo de Postgres y cuenta filas de la partición default: no llamarlo en cada status. |
| `tokengate_maintenance__refresh_catalog` | `Providers.request_catalog_refresh/0` — `providers.ex:367`; `Providers.catalog_refresh_in_flight?/0` — `:374` | ninguno | `{:ok, %Oban.Job{}}` o `{:error, term}` (debounce por unicidad del worker) | write | Es la misma acción del botón de la pantalla (`MaintenanceLive.handle_event("refresh_catalog")`, `maintenance_live.ex:234`): **sin frase de confirmación**, solo deshabilitado mientras hay un job en vuelo. No destructivo (descarga + upsert del mirror). Auditar como `settings.catalog_refresh`. |
| `tokengate_maintenance__rebuild_rollup` | `HourlyAggregate.backfill/3` — `lib/tokengate/metrics/rollup/hourly_aggregate.ex:330` (`backfill(from, to \\ nil, opts \\ [])`, aridades 1/2/3); `HourlyAggregate.backfill_gap/1` — `:443` | `from`, `to` como **structs `DateTime`** (guard `is_struct(from, DateTime)`), no strings; `opts[:on_progress]` | `{:ok, %{days, rows, from, to, remaining_days}}`; `backfill_gap/1` → `{:ok, %{status: :covered \| :backfilled \| :no_data, gap_hours, days, rows, dimension_days, dimension_rows}}` | destructive | Es **sincrónico** y cada día es una transacción: 90 días pueden ser minutos → ejecutar en `Task`/Oban, nunca dentro del request MCP (el cliente corta). Idempotente (upserts), re-ejecutable. **La pantalla no tiene este botón**: el backfill se corre con `mix tokengate.rollup.backfill` o `Tokengate.Release.rollup_backfill/1` (`lib/tokengate/release.ex:145`). No hay frase de la UI que copiar: la que exija el tool hay que definirla (proponer `"REBUILD"`) y no puede pretender "replicar MaintenanceLive". |
| `tokengate_maintenance__purge_logs` | `Logs.Retention.purge/1` — `retention.ex:101`; preview `Logs.Retention.preview/1` — `:70` | `confirm` (ver trampas) | `{:ok, %{cutoff_day, retention_days, partitions_dropped, default: %{deleted: n}, rollup: %{deleted: n}}}` (o `MatchError` si un paso falla: el cuerpo hace `{:ok, _} =` de cada uno) | destructive | **La frase `"PURGE"` no existe en el código**: `grep -r PURGE lib/` = 0. La pantalla confirma con un modal de números (`show_purge_confirm` → `purge_expired`, `maintenance_live.ex:136` y `:152`; botón "Yes, purge expired history", `:572-581`), sin texto tecleado. Si el tool exige frase, es una regla nueva del MCP, no una réplica de la UI. Borra raw + default + rollup de los mismos días **juntos** (simetría obligatoria para las lecturas híbridas) e invalida `DashboardCache`; no toca contadores durables, presupuestos del mes, usuarios, keys ni `audit_logs`. Multi-transacción: puede pasar de 120 s → Task/Oban. |
| `tokengate_maintenance__reset_counters` | `Budgets.Manager.reset_monthly_counters/0` — `lib/tokengate/budgets/manager.ex:735`; opcional `Budgets.Manager.clear_topup_counters/0` — `:778` | `confirm` | entero (entradas ETS borradas) en cada una | destructive | Solo ETS: el siguiente `reserve/3` re-siembra desde la DB (`load_from_db/2` → `Logs.cost_summary/1`), así que **si los logs no se truncaron el contador vuelve al valor real** y el "reset" no cambia el enforcement. El reset de la pantalla es el *full reset* (`reset_all_usage`, `maintenance_live.ex:95` → `Logs.truncate_request_logs/0`, `logs.ex:1829`, que ya llama a `reset_monthly_counters/0` y `clear_topup_counters/0`). Frase tecleada de la UI: `"RESET"` (`:96`, input en `:615`). `reset_monthly_counters/0` borra `{:limit, subject}` pero **no** los bolsines `{:topup, id}`, a propósito (`manager.ex:749-763`). |
| `tokengate_maintenance__reset_sticky` | `Routing.StickyTracker.clear_all/0` — `lib/tokengate/routing/sticky_tracker.ex:166` | `confirm` | `:ok` (`GenServer.call`) | destructive | La pantalla **no pide frase**: modal simple (`show_sticky_reset_confirm` `:185` → `reset_sticky_sessions` `:212`). El doc pide `"RESET"`: decisión nueva. Es **por nodo**: `StickyTracker` es un GenServer local y no publica por `CacheInvalidation`, así que en un cluster limpia solo el nodo que atendió la llamada. |
| `tokengate_maintenance__flush_cache` | `DashboardCache.invalidate_all/0` — `lib/tokengate/metrics/dashboard_cache.ex:163`; `Accounts.ApiKeyCache.invalidate_all/0` — `lib/tokengate/accounts/api_key_cache.ex:185`; `Tokengate.Cache.invalidate_all/0` — `lib/tokengate/cache.ex:100`; `Routing.Cache.invalidate_all/0` — `lib/tokengate/routing/cache.ex:154`; propagación `CacheInvalidation.dispatch/2` — `lib/tokengate/cache_invalidation.ex:67` | `target` (`dashboard` / `api_keys` / `routing` / `all`) | `:ok` en las cuatro (best-effort: una tabla ausente no falla) | write | `CacheInvalidation.dispatch/2` acepta **solo** `:api_key_cache` \| `:cache` \| `:routing_cache` (`cache_invalidation.ex:81-87`): **`DashboardCache` no tiene target** y su `invalidate_all/0` es local, sin broadcast → en multi-nodo queda obsoleto en los demás nodos. La pantalla **no tiene botón** para esto (nadie invalida caché a mano en Maintenance): no hay frase que replicar. No destructivo de datos. |

---

## 5. `health`, `alerts`, `audit`

| Tool | Respaldo | Entradas | Devuelve | Tipo | Trampas |
|---|---|---|---|---|---|
| `tokengate_health__status` | **Ya implementado**: `Tokengate.MCP.Tools.HealthStatus` — `lib/tokengate/mcp/tools/health_status.ex:1`, `execute/2` en `:30`, `oban_counts/0` en `:80`; registrado en `lib/tokengate/mcp/server.ex:27` | ninguno | `%{status: "ok" \| "degraded", database: "ok" \| "error", oban: %{state => count} \| "error" \| nil, version, uptime_seconds}` | read | `Tokengate.Release` **no tiene lector de salud** (`release.ex` solo expone `setup/create/migrate/seed/seeds_file/rollup_backfill/parse_datetime!`, `:38-191`): la versión viene de `Application.spec(:tokengate, :vsn)` (`:99`) y el uptime de `:erlang.statistics(:wall_clock)` (`:106`). Faltan `mcp_enabled` y `mode` respecto del doc: los leería `MCP.Settings`, que **no existe** (`lib/tokengate/mcp/settings.ex` no está). Timeout propio de 2 s (`@query_timeout`, `:26`); si la DB no responde, `oban` es `nil` (no se pregunta), no `"error"`. |
| `tokengate_health__providers` | **Parcial.** `CircuitBreakerManager.count_open/0` — `circuit_breaker_manager.ex:213`; `details/1` — `:189`; `status_all/0` — `:229`; `BreakerEvent.list_events/2` — `lib/tokengate/routing/breaker_event.ex:140`; `outages_by_credential/3` — `:203`; `Providers.count_error_api_keys/0` — `providers.ex:1102`; `Providers.list_api_keys_for_provider/1` — `:1112` | ventana (`from`, `to`) para eventos/outages: `list_events/2` exige `:from` (`Keyword.fetch!`) | `count_open/0` → entero de no-cerrados; `details/1` → `%{state, failures, open_streak, probe_in_flight?, last_reason, last_error_message, opened_at, next_probe_at}` (`:closed` si no está registrado); `status_all/0` → `%{credential_id => :closed | :open | :half_open}`; `list_events/2` → `[%BreakerEvent{credential_id, previous_state, new_state, reason, inserted_at}]`; `outages_by_credential/3` → `%{id => %{opens, minutes_open}}` | read | **Hueco**: `CredentialHealth` (salud blanda) **no tiene lector de conjunto**, solo `degraded?/1` por id (`credential_health.ex:66`) y `clear_all/0` (`:87`). Para "credenciales degradadas" hay que construir `CredentialHealth.degraded_ids/0` (la tabla `:tokengate_credential_health` es pública y mapea `api_key_id => degraded_since_ms`, `:37-40`). Sin eso el tool tendría que iterar todas las credenciales del sistema. |
| `tokengate_health__queues` | **No existe lector.** Único precedente: query ad-hoc dentro de `health_status.ex:80` (`group_by: job.state`) | — | — | read | Construir en `Tokengate.Metrics` (p. ej. `QueueStats.by_queue/0`: `Repo.aggregate`/`group_by [:queue, :state]` sobre `Oban.Job`). `Oban.check_queue/2` del doc no existe. `oban_jobs` crece: índice por `(queue, state)` y timeout propio (2-5 s), nunca el default de 15 s. |
| `tokengate_health__traffic` | `Logs.requests_per_minute/1` — `logs.ex:1040`; `Logs.realtime_summary/2` — `:993`; `Limits.Manager.total_inflight/0` — `limits/manager.ex:177` | `minutes` (default 60) para la serie; filtros + `window_seconds` para el resumen | `requests_per_minute/1` → lista zero-filled de `%{bucket: NaiveDateTime, request_count, prompt_tokens, completion_tokens, cost_usd: Decimal}`; `realtime_summary/2` → `%{request_count, req_per_min, avg_latency_ms, error_count, error_rate}`; in-flight entero | read | `requests_per_minute/1` **no acepta filtros** (siempre global) y devuelve tantos buckets como minutos (60 mapas): el tool debe recortar/agregar ("5 min y 1 h" = dos ventanas: 300 s y 3600 s). `cost_usd` es `Decimal`. `error_rate` ya es porcentaje 0-100 con 1 decimal (`:1589`). |
| `tokengate_alerts__list` | `Notifications.list_notifications/1` — `lib/tokengate/notifications.ex:357`; `count_notifications/1` — `:372`; `list_deliveries_by_notification/1` — `:415`; `Observability.destination_delivery_stats/1` — `lib/tokengate/observability.ex:108` | `:event`, `:status`, `:limit` (default 100, cap 1000 — `:46-47`), `:offset`; `destination_delivery_stats/1` acepta `hours` (default 24) | `[%Notification{event, severity, entity_type, entity_id, target_label, payload, status, attempts, telegram_message_id, error, sent_at, inserted_at}]`; entregas `%{notification_id => [%{status, chat_id, thread_id, label, error, attempts, sent_at}]}`; stats `%{destination_id => %{completed, pending, failed, last_error}}` | read | **No hay filtro por fecha ni por severidad** en `list_notifications/1`: filtra `:event`/`:status` y ordena por `inserted_at` desc, así que "recientes" = `limit`+`offset`, no una ventana. Para período real: filtrar en memoria sobre la página o construir lector. `payload` puede traer datos del sujeto (PII) → recortar. `destination_delivery_stats/1` escanea `oban_jobs` del worker `WebhookWorker` en 24 h sin cap. |
| `tokengate_audit__list` | `Auditing.list_audit_logs/1` — `lib/tokengate/auditing.ex:116`; `count_audit_logs/1` — `:149`; `get_audit_log/1` — `:164` | `:user_id`, `:actor_email`, `:entity_type`, `:entity_id`, `:action`, `:target_label`, `:ip`, `:from`/`:to` (`:to` **exclusivo**), `:limit` (default 100, cap 1000), `:offset` | `[%AuditLog{inserted_at, actor_email, actor_role, acting_as_email, action, entity_type, entity_id, target_label, origin, ip, user_agent, changes}]` ordenado `inserted_at DESC, id DESC` | read | `origin` default `"web"` (`audit_log.ex:39`): `"mcp"` hay que **escribirlo** al auditar, no existe todavía como valor leído. `changes` es el diff completo y puede llevar PII (emails, nombres, límites): no devolverlo entero por defecto. `:to` es exclusivo (`auditing.ex:262-263`). `actor_email`/`acting_as_email` son PII. |

---

## 6. Reglas del encargo, verificadas

### 6.1 `tokengate_requests__list`: tope de 200 y nada de exportación

* `Logs.list_logs/1` **sí acepta `:limit`** y lo clampa a `@max_limit 500` con default 50:
  `lib/tokengate/logs.ex:25-26` (`@default_limit 50`, `@max_limit 500`), `:793-799` (`clamp_limit/1`).
* El tope de **200** del contrato **no lo impone el lector**: lo tiene que imponer el tool.
  Pasar `limit: min(pedido, 200)` antes de llamar, y no exponer un offset/página que
  permita recorrer el histórico (el cursor `before` es keyset, no página).
* **No existe** (ni debe existir) tool de exportación. El camino de volumen es
  `Logs.stream_logs_for_export/1` (`logs.ex:336`), pensado para `Repo.stream/2` dentro de una
  transacción y **sin cap** ("no row cap that would silently drop the tail of the export").
  Ese camino se queda en `StatsExportController` (`lib/tokengate_web/controllers/stats_export_controller.ex`)
  y en el CSV del dashboard, fuera del MCP.

### 6.2 Destructivos ↔ pantalla de mantenimiento

Qué ejecuta cada botón **hoy** en `lib/tokengate_web/live/maintenance_live.ex` y qué frase pide:

| Tool | Handler / botón en la pantalla | Función real invocada | Frase tecleada |
|---|---|---|---|
| `tokengate_maintenance__reset_counters` | `reset_all_usage` (`:95`), botón `:628` | `Logs.truncate_request_logs/0` (`logs.ex:1829`) → incluye `Budgets.Manager.reset_monthly_counters/0` y `clear_topup_counters/0` | `"RESET"` (`:96`, input `:615`) |
| `tokengate_maintenance__purge_logs` | `show_purge_confirm` (`:136`) → `purge_expired` (`:152`), botón `:572-581` | `Logs.Retention.purge/0` (`retention.ex:101`) | **ninguna** (modal con preview de números) |
| `tokengate_maintenance__reset_sticky` | `show_sticky_reset_confirm` (`:185`) → `reset_sticky_sessions` (`:212`), botón `:667` | `StickyTracker.clear_all/0` (`sticky_tracker.ex:166`) | **ninguna** |
| `tokengate_maintenance__rebuild_rollup` | no existe en la pantalla | — (`Release.rollup_backfill/1`, `release.ex:145`) | **ninguna** |
| `tokengate_maintenance__refresh_catalog` | `refresh_catalog` (`:234`), botón `:428` | `Providers.request_catalog_refresh/0` (`providers.ex:367`) | ninguna (no destructivo) |
| `tokengate_maintenance__flush_cache` | no existe en la pantalla | — | **ninguna** |

Conclusión: el doc §4.5 ("cada `destructive` replica la confirmación por frase de
`MaintenanceLive` — misma frase") **solo se cumple para el full reset**. `"PURGE"` no
existe en el código (`grep -r PURGE lib/` = 0 resultados); para purge, sticky y rollup la
frase hay que inventarla y documentarla como decisión del MCP.

### 6.3 `request_logs` no guarda prompts ni respuestas — confirmado

* Moduledoc: "This table **never** stores prompt or completion content — only metadata
  (token counts, costs, latency, status). No PII or request/response bodies are persisted
  here" (`lib/tokengate/logs/request_log.ex:38-42`) y lo mismo en el contexto
  (`lib/tokengate/logs.ex:12-17`).
* Esquema verificado campo por campo (`request_log.ex:48-176`): hay `prompt_tokens`,
  `completion_tokens`, `cache_*_tokens`, `provider_cost_usd`, `cost_source`, `latency_ms`,
  `ttft_ms`, `error_reason`, `error_message` (255 chars), `model_requested`/`model_responded`,
  `session_id`, y las dimensiones del router — **ningún** campo de contenido. El único texto
  libre "de cuerpo" es `error_message`, recortado a `varchar(255)`.

### 6.4 Secretos de proveedor: solo nombre y estado (no hay prefijo)

* `provider_api_keys` guarda `api_key_encrypted` (`provider_api_key.ex:58`) y **no tiene
  columna de prefijo**: campos `name` (`:57`), `status` (`:59`), `position` (`:62`),
  `error_reason` (`:63`), `error_message` (`:64`), `error_at` (`:65`).
* `request_logs.provider_key_prefix` (`request_log.ex:151`) **no es un prefijo**: el proxy
  escribe `String.slice(key, -4, 4)`, los últimos 4 caracteres
  (`proxy_controller.ex:4537-4541`, y la UI lo pinta como `provider_key_suffix` en
  `monitoring_live.ex:1860`/`:2245`).
* Del lado del proxy, `api_keys.key_prefix` **sí** es un prefijo real
  (`api_key.ex:38`) y es lo único mostrable junto a `label`/`status`; `key_hash` nunca sale.
* Regla operativa para los tools: devolver `name`, `status`, `position`, `error_*` y
  `degraded?`/breaker; **jamás** `api_key_encrypted`, `key_hash`, ni el token de
  `revoke_and_replace_api_key/1` más allá de la respuesta única de creación/rotación.

---

## 7. Huecos

Tools que **no** se pueden implementar hoy solo con lectores existentes:

| Tool | Qué falta | Dónde debería vivir |
|---|---|---|
| `tokengate_requests__top` (`mode: "cost"`) | Lector "top por costo" de una ventana. Hoy solo existe el recorte en memoria del componente `ActivityRequests` (500 más recientes, no "las más caras del período"). `Rollup.top_errors/2` cubre `failed` (sin costo desperdiciado). | `Tokengate.Metrics` (`Logs.top_by_cost/1` con `ORDER BY provider_cost_usd DESC` + filtros) |
| `tokengate_providers__get` | **Dato inexistente**, no lector: `provider_api_keys` no guarda prefijo. Se puede devolver `name` + `status` + salud; "prefijo" no. | migración nueva (columna `key_prefix`), o aceptar la limitación |
| `tokengate_maintenance__status` | (a) tamaño de particiones en bytes (nadie lo calcula; `Retention.preview/1` da `reltuples`); (b) backlog de Oban por cola (`Oban.check_queue/2` no existe) | `Tokengate.Logs.PartitionWorker` (tamaños) y `Tokengate.Metrics` (backlog) |
| `tokengate_health__providers` | Lector de conjunto de `CredentialHealth` (solo hay `degraded?/1` por id) | `CredentialHealth.degraded_ids/0` (ETS `:tokengate_credential_health`) |
| `tokengate_health__queues` | No existe ningún lector de colas Oban por estado | `Tokengate.Metrics` (nuevo, `group_by [:queue, :state]`) |

Huecos parciales (el tool sale, con una columna menos o con una advertencia):

* `tokengate_apikeys__list` — "último uso": `api_keys` no tiene `last_used_at` y no hay lector de
  `max(inserted_at)` por `api_key_id` en `request_logs`.
* `tokengate_models__list` — "si está accesible": la accesibilidad es por sujeto
  (`Providers.list_accessible_models/1`); no hay noción global.
* `tokengate_catalog__state` — "modelos cargados": no hay `count_models/0`; `list_models/0` es un
  `Repo.all/1` sin cap.
* `tokengate_requests__list` — `min_cost_usd` no existe como filtro; el `search` real es `model_search`.
* `tokengate_maintenance__status` — `Rollup.cost_coverage/1` **no** mide "cobertura del rollup"; mide
  reparto de costo cubierto/sin precio. Para "¿hasta qué hora es confiable?" son
  `Rollup.coverage/0` + `StatsQueries.rollup_trusted?/4`.

---

## 8. Discrepancias doc ↔ código

| # | `docs/mcp.md` dice | El código dice | Impacto |
|---|---|---|---|
| 1 | "**Total: 44 tools**" (§4.6) | El propio doc tabula **46** (14 `analytics` + 32 del resto) | El contrato de 44 no cuadra con su catálogo; el recuento real es 46 |
| 2 | `tokengate_requests__list` … `Sources: Logs.list_logs/1, list_logs_compact/1`, `limit (max 200)` | `list_logs/1` permite hasta **500** (`logs.ex:26`); el 200 no está en el lector | El tool debe clamar a 200 él mismo |
| 3 | Entradas de `tokengate_requests__list`: `search`, `min_cost_usd`, `cursor` | `model_search` (`:496`), **no hay** `min_cost_usd`, y el cursor es `before` (tupla `{inserted_at, id}`) / `after` | El schema del tool no puede declarar esos nombres |
| 4 | `tokengate_requests__top` → `ActivityPeriods.activity_requests` | No existe ese módulo; hay `TokengateWeb.ActivityRequests`, un function component que ordena en memoria (`activity_requests.ex:47`) | No es un lector: `mode: cost` requiere lector nuevo |
| 5 | `tokengate_maintenance__status` → `Rollup.cost_coverage/1` + `Oban.check_queue/2` | `cost_coverage/1` mide reparto de costo, no cobertura temporal (`rollup.ex:3042`); `Oban.check_queue/2` no existe | Dos fuentes mal citadas; ver §7 |
| 6 | `tokengate_maintenance__purge_logs` → `confirm: "PURGE"` | No hay frase `PURGE` en el código; la UI confirma con modal de preview (`maintenance_live.ex:136-181`) | Frase nueva del MCP, no réplica |
| 7 | `tokengate_maintenance__reset_sticky` → `confirm: "RESET"` | La UI no pide frase para sticky (`maintenance_live.ex:185-232`) | Ídem |
| 8 | `tokengate_maintenance__reset_counters` → botón propio de reset mensual | No hay botón propio: vive dentro del full reset (`reset_all_usage`) y de `truncate_request_logs/0` | Si el tool solo limpia ETS, el enforcement vuelve a la carga desde la DB |
| 9 | `tokengate_health__status` → `Tokengate.Release` | `Release` no expone salud (solo `setup/create/migrate/seed/rollup_backfill`, `release.ex:41-198`); el tool ya implementado usa `Oban.Job` + `Application.spec` | El doc describe una fuente inexistente; el tool real es la referencia |
| 10 | `tokengate_health__status` devuelve "MCP habilitado, modo" | El tool implementado no los devuelve y `MCP.Settings` no existe (`lib/tokengate/mcp/settings.ex` ausente) | Falta el contexto de gobierno F1 |
| 11 | `tokengate_providers__get` → "credenciales (prefijo y estado)" | `provider_api_keys` no tiene prefijo (`provider_api_key.ex:57-65`) | Dato imposible hoy |
| 12 | `tokengate_apikeys__list` → "con último uso" | `api_keys` no tiene `last_used_at` (0 ocurrencias de `last_used` en `lib/`) | Columna imposible sin lector nuevo |
| 13 | `tokengate_subjects__list` → "gasto del período" | Los budgets son **mes UTC** (`Credits`/`Budgets`); `list_member_budgets/1` solo cambia la ventana diaria, no un período arbitrario | `period` en ese tool es decorativo |
| 14 | `tokengate_topups__list` → "top-ups del período con saldo y consumo" | El consumo se mide desde `inserted_at` del top-up (`topups.ex:157`), no por ventana | Hay que definir semántica |
| 15 | `tokengate_analytics__cost_coverage`/`tokengate_maintenance__status` insinúan % por proveedor/modelo | `cost_coverage/1` devuelve conteos por cubo (`billable`/`zero_cost`/`unpriced`), sin dimensión de proveedor | El % por dimensión lo calcula el tool o un lector nuevo |
| 16 | `tokengate_health__providers` → `CredentialHealth` | Sin lector de conjunto (`degraded?/1` por id) | Lector nuevo |
| 17 | Doc de `Accounts.admin_update_user/2` ("name, global_role, status") | `admin_update_changeset/2` castea también `@spend_fields` (`user.ex:69`, `:106-108`) | Trampa para quien implemente `tokengate_subjects__set_limit` leyendo solo el `@doc` |

---

## 9. Notas de implementación (para quien escriba los tools)

1. `period` se resuelve **siempre** antes de tocar un lector:
   `Tokengate.Periods.period_bounds/3` (`periods.ex:99`, devuelve `%{from, to, ...}`) y
   `previous_period_bounds/3` (`:191`). `custom` exige `from`/`to`. "Hoy" es día UTC.
2. Los lectores que agregan sobre `request_logs` **exigen ventana**: `Logs.ensure_window!/2`
   (`logs.ex:591`) revienta en dev/test (`:strict_stats_windows`) y clampa a la retención en
   producción. Un tool sin `from` devolvería "lo que sobrevivió a la retención" como si fuera
   el total.
3. `Decimal` → string; fechas ISO-8601 UTC (decisión §9.3 del doc). `error_rate`/`*_pct` ya
   vienen en 0-100.
4. Toda escritura: `Auditing.log/6` (`auditing.ex:56`) con `origin: "mcp"`,
   `actor_email: "mcp:<key name>"`, IP y `changes`. `origin` existe en el esquema
   (`audit_log.ex:39`, default `"web"`).
5. Los destructivos idempotentes y largos (`backfill/3`, `purge/1`) van en `Task`/Oban: el
   request MCP no debe quedarse esperando minutos.
