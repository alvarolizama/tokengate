defmodule Tokengate.MCP.Tools.Subjects.ListTool do
  @moduledoc """
  Who is spending, with the cap they are spending it against.

  Readers: `Tokengate.Budgets.list_service_budgets/0` and
  `Tokengate.Budgets.list_member_budgets/1` — the exact budget snapshots the
  Credits screen and the proxy's enforcement agree on, so an agent reading
  «este servicio está al 92 %» sees the same number that will answer 402.

  The spend reported here is the MONTHLY figure debited against the limit, which
  is what the limit applies to; it is not the period's spend. `tokengate_subjects__get`
  carries both. Key counts are deliberately not here: they would be one read
  per row (N+1); `tokengate_subjects__get` answers them for a single subject.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Budgets
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Periods

  @kinds ~w(service user)
  @max_rows 200

  schema do
    field(:kind, {:enum, @kinds}, default: "service")
    field(:timezone, :string, description: "IANA zone that defines the month/day boundaries")
    field(:limit, :integer, default: 50, description: "rows returned, max #{@max_rows}")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, kind} <- Common.dimension_param(params, :kind, @kinds),
         {:ok, tz} <- Common.timezone_param(params) do
      limit = params |> Common.integer_param(:limit, 50) |> max(1) |> min(@max_rows)
      kind = kind || "service"

      Common.reply(
        %{
          kind: kind,
          timezone: tz,
          limit: limit,
          spend_basis:
            "monthly spend debited against the limit (same figure the 402 enforcement uses)",
          rows: rows(kind, tz, limit)
        },
        frame
      )
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp rows("service", _tz, limit) do
    Budgets.list_service_budgets()
    |> Enum.sort_by(& &1.monthly_spend_usd, &desc_decimal/2)
    |> Enum.take(limit)
    |> Enum.map(fn row ->
      %{
        kind: "service",
        id: row.service.id,
        name: row.service.name,
        monthly_spend_usd: row.monthly_spend_usd,
        monthly_limit_usd: row.monthly_limit_usd,
        monthly_pct: row.monthly_pct,
        exhausted: row.exhausted?,
        has_credit: Map.get(row, :has_credit?),
        credit_remaining_usd: Map.get(row, :credit_remaining_usd),
        unlimited: Map.get(row, :unlimited?, false)
      }
      |> Common.serialize()
    end)
  end

  defp rows("user", tz, limit) do
    Budgets.list_member_budgets(tz)
    |> Enum.sort_by(& &1.monthly_spend_usd, &desc_decimal/2)
    |> Enum.take(limit)
    |> Enum.map(fn row ->
      %{
        kind: "user",
        id: row.member.user_id,
        name: row.member.user && row.member.user.name,
        group_id: row.member.group_id,
        group_name: row.member.group && row.member.group.name,
        monthly_spend_usd: row.monthly_spend_usd,
        monthly_limit_usd: row.monthly_limit_usd,
        monthly_pct: row.monthly_pct,
        exhausted: row.exhausted?,
        unlimited: Map.get(row, :unlimited?, false),
        remaining_topup_usd: Map.get(row, :remaining_topup_usd)
      }
      |> Common.serialize()
    end)
  end

  # Nil no es "cero gasto": ordenar por `nil` con `Enum.sort_by/2` a secas
  # mezclaría filas sin dato entre las de gasto real.
  defp desc_decimal(nil, nil), do: true
  defp desc_decimal(nil, _other), do: false
  defp desc_decimal(_left, nil), do: true

  defp desc_decimal(left, right),
    do: Decimal.compare(Decimal.new(to_string(left)), Decimal.new(to_string(right))) != :lt

  @doc false
  def default_timezone, do: Periods.default_timezone()
end
