defmodule Tokengate.Proxy.ProviderAdapterUnreadable403Test do
  @moduledoc """
  An unreadable `403` must not disable a credential.

  A body the gateway could not decode (`nil`, the raw string of a non-JSON
  body, an empty map) says nothing about the key: disabling it takes every
  lane of the provider out over a refusal that may be model-, tier- or
  edge-specific. It is a `:server_error` instead, so the breaker — which
  notifies and recovers through its probes — decides. A `401` is unambiguous
  and still disables.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Proxy.ProviderAdapter

  describe "classify_response/2 with a body the gateway could not decode" do
    test "a 403 with no body, raw text or an empty envelope is :server_error" do
      assert :server_error = ProviderAdapter.classify_response(403, nil)
      assert :server_error = ProviderAdapter.classify_response(403, "Forbidden")
      assert :server_error = ProviderAdapter.classify_response(403, %{})
    end

    test "a 401 still disables, readable or not" do
      assert :auth_error = ProviderAdapter.classify_response(401, nil)
      assert :auth_error = ProviderAdapter.classify_response(401, "not json at all")
    end

    test "a readable 403 about the key itself, and the scoped ones, keep their rules" do
      assert :auth_error =
               ProviderAdapter.classify_response(403, %{"message" => "invalid api key"})

      assert :model_not_available =
               ProviderAdapter.classify_response(403, %{"message" => "your tier lacks access"})
    end
  end
end
