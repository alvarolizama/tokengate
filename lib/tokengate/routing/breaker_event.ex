defmodule Tokengate.Routing.BreakerEvent do
  @moduledoc """
  Durable history of circuit breaker state transitions.

  Every transition that reaches
  `Tokengate.Routing.CircuitBreaker.sync_ets/4` is written here, off the proxy
  path: the breaker hands the transition to an unlinked writer task and keeps
  going. The task retries a bounded number of times — a pool that is
  momentarily busy must not cost the row — and when every attempt fails it
  logs the loss with the credential and the transition. It never raises and
  never blocks the caller.

  A plain Oban job does not fit this write. `Oban.insert/1` is an INSERT in
  the caller's process (Basic engine), so a downed or saturated pool loses a
  job that never landed: it is not in the queue for anyone to retry.
  `Tokengate.Logs.WriteWorker` documents the same failure for request logs and
  answers it with a synchronous fallback, which is exactly what a breaker
  cannot do.

  The table stores no provider: the provider is known from the credential at
  read time. Nothing secret is persisted — the reason is scrubbed and
  truncated by the proxy's own `Tokengate.Proxy.OpenAIAdapter.scrub_error_message/1`
  before the row is built.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query

  require Logger

  alias Tokengate.Proxy.OpenAIAdapter
  alias Tokengate.Repo

  @primary_key {:id, :binary_id, autogenerate: true}

  @states [:closed, :open, :half_open]

  # Four attempts, ~1.5s end to end: enough to ride out a pool that is
  # saturated or restarting, short enough that a downed database cannot pile
  # up writer tasks. Tests can shorten it with
  # `Application.put_env(:tokengate, :breaker_event_retry_backoff_ms, [...])`.
  @default_retry_backoff_ms [0, 100, 400, 1_000]

  @type state :: :closed | :open | :half_open

  @type outages :: %{opens: non_neg_integer(), minutes_open: float()}

  @type t :: %__MODULE__{
          id: binary() | nil,
          credential_id: String.t() | nil,
          previous_state: state() | nil,
          new_state: state() | nil,
          reason: String.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  schema "breaker_events" do
    # Plain reference (no association): `provider_api_keys.id` is a UUID while
    # the breaker also runs with synthetic ids in tests, and the history must
    # outlive the key it belongs to.
    field :credential_id, :string
    field :previous_state, Ecto.Enum, values: @states
    field :new_state, Ecto.Enum, values: @states
    field :reason, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  ## Writes ##################################################################

  @doc """
  Records a transition in the background: fire-and-forget.

  Returns as soon as the writer task is started — the breaker's process never
  waits for Postgres and never sees an error. `insert_fun` is injectable so
  tests can force a failure branch (same convention as
  `Tokengate.Logs.WriteWorker.enqueue/3`); production always uses
  `create_event/1`.
  """
  @spec record_transition(
          map(),
          (map() -> {:ok, t()} | {:error, Ecto.Changeset.t()})
        ) :: {:ok, pid()} | :ok
  def record_transition(attrs, insert_fun \\ &__MODULE__.create_event/1) when is_map(attrs) do
    event = normalize(attrs)

    cond do
      is_nil(event.credential_id) ->
        :ok

      event.previous_state == event.new_state ->
        :ok

      true ->
        # `Task.start/1` is unlinked and unsupervised on purpose: the writer
        # must not take the breaker down with it if it ever fails.
        {:ok, pid} = Task.start(fn -> write(event, retry_backoff(), insert_fun) end)
        {:ok, pid}
    end
  rescue
    error ->
      log_loss(attrs, error)
      :ok
  catch
    kind, reason ->
      log_loss(attrs, {kind, reason})
      :ok
  end

  @doc """
  Persists one transition synchronously.

  Used by the background writer and by tests; the breaker never calls it.
  """
  @spec create_event(map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def create_event(attrs) do
    %__MODULE__{}
    |> changeset(normalize(attrs))
    |> Repo.insert()
  end

  @doc false
  def changeset(attrs), do: changeset(%__MODULE__{}, attrs)

  def changeset(event, attrs) do
    event
    |> cast(attrs, [:credential_id, :previous_state, :new_state, :reason])
    |> validate_required([:credential_id, :previous_state, :new_state])
    |> put_inserted_at(attrs)
  end

  ## Reads ###################################################################

  @doc """
  The events of `credential_ids` inside `[from, to)`, oldest first.
  """
  @spec list_events([String.t()], keyword()) :: [t()]
  def list_events(credential_ids, opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to) || now()

    Repo.all(
      from e in __MODULE__,
        where: e.credential_id in ^credential_ids,
        where: e.inserted_at >= ^from and e.inserted_at < ^to,
        order_by: [asc: e.inserted_at, asc: e.id]
    )
  end

  @outages_sql """
  WITH timeline AS (
    SELECT id, credential_id, new_state, inserted_at
    FROM breaker_events
    WHERE credential_id = ANY($1::text[])
      AND inserted_at < $2
  ),
  labeled AS (
    SELECT
      credential_id,
      new_state,
      inserted_at,
      LEAD(inserted_at) OVER (
        PARTITION BY credential_id
        ORDER BY inserted_at, id
      ) AS next_at
    FROM timeline
  )
  SELECT
    credential_id,
    COUNT(*) FILTER (WHERE new_state = 'open' AND inserted_at >= $3) AS opens,
    COALESCE(
      SUM(
        GREATEST(
          EXTRACT(EPOCH FROM (
            LEAST(COALESCE(next_at, $2), $2) - GREATEST(inserted_at, $3)
          )),
          0
        )
      ) FILTER (WHERE new_state = 'open'),
      0
    ) AS open_seconds
  FROM labeled
  GROUP BY credential_id
  """

  @doc """
  Openings and open minutes of each credential over `[from, to)`.

  One grouped statement for the whole set: it takes every event before `to`
  (including the last one before `from`, which is what tells the read a
  breaker was already open when the window started) and chains them with
  `LEAD`, so each open interval ends at the next transition — or at `to` when
  the breaker is still open. Intervals are clipped to the window and returned
  in minutes, rounded to one decimal.
  """
  @spec outages_by_credential([String.t()], DateTime.t(), DateTime.t()) :: %{
          String.t() => outages()
        }
  def outages_by_credential([], _from, _to), do: %{}

  def outages_by_credential(credential_ids, from, to) do
    # Naive parameters: the column is `timestamp` without time zone, so the
    # comparison never depends on the session's TimeZone. Every window in
    # Activity is UTC.
    %{rows: rows} =
      Repo.query!(
        @outages_sql,
        [credential_ids, DateTime.to_naive(to), DateTime.to_naive(from)],
        timeout: stats_timeout()
      )

    Map.new(rows, fn [credential_id, opens, seconds] ->
      {credential_id, %{opens: opens, minutes_open: minutes(seconds)}}
    end)
  end

  ## Internals ###############################################################

  defp write(event, [], _insert_fun), do: log_loss(event, :no_attempts)

  defp write(event, [delay | rest], insert_fun) do
    if delay > 0, do: Process.sleep(delay)

    case attempt(event, insert_fun) do
      :ok ->
        :ok

      {:error, reason} when rest == [] ->
        log_loss(event, reason)

      {:error, _reason} ->
        write(event, rest, insert_fun)
    end
  end

  defp attempt(event, insert_fun) do
    case insert_fun.(event) do
      {:ok, _event} -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp retry_backoff do
    Application.get_env(:tokengate, :breaker_event_retry_backoff_ms, @default_retry_backoff_ms)
  end

  defp normalize(attrs) do
    %{
      credential_id: credential_id(attrs),
      previous_state: state(Map.get(attrs, :previous_state) || Map.get(attrs, "previous_state")),
      new_state: state(Map.get(attrs, :new_state) || Map.get(attrs, "new_state")),
      reason: format_reason(reason(attrs), error_message(attrs)),
      inserted_at: inserted_at(attrs)
    }
  end

  defp credential_id(attrs), do: Map.get(attrs, :credential_id) || Map.get(attrs, "credential_id")

  defp reason(attrs), do: Map.get(attrs, :reason) || Map.get(attrs, "reason")

  defp error_message(attrs),
    do: Map.get(attrs, :error_message) || Map.get(attrs, "error_message")

  defp inserted_at(attrs) do
    case Map.get(attrs, :inserted_at) || Map.get(attrs, "inserted_at") do
      %DateTime{} = inserted_at -> with_usec(inserted_at)
      _ -> now()
    end
  end

  defp state(value) when value in @states, do: value

  defp state(value) when is_binary(value) do
    Enum.find(@states, &(Atom.to_string(&1) == value))
  end

  defp state(_value), do: nil

  # The stored reason is the transition's own label plus the upstream message,
  # scrubbed and truncated by the same function the proxy persists logs with.
  defp format_reason(reason, error_message) do
    [reason_label(reason), reason_label(error_message)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(": ")
    |> OpenAIAdapter.scrub_error_message()
    |> blank_to_nil()
  end

  defp reason_label(nil), do: nil
  defp reason_label(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_label(reason) when is_binary(reason), do: reason
  defp reason_label(reason), do: inspect(reason)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(reason), do: reason

  defp put_inserted_at(changeset, attrs) do
    case Map.get(attrs, :inserted_at) || Map.get(attrs, "inserted_at") do
      %DateTime{} = inserted_at ->
        put_change(changeset, :inserted_at, with_usec(inserted_at))

      %NaiveDateTime{} = inserted_at ->
        put_change(
          changeset,
          :inserted_at,
          inserted_at |> DateTime.from_naive!("Etc/UTC") |> with_usec()
        )

      _ ->
        changeset
    end
  end

  defp log_loss(attrs, reason) do
    Logger.error(
      "breaker event lost: credential_id=#{inspect(credential_id(attrs))} " <>
        "transition=#{inspect(state(previous_state_of(attrs)))}->" <>
        "#{inspect(state(new_state_of(attrs)))} " <>
        "reason=#{inspect(format_reason(reason(attrs), error_message(attrs)))} " <>
        "error=#{describe(reason)}"
    )
  end

  defp previous_state_of(attrs),
    do: Map.get(attrs, :previous_state) || Map.get(attrs, "previous_state")

  defp new_state_of(attrs), do: Map.get(attrs, :new_state) || Map.get(attrs, "new_state")

  defp describe(%{__exception__: true} = error), do: Exception.message(error)
  defp describe(reason), do: inspect(reason)

  defp minutes(seconds) when is_integer(seconds), do: Float.round(seconds / 60, 1)
  defp minutes(%Decimal{} = seconds), do: Float.round(Decimal.to_float(seconds) / 60, 1)
  defp minutes(seconds) when is_float(seconds), do: Float.round(seconds / 60, 1)

  # `:utc_datetime_usec` rejects second-precision values; pad them instead of
  # refusing an otherwise valid timestamp.
  defp with_usec(%DateTime{microsecond: {microsecond, _precision}} = datetime) do
    %{datetime | microsecond: {microsecond, 6}}
  end

  defp now, do: DateTime.utc_now()

  defp stats_timeout, do: Application.get_env(:tokengate, :stats_query_timeout_ms, 15_000)
end
