defmodule Tokengate.Metrics.TransientRetry do
  @moduledoc """
  Bounded retry for read-only analytics queries interrupted by connection or
  administrator-shutdown errors.

  `57P01 (admin_shutdown)` does NOT prove the query never ran: AlloyDB's
  `promote_cancel_to_terminate` can surface statement cancellation or a
  `statement_timeout` termination as `57P01`. Retrying is safe only because
  every caller runs a read-only SELECT; queue/checkout timeouts are never
  retried because repeating a slow window scan would double the database load.
  """

  @transient_pg_codes ~w(57P01 57P03 08000 08001 08003 08006)
  @transient_codes [:admin_shutdown, :cannot_connect_now, :connection_failure]

  @spec run((-> term()), keyword()) :: {:ok, term()} | {:error, term()}
  def run(fun, opts \\ []) when is_function(fun, 0) do
    attempts = Keyword.get(opts, :attempts, 2)
    backoff_ms = Keyword.get(opts, :backoff_ms, 500)
    attempt(fun, max(attempts, 1), max(backoff_ms, 0))
  end

  defp attempt(fun, attempts_left, backoff_ms) do
    {:ok, fun.()}
  rescue
    exception ->
      if attempts_left > 1 and transient?(exception) do
        if backoff_ms > 0, do: Process.sleep(backoff_ms)
        attempt(fun, attempts_left - 1, backoff_ms)
      else
        {:error, exception}
      end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc false
  @spec transient?(term()) :: boolean()
  def transient?(%Postgrex.Error{postgres: pg}) when is_map(pg) do
    code = Map.get(pg, :code)
    pg_code = Map.get(pg, :pg_code)

    code in @transient_codes or pg_code in @transient_pg_codes or code in @transient_pg_codes
  end

  # The struct's documented reasons are :error/:queue_timeout; accept the
  # connection-closed atoms defensively for older/newer DBConnection builds.
  def transient?(%DBConnection.ConnectionError{reason: reason}),
    do: reason in [:connection_failure, :closed]

  def transient?(_other), do: false
end
