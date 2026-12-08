defmodule Tokengate.Limits.Supervisor do
  @moduledoc """
  Supervises the limits subsystem.

  Children:
  - `Tokengate.Limits.Manager` — ETS-backed RPM + concurrency gate.
  - `Tokengate.Limits.TokenBudget` — ETS-backed daily consumption counter per
    upstream offer (`provider_models`), in tokens or dollars, sealed by UTC day.

  The parent application (`Tokengate.Application`) wires this supervisor
  into its supervision tree. Tests start `Tokengate.Limits.Manager` and
  `Tokengate.Limits.TokenBudget` directly via `start_supervised!/1`.
  """

  use Supervisor

  @doc false
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      Tokengate.Limits.Manager,
      Tokengate.Limits.TokenBudget
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
