defmodule Tokengate.Providers.ProviderLimits do
  @moduledoc """
  The operational limits of a provider, in one place.

  An API key is only an alias + secret, so the throttle lives on the provider
  (`max_rpm`, `max_concurrent`, `max_concurrent_per_user`,
  `receive_timeout_ms`) and every key attached to it inherits the same gate.
  A `provider_model` may override any of the four for that upstream offer only:
  `nil` on the override means "inherit the provider's value".

  `nil` means unlimited for the three rate gates. For the receive timeout,
  `nil` means "use the global default" — the `:receive_timeout_ms` value under
  `config :tokengate, :proxy` (env `PROXY_RECEIVE_TIMEOUT_MS`), 120s out of the
  box — so a provider that never sets one keeps the global behaviour.
  """

  # Fallback applied when neither the provider nor the env sets a timeout.
  @global_timeout_ms 120_000

  @limit_fields [:max_rpm, :max_concurrent, :max_concurrent_per_user, :receive_timeout_ms]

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
  receive_timeout_ms:}`. Each override field on `provider_model` wins when set
  (not `nil`); otherwise the provider's value applies, and the receive timeout
  falls back to `default_receive_timeout_ms/0`.
  """
  @spec effective_limits(map(), map() | nil) :: %{
          max_rpm: integer() | nil,
          max_concurrent: integer() | nil,
          max_concurrent_per_user: integer() | nil,
          receive_timeout_ms: integer()
        }
  def effective_limits(provider, provider_model \\ nil) do
    %{
      max_rpm: limit_value(provider_model, :max_rpm) || limit_value(provider, :max_rpm),
      max_concurrent:
        limit_value(provider_model, :max_concurrent) || limit_value(provider, :max_concurrent),
      max_concurrent_per_user:
        limit_value(provider_model, :max_concurrent_per_user) ||
          limit_value(provider, :max_concurrent_per_user),
      receive_timeout_ms: receive_timeout_ms(provider, provider_model)
    }
  end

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

  @doc "The fields that can be overridden per provider model."
  def limit_fields, do: @limit_fields

  defp limit_value(%{} = source, field), do: Map.get(source, field)
  defp limit_value(_source, _field), do: nil
end
