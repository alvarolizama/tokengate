defmodule Tokengate.Metrics.ActivityBundleFailureTest do
  @moduledoc """
  A part of the period bundle that dies must not take the bundle — or the
  LiveView behind it — down with it.

  The mechanism is `Activity.run_parts/1`: the crash is caught INSIDE the task so
  the part's key survives (an `{:exit, reason}` from `Task.async_stream` carries
  no key at all), the failed part is left out of the result and named in
  `:failed`, and `build_period_bundle/4` fills the gap with an empty value
  instead of raising. On the screen side, `StatsLive.handle_async/3` merges only
  what answered and flags the load, so the previous period stays visible.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Consumer
  alias Tokengate.Metrics.Activity.Totals
  alias TokengateWeb.StatsLive

  @from ~U[2026-12-01 00:00:00Z]
  @to ~U[2026-12-30 00:00:00Z]

  describe "run_parts/1" do
    test "a raising part is reported with its key while the healthy one answers" do
      assert %{series: [:ok], failed: [users: %RuntimeError{message: "boom"}]} =
               Activity.run_parts(
                 users: fn -> raise "boom" end,
                 series: fn -> [:ok] end
               )
    end

    test "a thrown value is caught and keeps its key" do
      assert %{failed: [totals: {:throw, :nope}]} =
               Activity.run_parts(totals: fn -> throw(:nope) end)
    end

    test "an exit is caught and keeps its key" do
      assert %{failed: [totals: {:exit, :boom}]} =
               Activity.run_parts(totals: fn -> exit(:boom) end)
    end

    test "a clean run carries no failures" do
      assert %{totals: 1, users: 2, failed: []} =
               Activity.run_parts(totals: fn -> 1 end, users: fn -> 2 end)
    end

    test "a transient part is retried once and survives" do
      {:ok, agent} = Agent.start_link(fn -> [:raise, :ok] end)

      fun = fn ->
        case Agent.get_and_update(agent, fn [head | tail] -> {head, tail} end) do
          :ok ->
            :recovered

          :raise ->
            raise %Postgrex.Error{postgres: %{pg_code: "57P03"}}
        end
      end

      assert %{totals: :recovered, failed: []} = Activity.run_parts(totals: fun)
    end
  end

  describe "raise_on_failed_parts!/1" do
    test "returns the parts unchanged when nothing failed" do
      parts = %{totals: 1, failed: []}
      assert Activity.raise_on_failed_parts!(parts) == parts
    end

    test "re-raises the original exception from a failed part" do
      assert_raise RuntimeError, "boom", fn ->
        Activity.raise_on_failed_parts!(%{failed: [users: %RuntimeError{message: "boom"}]})
      end
    end
  end

  describe "build_period_bundle/4" do
    test "missing totals degrade to zeroed totals and an unknown source" do
      parts = %{
        users: [consumer("user-1")],
        services: [],
        providers: [],
        series: [:a_bucket],
        failed: [{:totals, %RuntimeError{message: "boom"}}]
      }

      bundle = Activity.build_period_bundle(parts, @from, @to, @to)

      assert bundle.totals == Totals.empty()
      assert bundle.previous == Totals.empty()
      # Nobody can say whether the window was served by the rollup: unknown,
      # not "raw".
      assert bundle.source == nil
      assert bundle.failed == [{:totals, %RuntimeError{message: "boom"}}]
      # The parts that answered are still in the bundle.
      assert bundle.consumers.users == [consumer("user-1")]
      assert bundle.series == [:a_bucket]
    end

    test "a missing consumer part is an empty list, not a crash" do
      parts = %{
        totals: %{totals: Totals.empty(), previous: Totals.empty(), source: :rollup},
        series: [],
        failed: [{:users, %RuntimeError{message: "boom"}}]
      }

      bundle = Activity.build_period_bundle(parts, @from, @to, @to)

      assert bundle.consumers == %{users: [], services: []}
      assert bundle.source == :rollup
      assert Enum.map(bundle.failed, &elem(&1, 0)) == [:users]
    end

    test "an empty part map still yields a whole bundle" do
      bundle = Activity.build_period_bundle(%{failed: []}, @from, @to, @to)

      assert bundle.failed == []
      assert bundle.window == %{from: @from, to: @to, seconds: nil}
      assert bundle.providers == []
      assert bundle.attention == []
    end
  end

  describe "StatsLive.reject_failed_bundle!/1" do
    test "passes a clean bundle through and raises on a failed sentinel" do
      assert StatsLive.reject_failed_bundle!(%{series: [:ok]}) == %{series: [:ok]}

      assert_raise RuntimeError, "boom", fn ->
        StatsLive.reject_failed_bundle!(%{stats_part_failed: %RuntimeError{message: "boom"}})
      end
    end
  end

  describe "StatsLive.handle_async/3" do
    test "a failed part keeps the previous period on screen and flags the load" do
      previous = [%{name: "previous period row"}]

      socket =
        build_socket(%{
          live_action: :index,
          sorts: %{},
          provider_ranking: previous,
          series: previous
        })

      data = %{
        stats_part_failed: %RuntimeError{message: "boom"},
        series: [:fresh]
      }

      assert {:noreply, socket} =
               StatsLive.handle_async(:stats_data, {:ok, {false, data}}, socket)

      assert socket.assigns.load_error == true
      assert socket.assigns.stats_loading == false
      # El aviso dice QUÉ se cayó: sin esto el operador sólo puede reportar
      # "no cargó", y en producción no hay logs a la mano.
      assert socket.assigns.load_error_detail == "boom"
      # The part that answered was merged in...
      assert socket.assigns.series == [:fresh]
      # ...and the one that died still shows the previous period.
      assert socket.assigns.provider_ranking == previous
    end

    test "a clean load merges the new data with no error flag" do
      socket = build_socket(%{live_action: :index, sorts: %{}, series: [:stale]})

      assert {:noreply, socket} =
               StatsLive.handle_async(:stats_data, {:ok, {false, %{series: [:fresh]}}}, socket)

      assert socket.assigns.load_error == false
      assert socket.assigns.load_error_detail == nil
      assert socket.assigns.series == [:fresh]
    end
  end

  # A consumer row shaped like the ones Consumers.fetch/2 returns: Attention
  # reads cost_usd, requests, previous and deltas off every row.
  defp consumer(id) do
    %Consumer{
      dimension: :users,
      id: id,
      label: id,
      sublabel: nil,
      subject_type: :user,
      requests: 1,
      errors: 0,
      error_rate: 0.0,
      prompt_tokens: 0,
      completion_tokens: 0,
      cache_read_tokens: 0,
      cost_usd: Decimal.new(0),
      avg_latency_ms: nil,
      previous: nil,
      deltas: nil
    }
  end

  defp build_socket(assigns) do
    %Phoenix.LiveView.Socket{assigns: Map.put(assigns, :__changed__, %{})}
  end
end
