defmodule Tokengate.MCP.Cache do
  @moduledoc """
  ETS cache for the MCP hot path, delegated to the generic `Tokengate.Cache`
  table (owned by its own supervised GenServer — same contract as
  `Accounts.ApiKeyCache`: TTL + explicit invalidation, never a dependency).

  Keyspace (tagged, never clashing with other datasets in the same table):

    * `{:mcp, :settings}` — the singleton settings row
      (kill switch, mode, rate limit) with a **short** TTL, because the
      operator's kill switch must bite within the TTL and not wait for a
      session to end.
    * `{:mcp, {:key, key_hash}}` — a resolved MCP API key entry.

  TTLs default to 5s (settings) and 60s (keys) and are configurable for
  tests via `:tokengate` → `:mcp_settings_cache_ms` / `:mcp_key_cache_ms`;
  a TTL of `0` effectively disables caching for that entry.
  """

  alias Tokengate.MCP.Settings

  @settings_key {:mcp, :settings}
  @tools_key {:mcp, :tools_enabled}
  @key_key_prefix :key

  @settings_ttl_ms :timer.seconds(5)
  @key_ttl_ms :timer.seconds(60)

  # ---------------------------------------------------------------------
  # Settings (kill switch, mode)
  # ---------------------------------------------------------------------

  @doc "Singleton settings row, cached briefly so the switch bites fast."
  @spec fetch_settings((-> Settings.t())) :: Settings.t()
  def fetch_settings(fun) when is_function(fun, 0) do
    Tokengate.Cache.fetch(@settings_key, settings_ttl_ms(), fun)
  end

  @doc "Drops the cached settings row (after a switch or mode write)."
  @spec invalidate_settings() :: :ok
  def invalidate_settings, do: Tokengate.Cache.invalidate(@settings_key)

  @doc """
  Per-tool enabled decisions (map `tool_name => boolean`), cached under its
  OWN key: the settings entry holds the singleton row, not this map, so an
  editor of one must not resurrect the other.
  """
  @spec fetch_tools((-> %{binary() => boolean()})) :: %{binary() => boolean()}
  def fetch_tools(fun) when is_function(fun, 0) do
    Tokengate.Cache.fetch(@tools_key, settings_ttl_ms(), fun)
  end

  @doc "Drops the cached per-tool map (after a tool toggle)."
  @spec invalidate_tools() :: :ok
  def invalidate_tools, do: Tokengate.Cache.invalidate(@tools_key)

  # ---------------------------------------------------------------------
  # Resolved keys
  # ---------------------------------------------------------------------

  def key_entry(key_hash), do: {:mcp, {@key_key_prefix, key_hash}}

  @doc """
  Resolved key entry by presented-token hash, computed on a miss.

  Only a HIT is cached. Caching `:error` would (a) let anyone fill the shared
  table with junk probes and (b) keep answering "invalid" for a key minted a
  second later — the exact opposite of what the governance track promises.
  `Tokengate.Cache.fetch/3` stores whatever the fun returns, so this walks the
  table itself; same rule as `Accounts.ApiKeyCache`.
  """
  @spec fetch_key(binary(), (-> term())) :: term()
  def fetch_key(key_hash, fun) when is_binary(key_hash) and is_function(fun, 0) do
    key = key_entry(key_hash)

    case peek(key) do
      {:hit, value} ->
        value

      :miss ->
        case fun.() do
          {:ok, _} = hit ->
            store(key, key_ttl_ms(), hit)
            hit

          other ->
            other
        end
    end
  end

  @doc """
  Rewrites the value of a LIVE key entry in place, keeping its expiry.

  Used to publish a stamp that a writer already made durable (the
  `last_used_at` throttle of `Tokengate.MCP.Auth`): the entry that was read a
  moment ago must carry the new stamp, or the next hit compares against the
  struct frozen at load time.

  It only mutates an entry that is still present and unexpired: an entry that
  was invalidated meanwhile (revocation, edit) must never be resurrected by a
  stamp update, and the original expiry is preserved because a re-store would
  extend the entry's TTL.
  """
  @spec update_key(binary(), (term() -> term())) :: :ok
  def update_key(key_hash, fun) when is_binary(key_hash) and is_function(fun, 1) do
    key = key_entry(key_hash)
    table = Tokengate.Cache.table()

    if :ets.whereis(table) != :undefined do
      try do
        case :ets.lookup(table, key) do
          [{^key, value, expires_at}] ->
            if now() < expires_at do
              :ets.insert(table, {key, fun.(value), expires_at})
            end

          [] ->
            :ok
        end
      rescue
        # The table went away between the `whereis` and the `lookup` (owner
        # died): degrade silently, never raise on the MCP read path.
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp peek(key) do
    table = Tokengate.Cache.table()

    if :ets.whereis(table) == :undefined do
      :miss
    else
      try do
        case :ets.lookup(table, key) do
          [{^key, value, expires_at}] ->
            if now() < expires_at do
              {:hit, value}
            else
              :ets.delete(table, key)
              :miss
            end

          [] ->
            :miss
        end
      rescue
        # La tabla se fue entre el `whereis` y el `lookup` (dueño muerto):
        # degradar a cálculo sin caché, nunca levantar.
        ArgumentError -> :miss
      end
    end
  end

  defp store(key, ttl_ms, value) do
    table = Tokengate.Cache.table()

    if :ets.whereis(table) != :undefined do
      try do
        :ets.insert(table, {key, value, now() + ttl_ms})
      rescue
        ArgumentError -> false
      end
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc "Drops the cache entry for one key hash (revocation / edit)."
  @spec invalidate_key(binary()) :: :ok
  def invalidate_key(key_hash) when is_binary(key_hash),
    do: Tokengate.Cache.invalidate(key_entry(key_hash))

  @doc "Drops every MCP entry (settings and keys)."
  @spec invalidate_all() :: :ok
  def invalidate_all, do: Tokengate.Cache.invalidate_all()

  # ---------------------------------------------------------------------
  # TTLs — read at call time, no compile-time pins: tests need 0.
  # ---------------------------------------------------------------------

  defp settings_ttl_ms,
    do:
      Application.get_env(:tokengate, :mcp_settings_cache_ms, @settings_ttl_ms) ||
        @settings_ttl_ms

  defp key_ttl_ms,
    do: Application.get_env(:tokengate, :mcp_key_cache_ms, @key_ttl_ms) || @key_ttl_ms
end
