defmodule Tokengate.Metrics.Activity.Consumer do
  @moduledoc """
  One row of "who is consuming": a user, a service, a model or a provider,
  with the same shape whatever the time scale.

  `previous` and `deltas` compare the row with the window before it; both are
  `nil` for a consumer that had no traffic in that window.

  `subject?` marks the row of the subject the bundle was asked for (the
  personal dashboard's own row inside the `top` ranking). It defaults to
  `false`, so every consumer built by the existing rankings keeps its
  meaning.
  """

  defstruct [
    :dimension,
    :id,
    :label,
    :sublabel,
    :subject_type,
    :requests,
    :errors,
    :error_rate,
    :prompt_tokens,
    :completion_tokens,
    :cache_read_tokens,
    :cost_usd,
    :avg_latency_ms,
    :previous,
    :deltas,
    subject?: false
  ]

  @type dimension :: :users | :services | :models | :providers
  @type subject :: :user | :service

  @type previous :: %{requests: non_neg_integer(), cost_usd: Decimal.t()}

  @type deltas :: %{requests: float() | nil, cost_usd: float() | nil}

  @type t :: %__MODULE__{
          dimension: dimension(),
          id: String.t() | nil,
          label: String.t() | nil,
          sublabel: String.t() | nil,
          subject_type: subject() | nil,
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          error_rate: float(),
          prompt_tokens: non_neg_integer(),
          completion_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cost_usd: Decimal.t(),
          avg_latency_ms: float() | nil,
          previous: previous() | nil,
          deltas: deltas() | nil,
          subject?: boolean()
        }
end
