defmodule Tokengate.Routing.StickyTracker do
  @moduledoc """
  GenServer that owns a public named ETS table (`:tokengate_sticky_routes`)
  mapping `{api_key_hash, model_id}` to `{model_provider_id, inserted_at, ttl_ms}`.

  The same API key is kept sticky to the same provider so that prompt-cache
  affinity is preserved across requests.

  Entries expire after their per-entry `ttl_ms` (or `@default_ttl_ms`,
  15 minutes, when `ttl_ms` is nil). Reads check the TTL lazily and
  return `nil` for expired entries, deleting them on the fly. A periodic
  sweep runs every `@sweep_interval_ms` to purge expired entries in bulk.

  The ETS table is created in `init/1` with `read_concurrency: true`. Every
  operation — reads, writes and clears — runs directly against the public
  table in the caller's process (no GenServer round-trip); the GenServer only
  owns the table and runs the periodic expiry sweep.

  ## Public API

    * `start_link/1`
    * `get/2`          – direct ETS read (no server round-trip), with TTL.
    * `put/3`          – async cast to the GenServer (uses default TTL).
    * `put/4`          – async cast with explicit per-entry TTL (ms).
    * `clear/2`        – sync call removing a single key.
    * `clear_all_for_provider/1` – drops all stickies pointing at any of the
      given model_provider_ids (used when a provider goes down).
  """

  use GenServer

  @table :tokengate_sticky_routes
  # Default sticky window: 15 minutes — enough cache affinity for prompt
  # caching without pinning users to degraded providers for too long.
  # Overridable per-entry via `put/4`.
  @default_ttl_ms 15 * 60 * 1000
  @sweep_interval_ms 5 * 60 * 1000

  @doc """
  Default sticky TTL applied when an entry is put without an explicit TTL.
  """
  def default_ttl_ms, do: @default_ttl_ms

  ## Public API ------------------------------------------------------------

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the `model_provider_id` stuck for `{api_key_hash, model_id}`,
  or `nil` when no sticky entry exists, the entry has expired, or the
  tracker is not running.

  Reads directly from the public ETS table — no GenServer round-trip.
  Expired entries are deleted lazily on read. Honors the per-entry TTL.
  """
  @spec get(binary(), binary()) :: binary() | nil
  def get(api_key_hash, model_id) do
    try do
      :ets.lookup(@table, {api_key_hash, model_id})
    rescue
      ArgumentError -> nil
    else
      [{_, {model_provider_id, inserted_at, ttl_ms}}] ->
        if expired?(inserted_at, ttl_ms) do
          delete_entry({api_key_hash, model_id})
          nil
        else
          model_provider_id
        end

      # Legacy entries written before per-entry TTL was added. Treat them
      # as if they were written with the default TTL — keeps behavior
      # unchanged across deploys.
      [{_, {model_provider_id, inserted_at}}] ->
        if expired?(inserted_at, @default_ttl_ms) do
          delete_entry({api_key_hash, model_id})
          nil
        else
          model_provider_id
        end

      [] ->
        nil
    end
  end

  @doc """
  Sticks `{api_key_hash, model_id}` to `model_provider_id` using the
  default TTL (15 minutes).
  """
  @spec put(binary(), binary(), binary()) :: :ok
  def put(api_key_hash, model_id, model_provider_id) do
    put(api_key_hash, model_id, model_provider_id, nil)
  end

  @doc """
  Sticks `{api_key_hash, model_id}` to `model_provider_id` with an
  explicit per-entry TTL in milliseconds. When `ttl_ms` is nil, the
  default TTL (15 min) applies.
  """
  @spec put(binary(), binary(), binary(), non_neg_integer() | nil) :: :ok
  def put(api_key_hash, model_id, model_provider_id, ttl_ms)
      when is_binary(api_key_hash) and is_binary(model_id) and
             is_binary(model_provider_id) do
    :ets.insert(
      @table,
      {{api_key_hash, model_id},
       {model_provider_id, System.monotonic_time(:millisecond), ttl_ms || @default_ttl_ms}}
    )

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Removes the sticky entry for `{api_key_hash, model_id}`.
  """
  @spec clear(binary(), binary()) :: :ok
  def clear(api_key_hash, model_id) do
    delete_entry({api_key_hash, model_id})
    :ok
  end

  @doc """
  Drops all sticky entries for the given `api_key_hash` across every model model.

  Useful when an admin wants to force a group member off their current provider
  so routing can rebalance them on the next request.
  """
  @spec clear_all_for_api_key_hash(binary()) :: :ok
  def clear_all_for_api_key_hash(api_key_hash) when is_binary(api_key_hash) do
    try do
      :ets.select_delete(@table, [{{{api_key_hash, :_}, :_}, [], [true]}])
      :ok
    rescue
      ArgumentError -> :ok
    end
  end

  @doc """
  Drops all sticky entries for every hash in `api_key_hashes` in one pass.

  Un sujeto (usuario o servicio) tiene N keys; limpiar su stickiness es limpiar
  la de todas ellas. Un solo call en vez de N.
  """
  @spec clear_all_for_api_key_hashes([binary()]) :: :ok
  def clear_all_for_api_key_hashes(api_key_hashes) when is_list(api_key_hashes) do
    try do
      Enum.each(api_key_hashes, fn
        hash when is_binary(hash) ->
          :ets.select_delete(@table, [{{{hash, :_}, :_}, [], [true]}])

        _other ->
          :ok
      end)

      :ok
    rescue
      ArgumentError -> :ok
    end
  end

  @doc """
  Drops all sticky entries pointing at any of the given `model_provider_ids`.

  Called when a provider goes down so that traffic is redistributed. Runs
  directly on the public ETS table (no GenServer call, no full-table foldl):
  one `select_delete` per id plus the expiry purge the old handler also did.
  """
  @spec clear_all_for_provider([binary()]) :: :ok
  def clear_all_for_provider(model_provider_ids) when is_list(model_provider_ids) do
    now = System.monotonic_time(:millisecond)

    try do
      Enum.each(model_provider_ids, fn
        id when is_binary(id) ->
          # 3-tuple entries (current write shape) and legacy 2-tuple entries.
          :ets.select_delete(@table, [{{{:_, :_}, {id, :_, :_}}, [], [true]}])
          :ets.select_delete(@table, [{{{:_, :_}, {id, :_}}, [], [true]}])

        _other ->
          :ok
      end)

      purge_expired(now)
      :ok
    rescue
      ArgumentError -> :ok
    end
  end

  @doc """
  Drops ALL sticky entries from the ETS table.

  Useful as an admin-level "reset all stickiness" action.
  """
  @spec clear_all() :: :ok
  def clear_all do
    try do
      :ets.delete_all_objects(@table)
      :ok
    rescue
      ArgumentError -> :ok
    end
  end

  @doc false
  # Test helper: ages the entry past its TTL so the next get/2 returns nil
  # without `Process.sleep`. `key` is the full {api_key_hash, model_id}
  # tuple. `ms` is how many milliseconds to add to the elapsed time.
  def backdate_for_test(key, ms) do
    case :ets.lookup(@table, key) do
      [{^key, {model_provider_id, inserted_at, ttl_ms}}] ->
        :ets.insert(@table, {key, {model_provider_id, inserted_at - ms, ttl_ms}})
        :ok

      [] ->
        :ok
    end
  end

  ## GenServer callbacks ---------------------------------------------------

  @impl true
  def init(_opts) do
    table =
      :ets.new(@table, [
        :set,
        :public,
        :named_table,
        read_concurrency: true
      ])

    schedule_sweep()
    {:ok, %{table: table}}
  end

  @impl true
  def handle_info(:sweep, state) do
    purge_expired()
    schedule_sweep()
    {:noreply, state}
  end

  ## Internal helpers ------------------------------------------------------

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end

  defp purge_expired do
    purge_expired(System.monotonic_time(:millisecond))
  end

  # O(what expired) delete via ETS match spec: the guard computes
  # `inserted_at + ttl_ms < now` (equivalent to `now - inserted_at > ttl_ms`).
  # Legacy 2-tuple entries use the default TTL. Missing table is a no-op.
  defp purge_expired(now) do
    :ets.select_delete(@table, [
      {{{:_, :_}, {:"$1", :"$2", :"$3"}}, [{:<, {:+, :"$2", :"$3"}, now}], [true]}
    ])

    :ets.select_delete(@table, [
      {{{:_, :_}, {:"$1", :"$2"}}, [{:<, {:+, :"$2", @default_ttl_ms}, now}], [true]}
    ])

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Deletes an expired entry directly from the public ETS table instead of
  # casting to the GenServer — under heavy traffic the per-request cast storm
  # is thousands of messages. The table may be gone during hot-reload;
  # `:ets.delete/2` then raises ArgumentError, which is a best-effort no-op.
  defp delete_entry(key) do
    try do
      :ets.delete(@table, key)
    rescue
      ArgumentError -> :ok
    end
  end

  defp expired?(inserted_at, ttl_ms),
    do: expired?(inserted_at, ttl_ms, System.monotonic_time(:millisecond))

  defp expired?(inserted_at, ttl_ms, now), do: now - inserted_at > ttl_ms
end
