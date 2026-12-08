defmodule Tokengate.MCP.Tools.Config.RouterStatus do
  @moduledoc """
  The SmartRouter's active configuration: version, presets, baseline and shadow
  mode.

  Reader: `Tokengate.SmartRouter.Config.get/0` — the configuration the proxy
  actually routes with, not a copy. No window, no period: this is a state
  question, not a traffic question (`tokengate_router__analytics` answers the traffic).
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.SmartRouter.Config

  schema do
    # Sin entradas: el estado activo es uno solo.
  end

  @impl true
  def execute(_params, frame) do
    Common.reply(%{config: Common.serialize(Config.get())}, frame)
  end
end
