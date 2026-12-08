defmodule Tokengate.MCP.Resources.ConfigLimits do
  @moduledoc """
  The limits in force right now, per service, user and group.

  Readers: `Tokengate.Budgets.list_service_budgets/0`, `list_member_budgets/1`
  and `list_group_budgets/1` — the same snapshots the proxy's 402 enforcement
  reads, so what this resource says is what will actually happen to the next
  request.

  No key material and no email: a subject is its `id`, its name and its caps.
  """

  use Anubis.Server.Component,
    type: :resource,
    uri: "tg://config/limits",
    name: "Limits in force",
    mime_type: "application/json"

  alias Anubis.Server.Response
  alias Tokengate.Budgets
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Periods

  @impl true
  def read(params, frame) do
    tz = Map.get(params, "timezone") || Periods.default_timezone()

    payload = %{
      timezone: tz,
      services:
        Budgets.list_service_budgets()
        |> Enum.map(&Common.serialize/1),
      members:
        Budgets.list_member_budgets(tz)
        |> Enum.map(&Common.serialize/1),
      groups:
        Budgets.list_group_budgets(tz)
        |> Enum.map(&Common.serialize/1)
    }

    {:reply, Response.json(Response.resource(), Common.serialize(payload)), frame}
  end
end
