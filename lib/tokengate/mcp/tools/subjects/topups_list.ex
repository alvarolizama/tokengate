defmodule Tokengate.MCP.Tools.Subjects.TopupsList do
  @moduledoc """
  The top-ups of one subject: how much was bought, how much is left and whether
  it still grants credit.

  Readers: `Tokengate.Credits.Topups.list_for_user/1` / `list_for_service/1`,
  plus `remaining_usd/1`, `consumed_usd/1` and `grants_credit?/1` on each row —
  the same functions the Credits screen draws. The remaining amount is the
  second spending path after the monthly cap, so it is reported per top-up and
  summed in `summary/1` of the same module.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Credits.Topups
  alias Tokengate.MCP.Tools.Analytics.Common

  @kinds ~w(service user)

  schema do
    field(:kind, {:enum, @kinds}, default: "service")
    field(:id, :string, required: true, description: "service_id or user_id")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, kind} <- Common.dimension_param(params, :kind, @kinds),
         {:ok, id} <- subject_id(params) do
      kind = kind || "service"
      subject = subject(kind, id)

      Common.reply(
        %{
          kind: kind,
          id: id,
          summary: Common.serialize(Topups.summary(subject)),
          topups:
            subject
            |> topups()
            |> Enum.map(fn topup ->
              %{
                topup: Common.serialize(topup),
                consumed_usd: Common.serialize(Topups.consumed_usd(topup)),
                remaining_usd: Common.serialize(Topups.remaining_usd(topup)),
                grants_credit?: Topups.grants_credit?(topup)
              }
            end)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp subject("service", id), do: {:service, id}
  defp subject("user", id), do: {:user, id}

  defp topups({:service, id}), do: Topups.list_for_service(id)
  defp topups({:user, id}), do: Topups.list_for_user(id)

  defp subject_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the service_id or user_id whose top-ups to list"}
    end
  end
end
