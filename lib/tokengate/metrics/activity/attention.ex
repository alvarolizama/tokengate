defmodule Tokengate.Metrics.Activity.Attention do
  @moduledoc """
  What deserves attention, read off the rows the bundle already carries.

  Three rules, and each one only speaks when there is enough traffic behind it:

      * `:breaker_open` (high): a provider has a credential with its breaker
        open right now.
      * `:provider_failing` (high): a provider failed at least
        `@error_rate_percent` of its requests in the window, with at least
        `@min_requests` requests behind it.
      * `:consumer_spending` (warning): a consumer spent at least
        `@spend_factor` times what it spent in the window before, with at
        least `@min_spend_usd` behind it.

  Nothing here queries the database: the rules work on the provider and
  consumer rows, so the list costs nothing on top of the bundle.
  """

  alias Tokengate.Metrics.Activity.Alert
  alias Tokengate.Metrics.Activity.Provider

  @error_rate_percent 10.0
  @min_requests 5
  @spend_factor 3
  @min_spend_usd Decimal.new("1.0")

  @severity_order %{high: 0, warning: 1}

  @doc """
  Alerts for `providers` and for the consumers of each dimension in
  `consumers` (a keyword list such as `[users: rows, services: rows]`),
  high severity first.
  """
  @spec build([Provider.t()], keyword()) :: [Alert.t()]
  def build(providers, consumers \\ []) do
    (Enum.flat_map(providers, &provider_alerts/1) ++ Enum.flat_map(consumers, &consumer_alerts/1))
    |> sort()
  end

  defp provider_alerts(%Provider{} = provider) do
    breaker_alerts =
      provider.credentials
      |> Enum.filter(&(&1.breaker == :open))
      |> Enum.map(fn credential ->
        %Alert{
          kind: :breaker_open,
          severity: :high,
          dimension: :providers,
          id: provider.id,
          label: provider.name,
          subject_type: nil,
          details: %{credential_id: credential.id, credential_name: credential.name}
        }
      end)

    failing_alerts =
      if provider.requests >= @min_requests and provider.error_rate >= @error_rate_percent do
        [
          %Alert{
            kind: :provider_failing,
            severity: :high,
            dimension: :providers,
            id: provider.id,
            label: provider.name,
            subject_type: nil,
            details: %{
              error_rate: provider.error_rate,
              errors: provider.errors,
              requests: provider.requests
            }
          }
        ]
      else
        []
      end

    breaker_alerts ++ failing_alerts
  end

  defp consumer_alerts({dimension, rows}) do
    rows
    |> Enum.filter(&spending_jump?/1)
    |> Enum.map(fn row ->
      %Alert{
        kind: :consumer_spending,
        severity: :warning,
        dimension: dimension,
        id: row.id,
        label: row.label,
        subject_type: row.subject_type,
        details: %{
          cost_usd: row.cost_usd,
          previous_cost_usd: row.previous.cost_usd,
          factor: spending_factor(row)
        }
      }
    end)
  end

  defp spending_jump?(%{previous: nil}), do: false

  defp spending_jump?(row) do
    Decimal.compare(row.cost_usd, @min_spend_usd) in [:gt, :eq] and
      spending_factor(row) >= @spend_factor
  end

  defp spending_factor(row) do
    if Decimal.equal?(row.previous.cost_usd, Decimal.new(0)) do
      :infinity
    else
      row.cost_usd |> Decimal.div(row.previous.cost_usd) |> Decimal.to_float()
    end
  end

  defp sort(alerts) do
    Enum.sort_by(alerts, &{@severity_order[&1.severity], &1.kind, &1.label || ""})
  end
end
