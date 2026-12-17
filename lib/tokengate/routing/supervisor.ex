defmodule Tokengate.Routing.Supervisor do
  @moduledoc """
  Supervisor for routing-related processes.

  Supervises:

    * `Tokengate.Routing.StickyTracker` – ETS-backed sticky-route GenServer
      (`{api_key_hash, model_id} -> model_route_id`).
    * `Tokengate.Routing.TierCooldown` – ETS-backed per-offer cooldown for
      best-effort tiers (flex/spot) after a 429/5xx.
    * `Tokengate.Routing.CredentialHealth` – ETS-backed soft health tracker
      per API key (slow-key degradation).
    * `Registry` (`Tokengate.Routing.CircuitBreakerRegistry`) – name registry
      for per-key circuit breakers.
    * `Tokengate.Routing.CircuitBreakerManager` – DynamicSupervisor that
      lazily starts one `Tokengate.Routing.CircuitBreaker` per API key.
    * `Tokengate.SmartRouter.SessionPin` – ETS pin
      `{subject_id, session_key} -> destination` (Layer 0).
    * `Tokengate.SmartRouter.DecisionCache` – short-lived ETS cache of
      classifier answers.
    * `Tokengate.Routing.DecisionTaskSupervisor` – isolated, timeout-bounded
      `Task.Supervisor` for the on-demand classifier call.
  """

  use Supervisor

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(_opts) do
    children = [
      {Tokengate.Routing.StickyTracker, name: Tokengate.Routing.StickyTracker},
      {Tokengate.Routing.TierCooldown, name: Tokengate.Routing.TierCooldown},
      {Tokengate.Routing.CredentialHealth, name: Tokengate.Routing.CredentialHealth},
      {Registry, keys: :unique, name: Tokengate.Routing.CircuitBreakerRegistry},
      Tokengate.Routing.CircuitBreakerManager,
      {Tokengate.SmartRouter.SessionPin, name: Tokengate.SmartRouter.SessionPin},
      {Tokengate.SmartRouter.DecisionCache, name: Tokengate.SmartRouter.DecisionCache},
      {Task.Supervisor, name: Tokengate.Routing.DecisionTaskSupervisor},
      {Task.Supervisor, name: Tokengate.Routing.RecoveryTaskSupervisor},
      Tokengate.Routing.RecoveryProber
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
