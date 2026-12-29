defmodule TokengateWeb.StatsFreshnessTest do
  use ExUnit.Case, async: false

  alias TokengateWeb.StatsFreshness

  @tz "Etc/UTC"

  # The rollup raw tail is 3h: "yesterday" is the closed UTC day ending at
  # today's UTC midnight. Now-3h floored to the hour:
  #   * 02:30 UTC -> floor = yesterday 23:00 -> to (00:00) is AFTER the tail
  #   * 03:00 UTC -> floor = today 00:00     -> to equals the tail floor
  @before_boundary ~U[2026-03-10 02:30:00Z]
  @at_boundary ~U[2026-03-10 03:00:00Z]
  @after_boundary ~U[2026-03-10 04:00:00Z]

  describe "structural_ttl/3" do
    test "per-period values" do
      assert StatsFreshness.structural_ttl("today", @after_boundary, @tz) == 60_000
      assert StatsFreshness.structural_ttl("week", @after_boundary, @tz) == 180_000
      assert StatsFreshness.structural_ttl("30d", @after_boundary, @tz) == 300_000
      assert StatsFreshness.structural_ttl("unknown", @after_boundary, @tz) == 60_000
    end

    test "yesterday keeps the short TTL while it overlaps the rollup raw tail" do
      assert StatsFreshness.structural_ttl("yesterday", @before_boundary, @tz) == 60_000
    end

    test "yesterday gets the long TTL at and past the tail boundary" do
      assert StatsFreshness.structural_ttl("yesterday", @at_boundary, @tz) == 600_000
      assert StatsFreshness.structural_ttl("yesterday", @after_boundary, @tz) == 600_000
    end

    test "yesterday boundary holds for a non-UTC timezone (the window is UTC-anchored)" do
      assert StatsFreshness.structural_ttl("yesterday", @before_boundary, "America/Mexico_City") ==
               60_000

      assert StatsFreshness.structural_ttl("yesterday", @after_boundary, "America/Mexico_City") ==
               600_000
    end
  end

  describe "structural_stale_ttl/1" do
    test "single stale grace for every period" do
      for period <- ["today", "yesterday", "week", "30d", "unknown"] do
        assert StatsFreshness.structural_stale_ttl(period) == 600_000
      end
    end
  end

  describe "counters_ttl/1 and counters_stale_ttl/1" do
    test "today gets the short TTL and grace" do
      assert StatsFreshness.counters_ttl("today") == 3_500
      assert StatsFreshness.counters_stale_ttl("today") == 7_000
    end

    test "other canonical periods get the longer TTL and grace" do
      for period <- ["yesterday", "week", "30d"] do
        assert StatsFreshness.counters_ttl(period) == 30_000
        assert StatsFreshness.counters_stale_ttl(period) == 60_000
      end
    end

    test "unknown periods fall back to the today values" do
      assert StatsFreshness.counters_ttl("month") == 3_500
      assert StatsFreshness.counters_stale_ttl("month") == 7_000
    end
  end

  describe "other_canonical_periods/1" do
    test "returns every canonical period except the current one" do
      assert StatsFreshness.other_canonical_periods("today") == ~w(yesterday week 30d)
      assert StatsFreshness.other_canonical_periods("yesterday") == ~w(today week 30d)
      assert StatsFreshness.other_canonical_periods("week") == ~w(today yesterday 30d)
      assert StatsFreshness.other_canonical_periods("30d") == ~w(today yesterday week)
    end
  end

  describe "prewarm_enabled?/0" do
    setup do
      previous = Application.get_env(:tokengate, :stats_period_prewarm)

      on_exit(fn ->
        if previous do
          Application.put_env(:tokengate, :stats_period_prewarm, previous)
        else
          Application.delete_env(:tokengate, :stats_period_prewarm)
        end
      end)

      :ok
    end

    test "follows the enabled flag" do
      Application.put_env(:tokengate, :stats_period_prewarm, enabled: true)
      assert StatsFreshness.prewarm_enabled?()

      Application.put_env(:tokengate, :stats_period_prewarm, enabled: false)
      refute StatsFreshness.prewarm_enabled?()
    end

    test "defaults to enabled when the config is missing" do
      Application.delete_env(:tokengate, :stats_period_prewarm)
      assert StatsFreshness.prewarm_enabled?()
    end

    test "ignores a non-keyword value safely" do
      Application.put_env(:tokengate, :stats_period_prewarm, :not_a_keyword)
      assert StatsFreshness.prewarm_enabled?()
    end
  end
end
