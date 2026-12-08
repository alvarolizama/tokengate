defmodule Tokengate.MCP.Tools.Health.AlertsList do
  @moduledoc """
  Recent notifications and how their delivery went.

  Readers: `Tokengate.Notifications.list_notifications/1` and
  `Tokengate.Observability.destination_delivery_stats/1` — the notifications
  table and the OTLP delivery counters, so «¿se entregó la alerta?» can be
  answered without opening two screens.

  The filters announced here are the two the reader implements (`:event`,
  `:status`); there is no severity column on the notification row, and
  announcing one would answer unfiltered results under a filtered name.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Notifications
  alias Tokengate.Observability

  @max_rows 200

  schema do
    field(:event, :string, description: "only this notification event")
    field(:status, :string, description: "only this delivery status")
    field(:limit, :integer, default: 50, description: "rows returned, max #{@max_rows}")
  end

  @impl true
  def execute(params, frame) do
    limit = params |> Common.integer_param(:limit, 50) |> max(1) |> min(@max_rows)

    filters =
      %{limit: limit}
      |> put_present(params, [:event, :status])

    Common.reply(
      %{
        limit: limit,
        notifications: Common.serialize(Notifications.list_notifications(filters)),
        delivery: Common.serialize(Observability.destination_delivery_stats())
      },
      frame
    )
  end

  defp put_present(filters, params, keys) do
    Enum.reduce(keys, filters, fn key, acc ->
      case Common.param(params, key) do
        nil -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end
end
