defmodule Tokengate.MCP.Tools.Requests.TopTool do
  @moduledoc """
  The outliers of a window: the most expensive requests, or the failed ones.

  Two readers, both already used by the dashboards:

    * `Tokengate.Logs.list_logs_compact/1` for the rows themselves. The listing
      is newest-first and has no cost ranking, so this tool ranks the newest
      `#{200}` rows of the window and says so in `scanned` — it never claims to
      have ranked a whole month. Writing a new cost-ordered aggregate here
      would put a second source of truth next to the SQL the tables use.
    * `Tokengate.Metrics.Rollup.top_errors/2` for the failure mix, which is the
      fallback distribution by status code (a count per code, not a row list).

  `scanned` and `ranked_within` are part of the answer because "the most
  expensive request of the period" and "of the newest 200 rows" are different
  claims and the caller deserves to know which one it got.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Metrics.Rollup

  @modes ~w(cost failed)
  @scan_rows 200

  schema do
    field(:mode, {:enum, @modes},
      default: "cost",
      description: "cost = most expensive, failed = failed requests"
    )

    field(:period, {:enum, Common.period_labels()}, default: "today")
    field(:from, :string, description: "ISO-8601 window start (custom period)")
    field(:to, :string, description: "ISO-8601 window end (custom period)")
    field(:timezone, :string)
    field(:limit, :integer, default: 10, description: "rows returned, max #{@scan_rows}")
  end

  @impl true
  def execute(params, frame) do
    with {:ok, mode} <- Common.dimension_param(params, :mode, @modes),
         {:ok, window} <- Common.resolve_window(params, "today") do
      rank(mode || "cost", window, params, frame)
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp rank(mode, window, params, frame) do
    limit = params |> Common.integer_param(:limit, 10) |> max(1) |> min(@scan_rows)

    filters =
      %{from: window.from, to: window.to, limit: @scan_rows}
      |> then(fn filters ->
        if mode == "failed", do: Map.put(filters, :status_class, "errors"), else: filters
      end)

    rows =
      filters
      |> Logs.list_logs_compact()
      |> Enum.sort_by(&cost_key/1, :desc)
      |> Enum.take(limit)

    Common.reply(
      %{
        period_resolved: Common.period_resolved(window),
        mode: mode,
        scanned: @scan_rows,
        ranked_within:
          "the newest #{@scan_rows} rows of the window, ranked by provider cost — not the whole window",
        returned: length(rows),
        rows: Common.serialize(rows),
        failure_mix: if(mode == "failed", do: failure_mix(window), else: nil)
      },
      frame
    )
  end

  # `provider_cost_usd` puede venir nil (log viejo o fila sin precio): eso no
  # es "lo más barato", así que va al final y no rompe el comparador.
  defp cost_key(%{provider_cost_usd: nil}), do: Decimal.new(0)
  defp cost_key(%{provider_cost_usd: cost}), do: Decimal.new(to_string(cost))
  defp cost_key(_row), do: Decimal.new(0)

  defp failure_mix(window) do
    Rollup.top_errors(nil, from: window.from, to: window.to, limit: 10)
    |> Common.serialize()
  end
end
