defmodule Tokengate.Providers.ServiceTiersDefaultTest do
  @moduledoc """
  A paid `service_tier` is never the default of a new offer: `priority` costs
  more and is served ahead of Standard traffic, so it has to be picked on
  purpose — on Fireworks too.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Providers.ServiceTiers

  test "every provider opens a new offer on Standard" do
    for key <- ["fireworks-ai", "openrouter", "openai", "custom", nil] do
      assert ServiceTiers.default_for(key) == ""
    end
  end

  test "the paid tiers stay offered, just never preselected" do
    assert "priority" in ServiceTiers.values_for("fireworks-ai")

    for key <- ["fireworks-ai", "openrouter", "openai"] do
      refute ServiceTiers.default_for(key) in ServiceTiers.values_for(key)
    end
  end
end
