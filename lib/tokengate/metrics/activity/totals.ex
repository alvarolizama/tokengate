defmodule Tokengate.Metrics.Activity.Totals do
  @moduledoc """
  Served traffic of one window, split by subject (users and services).

  `from_rows/1` builds the totals out of the rows of one grouped query: every
  row carries `subject_type` and the measures already summed by the database,
  so the totals are exact sums of those sums. A `router_decision` row never
  reaches here: it is the classifier's own call, not served traffic.
  """

  defstruct [
    :requests,
    :errors,
    :error_rate,
    :prompt_tokens,
    :completion_tokens,
    :cache_read_tokens,
    :cost_usd,
    :avg_latency_ms,
    :by_subject,
    :shares
  ]

  @type subject :: :user | :service

  @type t :: %__MODULE__{
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          error_rate: float(),
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cost_usd: Decimal.t(),
          avg_latency_ms: float() | nil,
          by_subject: %{optional(subject()) => t()},
          shares: %{optional(subject()) => float() | nil}
        }

  @doc "Totals with no traffic: zero counts, zero cost and an empty split."
  @spec empty() :: t()
  def empty do
    %__MODULE__{
      requests: 0,
      errors: 0,
      error_rate: 0.0,
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cost_usd: Decimal.new(0),
      avg_latency_ms: nil,
      by_subject: %{},
      shares: %{}
    }
  end

  @doc """
  Totals of the window out of its grouped rows, with the per-subject split and
  each subject's share of the cost (`nil` when the window cost nothing).
  """
  @spec from_rows([map()]) :: t()
  def from_rows([]), do: empty()

  def from_rows(rows) do
    by_subject =
      rows
      |> Enum.group_by(fn row -> normalize_subject(row.subject_type) end)
      |> Map.new(fn {subject, subject_rows} -> {subject, sum_rows(subject_rows)} end)

    total = sum_rows(rows)
    %__MODULE__{total | by_subject: by_subject, shares: shares(total.cost_usd, by_subject)}
  end

  defp sum_rows(rows) do
    requests = Enum.sum(Enum.map(rows, & &1.requests))
    errors = Enum.sum(Enum.map(rows, & &1.errors))
    latency_samples = Enum.sum(Enum.map(rows, & &1.latency_samples))

    %__MODULE__{
      requests: requests,
      errors: errors,
      error_rate: error_rate(errors, requests),
      prompt_tokens: Enum.sum(Enum.map(rows, & &1.prompt_tokens)),
      completion_tokens: Enum.sum(Enum.map(rows, & &1.completion_tokens)),
      cache_read_tokens: Enum.sum(Enum.map(rows, & &1.cache_read_tokens)),
      cost_usd: Enum.reduce(Enum.map(rows, & &1.cost_usd), Decimal.new(0), &Decimal.add/2),
      avg_latency_ms:
        if(latency_samples == 0,
          do: nil,
          else: Enum.sum(Enum.map(rows, & &1.latency_sum_ms)) / latency_samples
        ),
      by_subject: %{},
      shares: %{}
    }
  end

  defp shares(total_cost, by_subject) do
    if Decimal.equal?(total_cost, Decimal.new(0)) do
      Map.new(Enum.map(by_subject, fn {subject, _} -> {subject, nil} end))
    else
      Map.new(by_subject, fn {subject, totals} ->
        {subject, totals.cost_usd |> Decimal.div(total_cost) |> Decimal.to_float()}
      end)
    end
  end

  @doc "Errors per hundred requests, with one decimal."
  @spec error_rate(non_neg_integer(), non_neg_integer()) :: float()
  def error_rate(_errors, 0), do: 0.0

  def error_rate(errors, requests), do: Float.round(errors / requests * 100, 1)

  # Rows predating the subject dimension carry NULL: they were user traffic.
  defp normalize_subject(nil), do: :user
  defp normalize_subject("user"), do: :user
  defp normalize_subject("service"), do: :service

  # `subject_type` is `varchar(255) NOT NULL DEFAULT 'user'` with NO check
  # constraint, and the writer copies whatever the proxy hands it
  # (`args["subject_type"] || "user"`), so the column can hold a value outside
  # the vocabulary. The split is binary and ONE such row used to raise
  # `FunctionClauseError` inside the bundle — taking the whole activity part,
  # and with it the totals, the chart, "what changed" and the tabs, while the
  # KPI cards kept rendering (they never group by subject). Unknown values are
  # counted as user traffic, which is what the column defaults to.
  defp normalize_subject(_other), do: :user
end
