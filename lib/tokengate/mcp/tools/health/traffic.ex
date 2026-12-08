defmodule Tokengate.MCP.Tools.Health.Traffic do
  @moduledoc """
  Live traffic shape: requests per minute and the realtime summary at two
  horizons.

  Readers: `Tokengate.Logs.requests_per_minute/1` and
  `Tokengate.Logs.realtime_summary/2` — the same two the "En vivo" tab draws.
  Both horizons are reported (5 min and 1 h) because an agent asking «¿está
  caído?» needs to tell a dip from a trend, and one number cannot.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common

  schema do
    field(:minutes, :integer, default: 60, description: "the long horizon, max 1440")
  end

  @impl true
  def execute(params, frame) do
    minutes = params |> Common.integer_param(:minutes, 60) |> max(5) |> min(1440)

    Common.reply(
      %{
        short_window: %{
          seconds: 300,
          summary: Common.serialize(Logs.realtime_summary(%{}, 300))
        },
        long_window: %{
          minutes: minutes,
          summary: Common.serialize(Logs.realtime_summary(%{}, minutes * 60))
        },
        per_minute: Common.serialize(Logs.requests_per_minute(minutes))
      },
      frame
    )
  end
end
