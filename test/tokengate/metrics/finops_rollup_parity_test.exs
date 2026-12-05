defmodule Tokengate.Metrics.FinopsRollupParityTest do
  @moduledoc """
  Parity between the rollup-backed FinOps reads (`Rollup.finops_*`) and the
  raw `request_logs` path, plus the guarantees that make the rollup
  trustworthy at all:

    * `aggregate_hours/2` writes the four FinOps dimensions (subject_type,
      service_id, request_type, agent_type) and the upsert is idempotent;
    * for a CLOSED, fully covered window, every rollup-backed FinOps read
      returns the same numbers as the raw implementation (requests, cost,
      tokens, errors and the per-subject rows);
    * a window the rollup does not own (a raw hour with no bucket, or a
      bucket aggregated before the dimensions existed) falls back to raw;
    * `backfill_gap/1` converges the days aggregated before the migration.

  `async: false` — the tests flip the global `:stats_rollup` flag.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Providers
  alias Tokengate.Repo

  import Ecto.Query

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  # ---------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------

  defp unique, do: System.unique_integer([:positive])

  defp user_fixture(name) do
    {:ok, user} =
      Accounts.register_user(%{
        email: "finops-rollup-#{unique()}@example.com",
        name: name,
        password: "ValidPassword123"
      })

    user
  end

  defp member_fixture(name) do
    {:ok, group} = Accounts.create_group(%{name: "FinOps Rollup Group #{unique()}"})
    user = user_fixture(name)
    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user}
  end

  defp service_fixture(name) do
    {:ok, service} = Accounts.create_service(%{name: name})
    service
  end

  defp model_fixture(name) do
    {:ok, model} =
      Providers.create_model(%{"name" => "#{name}-#{unique()}", "context_window" => 128_000})

    model
  end

  defp provider_fixture(name) do
    {:ok, provider} =
      Providers.create_provider(%{
        "name" => "#{name} #{unique()}",
        "base_url" => "http://finops-rollup-#{unique()}.test"
      })

    provider
  end

  defp log!(inserted_at, attrs) do
    {:ok, log} =
      attrs
      |> Map.new()
      |> Map.put_new(:model_requested, "gpt-4")
      |> Map.put(:inserted_at, inserted_at)
      |> Logs.log_request()

    log
  end

  defp dec!(value), do: Decimal.new(value)

  defp at(day, time), do: DateTime.new!(day, time, "Etc/UTC")

  # Same bound the rollup half stops at (`Rollup`'s `@rollup_tail_hours`).
  defp rollup_tail_floor do
    dt = DateTime.utc_now() |> DateTime.add(-3 * 3600, :second)
    %{dt | minute: 0, second: 0, microsecond: {0, 0}}
  end

  defp enable_hybrid! do
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    :ok
  end

  defp with_hybrid(hybrid?, fun) do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: hybrid?)

    try do
      fun.()
    after
      Application.put_env(:tokengate, :stats_rollup, original)
    end
  end

  # ---------------------------------------------------------------------
  # Dataset: two closed days, users AND services, several request types
  # and agents, plus the classifier's own billed call.
  # ---------------------------------------------------------------------

  defp seed! do
    {member_a, user_a} = member_fixture("FinOps Rollup User A")
    {member_b, user_b} = member_fixture("FinOps Rollup User B")
    service_1 = service_fixture("FinOps Rollup Service One")
    service_2 = service_fixture("FinOps Rollup Service Two")
    model = model_fixture("finops-rollup-model")
    provider = provider_fixture("FinOps Rollup Provider")

    day1 = Date.add(Date.utc_today(), -3)
    day2 = Date.add(Date.utc_today(), -2)

    # 1 — user A, chat, recovered fallback (200 over an upstream 500).
    log!(at(day1, ~T[10:05:00]), %{
      group_member_id: member_a.id,
      user_id: user_a.id,
      subject_type: "user",
      model_id: model.id,
      provider_id: provider.id,
      request_type: "chat",
      agent_type: "claude-code",
      status_code: 200,
      provider_status_code: 500,
      prompt_tokens: 100,
      completion_tokens: 50,
      cache_read_tokens: 10,
      cache_creation_tokens: 5,
      cost_usd: dec!("1.000000"),
      latency_ms: 500,
      prompt_tokens_saved_est: 7
    })

    # 2 — user B, chat, upstream error.
    log!(at(day1, ~T[11:15:00]), %{
      group_member_id: member_b.id,
      user_id: user_b.id,
      subject_type: "user",
      request_type: "chat",
      agent_type: "cursor",
      status_code: 500,
      prompt_tokens: 200,
      completion_tokens: 100,
      cost_usd: dec!("2.000000"),
      latency_ms: 1000
    })

    # 3 — service 1, embeddings, thinking.
    log!(at(day2, ~T[09:30:00]), %{
      service_id: service_1.id,
      subject_type: "service",
      model_id: model.id,
      provider_id: provider.id,
      request_type: "embeddings",
      agent_type: "api",
      status_code: 200,
      prompt_tokens: 300,
      completion_tokens: 120,
      cost_usd: dec!("3.000000"),
      think: true
    })

    # 4 — service 1, chat, local cache hit paid from a top-up.
    log!(at(day2, ~T[09:45:00]), %{
      service_id: service_1.id,
      subject_type: "service",
      request_type: "chat",
      agent_type: "api",
      status_code: 200,
      prompt_tokens: 400,
      completion_tokens: 200,
      cache_read_tokens: 50,
      cost_usd: dec!("4.000000"),
      latency_ms: 800,
      cache_hit: true,
      credit_topup_id: Ecto.UUID.generate()
    })

    # 5 — service 2, chat, effort applied (reasoning variant).
    log!(at(day2, ~T[23:30:00]), %{
      service_id: service_2.id,
      subject_type: "service",
      request_type: "chat",
      agent_type: "vscode",
      status_code: 200,
      prompt_tokens: 500,
      completion_tokens: 250,
      cost_usd: dec!("5.000000"),
      latency_ms: 1200,
      effort_applied: "high"
    })

    # 6 — the classifier's own billed call: not served traffic.
    log!(at(day2, ~T[09:31:00]), %{
      group_member_id: member_a.id,
      user_id: user_a.id,
      subject_type: "user",
      model_id: model.id,
      provider_id: provider.id,
      request_type: "router_decision",
      agent_type: "api",
      status_code: 200,
      prompt_tokens: 10,
      completion_tokens: 5,
      cost_usd: dec!("0.250000")
    })

    %{
      from: at(day1, ~T[00:00:00]),
      to: at(Date.add(day2, 1), ~T[00:00:00]),
      day1: day1,
      day2: day2,
      member_a: member_a,
      member_b: member_b,
      user_a: user_a,
      user_b: user_b,
      service_1: service_1,
      service_2: service_2,
      model: model,
      provider: provider
    }
  end

  defp window(data), do: [from: data.from, to: data.to]

  # ---------------------------------------------------------------------
  # Every FinOps read, keyed the same way in both paths.
  # ---------------------------------------------------------------------

  defp read_finops(opts) do
    service_id = Keyword.fetch!(opts, :service_id)
    opts = Keyword.delete(opts, :service_id)

    %{
      overview: Rollup.finops_overview(opts),
      series: Rollup.finops_subject_series(Keyword.put(opts, :granularity, :day)),
      hourly_series: Rollup.finops_subject_series(Keyword.put(opts, :granularity, :hour)),
      request_types: Rollup.finops_request_type_breakdown(opts),
      # Both are ranked by cost and ties are not ordered by the DB, so sort
      # before comparing: the NUMBERS are what must match.
      subjects: Rollup.finops_subject_scatter(opts) |> sort_by_key(&subject_key/1),
      models: Rollup.finops_entity_scatter(:model, opts) |> sort_by_key(&entity_key/1),
      providers: Rollup.finops_entity_scatter(:provider, opts) |> sort_by_key(&entity_key/1),
      service_summary:
        Rollup.service_finops_summary(service_id, opts)
        |> Map.update!(:by_model, &sort_by_key(&1, fn row -> to_string(row.model_name) end)),
      service_series:
        Rollup.service_finops_series(service_id, Keyword.put(opts, :granularity, :day))
    }
  end

  defp subject_key(row), do: {row.subject_type, to_string(row.subject_id)}

  defp entity_key(row), do: to_string(row.entity_id)

  defp sort_by_key(rows, fun), do: Enum.sort_by(rows, fun)

  defp assert_equivalent(left, right, path \\ "$")

  defp assert_equivalent(%Decimal{} = left, %Decimal{} = right, path) do
    assert Decimal.compare(left, right) == :eq, "#{path}: expected #{left}, got #{right}"
  end

  defp assert_equivalent(%DateTime{} = left, %DateTime{} = right, path) do
    assert DateTime.compare(left, right) == :eq, "#{path}: #{left} != #{right}"
  end

  defp assert_equivalent(%Date{} = left, %Date{} = right, path) do
    assert Date.compare(left, right) == :eq, "#{path}: #{left} != #{right}"
  end

  defp assert_equivalent(left, right, path) when is_map(left) and is_map(right) do
    assert Enum.sort(Map.keys(left)) == Enum.sort(Map.keys(right)),
           "#{path}: key mismatch #{inspect(Map.keys(left))} vs #{inspect(Map.keys(right))}"

    Enum.each(Map.keys(left), fn key ->
      assert_equivalent(Map.fetch!(left, key), Map.fetch!(right, key), "#{path}.#{key}")
    end)
  end

  defp assert_equivalent(left, right, path) when is_list(left) and is_list(right) do
    assert length(left) == length(right),
           "#{path}: expected #{length(left)} rows, got #{length(right)}"

    left
    |> Enum.zip(right)
    |> Enum.with_index()
    |> Enum.each(fn {{l, r}, index} -> assert_equivalent(l, r, "#{path}[#{index}]") end)
  end

  defp assert_equivalent(left, right, path) do
    assert left == right, "#{path}: expected #{inspect(left)}, got #{inspect(right)}"
  end

  defp snapshot(rows) do
    rows
    |> Enum.map(fn row ->
      {row.day, row.hour_utc, row.user_id, row.group_member_id, row.model_id, row.provider_id,
       row.subject_type, row.service_id, row.request_type, row.agent_type, row.request_count,
       row.error_count, row.prompt_tokens, row.completion_tokens, row.cost_micro,
       row.error_cost_micro, row.billable_request_count, row.fallback_recovered_count,
       row.think_count, row.think_cost_micro, row.think_cost_ok_micro,
       row.think_completion_tokens, row.local_cache_hit_count, row.topup_count,
       row.topup_cost_micro, row.prompt_tokens_saved_est, row.decision_count,
       row.decision_cost_micro, row.router_decision_cost_micro}
    end)
    |> Enum.sort()
  end

  defp rollup_rows(%{from: from, to: to}) do
    Repo.all(
      from(m in RequestMetricsHourly,
        where: m.hour_utc >= ^from and m.hour_utc < ^to,
        order_by: [m.hour_utc, m.user_id, m.model_id, m.request_type]
      )
    )
  end

  # ---------------------------------------------------------------------
  # (a) Dimensions + idempotency
  # ---------------------------------------------------------------------

  describe "HourlyAggregate.aggregate_hours/2" do
    test "writes the FinOps dimensions and re-aggregating yields the same rows" do
      data = seed!()

      {:ok, rows_written} = HourlyAggregate.aggregate_hours(data.from, data.to)
      assert rows_written > 0

      rows = rollup_rows(data)

      assert Enum.all?(rows, &(&1.subject_type in ["user", "service"]))
      assert Enum.any?(rows, &(&1.request_type == "embeddings"))
      assert Enum.any?(rows, &(&1.agent_type == "cursor"))
      assert Enum.any?(rows, &(&1.service_id == data.service_1.id))
      assert Enum.any?(rows, &(&1.subject_type == "user" and is_binary(&1.user_id)))

      decision = Enum.find(rows, &(&1.request_type == "router_decision"))
      assert decision.decision_count == 1
      assert decision.request_count == 0
      assert decision.decision_cost_micro == 250_000

      before = snapshot(rows)

      {:ok, rows_written_again} = HourlyAggregate.aggregate_hours(data.from, data.to)
      assert rows_written_again == rows_written
      assert snapshot(rollup_rows(data)) == before
    end
  end

  # ---------------------------------------------------------------------
  # (b) Reconciliation against the raw implementation
  # ---------------------------------------------------------------------

  describe "rollup-backed FinOps reads" do
    test "return the same numbers as the raw path for a closed, covered window" do
      data = seed!()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)

      opts = Keyword.put(window(data), :service_id, data.service_1.id)

      raw = with_hybrid(false, fn -> read_finops(opts) end)

      enable_hybrid!()
      from_rollup = read_finops(opts)

      assert_equivalent(raw, from_rollup)

      # Pin the absolute numbers too: parity alone would also hold if both
      # paths were wrong.
      overall = from_rollup.overview.overall
      assert overall.requests == 5
      assert Decimal.compare(overall.cost_usd, dec!("15.000000")) == :eq
      # Same SCALE as the raw `SUM(numeric(12,6))`: the CSV export prints the
      # Decimal verbatim, so `15` and `15.000000` are not interchangeable.
      assert Decimal.to_string(overall.cost_usd) == "15.000000"
      assert overall.prompt_tokens == 1500
      assert overall.completion_tokens == 720
      assert overall.error_requests == 1
      assert Decimal.compare(overall.error_cost_usd, dec!("2.000000")) == :eq
      assert overall.think_requests == 2
      assert Decimal.compare(overall.think_cost_usd, dec!("8.000000")) == :eq
      assert overall.local_cache_hits == 1
      assert overall.topup_requests == 1
      assert Decimal.compare(overall.topup_cost_usd, dec!("4.000000")) == :eq
      assert overall.fallback_recovered_count == 1
      assert overall.prompt_tokens_saved_est == 7
      # Decision row: the classifier's own 0.25 is reported once, never as
      # served cost.
      assert Decimal.compare(overall.router_decision_cost_usd, dec!("0.250000")) == :eq

      assert from_rollup.overview.users.requests == 2
      assert from_rollup.overview.services.requests == 3
      assert from_rollup.overview.users.active_subjects == 2
      assert from_rollup.overview.services.active_subjects == 2
      assert length(from_rollup.subjects) == 4
      assert length(from_rollup.request_types) == 2
    end

    test "merge the closed rollup half with the raw tail" do
      data = seed!()
      tail_floor = rollup_tail_floor()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)
      enable_hybrid!()

      # A live row inside the last 3 h: NOT in the rollup, must come from the
      # raw edge of the union.
      log!(DateTime.add(DateTime.utc_now(), -1800, :second), %{
        group_member_id: data.member_a.id,
        user_id: data.user_a.id,
        subject_type: "user",
        request_type: "chat",
        status_code: 200,
        cost_usd: dec!("2.500000")
      })

      opts = [from: data.from, to: DateTime.utc_now() |> DateTime.truncate(:second)]

      assert DateTime.compare(tail_floor, data.to) == :gt
      from_rollup = read_finops(Keyword.put(opts, :service_id, data.service_1.id))

      raw =
        with_hybrid(false, fn ->
          read_finops(Keyword.put(opts, :service_id, data.service_1.id))
        end)

      assert_equivalent(raw, from_rollup)
      assert from_rollup.overview.overall.requests == 6
      assert Decimal.compare(from_rollup.overview.overall.cost_usd, dec!("17.500000")) == :eq
    end

    test "answer from the rollup, not from request_logs" do
      data = seed!()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)
      enable_hybrid!()

      baseline = Rollup.finops_overview(window(data)).overall

      # Tamper a measure the coverage guard does NOT reconcile (it only
      # compares request counts). The rollup answer must move — proof that
      # the reads come from `request_metrics_hourly` — while the raw answer
      # stays the same.
      {_, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly,
            where: m.hour_utc == ^DateTime.new!(data.day1, ~T[10:00:00])
          ),
          inc: [cost_micro: 1_000_000]
        )

      tampered = Rollup.finops_overview(window(data)).overall
      assert Decimal.compare(tampered.cost_usd, Decimal.add(baseline.cost_usd, dec!("1"))) == :eq

      raw = with_hybrid(false, fn -> Rollup.finops_overview(window(data)).overall end)
      assert Decimal.compare(raw.cost_usd, baseline.cost_usd) == :eq
    end
  end

  # ---------------------------------------------------------------------
  # (c) Fallback
  # ---------------------------------------------------------------------

  describe "fallback" do
    test "a window with a raw hour the rollup does not own is read raw" do
      data = seed!()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)
      enable_hybrid!()

      # Late-arriving row in an hour the rollup already wrote: the rollup
      # cannot have it, so the rollup half disagrees with the raw count and
      # the whole window is answered raw.
      log!(at(data.day1, ~T[10:30:00]), %{
        group_member_id: data.member_a.id,
        user_id: data.user_a.id,
        subject_type: "user",
        request_type: "chat",
        status_code: 200,
        cost_usd: dec!("10.000000")
      })

      result = Rollup.finops_overview(window(data))
      raw = with_hybrid(false, fn -> Rollup.finops_overview(window(data)) end)

      assert_equivalent(raw, result)
      assert result.overall.requests == 6
      assert Decimal.compare(result.overall.cost_usd, dec!("25.000000")) == :eq
      # The late row is a user, not a service.
      assert result.users.requests == 3
    end

    test "a bucket with NULL subject_type forces the raw path" do
      data = seed!()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)
      enable_hybrid!()

      # Pre-migration shape: the bucket exists but carries no subject kind.
      # Its request_count still reconciles, so ONLY the NULL-dimension check
      # can catch it — and a naive rollup read would drop the user/service
      # split entirely.
      {_, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly, where: m.day == ^data.day1),
          set: [subject_type: nil]
        )

      result = Rollup.finops_overview(window(data))
      raw = with_hybrid(false, fn -> Rollup.finops_overview(window(data)) end)

      assert_equivalent(raw, result)
      assert result.users.requests == 2
      assert result.services.requests == 3
    end
  end

  # ---------------------------------------------------------------------
  # (d) Self-healing of pre-migration rows
  # ---------------------------------------------------------------------

  describe "backfill_gap/1" do
    test "re-aggregates a day whose buckets predate the FinOps dimensions" do
      data = seed!()
      {:ok, _} = HourlyAggregate.aggregate_hours(data.from, data.to)

      {_, _} =
        Repo.update_all(
          from(m in RequestMetricsHourly, where: m.day == ^data.day1),
          set: [subject_type: nil]
        )

      assert data.day1 in HourlyAggregate.stale_dimension_days()

      {:ok, result} = HourlyAggregate.backfill_gap()

      assert result.dimension_days >= 1
      assert result.dimension_rows > 0
      refute data.day1 in HourlyAggregate.stale_dimension_days()
      assert Enum.all?(rollup_rows(data), &(&1.subject_type in ["user", "service"]))
    end
  end
end
