defmodule Tokengate.Logs.WriteWorker do
  @moduledoc """
  Oban worker that persists request logs off the hot path.

  The proxy hot path never touches Postgres synchronously: log entries are
  enqueued here (queue `:logs`) and written to the partitioned
  `request_logs` table asynchronously. After a successful insert the entry
  is dispatched to the organization's observability destinations via
  `Tokengate.Observability.WebhookWorker.dispatch/1`.

  `provider_cost_usd` arrives as a JSON string — the RequestLog changeset
  casts it back. Request logs NEVER contain prompt/completion content.
  """

  use Oban.Worker, queue: :logs, max_attempts: 5

  require Logger

  import Ecto.Query, warn: false

  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Observability.WebhookWorker
  alias Tokengate.Repo

  @pubsub Tokengate.PubSub
  @logs_topic "logs:new"

  @doc """
  Enqueues `job` on the `:logs` queue, falling back to a direct insert when
  the enqueue itself fails.

  `Oban.insert/1` is a plain INSERT in the caller process (Basic engine), so a
  saturated pool or a downed DB makes it return `{:error, _}` — and the job,
  with it the durable row, the webhook fan-out and the feed event, used to
  vanish behind a log line. The client already got its answer, so the response
  must not change; but the row IS the accounting record: losing it leaves the
  realtime collector counting a request that no spend/budget report can see.

  Fallback contract (no in-process retry):

    * the row is inserted synchronously via `Logs.log_request/1` with the SAME
      args — same subject, cost, tokens, `inserted_at` partition — so the
      accounting row survives;
    * the fan-out (webhooks + `logs:new` broadcast) is NOT re-run inline: that
      is Oban's job and coupling the response tail to a second delivery path
      would be a redesign. The row survives; that event is not broadcast;
    * the budget settlement already happened in the caller's `after`, so the
      fallback never re-prices the request: no phantom cost is created.

  `insert_fun` lets tests force the failure branch; production always uses
  `Oban.insert/1`.

  ## Where the insert runs (F52, revised 2026-12-08)

  **The per-request `Oban.insert/1` is gone.** This module used to enqueue one
  Oban job from the request process and let that job do the durable INSERT;
  the reasoning at the time was that Oban's Basic engine makes `insert/1` a
  single INSERT on a pool the request already holds, so a buffer would only
  add a hop. Measurement proved the cost was not the hop but the round trips:
  `begin` + `INSERT` + `pg_notify` + `commit` inside a process that still owns
  its keep-alive connection, ~4 queries per request, which at ~5k req/s against
  a pool of 10 turned into 2.3 ms of pool wait per query and 9.5 ms per
  request — paid by the client as p50 latency.

  So `enqueue/3` now stages the row in `Tokengate.Logs.WriteBuffer`, which
  writes the whole batch with one `insert_all` and one fan-out pass. What this
  module still owns:

    * the **args → attrs** mapping (`attrs_from_args/1`) — the single source of
      truth for what a `request_logs` row carries, shared by the buffer, this
      worker and the synchronous fallback;
    * `perform/1`, which stays as the execution path for jobs enqueued before
      the buffer existed (and for tests that drive it directly);
    * the **last-resort synchronous insert** (`fallback_insert/2`) used when the
      buffer reports a failed write.

  Durability moved from "one Oban row per request" to "the batch is retried,
  then written row by row": the staged window (`flush_ms`, 200 ms) is what the
  throughput is bought with, and it is documented in `WriteBuffer`.
  """
  @spec enqueue(
          Ecto.Changeset.t() | Oban.Job.t(),
          map(),
          (Ecto.Changeset.t() | Oban.Job.t() -> {:ok, Oban.Job.t()} | :ok | {:error, term()})
        ) :: :ok | :error
  def enqueue(job, context, insert_fun \\ nil) do
    insert_fun = insert_fun || (&default_insert(&1, context))

    case insert_fun.(job) do
      {:ok, _job} ->
        :ok

      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "durable request log enqueue failed: #{inspect(reason)} " <> context_fields(context)
        )

        fallback_insert(job_args(job), context)
    end
  end

  # The production path: hand the args to the batched writer. In buffered mode
  # this is one `:ets.insert` in the caller's process; with `flush_ms: 0`
  # (tests) it writes right here, in the caller's process.
  defp default_insert(job, context), do: Tokengate.Logs.WriteBuffer.push(job_args(job), context)

  # `WriteWorker.new/1` returns a changeset (that is what `Oban.insert/1`
  # takes), while a performed/queued job is a struct — the fallback must read
  # the same attrs from either shape.
  defp job_args(%Oban.Job{args: args}), do: args

  defp job_args(%Ecto.Changeset{} = changeset),
    do: Ecto.Changeset.get_field(changeset, :args) || %{}

  # Last-resort direct insert. Reuses the job args through `attrs_from_args/1`,
  # so the row is identical to the one the worker would have written (minus
  # `oban_job_id`, which only the enqueued job knows). Never raises: the proxy
  # tail must stay silent.
  defp fallback_insert(args, context) do
    case Logs.log_request(attrs_from_args(args)) do
      {:ok, log} ->
        Logger.warning(
          "durable request log persisted by fallback insert: id=#{log.id} " <>
            context_fields(context)
        )

        :ok

      {:error, changeset} ->
        Logger.error(
          "durable request log fallback insert failed: #{inspect(changeset.errors)} " <>
            context_fields(context)
        )

        :error
    end
  rescue
    error ->
      Logger.error(
        "durable request log fallback insert raised: #{Exception.message(error)} " <>
          context_fields(context)
      )

      :error
  end

  @doc false
  def context_fields(context) do
    "model_id=#{inspect(context[:model_id])} " <>
      "provider_id=#{inspect(context[:provider_id])} " <>
      "status=#{inspect(context[:status])} " <>
      "error_reason=#{inspect(context[:error_reason])}"
  end

  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: args}) do
    # Idempotencia — dos garantías SEPARADAS (auditoría Alto 2):
    #
    #   1. **INSERT**: el par único (oban_job_id, inserted_at) y el
    #      `on_conflict: :nothing` de `Logs.log_request/1` hacen que un
    #      reintento nunca duplique la fila. Se mantiene intacto.
    #
    #   2. **Fan-out** (dispatch de webhooks + broadcast `{:new_log, _}`): NO
    #      se salta en el reintento. Antes había un atajo
    #      `if request_log_seen?(...) -> :ok` que asumía "si la fila existe, el
    #      primer intento ya entregó todo": falso cuando el proceso murió en el
    #      HUECO entre el insert y el dispatch (o cuando `Oban.insert` del
    #      webhook falló). Esa fila quedaba persistida y el webhook se perdía
    #      para siempre, porque el reintento se iba por el atajo.
    #
    # Por eso el reintento vuelve a correr el insert (no-op), el dispatch y el
    # broadcast. El dispatch es idempotente por (destination_id, request_log_id)
    # vía `unique` de Oban en `WebhookWorker`; el broadcast puede repetirse una
    # vez en esa ventana de crash y es inocuo: `stream_insert/4` está llaveado
    # por el id del log, así que reinsertar la misma fila actualiza el item en
    # el feed en vez de duplicarlo.
    insert_and_deliver(job_id, args)
  end

  defp insert_and_deliver(job_id, args) do
    attrs = args |> attrs_from_args() |> Map.put(:oban_job_id, job_id)

    case Logs.log_request(attrs) do
      {:ok, request_log} ->
        request_log = reload_for_delivery(request_log, job_id)

        case WebhookWorker.dispatch(request_log) do
          {:ok, _count} ->
            broadcast_new_log(request_log)
            :ok

          # `Oban.insert` puede fallar (pool saturado, conexión caída). Antes
          # era `Oban.insert!`/se ignoraba: la excepción mataba el job DESPUÉS
          # del insert y el atajo `request_log_seen?` del reintento se comía el
          # fan-out, así que el webhook no se entregaba nunca. Devolver
          # `{:error, _}` deja que Oban reintente: el insert es no-op y el
          # dispatch se reintenta (idempotente por destino+log).
          {:error, reason} ->
            {:error, "webhook dispatch failed: #{inspect(reason)}"}
        end

      {:error, changeset} ->
        {:error, "request log insert failed: #{inspect(changeset.errors)}"}
    end
  end

  # The attrs a `request_logs` row carries, built once and shared by the
  # buffered writer, the worker path and the enqueue fallback: all three must
  # write the SAME row (same subject, cost, tokens and partition timestamp).
  # The atom keys matter — `Logs.log_request/1` merges an atom `:inserted_at`,
  # so a string-keyed map would raise `Ecto.CastError` (mixed keys).
  @doc false
  def attrs_from_args(args) do
    %{
      # The proxy pre-generates the log id (S4/Shadow): the Shadow evaluator is
      # dispatched with `{request_log_id, request_inserted_at}` right after the
      # response, so the row it will point at has to be knowable before this
      # worker runs. `nil` keeps the schema autogeneration for every other row;
      # a non-UUID string is refused here so a malformed `id` can never blow up
      # the INSERT of an otherwise valid accounting row.
      id: uuid_or_nil(args["id"]),
      group_member_id: args["group_member_id"],
      # El sujeto del gasto viaja en la fila: sin la columna, agregar por
      # usuario exigía un `join` a `group_members` que el servicio no paga.
      user_id: args["user_id"],
      service_id: args["service_id"],
      subject_type: args["subject_type"] || "user",
      provider_id: args["provider_id"],
      model_provider_id: args["model_provider_id"],
      provider_model_id: args["provider_model_id"],
      model_id: args["model_id"],
      model_requested: args["model_requested"],
      model_responded: args["model_responded"],
      agent_type: args["agent_type"] || "unknown",
      status_code: args["status_code"],
      provider_status_code: args["provider_status_code"],
      error_reason: args["error_reason"],
      error_message: args["error_message"],
      prompt_tokens: args["prompt_tokens"] || 0,
      completion_tokens: args["completion_tokens"] || 0,
      cache_read_tokens: args["cache_read_tokens"] || 0,
      cache_creation_tokens: args["cache_creation_tokens"] || 0,
      provider_cost_usd: args["provider_cost_usd"],
      # La procedencia del costo viaja en los args del job (JSON) y el fallback
      # síncrono lee el MISMO mapa: si falta aquí, se descarta en silencio
      # antes del changeset y la fila nace sin su `$0` explicado.
      cost_source: args["cost_source"],
      # Qué se debitó: el top-up (nuevo modelo) y, en filas viejas, la
      # suscripción (evidencia histórica). El proxy los pone en los args.
      credit_topup_id: args["credit_topup_id"],
      credit_subscription_id: args["credit_subscription_id"],
      latency_ms: args["latency_ms"],
      ttft_ms: args["ttft_ms"],
      streaming: args["streaming"] || false,
      # Durable marker for a gateway-local cache hit (nothing reached an
      # upstream): set ONLY by the cache-hit log paths.
      cache_hit: args["cache_hit"] || false,
      request_type: args["request_type"] || "chat",
      think: args["think"] || false,
      effort: args["effort"],
      # What the winning attempt sent to the wire (nil = no effort on the wire).
      effort_applied: args["effort_applied"],
      api_key_prefix: args["api_key_prefix"],
      api_key_id: args["api_key_id"],
      # Nombre de la key del cliente al momento de la request: viaja en el
      # payload de `logs:new` para que el feed en vivo lo pinte sin una query.
      api_key_label: args["api_key_label"],
      session_id: args["session_id"],
      credential_name: args["credential_name"],
      credential_id: args["credential_id"],
      client_agent: args["client_agent"],
      provider_key_prefix: args["provider_key_prefix"],
      # SmartRouter telemetry (S3). Same keys on the Oban path and the
      # synchronous fallback: both read THIS function, so an async write and a
      # failed-enqueue insert persist identical router metadata.
      routed_via_router: args["routed_via_router"] || false,
      model_resolved: args["model_resolved"],
      # Which configuration VERSION decided (the serving Default or a promoted
      # one): the audit trail the version comparison reads back.
      router_config_id: args["router_config_id"],
      router_use_case_id: args["router_use_case_id"],
      router_use_case_key: args["router_use_case_key"],
      router_use_case_model_id: args["router_use_case_model_id"],
      router_effort_tier: args["router_effort_tier"],
      router_decision_source: args["router_decision_source"],
      router_decision_ms: args["router_decision_ms"],
      router_decision_cost_usd: args["router_decision_cost_usd"],
      router_baseline_model_id: args["router_baseline_model_id"],
      router_baseline_cost_usd: args["router_baseline_cost_usd"],
      router_direct_access: args["router_direct_access"],
      prompt_tokens_saved_est: args["prompt_tokens_saved_est"],
      inserted_at: parse_inserted_at(args["inserted_at"])
    }
  end

  # One query for every association the delivery path reads. `Repo.preload/2`
  # after the insert issued up to four extra round-trips per job; the joins
  # fetch the same data in a single statement (Ecto still builds one struct per
  # row, not one per join row).
  #
  # The preloads are ALL live on consumers — none is dead weight:
  #   * `provider`  → `Stats.provider_logo/1` on the "En vivo" feed (`logo_url`)
  #   * `service`   → `feed_who/1` for service-subject logs (`svc · <name>`)
  #   * `group_member.user.email` → `feed_who/1` identity column
  #   * `group_member.group` → Monitoring's scope filter (`group.id`)
  #   * `group_member.user/group` → `OtlpBuilder.build_identity/1`
  #     (`"<group.name> - <user.email>"`)
  #
  # `inserted_at` is a partition key: pinning it prunes the lookup to the day
  # the row was just written instead of probing every partition.
  #
  # `job_id` is the FALLBACK key: `Logs.log_request/1` inserts with
  # `on_conflict: :nothing`, and Ecto still returns `{:ok, struct}` with the
  # NEWLY generated primary key — a PHANTOM id when the row already existed.
  # Reloading by that id misses, and the old code then broadcast/dispatched a
  # log id that is nowhere in the table (the webhook receiver got a span for a
  # nonexistent request, and the retried fan-out never deduped because the
  # phantom id is fresh on every attempt). The unique key the worker actually
  # knows is (oban_job_id, inserted_at), so that is where the reload lands.
  defp reload_for_delivery(%RequestLog{id: id, inserted_at: inserted_at} = log, job_id) do
    inserted_at = DateTime.truncate(inserted_at, :second)

    with nil <- delivery_query() |> where(^by_id(id, inserted_at)) |> Repo.one(),
         nil <- delivery_query() |> where(^by_job(job_id, inserted_at)) |> Repo.one() do
      bare_for_broadcast(log)
    end
  end

  defp by_id(id, inserted_at), do: dynamic([rl], rl.id == ^id and rl.inserted_at == ^inserted_at)

  defp by_job(job_id, inserted_at) when is_integer(job_id),
    do: dynamic([rl], rl.oban_job_id == ^job_id and rl.inserted_at == ^inserted_at)

  defp by_job(_job_id, _inserted_at), do: dynamic(false)

  # `ON CONFLICT DO NOTHING` (a duplicate (oban_job_id, inserted_at) pair)
  # leaves no row to reload. Broadcast the bare struct with the association
  # fields explicitly nil — the same shape the old `Repo.preload/2` produced —
  # so consumers' `log.provider` style reads never see a
  # `%Ecto.Association.NotLoaded{}`.
  defp bare_for_broadcast(log), do: %{log | provider: nil, service: nil, group_member: nil}

  defp delivery_query do
    from(rl in RequestLog,
      left_join: p in assoc(rl, :provider),
      left_join: s in assoc(rl, :service),
      left_join: gm in assoc(rl, :group_member),
      left_join: u in assoc(gm, :user),
      left_join: g in assoc(gm, :group),
      # El nombre de la key viaja en el mismo statement: el feed en vivo pinta
      # junto al sujeto quién consume, y así el payload no arrastra una query
      # extra ni depende de lo que traía el job.
      left_join: ak in assoc(rl, :api_key),
      select_merge: %{api_key_label: ak.label},
      preload: [provider: p, service: s, group_member: {gm, user: u, group: g}]
    )
  end

  defp parse_inserted_at(nil), do: nil

  defp parse_inserted_at(iso_string) when is_binary(iso_string) do
    case DateTime.from_iso8601(iso_string) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  # A pre-generated primary key only travels when it really is a UUID: the
  # column is `uuid`, so `"abc"` would make the whole INSERT fail (and the
  # accounting row with it) just to save one autogeneration.
  defp uuid_or_nil(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid_or_nil(_value), do: nil

  # One message per request on `logs:new`, carrying only what the feeds READ.
  #
  # The broadcast used to serialize the five preloaded structs — provider,
  # service, member, its user and its group, each one dragging its own
  # `NotLoaded` associations — for every subscriber. The feeds only pattern
  # match on the association FIELDS (`provider.name`, `service.name`,
  # `group_member.user.email`, `group_member.group.{id,name}`), so the event
  # now ships the log struct plus those three shapes. The webhook fan-out
  # still runs on the FULL reloaded struct: it needs the real associations.
  defp broadcast_new_log(log) do
    Phoenix.PubSub.broadcast(@pubsub, @logs_topic, {:new_log, feed_payload(log)})
  end

  @doc false
  # The feed shape for a row written by `Tokengate.Logs.WriteBuffer`: the same
  # `feed_payload/1` shape, but built from maps the buffer resolved with one
  # query per association kind for the whole BATCH instead of a per-row reload.
  #
  # `identity` is `%{provider: %{id => shape}, service: ..., member: ...,
  # api_key: %{id => label}}`; a missing entry stays `nil`, exactly like a row
  # whose association does not exist.
  def with_feed_shapes(%RequestLog{} = log, identity) do
    %{
      log
      | provider: Map.get(identity.provider, log.provider_id),
        service: Map.get(identity.service, log.service_id),
        group_member: Map.get(identity.member, log.group_member_id),
        api_key_label: log.api_key_label || Map.get(identity.api_key, log.api_key_id)
    }
  end

  defp feed_payload(%RequestLog{} = log) do
    %{
      log
      | provider: name_shape(log.provider),
        service: name_shape(log.service),
        group_member: member_shape(log.group_member)
    }
  end

  defp name_shape(%{name: name} = source) do
    %{name: name, logo_url: Map.get(source, :logo_url)}
  end

  defp name_shape(_), do: nil

  defp member_shape(%{user: %{email: email}} = member) do
    group =
      case Map.get(member, :group) do
        %{name: name} = source -> %{name: name, id: Map.get(source, :id)}
        _ -> nil
      end

    %{user: %{email: email}, group: group}
  end

  defp member_shape(_), do: nil
end
