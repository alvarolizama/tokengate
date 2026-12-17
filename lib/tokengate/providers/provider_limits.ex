defmodule Tokengate.Providers.ProviderLimits do
  @moduledoc """
  The operational limits of a provider, in one place.

  An API key is only an alias + secret, so the throttle lives on the provider
  (`max_rpm`, `max_concurrent`, `max_concurrent_per_user`,
  `receive_timeout_ms`, `first_token_timeout_ms`) and every key attached to it
  inherits the same gate. A `provider_model` may override any of the five for
  that upstream offer only: `nil` on the override means "inherit the provider's
  value".

  `nil` means unlimited for the three rate gates. For the receive timeout,
  `nil` means "use the global default" — the `:receive_timeout_ms` value under
  `config :tokengate, :proxy` (env `PROXY_RECEIVE_TIMEOUT_MS`), 120s out of the
  box — so a provider that never sets one keeps the global behaviour.
  """

  # Fallback applied when neither the provider nor the env sets a timeout.
  @global_timeout_ms 120_000

  @doc """
  Global receive timeout (ms) — the value used for providers that don't
  define their own.
  """
  def default_receive_timeout_ms do
    :tokengate
    |> Application.get_env(:proxy, [])
    |> Keyword.get(:receive_timeout_ms, @global_timeout_ms)
  end

  @doc """
  Effective limits for a provider, optionally overridden per `provider_model`.

  Returns `%{max_rpm:, max_concurrent:, max_concurrent_per_user:,
  receive_timeout_ms:, daily_limit:}`. Each override field on `provider_model`
  wins when set (not `nil`); otherwise the provider's value applies, and the
  receive timeout falls back to `default_receive_timeout_ms/0`.

  `daily_limit` is the offer's daily consumption cap (`:none` when the offer
  does not set one). It is NOT inheritable: it belongs to the offer row, which
  is what actually burns tokens upstream, so every route mounting that row
  shares the same budget.
  """
  @spec effective_limits(map(), map() | nil) :: %{
          max_rpm: integer() | nil,
          max_concurrent: integer() | nil,
          max_concurrent_per_user: integer() | nil,
          receive_timeout_ms: integer(),
          first_token_timeout_ms: integer(),
          daily_limit: daily_limit()
        }
  def effective_limits(provider, provider_model \\ nil) do
    %{
      max_rpm: limit_value(provider_model, :max_rpm) || limit_value(provider, :max_rpm),
      max_concurrent:
        limit_value(provider_model, :max_concurrent) || limit_value(provider, :max_concurrent),
      max_concurrent_per_user:
        limit_value(provider_model, :max_concurrent_per_user) ||
          limit_value(provider, :max_concurrent_per_user),
      receive_timeout_ms: receive_timeout_ms(provider, provider_model),
      first_token_timeout_ms: first_token_timeout_ms(provider, provider_model),
      daily_limit: daily_limit(provider_model)
    }
  end

  @type daily_limit ::
          :none
          | %{unit: :tokens, amount: non_neg_integer(), since: DateTime.t() | nil}
          | %{unit: :usd, amount: Decimal.t(), since: DateTime.t() | nil}

  @doc """
  Daily consumption cap of one offer, in its own unit: tokens as an integer,
  dollars as a `Decimal`. `:none` means the offer has no cap.

  `:since` is when the cap started counting (`provider_models.daily_limit_since`,
  stamped on every change of unit or amount). The counter seeds from
  `max(00:00 UTC, since)`, so capping an offer that already burned a lot today
  does not block it retroactively. `nil` means "since the start of the day".

  A row with a unit but no amount (or the other way round) is `:none` here
  instead of raising: the changeset and the DB CHECK reject that shape, so a
  half-written row can only come from a manual edit and must not take the
  proxy down — it simply serves uncapped.
  """
  @spec daily_limit(map() | nil) :: daily_limit()
  def daily_limit(provider_model \\ nil) do
    since = limit_value(provider_model, :daily_limit_since)

    case limit_value(provider_model, :daily_limit_unit) do
      "tokens" ->
        daily_limit_entry(:tokens, limit_value(provider_model, :daily_limit_amount), since)

      "usd" ->
        daily_limit_entry(:usd, limit_value(provider_model, :daily_limit_amount), since)

      _unit ->
        :none
    end
  end

  defp daily_limit_entry(:tokens, amount, since) do
    case token_count(amount) do
      tokens when is_integer(tokens) and tokens > 0 ->
        %{unit: :tokens, amount: tokens, since: since}

      _none ->
        :none
    end
  end

  defp daily_limit_entry(:usd, %Decimal{} = amount, since) do
    if Decimal.compare(amount, 0) == :gt,
      do: %{unit: :usd, amount: amount, since: since},
      else: :none
  end

  defp daily_limit_entry(:usd, amount, since) when is_number(amount) and amount > 0 do
    %{unit: :usd, amount: Decimal.new(to_string(amount)), since: since}
  end

  defp daily_limit_entry(_unit, _amount, _since), do: :none

  defp token_count(%Decimal{} = amount), do: amount |> Decimal.round(0) |> Decimal.to_integer()
  defp token_count(amount) when is_integer(amount), do: amount
  defp token_count(_amount), do: nil

  @doc """
  Effective upstream receive timeout (ms): the `provider_model` override when
  set, then the provider's own value, then the global default.
  """
  def receive_timeout_ms(provider, provider_model \\ nil) do
    case limit_value(provider_model, :receive_timeout_ms) ||
           limit_value(provider, :receive_timeout_ms) do
      ms when is_integer(ms) -> ms
      _ -> default_receive_timeout_ms()
    end
  end

  @doc """
  Global first-token timeout (ms): how long a streaming attempt waits for its
  first chunk when neither the offer nor the provider sets one.
  """
  def default_first_token_timeout_ms do
    Application.get_env(:tokengate, :first_token_timeout_ms, 10_000)
  end

  @doc """
  Effective first-token timeout (ms): the `provider_model` override when set,
  then the provider's own value, then the global default.
  """
  def first_token_timeout_ms(provider, provider_model \\ nil) do
    case limit_value(provider_model, :first_token_timeout_ms) ||
           limit_value(provider, :first_token_timeout_ms) do
      ms when is_integer(ms) -> ms
      _ -> default_first_token_timeout_ms()
    end
  end

  defp limit_value(%{} = source, field), do: Map.get(source, field)
  defp limit_value(_source, _field), do: nil
end
