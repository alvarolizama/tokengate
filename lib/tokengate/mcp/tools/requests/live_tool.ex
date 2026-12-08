defmodule Tokengate.MCP.Tools.Requests.LiveTool do
  @moduledoc """
  What is happening right now: the last N minutes of traffic, the cost drivers
  and the in-flight count.

  Readers: `Tokengate.Logs.realtime_summary/2` (one index range scan over
  `inserted_at`), `Tokengate.Logs.live_cost_drivers/2` (the same minute window,
  grouped) and `Tokengate.Limits.Manager.total_inflight/0` (in memory, not the
  database). No window resolution here on purpose: a live question is answered
  in MINUTES, and `period`/`from` would be a second, confusing time vocabulary.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Limits.Manager
  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common

  # Una "vista en vivo" de más de una hora ya no es en vivo: es el período.
  @max_minutes 60

  schema do
    field(:minutes, :integer,
      default: 15,
      description: "look-back window in minutes, max #{@max_minutes}"
    )
  end

  @impl true
  def execute(params, frame) do
    minutes = params |> Common.integer_param(:minutes, 15) |> max(1) |> min(@max_minutes)
    window_seconds = minutes * 60

    summary = Logs.realtime_summary(%{}, window_seconds)

    Common.reply(
      %{
        window_minutes: minutes,
        summary: Common.serialize(summary),
        cost_drivers: Common.serialize(Logs.live_cost_drivers(minutes, 5)),
        inflight_requests: Manager.total_inflight()
      },
      frame
    )
  end
end
