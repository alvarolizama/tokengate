defmodule Tokengate.MCP.Tools.Subjects.TopupsList do
  @moduledoc """
  The top-ups of one subject: how much was bought, how much is left and whether
  it still grants credit.

  Readers: `Tokengate.Credits.Topups.list_for_user/1` / `list_for_service/1`,
  plus `Tokengate.Credits.Topups.consumed_by_topup_ids/1` over the whole list —
  the same functions the Credits screen draws. The remaining amount is the
  second spending path after the monthly cap, so it is reported per top-up and
  summed in `summary/1` of the same module.

  The rows are read in ONE batch: consumption comes from the aggregate reader
  (counter sweep for the whole list, plus ONE grouped log sum for the top-ups
  without a counter row) and `remaining_usd`/`grants_credit?` are then derived
  in memory with the same arithmetic `Tokengate.Credits.Topups` applies. The
  per-row `consumed_usd/1` + `remaining_usd/1` + `grants_credit?/1` chain is
  what this tool used to pay, and it re-read the same counter once per call:
  3 queries per top-up.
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
      topups = topups(subject)
      # One batch read for the WHOLE list: counters first, one grouped log sum
      # for the top-ups without a counter row.
      consumed = Topups.consumed_by_topup_ids(topups)
      now = DateTime.utc_now()

      Common.reply(
        %{
          kind: kind,
          id: id,
          summary: Common.serialize(Topups.summary(subject)),
          topups:
            Enum.map(topups, fn topup ->
              row(topup, Map.get(consumed, topup.id, Decimal.new(0)), now)
            end)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  # Same shape and same arithmetic `Topups.remaining_usd/1` +
  # `Topups.grants_credit?/2` apply, over the consumption already read once.
  defp row(topup, consumed_usd, now) do
    remaining = remaining_usd(topup, consumed_usd)

    %{
      topup: Common.serialize(topup),
      consumed_usd: Common.serialize(consumed_usd),
      remaining_usd: Common.serialize(remaining),
      grants_credit?: grants_credit?(topup, remaining, now)
    }
  end

  defp remaining_usd(topup, consumed_usd) do
    remaining = Decimal.sub(topup.amount_usd, consumed_usd)
    if Decimal.compare(remaining, 0) == :lt, do: Decimal.new(0), else: remaining
  end

  defp grants_credit?(topup, remaining, now) do
    topup.status == "active" and
      (is_nil(topup.expires_at) or DateTime.compare(topup.expires_at, now) == :gt) and
      Decimal.compare(remaining, 0) == :gt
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
