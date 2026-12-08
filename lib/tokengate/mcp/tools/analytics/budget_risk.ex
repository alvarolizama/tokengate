defmodule Tokengate.MCP.Tools.Analytics.BudgetRisk do
  @moduledoc """
  Who is about to hit their cap: monthly spend, limit, % used, top-up
  remaining and whether ANY spending path is left (`has_path?`), for members,
  services and groups.

  Readers: `Budgets.list_member_budgets/1`, `list_service_budgets/0`,
  `list_group_budgets/1` and `count_exhausted/1` — the exact budget snapshot
  the Credits screen and the monthly enforcement agree on. `has_path?` is the
  negation of the reader's own `exhausted?` (no new policy decided here: it
  is what the proxy answers 402 to).
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Budgets
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Periods

  schema do
    field(:timezone, :string)
    # Sólo devuelve rows at/above this % of their monthly limit (0 incluye todo).
    field(:min_pct, :integer, default: 0)
  end

  @impl true
  def execute(params, frame) do
    tz = Common.param(params, :timezone) || Periods.default_timezone()
    min_pct = Common.integer_param(params, :min_pct, 0)

    case DateTime.now(tz) do
      {:ok, _} ->
        member_budgets = Budgets.list_member_budgets(tz)
        service_budgets = Budgets.list_service_budgets()
        group_budgets = Budgets.list_group_budgets(tz)

        Common.reply(
          %{
            timezone: tz,
            members:
              Enum.filter(member_budgets, &at_or_above?(&1.monthly_pct, min_pct))
              |> Enum.map(&member_row/1),
            services:
              Enum.filter(service_budgets, &at_or_above?(&1.monthly_pct, min_pct))
              |> Enum.map(&service_row/1),
            groups:
              Enum.filter(group_budgets, &at_or_above?(&1.monthly_pct, min_pct))
              |> Enum.map(&group_row/1),
            exhausted_count: Budgets.count_exhausted(tz)
          },
          frame
        )

      {:error, _} ->
        Common.error_reply("unknown timezone `#{inspect(tz)}` (IANA name expected)", frame)
    end
  end

  # Un % nil no nivela: "sin límite" no da por encima de min_pct — pero
  # min_pct 0 es "todo", así que con 0 también entra (sin límite vale 0%).
  defp at_or_above?(nil, 0), do: true
  defp at_or_above?(nil, _min_pct), do: false
  defp at_or_above?(pct, min_pct), do: pct >= min_pct

  # No emails: el usuario sale por id/nombre (PII no sale por el MCP).
  defp member_row(b) do
    member = b.member

    %{
      member_id: member.id,
      user_id: member.user_id,
      user_name: member.user && member.user.name,
      group_id: member.group_id,
      group_name: member.group && member.group.name,
      monthly_spend_usd: b.monthly_spend_usd,
      real_monthly_spend_usd: b.real_monthly_spend_usd,
      monthly_limit_usd: b.monthly_limit_usd,
      monthly_pct: b.monthly_pct,
      daily_spend_usd: b.daily_spend_usd,
      credit_remaining_usd: b.credit_remaining_usd,
      remaining_topup_usd: b.remaining_topup_usd,
      unlimited?: b.unlimited?,
      # `exhausted?` del lector ES el criterio 402 del proxy; has_path? es su
      # negación, no una decisión nueva de este tool.
      has_path?: not b.exhausted?
    }
  end

  defp service_row(b) do
    %{
      service_id: b.service.id,
      service_name: b.service.name,
      monthly_spend_usd: b.monthly_spend_usd,
      monthly_limit_usd: b.monthly_limit_usd,
      monthly_pct: b.monthly_pct,
      has_path?: not b.exhausted?
    }
  end

  defp group_row(b) do
    %{
      group_id: b.group.id,
      group_name: b.group.name,
      member_count: b.member_count,
      monthly_spend_usd: b.monthly_spend_usd,
      real_monthly_spend_usd: b.real_monthly_spend_usd,
      monthly_limit_usd: b.monthly_limit_usd,
      monthly_pct: b.monthly_pct,
      has_unlimited?: b.has_unlimited?
    }
  end
end
