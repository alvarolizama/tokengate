defmodule Tokengate.Logs.Inflight do
  @moduledoc """
  ETS-backed registry of in-flight (pending) proxy requests.

  Powers the "Pending" rows in the Logs UI: the proxy registers a request
  here right before calling the provider and completes it when the
  response finishes (or fails), so connected LiveViews see the request
  live while it streams.

  ## Concurrency model

  Same pattern as `Tokengate.Metrics.Collector`: the GenServer only owns
  the public named ETS table `:tokengate_inflight_requests` and runs the
  TTL sweep. `start_request/1`, `finish_request/1` and `list/0` run in the
  caller's process directly against the table — no GenServer bottleneck
  on the hot path.

  ## TTL sweep

  Entries older than `ttl_ms/0` are swept every minute and broadcast as
  done, so a crashed request never leaves a phantom "Pending" row.

  ## PubSub

  Topic `logs:inflight`:

    * `{:inflight_started, entry}` — on `start_request/1`
    * `{:inflight_done, id}` — on `finish_request/1` or TTL sweep
  """

  use GenServer

  @table :tokengate_inflight_requests
  @pubsub Tokengate.PubSub
  @topic "logs:inflight"
  @ttl_ms 10 * 60 * 1_000
  @sweep_interval_ms 60_000

  @typedoc "An in-flight request entry."
  @type entry :: %{
          id: String.t(),
          group_member_id: term(),
          subject_type: String.t() | nil,
          service_name: String.t() | nil,
          user_email: String.t() | nil,
          group_name: String.t() | nil,
          model_requested: String.t() | nil,
          agent_type: String.t() | nil,
          client_agent: String.t() | nil,
          group_id: String.t() | nil,
          streaming: boolean(),
          think: boolean(),
          effort: String.t() | nil,
          provider_name: String.t() | nil,
          api_key_prefix: String.t() | nil,
          credential_name: String.t() | nil,
          credential_id: String.t() | nil,
          provider_key_suffix: String.t() | nil,
          # SmartRouter live fields (nil for a direct request): who is running
          # which use case on which resolved model RIGHT NOW. Zero DB queries —
          # the monitor reads them off the ETS entry.
          routed_via_router: boolean(),
          model_resolved: String.t() | nil,
          router_use_case_key: String.t() | nil,
          router_effort_tier: String.t() | nil,
          router_decision_source: String.t() | nil,
          started_at: DateTime.t()
        }

  ## Public API (caller process) -----------------------------------------

  @doc "The PubSub topic for in-flight events."
  def topic, do: @topic

  @doc "Sweep TTL in milliseconds (exposed for tests/UI hints)."
  def ttl_ms, do: @ttl_ms

  @doc """
  Registers an in-flight request. Accepts an optional `:id` (generated
  otherwise) and returns the full entry. Broadcasts `:inflight_started`.
  """
  @spec start_request(map()) :: entry()
  def start_request(attrs) do
    ensure_table_available()

    entry = %{
      id: Map.get(attrs, :id) || Ecto.UUID.generate(),
      group_member_id: Map.get(attrs, :group_member_id),
      subject_type: Map.get(attrs, :subject_type),
      service_name: Map.get(attrs, :service_name),
      user_email: Map.get(attrs, :user_email),
      group_name: Map.get(attrs, :group_name),
      model_requested: Map.get(attrs, :model_requested),
      agent_type: Map.get(attrs, :agent_type),
      client_agent: Map.get(attrs, :client_agent),
      group_id: Map.get(attrs, :group_id),
      streaming: Map.get(attrs, :streaming, false),
      think: Map.get(attrs, :think, false),
      effort: Map.get(attrs, :effort),
      provider_name: Map.get(attrs, :provider_name),
      api_key_prefix: Map.get(attrs, :api_key_prefix),
      credential_name: Map.get(attrs, :credential_name),
      credential_id: Map.get(attrs, :credential_id),
      provider_key_suffix: Map.get(attrs, :provider_key_suffix),
      routed_via_router: Map.get(attrs, :routed_via_router, false),
      model_resolved: Map.get(attrs, :model_resolved),
      router_use_case_key: Map.get(attrs, :router_use_case_key),
      router_effort_tier: Map.get(attrs, :router_effort_tier),
      router_decision_source: Map.get(attrs, :router_decision_source),
      started_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }

    safe_insert({entry.id, entry, mono_now()})
    Phoenix.PubSub.broadcast(@pubsub, @topic, {:inflight_started, entry})

    entry
  end

  @doc """
  Completes an in-flight request. Idempotent: unknown ids are a noop.
  Broadcasts `:inflight_done` only when the entry existed.
  """
  @spec finish_request(String.t()) :: :ok
  def finish_request(id) do
    ensure_table_available()

    case safe_take(id) do
      [] ->
        :ok

      [_] ->
        Phoenix.PubSub.broadcast(@pubsub, @topic, {:inflight_done, id})
        :ok
    end
  end

  @doc "All in-flight entries, most recent first."
  @spec list() :: [entry()]
  def list do
    ensure_table_available()

    @table
    |> safe_select([{{:"$1", :"$2", :"$3"}, [], [{{:"$2", :"$3"}}]}])
    |> Enum.map(fn {entry, _mono} -> entry end)
    |> Enum.sort_by(& &1.started_at, {:desc, DateTime})
  end

  @doc """
  Number of currently in-flight requests — the count the dashboard's
  "En vuelo" badge and the logs page render. Reads the ETS table size
  directly, so it avoids building the full entry list.
  """
  @spec count() :: non_neg_integer()
  def count do
    ensure_table_available()
    :ets.info(@table, :size) || 0
  rescue
    ArgumentError -> 0
  end

  @doc """
  In-flight count per credential — groups current entries by `credential_id`.
  Returns a list of maps sorted by count descending. Each map has:

    * `:credential_id` — the credential id
    * `:count` — number of in-flight requests

  Pass an integer to cap the result, or `nil` (default) for all credentials.
  Entries without a `credential_id` are ignored.
  """
  @spec count_by_credential(non_neg_integer() | nil) :: [
          %{credential_id: String.t(), count: non_neg_integer()}
        ]
  def count_by_credential(limit \\ nil) do
    ensure_table_available()

    @table
    |> safe_select([{{:"$1", %{credential_id: :"$2"}, :"$3"}, [], [:"$2"]}])
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
    |> Enum.map(fn {credential_id, count} -> %{credential_id: credential_id, count: count} end)
    |> Enum.sort_by(& &1.count, :desc)
    |> then(fn entries -> if limit, do: Enum.take(entries, limit), else: entries end)
  end

  @doc false
  # Test helper: ages an entry past the TTL so the sweep picks it up.
  def backdate_for_test(id, ms) do
    ensure_table_available()

    case safe_lookup(id) do
      [{^id, entry, mono}] ->
        safe_insert({id, entry, mono - ms})
        :ok

      [] ->
        :ok
    end
  end

  ## GenServer (table owner + sweeper) ------------------------------------

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ensure_table()
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:ensure_table, _from, state) do
    ensure_table()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    ensure_table()
    cutoff = mono_now() - @ttl_ms

    @table
    |> safe_select([{{:"$1", :"$2", :"$3"}, [{:<, :"$3", cutoff}], [:"$1"]}])
    |> Enum.each(fn id -> finish_request(id) end)

    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## Internals -------------------------------------------------------------

  # Only the GenServer calls this (init / handle_call / handle_info), so the
  # table is always owned by the keeper and survives the request processes
  # that use it.
  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :public,
          :set,
          write_concurrency: true,
          read_concurrency: true
        ])

      _tid ->
        @table
    end
  end

  # Callers must never create the table: if it is missing (owner restarting,
  # table deleted), ask the keeper to recreate it. A dead keeper degrades to
  # `:unavailable` instead of taking the request process down with an exit.
  defp ensure_table_available do
    if :ets.whereis(@table) != :undefined do
      :ok
    else
      try do
        GenServer.call(__MODULE__, :ensure_table, 1_000)
      catch
        :exit, _ -> :unavailable
      end
    end
  end

  defp safe_insert(object) do
    :ets.insert(@table, object)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp safe_take(id) do
    :ets.take(@table, id)
  rescue
    ArgumentError -> []
  end

  defp safe_lookup(id) do
    :ets.lookup(@table, id)
  rescue
    ArgumentError -> []
  end

  defp safe_select(table, match_spec) do
    :ets.select(table, match_spec)
  rescue
    ArgumentError -> []
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)

  defp mono_now, do: System.monotonic_time(:millisecond)
end
