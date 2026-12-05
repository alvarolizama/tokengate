defmodule Tokengate.Metrics.Activity.Alert do
  @moduledoc """
  One thing worth doing something about, found by `Activity.Attention`.

  The `kind` and the numbers travel; the words are the interface's job, so
  every alert carries what it takes to explain it in `details`.
  """

  defstruct [:kind, :severity, :dimension, :id, :label, :subject_type, :details]

  @type kind :: :breaker_open | :provider_failing | :consumer_spending

  @type severity :: :high | :warning

  @type t :: %__MODULE__{
          kind: kind(),
          severity: severity(),
          dimension: :providers | Activity.Consumer.dimension(),
          id: String.t() | nil,
          label: String.t() | nil,
          subject_type: Activity.Consumer.subject() | nil,
          details: map()
        }
end
