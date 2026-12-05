defmodule Tokengate.Metrics.Activity.Delta do
  @moduledoc """
  Percent changes against a baseline, shared by every part of the bundle.

  A change is `nil` when there is no baseline: no traffic in the window before,
  or a zero to compare against. It is never an invented zero.
  """

  @type t :: %{
          requests: float() | nil,
          tokens: float() | nil,
          errors: float() | nil,
          cost_usd: float() | nil
        }

  @doc "Percent change of `current` against `previous`, or `nil`."
  @spec pct(number() | Decimal.t(), number() | Decimal.t() | nil) :: float() | nil
  def pct(_current, nil), do: nil

  def pct(current, previous) when is_number(current) and is_number(previous) do
    if previous == 0, do: nil, else: Float.round((current - previous) / abs(previous) * 100, 1)
  end

  def pct(%Decimal{} = current, %Decimal{} = previous) do
    if Decimal.equal?(previous, Decimal.new(0)) do
      nil
    else
      current
      |> Decimal.sub(previous)
      |> Decimal.div(Decimal.abs(previous))
      |> Decimal.mult(100)
      |> Decimal.round(1)
      |> Decimal.to_float()
    end
  end

  @doc "Requests, tokens, errors and cost of `totals` against `previous`."
  @spec between(Activity.Totals.t(), Activity.Totals.t()) :: t()
  def between(totals, previous) do
    %{
      requests: pct(totals.requests, previous.requests),
      tokens:
        pct(
          totals.prompt_tokens + totals.completion_tokens,
          previous.prompt_tokens + previous.completion_tokens
        ),
      errors: pct(totals.errors, previous.errors),
      cost_usd: pct(totals.cost_usd, previous.cost_usd)
    }
  end
end
