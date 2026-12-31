defmodule Tokengate.Limits.TokenBudget do
  @moduledoc """
  Contador ETS del consumo **diario** de una oferta upstream (`provider_models`).

  El tope es de la OFERTA, no de la ruta ni de la key: N rutas (global,
  exclusiva de perfil, exclusiva de servicio, del ruteador) y N keys montan la
  misma fila, y todas suman al mismo contador. Esa fila es la que se ata al
  upstream y la que quema tokens, así que el número que topa es uno solo.

  ## Unidades

  El tope se configura en UNA unidad por oferta:

    * `:tokens` — `prompt_tokens + cache_creation_tokens + completion_tokens`.
      `prompt_tokens` YA incluye los cacheados (ver
      `Tokengate.Proxy.UsageNormalizer`), así que sumar
      `cache_read_tokens` encima contaría doble.
    * `:usd` — `provider_cost_usd` (el dinero que de verdad se pagó).

  ## El día

  El día es UTC. El contador guarda el sello del día en que se llenó
  (`Date.utc_today/0`): si el sello ya no es hoy, se re-siembra desde
  `request_logs`. No hay worker de reseteo y **no se escribe `enabled` en la
  base** al llegar al tope — el "apagado" es el sello, así que a medianoche la
  oferta vuelve a servir sola, sin carrera entre réplicas ni estado que
  deshacer.

  ## Reserva y settle

  Mismo contrato que `Tokengate.Budgets.Manager`: la request **reserva** antes
  de salir al wire y **liquida** con el consumo real al cerrar. Reservar no es
  adorno: sin el hold, N requests concurrentes leen el mismo contador, todas
  pasan y el tope se rebasa por N × tamaño de request. El bump es
  `:ets.update_counter/4`, atómico, sin lock.

  `settle/2` y `release/1` sólo tocan el contador si sigue VIVO y en SU día:
  un settle tardío que cae después de la medianoche no ensucia el contador del
  día nuevo.

  ## Fail-open

  La tabla ETS es un acelerador, no la verdad (la verdad es `request_logs`).
  Si la tabla no existe — nodo arrancando, hot upgrade, tabla dropeada — el
  contador **deja pasar** y la siguiente lectura re-crea la tabla y siembra
  desde la base. Un guard de presupuesto nunca puede producir un 500.

  ## Tabla

  `:tokengate_token_budgets` — un `:set` público con objetos planos:

      {{provider_model_id, unit}, consumed_micro, day_stamp}

  `consumed_micro` es un entero: tokens tal cual, dólares en micro-USD. La
  posición importa: `:ets.update_counter/4` bumpea la 2.
  """

  use GenServer

  alias Tokengate.Repo

  @table :tokengate_token_budgets
  @micro 1_000_000
  @units [:tokens, :usd]
  # Cold-start single-flight timeout for follower callers waiting on a leader.
  @seed_call_timeout_ms 15_000
  @seed_max_retries 3

  @type unit :: :tokens | :usd
  @type limit :: :none | %{unit: unit(), amount: integer() | Decimal.t()}

  @type hold ::
          %{kind: :none}
          | %{key: {binary(), unit()}, unit: unit(), micro: non_neg_integer(), period: Date.t()}

  # ---------------------------------------------------------------------------
  # Public API — enforcement
  # ---------------------------------------------------------------------------

  @doc """
  Reserves `requested` (in the limit's own unit) against the offer's daily
  counter.

  `limit` is what `Tokengate.Providers.ProviderLimits.daily_limit/1` returns:
  `:none` (no cap, nothing is held and nothing is read), a token cap or a
  dollar cap. A cap of `0` is ZERO — it rejects instead of meaning unlimited.

  Returns `{:ok, hold}` to hand to `settle/2` / `release/1`, or
  `{:error, :exhausted}` when the counter was already at or over the cap.
  """
  @spec reserve(binary() | nil, limit(), number() | Decimal.t() | nil) ::
          {:ok, hold()} | {:error, :exhausted}
  def reserve(_provider_model_id, :none, _requested), do: {:ok, %{kind: :none}}

  def reserve(nil, _limit, _requested), do: {:ok, %{kind: :none}}

  def reserve(provider_model_id, %{unit: unit, amount: limit_amount} = limit, requested)
      when unit in @units do
    ensure_loaded(provider_model_id, unit, Map.get(limit, :since))

    limit_micro = to_micro(unit, limit_amount)
    requested_micro = to_micro(unit, requested)

    if limit_micro <= 0 do
      {:error, :exhausted}
    else
      new = bump(provider_model_id, unit, requested_micro)

      # Gate atómico: "new − requested" es el valor ANTES de este bump, así que
      # un contador que ya estaba en/sobre el techo rechaza sin ventana de
      # carrera. Un pedido mayor al remanente sí pasa (es un hold: el settle lo
      # corrige) pero deja seco al siguiente concurrente.
      if new - requested_micro >= limit_micro do
        bump(provider_model_id, unit, -requested_micro)
        {:error, :exhausted}
      else
        {:ok,
         %{
           key: key(provider_model_id, unit),
           unit: unit,
           micro: requested_micro,
           period: today()
         }}
      end
    end
  end

  @doc """
  Swaps a hold for the real consumption of the request.

  The counter moves from the held amount to `actual` (same unit). Nothing
  happens when the hold carried no cap (`:none`) or when the counter was
  already evicted by the rollover: the surviving counter, re-seeded from
  `request_logs`, is the truth.
  """
  @spec settle(hold(), number() | Decimal.t() | nil) :: :ok
  def settle(%{kind: :none}, _actual), do: :ok

  def settle(%{key: {provider_model_id, unit}, micro: held, period: period}, actual) do
    if live?(provider_model_id, unit, period) do
      bump(provider_model_id, unit, to_micro(unit, actual) - held)
    end

    :ok
  end

  @doc """
  Releases a hold without recording consumption (the request never produced a
  real usage: provider failure, exception, gate refusal downstream).

  Exactly one of `settle/2` or `release/1` must be called per hold.
  """
  @spec release(hold()) :: :ok
  def release(%{kind: :none}), do: :ok

  def release(%{key: {provider_model_id, unit}, micro: held, period: period}) do
    if live?(provider_model_id, unit, period) do
      bump(provider_model_id, unit, -held)
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # Public API — reads (display and gates)
  # ---------------------------------------------------------------------------

  @doc """
  Consumption of the offer today, in its own unit: tokens as an integer,
  dollars as a `Decimal`.
  """
  @spec used_today(binary(), unit(), DateTime.t() | nil) :: non_neg_integer() | Decimal.t()
  def used_today(provider_model_id, unit, since \\ nil) when unit in @units do
    ensure_loaded(provider_model_id, unit, since)
    from_micro(unit, read(provider_model_id, unit))
  end

  @doc """
  The offer's daily budget as the operator screen needs it:

      %{unit: :tokens | :usd, limit: number, used: number, remaining: number,
        exhausted?: boolean, resets_in: seconds}

  `:none` (no cap) answers a map with `unit: nil` and `limit: nil`, so the UI
  has one shape to render.
  """
  @spec status(binary(), limit()) :: map()
  def status(_provider_model_id, :none), do: uncapped_status()

  def status(provider_model_id, %{unit: unit, amount: limit} = daily_limit) do
    used = used_today(provider_model_id, unit, Map.get(daily_limit, :since))
    limit_micro = to_micro(unit, limit)
    used_micro = to_micro(unit, used)

    %{
      unit: unit,
      limit: limit,
      used: used,
      remaining: from_micro(unit, max(limit_micro - used_micro, 0)),
      exhausted?: used_micro >= limit_micro,
      resets_in: resets_in()
    }
  end

  defp uncapped_status do
    %{
      unit: nil,
      limit: nil,
      used: nil,
      remaining: nil,
      exhausted?: false,
      resets_in: resets_in()
    }
  end

  @doc """
  Seconds until the counter reopens: the next 00:00 UTC.
  """
  @spec resets_in(DateTime.t()) :: non_neg_integer()
  def resets_in(now \\ DateTime.utc_now()) do
    tomorrow = DateTime.new!(Date.add(DateTime.to_date(now), 1), ~T[00:00:00])
    max(DateTime.diff(tomorrow, now, :second), 0)
  end

  @doc """
  Vuelve a sembrar el contador desde la base.

  Público porque la reparación de drift (un proceso muerto entre el hold y el
  settle deja un hold fantasma) y las pruebas necesitan releer la verdad durable.
  La lectura a la base ocurre en el proceso LLAMADOR, no en el GenServer.

  Con `force: true` la siembra pisa lo que haya en ETS aunque el sello y el
  arranque coincidan: es lo que necesita un reinicio manual del contador, donde
  el `since` nuevo puede caer en el mismo segundo que el viejo y el
  anti-clobber lo tomaría por una lectura vieja.
  """
  @spec reseed(binary(), unit(), DateTime.t() | nil, keyword()) :: :ok
  def reseed(provider_model_id, unit, since \\ nil, opts \\ []) when unit in @units do
    seed(
      key(provider_model_id, unit),
      provider_model_id,
      unit,
      today(),
      since,
      Keyword.get(opts, :force, false)
    )
  end

  @doc """
  Consumption of the offer today, read from `request_logs` and returned in
  micro units (tokens as-is, dollars in micro-USD). Used by `reseed/2` and by
  the tests that pin the SQL.
  """
  @spec load_from_db(binary(), unit(), DateTime.t() | nil) :: non_neg_integer()
  def load_from_db(provider_model_id, unit, since \\ nil) when unit in @units do
    # El parámetro se manda como uuid DUMPEADO (16 bytes): Postgrex mira el tipo
    # de la columna, y con un string le pasa la representación de texto y
    # explota en el encode. Un id que no es uuid no tiene contador posible.
    with {:ok, dumped_id} <- Ecto.UUID.dump(provider_model_id) do
      %{rows: [[value]]} =
        Repo.query!(
          "SELECT COALESCE(SUM(#{measure_sql(unit)}), 0) " <>
            "FROM request_logs WHERE provider_model_id = $1 AND inserted_at >= $2::timestamptz",
          [dumped_id, count_floor(since)]
        )

      to_micro(unit, value)
    else
      _not_a_uuid -> 0
    end
  end

  # Desde dónde se cuenta: el inicio del día UTC, o el momento en que el tope se
  # guardó si es posterior. Un `since` anterior a la medianoche no puede correr
  # la ventana hacia atrás (el día se resetea a las 00:00 UTC igual).
  defp count_floor(nil), do: utc_day_start()

  defp count_floor(%DateTime{} = since) do
    if DateTime.compare(since, utc_day_start()) == :gt, do: since, else: utc_day_start()
  end

  defp count_floor(_other), do: utc_day_start()

  # ---------------------------------------------------------------------------
  # Internals
  # ---------------------------------------------------------------------------

  defp measure_sql(:tokens), do: "prompt_tokens + cache_creation_tokens + completion_tokens"
  defp measure_sql(:usd), do: "provider_cost_usd"

  defp key(provider_model_id, unit), do: {provider_model_id, unit}

  defp today, do: Date.utc_today()

  defp utc_day_start, do: DateTime.new!(today(), ~T[00:00:00])

  # Reads the counter, seeding it when it is absent, when its stamp is not today
  # (rollover) or when the offer's cap was re-stamped (`since` changed: a new
  # cap starts counting from its own moment, not from the day's). `:missing_table`
  # is fail-open: there is nothing to count against, so the offer keeps serving
  # while the table comes back.
  defp ensure_loaded(provider_model_id, unit, since) do
    stamp = today()
    table_key = key(provider_model_id, unit)

    case lookup(table_key) do
      :missing_table ->
        ensure_table()
        :ok

      {_consumed, ^stamp, stored_since} when stored_since == since ->
        :ok

      _absent_or_stale ->
        seed_single_flight(table_key, provider_model_id, unit, stamp, since, @seed_max_retries)
    end
  end

  # Single-flight coordinated by this module's GenServer (which never runs SQL):
  # the first caller runs the aggregate in its OWN process; followers block in
  # `GenServer.call` until the seeded value is already written to ETS. The
  # leader process is monitored, so even a `:kill` wakes followers to retry.
  # A follower never proceeds against an unseeded counter.
  defp seed_single_flight(table_key, provider_model_id, unit, stamp, since, 0),
    do: seed(table_key, provider_model_id, unit, stamp, since)

  defp seed_single_flight(table_key, provider_model_id, unit, stamp, since, retries_left) do
    case lookup(table_key) do
      {_consumed, ^stamp, ^since} ->
        :ok

      _ ->
        case join_seed_call(table_key) do
          :run_seed ->
            run_as_seed_leader(table_key, provider_model_id, unit, stamp, since)

          :run_local_seed ->
            seed(table_key, provider_model_id, unit, stamp, since)

          :ok ->
            # Happens-after: leader wrote the ETS entry before the GenServer replied.
            case lookup(table_key) do
              {_consumed, ^stamp, ^since} ->
                :ok

              _other ->
                seed_single_flight(
                  table_key,
                  provider_model_id,
                  unit,
                  stamp,
                  since,
                  retries_left - 1
                )
            end

          :retry ->
            seed_single_flight(table_key, provider_model_id, unit, stamp, since, retries_left - 1)
        end
    end
  end

  defp join_seed_call(table_key) do
    GenServer.call(__MODULE__, {:join_seed, table_key}, @seed_call_timeout_ms)
  catch
    :exit, _reason -> :run_local_seed
  end

  defp run_as_seed_leader(table_key, provider_model_id, unit, stamp, since) do
    try do
      seed(table_key, provider_model_id, unit, stamp, since)
      _ = GenServer.call(__MODULE__, {:seed_finished, table_key, :ok}, @seed_call_timeout_ms)
      :ok
    catch
      kind, reason ->
        stack = __STACKTRACE__

        _ =
          try do
            GenServer.call(__MODULE__, {:seed_finished, table_key, :error}, 5_000)
          catch
            :exit, _ -> :ok
          end

        :erlang.raise(kind, reason, stack)
    end
  end

  defp lookup(key) do
    case :ets.lookup(@table, key) do
      [] -> :absent
      [{^key, consumed, stamp, since}] -> {consumed, stamp, since}
      # Objeto de 3-tuplas de una versión anterior del nodo (hot upgrade): se
      # trata como ausente y la siembra lo reescribe con la forma nueva.
      [{^key, _consumed, _stamp}] -> :absent
    end
  rescue
    ArgumentError -> :missing_table
  end

  defp read(provider_model_id, unit) do
    :ets.lookup_element(@table, key(provider_model_id, unit), 2, 0)
  rescue
    ArgumentError -> 0
  end

  # Atomic bump. The two-tuple form is deliberate: the four-tuple form
  # `{pos, incr, threshold, setvalue}` inserts the DEFAULT object and returns it
  # WITHOUT applying the increment when the key is missing (measured), which
  # would silently swallow the first hold of every offer. So the floor is
  # applied as a second bump instead, and only in the rare negative case a
  # duplicate release can produce.
  defp bump(provider_model_id, unit, inc) when is_integer(inc) do
    key = key(provider_model_id, unit)
    default = {key, 0, today(), nil}

    case :ets.update_counter(@table, key, {2, inc}, default) do
      negative when negative < 0 ->
        _ = :ets.update_counter(@table, key, {2, -negative})
        0

      new ->
        new
    end
  rescue
    ArgumentError -> 0
  end

  defp live?(provider_model_id, unit, period) do
    :ets.lookup_element(@table, key(provider_model_id, unit), 3, :missing) == period
  rescue
    ArgumentError -> false
  end

  defp seed(key, provider_model_id, unit, stamp, since, force \\ false) do
    micro = load_from_db(provider_model_id, unit, since)
    GenServer.call(__MODULE__, {:seed, key, micro, stamp, since, force})
  end

  defp to_micro(:tokens, amount) when is_integer(amount), do: amount
  defp to_micro(:tokens, nil), do: 0

  defp to_micro(:tokens, %Decimal{} = amount),
    do: amount |> Decimal.round(0) |> Decimal.to_integer()

  defp to_micro(:usd, %Decimal{} = amount),
    do: amount |> Decimal.mult(@micro) |> Decimal.round(0) |> Decimal.to_integer()

  defp to_micro(:usd, amount) when is_integer(amount), do: amount * @micro
  defp to_micro(:usd, amount) when is_float(amount), do: round(amount * @micro)
  defp to_micro(:usd, nil), do: 0
  defp to_micro(_unit, _amount), do: 0

  defp from_micro(:tokens, micro), do: micro
  defp from_micro(:usd, micro), do: Decimal.div(Decimal.new(micro), @micro)

  # ---------------------------------------------------------------------------
  # GenServer — table owner + guarded seed
  # ---------------------------------------------------------------------------

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    do_ensure_table()
    {:ok, %{loading: %{}}}
  end

  @impl true
  def handle_call({:seed, key, micro, stamp, since, force}, _from, state) do
    # Anti-clobber: escribir sólo si la clave falta (primera siembra), si su
    # sello es de otro día (re-siembra legítima del rollover) o si el tope se
    # re-estampó (otro `since` ⇒ otro arranque que contar). Un contador VIVO del
    # día en curso y del mismo arranque gana sobre la semilla perezosa — si no,
    # N procesos que ven la clave ausente borrarían con su lectura de DB el
    # consumo que otros ya bumpearon.
    write? =
      force or
        case :ets.lookup(@table, key) do
          [] ->
            true

          [{^key, _consumed, stored_stamp, stored_since}] ->
            stored_stamp != stamp or stored_since != since

          [{^key, _consumed, _stored_stamp}] ->
            true
        end

    if write?, do: :ets.insert(@table, {key, micro, stamp, since})

    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:ensure_table, _from, state) do
    do_ensure_table()
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:join_seed, key}, from, state) do
    loading = Map.get(state, :loading, %{})

    case Map.fetch(loading, key) do
      {:ok, {ref, waiters}} ->
        {:noreply, %{state | loading: Map.put(loading, key, {ref, [from | waiters]})}}

      :error ->
        {leader_pid, _} = from
        ref = Process.monitor(leader_pid)
        {:reply, :run_seed, %{state | loading: Map.put(loading, key, {ref, []})}}
    end
  end

  @impl true
  def handle_call({:seed_finished, key, outcome}, _from, state) do
    loading = Map.get(state, :loading, %{})

    case Map.pop(loading, key) do
      {{ref, waiters}, rest} ->
        Process.demonitor(ref, [:flush])
        reply = if outcome == :ok, do: :ok, else: :retry
        Enum.each(waiters, &GenServer.reply(&1, reply))
        {:reply, :ok, %{state | loading: rest}}

      {nil, rest} ->
        {:reply, :ok, %{state | loading: rest}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    loading = Map.get(state, :loading, %{})

    case Enum.find(loading, fn {_key, {stored_ref, _waiters}} -> stored_ref == ref end) do
      {key, {_ref, waiters}} ->
        Enum.each(waiters, &GenServer.reply(&1, :retry))
        {:noreply, %{state | loading: Map.delete(loading, key)}}

      nil ->
        {:noreply, state}
    end
  end

  # The table belongs to this GenServer: when it vanishes (an ETS delete, a hot
  # upgrade) only the owner can recreate it, so every caller asks here instead
  # of creating an unnamed table that would die with the request process.
  defp ensure_table, do: GenServer.call(__MODULE__, :ensure_table)

  defp do_ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :set,
        :public,
        :named_table,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    :ok
  end
end
