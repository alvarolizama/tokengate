defmodule Tokengate.Routing.Strategy do
  @moduledoc """
  Behaviour for route selection strategies.

  A strategy receives the candidate `Tokengate.Providers.ModelRoute` structs
  (each with its `provider_model` preloaded) and an options map, and is
  responsible for selecting a single route plus the API key that should serve
  it — or returning an error when none is available.

  ## Options

  Strategies never call the circuit breaker directly. Instead, the caller
  injects availability through the `:available?` predicate in `opts`:

    * `:api_key_hash`  – opaque binary identifying the API key (used for
      sticky / prompt-cache affinity). May be absent.
    * `:model_id` – binary id of the model being routed. Used as part of the
      sticky key together with `:api_key_hash`.
    * `:available?` – `fn(api_key_id) -> boolean`. Defaults to
      `fn _ -> true end`. The circuit breaker is injected here by the caller.
    * `:exclude_api_key_ids` – key ids the cascade already tried.

  ## Return value

    * `{:ok, route, api_key}` – the selected route and its serving key.
    * `{:error, :no_available_provider}` – no candidate had an eligible key.
  """

  @type candidate :: Tokengate.Providers.ModelRoute.t()

  @callback select(candidates :: [candidate()], opts :: map()) ::
              {:ok, candidate(), Tokengate.Providers.ProviderApiKey.t()}
              | {:error, :no_available_provider}
end
