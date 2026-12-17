defmodule Tokengate.Routing.TierCooldown do
  @moduledoc """
  Per-offer cooldown for best-effort tiers (flex/spot).

  A best-effort offer answers 429/5xx when its capacity is exhausted — a
  property of the TIER, not of the credential that served it. When that
  happens the cascade excludes the offer and arms this cooldown for
  `tier_cooldown_ms` (config `:tokengate, :proxy`, default 30 000 ms) so the
  next requests skip it without even trying it, while the standard offer of
  the same provider keeps serving with the same key.

  Entries live in a public named ETS table (`:tokengate_tier_cooldowns`) as
  `provider_model_id => until_monotonic_ms`. Reads are direct (no GenServer
  round-trip) and expire lazily; writes degrade to a no-op when the table is
  absent (boot, isolated tests), so routing never crashes because of it.
  """

  use GenServer

  @table :tokengate_tier_cooldowns
  @default_cooldown_ms 30_000

  @doc "Default cooldown (ms) when `:proxy, :tier_cooldown_ms` is not set."
  def default_cooldown_ms, do: @default_cooldown_ms

  @doc "Configured cooldown (ms) for a best-effort offer failure."
  def cooldown_ms do
    case Application.get_env(:tokengate, :proxy, []) |> Keyword.get(:tier_cooldown_ms) do
      ms when is_integer(ms) and ms >= 0 -> ms
      _ -> @default_cooldown_ms
    end
  end

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Arms the cooldown for `provider_model_id` for `ms` milliseconds (the
  configured `tier_cooldown_ms` when `ms` is nil). A non-positive window is a
  no-op.
  """
  @spec arm(binary(), non_neg_integer() | nil) :: :ok
  def arm(provider_model_id, ms \\ nil) when is_binary(provider_model_id) do
    ttl = if is_integer(ms), do: ms, else: cooldown_ms()

    if ttl > 0 do
      until = System.monotonic_time(:millisecond) + ttl

      try do
        :ets.insert(@table, {provider_model_id, until})
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc "Remaining cooldown (ms) for `provider_model_id`; 0 when not cooling."
  @spec remaining_ms(binary()) :: non_neg_integer()
  def remaining_ms(provider_model_id) when is_binary(provider_model_id) do
    try do
      case :ets.lookup(@table, provider_model_id) do
        [{^provider_model_id, until}] ->
          remaining = until - System.monotonic_time(:millisecond)

          if remaining > 0 do
            remaining
          else
            :ets.delete(@table, provider_model_id)
            0
          end

        [] ->
          0
      end
    rescue
      ArgumentError -> 0
    end
  end

  @doc "Whether `provider_model_id` is currently in cooldown."
  @spec active?(binary()) :: boolean()
  def active?(provider_model_id), do: remaining_ms(provider_model_id) > 0

  @doc "Clears the cooldown of `provider_model_id` (e.g. after it served)."
  @spec clear(binary()) :: :ok
  def clear(provider_model_id) when is_binary(provider_model_id) do
    try do
      :ets.delete(@table, provider_model_id)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  @doc "Drops every cooldown (tests / admin reset)."
  @spec clear_all() :: :ok
  def clear_all do
    try do
      :ets.delete_all_objects(@table)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  ## GenServer callbacks ---------------------------------------------------

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, %{table: @table}}
  end
end
