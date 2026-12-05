defmodule TokengateWeb.StatsLiveRedesignTest do
  @moduledoc """
  The three blocks that open the live dashboard, rendered over a hand-built
  activity package: the totals band, the attention list and the single chart
  with its metric selector.

  The components are pure — they read the package they are given and fetch
  nothing — so this file needs no database and no LiveView.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Tokengate.Metrics.Activity.Alert
  alias Tokengate.Metrics.Activity.Provider
  alias Tokengate.Metrics.Activity.Totals
  alias TokengateWeb.ActivityAttention
  alias TokengateWeb.ActivityChart
  alias TokengateWeb.ActivityTotals
  alias TokengateWeb.StatsHelpers, as: Stats

  describe "activity_totals/1" do
    test "renders cost, tokens and requests split by subject with their change" do
      html = render_totals(%{requests: 150.0, tokens: nil, errors: nil, cost_usd: -20.0})

      # cost
      assert text(html, "#live-totals-cost-value") == Stats.money(Decimal.new("4.000000"))
      assert text(html, "#live-totals-cost-delta") == "-20.0%"
      assert text(html, "#live-totals-cost-share-user") =~ "75.0%"
      assert text(html, "#live-totals-cost-share-service") =~ "25.0%"

      # tokens
      assert text(html, "#live-totals-tokens-value") == Stats.format_compact(750)
      assert text(html, "#live-totals-tokens-share-user") =~ "80.0%"
      assert text(html, "#live-totals-tokens-share-service") =~ "20.0%"

      # requests
      assert text(html, "#live-totals-requests-value") == Stats.format_number(5)
      assert text(html, "#live-totals-requests-delta") == "+150.0%"
      assert text(html, "#live-totals-requests-share-user") =~ "80.0%"
      assert text(html, "#live-totals-requests-share-service") =~ "20.0%"
    end

    test "a change without a baseline renders an em dash, never a zero" do
      html = render_totals(%{requests: nil, tokens: nil, errors: nil, cost_usd: nil})

      assert text(html, "#live-totals-cost-delta") == "—"
      assert text(html, "#live-totals-tokens-delta") == "—"
      assert text(html, "#live-totals-requests-delta") == "—"
    end

    test "counts requests in flight, providers up and down and open breakers" do
      html = render_totals(%{requests: 150.0, tokens: nil, errors: nil, cost_usd: -20.0})

      assert text(html, "#live-totals-inflight-value") == Stats.format_number(3)
      assert text(html, "#live-totals-providers-up") == "1 up"
      assert text(html, "#live-totals-providers-down") == "1 down"
      assert text(html, "#live-totals-breakers-value") == "1 open"

      # The previous window travels with the band: it is the delta's baseline.
      assert html =~ ~s{title="#{Stats.money(previous().cost_usd)}"}
    end
  end

  describe "activity_attention/1" do
    test "says everything is in order when there is nothing to report" do
      html =
        render_component(&ActivityAttention.activity_attention/1, %{
          id: "live-attention",
          alerts: []
        })

      assert text(html, "#live-attention-clear") =~ "Everything is in order"
      assert text(html, "#live-attention-count") == "0"
      refute html =~ "live-attention-alert-0"
    end

    test "renders one row per alert with its severity, label and details" do
      alerts = [
        %Alert{
          kind: :breaker_open,
          severity: :high,
          dimension: :providers,
          id: "p1",
          label: "Alpha",
          details: %{credential_id: "c1", credential_name: "key 1"}
        },
        %Alert{
          kind: :consumer_spending,
          severity: :warning,
          dimension: :services,
          id: "s1",
          label: "Batch",
          subject_type: :service,
          details: %{
            cost_usd: Decimal.new("9.000000"),
            previous_cost_usd: Decimal.new("2.000000"),
            factor: 4.5
          }
        }
      ]

      html =
        render_component(&ActivityAttention.activity_attention/1, %{
          id: "live-attention",
          alerts: alerts
        })

      assert text(html, "#live-attention-count") == "2"
      refute html =~ "live-attention-clear"

      assert text(html, "#live-attention-alert-0-label") == "Alpha"
      assert text(html, "#live-attention-alert-0-severity") == "High"
      assert text(html, "#live-attention-alert-0-details") =~ "Circuit breaker opened"
      assert text(html, "#live-attention-alert-0-details") =~ "key 1"

      assert text(html, "#live-attention-alert-1-label") == "Batch"
      assert text(html, "#live-attention-alert-1-severity") == "Warning"
      assert text(html, "#live-attention-alert-1-details") =~ "Spend $9.0000"
      assert text(html, "#live-attention-alert-1-details") =~ "4.5×"
    end
  end

  describe "activity_chart/1" do
    test "draws the 60 baseline bars with an empty series" do
      html = render_chart([])

      assert bar_count(html) == 60
      assert text(html, "#live-chart-empty") =~ "no traffic"
      refute html =~ "live-chart-bar-59-users"
    end

    test "stacks users over services for the selected metric and highlights it" do
      html = render_chart(chart_series())

      # 3 user requests and 1 service request in the last minute: 75% / 25% of
      # the busiest minute. The first bucket carries no traffic.
      assert attribute(html, "#live-chart-bar-1-users", "style") == "height: 75.0%"
      assert attribute(html, "#live-chart-bar-1-services", "style") == "height: 25.0%"
      # The quiet minute keeps its slot, with no segments stacked on it.
      assert html =~ ~r/id="live-chart-bar-0"/
      refute html =~ ~s{id="live-chart-bar-0-users"}
      refute html =~ "live-chart-empty"
    end

    test "the selector offers the three metrics through the chart_metric event" do
      html = render_chart(chart_series())

      assert length(Regex.scan(~r/phx-click="chart_metric"/, html)) == 3

      for metric <- ~w(requests tokens cost) do
        assert html =~ ~s{phx-value-metric="#{metric}"}
        assert html =~ ~s{id="live-chart-metric-#{metric}"}
      end

      assert html =~ ~r/id="live-chart-metric-requests"[^>]*btn-primary/
      assert html =~ ~r/id="live-chart-metric-tokens"[^>]*btn-ghost/
      assert html =~ ~r/id="live-chart-metric-cost"[^>]*btn-ghost/
    end

    test "renders the cost bucket with its dollar value" do
      html =
        render_component(&ActivityChart.activity_chart/1, %{
          id: "live-chart",
          series: chart_series(),
          metric: :cost
        })

      assert html =~ ~r/id="live-chart-metric-cost"[^>]*btn-primary/
      assert attribute(html, "#live-chart-bar-1-users", "style") == "height: 75.0%"
      assert attribute(html, "#live-chart-bar-1", "title") =~ "$1.0000"
    end
  end

  ## Fixtures ---------------------------------------------------------------

  defp render_totals(deltas) do
    render_component(&ActivityTotals.activity_totals/1, %{
      id: "live-totals",
      totals: totals(),
      previous: previous(),
      deltas: deltas,
      providers: providers()
    })
  end

  defp render_chart(series) do
    render_component(&ActivityChart.activity_chart/1, %{
      id: "live-chart",
      series: series,
      metric: :requests
    })
  end

  defp totals do
    Totals.from_rows([
      %{
        subject_type: "user",
        requests: 4,
        errors: 0,
        latency_sum_ms: 1_000,
        latency_samples: 4,
        prompt_tokens: 400,
        completion_tokens: 200,
        cache_read_tokens: 0,
        cost_usd: Decimal.new("3.000000")
      },
      %{
        subject_type: "service",
        requests: 1,
        errors: 0,
        latency_sum_ms: 200,
        latency_samples: 1,
        prompt_tokens: 100,
        completion_tokens: 50,
        cache_read_tokens: 0,
        cost_usd: Decimal.new("1.000000")
      }
    ])
  end

  defp previous do
    Totals.from_rows([
      %{
        subject_type: "user",
        requests: 2,
        errors: 0,
        latency_sum_ms: 500,
        latency_samples: 2,
        prompt_tokens: 100,
        completion_tokens: 50,
        cache_read_tokens: 0,
        cost_usd: Decimal.new("2.000000")
      }
    ])
  end

  defp providers do
    [
      %Provider{
        id: "p1",
        name: "Alpha",
        state: :up,
        credentials: [
          %{id: "c1", name: "k1", status: "active", breaker: :closed, inflight: 2}
        ],
        requests: 4,
        errors: 0,
        error_rate: 0.0,
        cost_usd: Decimal.new("3.000000")
      },
      %Provider{
        id: "p2",
        name: "Beta",
        state: :down,
        credentials: [
          %{id: "c2", name: "k2", status: "active", breaker: :open, inflight: 1}
        ],
        requests: 1,
        errors: 1,
        error_rate: 100.0,
        cost_usd: Decimal.new("1.000000")
      }
    ]
  end

  # Two minutes of the hour: a quiet one and the last one, with traffic on both
  # subjects.
  defp chart_series do
    [
      bucket(~N[2026-12-05 19:00:00]),
      bucket(~N[2026-12-05 19:01:00], user: {3, 300, "0.750000"}, service: {1, 100, "0.250000"})
    ]
  end

  defp bucket(minute, opts \\ []) do
    %{
      minute: minute,
      by_subject: %{
        user: subject(Keyword.get(opts, :user)),
        service: subject(Keyword.get(opts, :service))
      }
    }
  end

  defp subject(nil), do: %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}

  defp subject({requests, tokens, cost_usd}),
    do: %{requests: requests, tokens: tokens, cost_usd: Decimal.new(cost_usd)}

  ## Helpers ----------------------------------------------------------------

  defp text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.trim()
  end

  defp attribute(html, selector, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp bar_count(html), do: length(Regex.scan(~r/id="live-chart-bar-\d+"/, html))
end
