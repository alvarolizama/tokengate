defmodule Tokengate.Metrics.Activity.Provider do
  @moduledoc """
  One provider row of the activity bundle.

  The credentials' breaker state and in-flight requests are always the current
  ones (they only exist in memory); the traffic is the one of the window the
  bundle was built for.

  `state` is `:up` when every active credential can serve traffic, `:degraded`
  when some credential is open, half-open or in error, and `:down` when no
  active credential is left.
  """

  defstruct [
    :id,
    :name,
    :key,
    :logo_url,
    :state,
    :credentials,
    :requests,
    :errors,
    :error_rate,
    :cost_usd,
    :avg_latency_ms,
    :fallbacks,
    :outages
  ]

  @type state :: :up | :degraded | :down

  @type credential :: %{
          id: String.t(),
          name: String.t() | nil,
          status: String.t(),
          breaker: :closed | :open | :half_open,
          inflight: non_neg_integer()
        }

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t() | nil,
          key: String.t() | nil,
          logo_url: String.t() | nil,
          state: state(),
          credentials: [credential()],
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          error_rate: float(),
          cost_usd: Decimal.t(),
          avg_latency_ms: float() | nil,
          fallbacks: non_neg_integer(),
          outages: nil
        }
end
