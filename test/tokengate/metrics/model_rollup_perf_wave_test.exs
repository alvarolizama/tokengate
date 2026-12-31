defmodule Tokengate.Metrics.ModelRollupPerfWaveTest do
  @moduledoc """
  Performance wave (WS5) — data layer:

  * P-DB 2: the four rollup readers of the model detail (`rollup_member_for_model_rows`,
    `rollup_group_for_model_rows`, `rollup_service_for_model_rows`,
    `rollup_daily_provider_for_model_rows`) now bound `day` through the existing
    `rollup_day_bounds/3`, so `request_metrics_hourly_model_idx (day, hour_utc,
    model_id)` can be used. The tests assert the emitted SQL carries the `day`
    predicate and that the numbers are unchanged.
  * P-DB 1: `Rollup.breakdown_by_provider_for_model/2` aggregates the raw scan by
    the columns of `request_logs` first and resolves the catalog after. The
    legacy single-pass query is kept here verbatim as `legacy_breakdown/2` and
    the two are compared row by row (keys + values) over adversarial fixtures
    (an offer without `upstream_model` with two different `model_responded`
    values, `credential_name` present/absent, two providers, other model, rows
    out of the window).
  """

  # async: false — the hybrid tests flip the global :stats_rollup flag and the
  # SQL capture uses a global telemetry handler.
  use Tokengate.DataCase, async: false

  import Ecto.Query

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries
  alias Tokengate.Providers
  alias Tokengate.Providers.ModelRoute
  alias Tokengate.Providers.Provider
  alias Tokengate.Providers.ProviderApiKey
  alias Tokengate.Providers.ProviderModel
  alias Tokengate.Repo

  # ---------------------------------------------------------------------
  # P-DB 2 — the 4 rollup readers bound `day`
  # ---------------------------------------------------------------------

  describe "P-DB 2: model detail rollup readers carry the day predicate" do
    setup do
      original = Application.get_env(:tokengate, :stats_rollup)
      Application.put_env(:tokengate, :stats_rollup, hybrid: true)
      on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)

      unique = System.unique_integer([:positive])

      {:ok, model_a} =
        Providers.create_model(%{"name" => "wave-a-#{unique}", "context_window" => 128_000})

      {:ok, model_b} =
        Providers.create_model(%{"name" => "wave-b-#{unique}", "context_window" => 128_000})

      {:ok, provider} =
        Providers.create_provider(%{name: "Wave P #{unique}", base_url: "http://localhost:1"})

      {:ok, service} = Accounts.create_service(%{name: "wave-svc-#{unique}"})
      {member, user, group} = member_fixture(unique)

      %{
        unique: unique,
        model_a: model_a,
        model_b: model_b,
        provider: provider,
        service: service,
        member: member,
        user: user,
        group: group
      }
    end

    test "each of the 4 rollup queries filters by day and returns only the model's window", ctx do
      from = hours_ago(72)

      # Model A, closed hours: two rows for the member, one for the service.
      log_ctx(ctx, hour_ago(48, 15),
        provider_cost_usd: "1.250000",
        prompt_tokens: 100,
        completion_tokens: 50,
        latency_ms: 500
      )

      log_ctx(ctx, hour_ago(47, 45),
        provider_cost_usd: "0.250000",
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 250
      )

      log_ctx(ctx, hour_ago(46, 10),
        subject_type: "service",
        group_member_id: nil,
        user_id: nil,
        service_id: ctx.service.id,
        provider_cost_usd: "0.500000",
        prompt_tokens: 20,
        completion_tokens: 10,
        latency_ms: 300
      )

      # Model A, fresh tail (raw on both reads) and out-of-window row.
      log_ctx(ctx, minutes_ago(30),
        provider_cost_usd: "0.100000",
        prompt_tokens: 1,
        completion_tokens: 1,
        latency_ms: 100
      )

      log_ctx(ctx, hours_ago(80), provider_cost_usd: "9.990000")

      # Model B, same closed hour: must never leak into model A's rows.
      log_ctx(ctx, hour_ago(48, 20),
        model_id: ctx.model_b.id,
        provider_cost_usd: "7.770000",
        prompt_tokens: 7_000,
        completion_tokens: 7_000
      )

      {:ok, _} = HourlyAggregate.aggregate_hours(hours_ago(72), hours_ago(3))

      opts = [from: from]

      member_sql =
        capture_sql(fn -> StatsQueries.breakdown_by_member_for_model(ctx.model_a.id, opts) end)

      member_rows = StatsQueries.breakdown_by_member_for_model(ctx.model_a.id, opts)

      assert [member_row] = member_rows
      assert member_row.group_member_id == ctx.member.id
      assert member_row.group_id == ctx.group.id
      assert member_row.request_count == 3
      assert member_row.prompt_tokens == 111
      assert member_row.completion_tokens == 56
      assert Decimal.equal?(member_row.cost_usd, Decimal.new("1.600000"))

      assert_rollup_sql_has_day(member_sql, "\"group_members\"")

      group_sql =
        capture_sql(fn -> StatsQueries.breakdown_by_group_for_model(ctx.model_a.id, opts) end)

      assert [group_row] = StatsQueries.breakdown_by_group_for_model(ctx.model_a.id, opts)
      assert group_row.group_id == ctx.group.id
      assert group_row.request_count == 3
      assert Decimal.equal?(group_row.cost_usd, Decimal.new("1.600000"))
      assert_rollup_sql_has_day(group_sql, "\"groups\"")

      service_sql =
        capture_sql(fn -> StatsQueries.breakdown_by_service_for_model(ctx.model_a.id, opts) end)

      assert [service_row] = StatsQueries.breakdown_by_service_for_model(ctx.model_a.id, opts)
      assert service_row.service_id == ctx.service.id
      assert service_row.request_count == 1
      assert Decimal.equal?(service_row.cost_usd, Decimal.new("0.500000"))
      assert_rollup_sql_has_day(service_sql, "\"services\"")

      series_sql =
        capture_sql(fn ->
          StatsQueries.daily_series_by_provider_for_model(ctx.model_a.id, opts)
        end)

      series = StatsQueries.daily_series_by_provider_for_model(ctx.model_a.id, opts)
      assert series != []
      assert Enum.all?(series, &(&1.label == "Wave P #{ctx.unique}"))
      # 4 model-A rows inside the window (3 user + 1 service); model B and the
      # out-of-window row contribute nothing.
      assert Enum.sum(Enum.map(series, & &1.request_count)) == 4

      assert Decimal.equal?(
               Enum.reduce(series, Decimal.new(0), &Decimal.add(&1.total_cost_usd, &2)),
               Decimal.new("2.100000")
             )

      assert_rollup_sql_has_day(series_sql, "date_trunc('day'")

      # Parity with the raw readers over the same fixtures (rollup half + raw
      # edges == whole window raw).
      assert sorted_rows(StatsQueries.breakdown_by_member_for_model(ctx.model_a.id, opts)) ==
               sorted_rows(Rollup.breakdown_by_member_for_model(ctx.model_a.id, opts))

      assert sorted_rows(StatsQueries.breakdown_by_group_for_model(ctx.model_a.id, opts)) ==
               sorted_rows(Rollup.breakdown_by_group_for_model(ctx.model_a.id, opts))

      assert sorted_rows(StatsQueries.breakdown_by_service_for_model(ctx.model_a.id, opts)) ==
               sorted_rows(Rollup.breakdown_by_service_for_model(ctx.model_a.id, opts))

      assert sorted_rows(StatsQueries.daily_series_by_provider_for_model(ctx.model_a.id, opts)) ==
               sorted_rows(Rollup.daily_series_by_provider_for_model(ctx.model_a.id, opts))
    end
  end

  # ---------------------------------------------------------------------
  # P-DB 1 — breakdown_by_provider_for_model parity against the legacy query
  # ---------------------------------------------------------------------

  describe "P-DB 1: breakdown_by_provider_for_model/2" do
    test "matches the legacy single-pass query over the adversarial fixtures" do
      unique = System.unique_integer([:positive])
      {member, _user, _group} = member_fixture(unique)

      {:ok, model_a} =
        Providers.create_model(%{"name" => "prov-a-#{unique}", "context_window" => 128_000})

      {:ok, model_b} =
        Providers.create_model(%{"name" => "prov-b-#{unique}", "context_window" => 128_000})

      {:ok, provider_1} =
        Providers.create_provider(%{name: "Prov One #{unique}", base_url: "http://localhost:1"})

      {:ok, provider_2} =
        Providers.create_provider(%{name: "Prov Two #{unique}", base_url: "http://localhost:2"})

      Repo.update_all(from(p in Provider, where: p.id == ^provider_1.id),
        set: [logo_url: "https://cdn.example/one.png"]
      )

      offer_1 = offer_fixture(model_a, provider_1, "upstream-one-#{unique}")
      offer_2 = offer_fixture(model_a, provider_2, "upstream-two-#{unique}")

      day = Date.add(Date.utc_today(), -1)
      at = DateTime.new!(day, ~T[12:00:00], "Etc/UTC")
      from = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
      to = DateTime.new!(day, ~T[23:59:59], "Etc/UTC")

      # 1) Offer 1 (has upstream_model): two different `model_responded` values
      #    collapse into ONE group named after the offer.
      log(member, at, %{
        model_id: model_a.id,
        provider_id: provider_1.id,
        model_provider_id: offer_1.id,
        provider_model_id: offer_1.offer.id,
        credential_id: offer_1.api_key.id,
        model_responded: "responded-alpha",
        credential_name: nil,
        provider_cost_usd: "1.000000"
      })

      log(member, DateTime.add(at, 1, :second), %{
        model_id: model_a.id,
        provider_id: provider_1.id,
        model_provider_id: offer_1.id,
        provider_model_id: offer_1.offer.id,
        credential_id: offer_1.api_key.id,
        model_responded: "responded-beta",
        credential_name: "stale-credential-name",
        provider_cost_usd: "2.000000"
      })

      # 2) Offer 2 (live offer, other provider): one group named after the
      #    offer, labeled with the key's name.
      log(member, DateTime.add(at, 2, :second), %{
        model_id: model_a.id,
        provider_id: provider_2.id,
        model_provider_id: offer_2.id,
        provider_model_id: offer_2.offer.id,
        credential_id: offer_2.api_key.id,
        model_responded: "upstream-two-#{unique}",
        provider_cost_usd: "3.000000"
      })

      # 3) No catalog row at all (the offer/route is gone): the COALESCE falls
      #    back to the row's own text, so two different `model_responded`
      #    values stay in TWO groups, and the row's `credential_name` labels
      #    the group (a NULL one stays NULL).
      log(member, DateTime.add(at, 3, :second), %{
        model_id: model_a.id,
        provider_id: provider_2.id,
        model_provider_id: nil,
        provider_model_id: nil,
        credential_id: nil,
        credential_name: "legacy-cred",
        model_responded: "fallback-x",
        provider_cost_usd: "4.000000"
      })

      log(member, DateTime.add(at, 4, :second), %{
        model_id: model_a.id,
        provider_id: provider_2.id,
        model_provider_id: nil,
        provider_model_id: nil,
        credential_id: nil,
        credential_name: nil,
        model_responded: "fallback-y",
        provider_cost_usd: "0.500000"
      })

      # 4) Same fallback name, different provider: a separate group by `p.id`.
      log(member, DateTime.add(at, 5, :second), %{
        model_id: model_a.id,
        provider_id: provider_1.id,
        model_provider_id: nil,
        provider_model_id: nil,
        credential_id: nil,
        credential_name: "legacy-cred",
        model_responded: "fallback-x",
        provider_cost_usd: "0.250000"
      })

      # 4) Other model and out-of-window rows: excluded by both.
      log(member, DateTime.add(at, 6, :second), %{
        model_id: model_b.id,
        provider_id: provider_1.id,
        model_provider_id: offer_1.id,
        provider_cost_usd: "50.000000"
      })

      log(member, DateTime.new!(Date.add(day, -1), ~T[12:00:00], "Etc/UTC"), %{
        model_id: model_a.id,
        provider_id: provider_1.id,
        model_provider_id: offer_1.id,
        model_responded: "out-of-window",
        provider_cost_usd: "60.000000"
      })

      opts = [from: from, to: to]

      new_rows = Rollup.breakdown_by_provider_for_model(model_a.id, opts)
      legacy_rows = legacy_breakdown(model_a.id, opts)

      assert length(new_rows) == length(legacy_rows)

      assert Enum.map(new_rows, &row_key/1) |> Enum.sort() ==
               Enum.map(legacy_rows, &row_key/1) |> Enum.sort()

      new_rows
      |> Enum.sort_by(&row_key/1)
      |> Enum.zip(Enum.sort_by(legacy_rows, &row_key/1))
      |> Enum.each(fn {new_row, legacy_row} ->
        assert Enum.sort(Map.keys(new_row)) == Enum.sort(Map.keys(legacy_row))

        Enum.each(legacy_row, fn {key, value} ->
          assert new_row[key] == value,
                 "field #{inspect(key)} differs: new=#{inspect(new_row[key])} legacy=#{inspect(value)}"
        end)
      end)

      # The adversarial shape survived: offer 2 splits in two provider_model
      # rows (fallback-x / fallback-y), and the nil-credential rows keep their
      # own credential_name.
      models = Enum.map(new_rows, & &1.provider_model) |> Enum.sort()
      assert "fallback-x" in models
      assert "fallback-y" in models
      assert "upstream-one-#{unique}" in models
      assert Enum.all?(new_rows, &(&1.provider_model != "responded-alpha"))
      assert Enum.all?(new_rows, &(&1.provider_model != "responded-beta"))

      # Total cost is the sum of every in-window row of model A.
      total =
        Enum.reduce(new_rows, Decimal.new(0), &Decimal.add(&1.cost_usd, &2))

      assert Decimal.equal?(total, Decimal.new("10.750000"))

      # The provider logo comes from the catalog, resolved after the aggregate.
      assert Enum.find(new_rows, &(&1.provider_id == provider_1.id)).provider_logo_url ==
               "https://cdn.example/one.png"

      assert Enum.find(new_rows, &(&1.provider_id == provider_2.id)).provider_logo_url == nil
    end

    test "the emitted SQL aggregates request_logs without catalog joins and drops logo_url from the GROUP BY" do
      unique = System.unique_integer([:positive])
      {member, _user, _group} = member_fixture(unique)

      {:ok, model} =
        Providers.create_model(%{"name" => "prov-sql-#{unique}", "context_window" => 128_000})

      {:ok, provider} =
        Providers.create_provider(%{name: "Prov SQL #{unique}", base_url: "http://localhost:1"})

      offer = offer_fixture(model, provider, "upstream-sql-#{unique}")

      log(member, DateTime.utc_now() |> DateTime.truncate(:second), %{
        model_id: model.id,
        provider_id: provider.id,
        model_provider_id: offer.id,
        provider_model_id: offer.offer.id,
        credential_id: offer.api_key.id,
        provider_cost_usd: "1.000000"
      })

      sqls =
        capture_sql(fn ->
          Rollup.breakdown_by_provider_for_model(model.id, from: ~U[2020-01-01 00:00:00Z])
        end)

      [main_sql] =
        Enum.filter(sqls, &(&1 =~ "FROM \"request_logs\"" and &1 =~ "FROM (SELECT"))

      assert main_sql =~ "request_logs"
      assert main_sql =~ "GROUP BY"

      # The aggregated subquery is over request_logs only: the catalog joins
      # happen OUTSIDE it (the `FROM (SELECT ... FROM "request_logs"` block is
      # closed before the first catalog table appears).
      {subquery, outer} = split_subquery(main_sql)
      refute subquery =~ "\"providers\""
      refute subquery =~ "\"provider_models\""
      refute subquery =~ "\"provider_api_keys\""
      refute subquery =~ "\"model_routes\""

      assert outer =~ "\"providers\""
      assert outer =~ "\"provider_models\""
      assert outer =~ "\"provider_api_keys\""

      # logo_url is no longer part of any GROUP BY; it is fetched in one small
      # read afterwards.
      refute main_sql =~ "logo_url"

      assert Enum.any?(
               sqls,
               &(&1 =~ "FROM \"providers\"" and &1 =~ "SELECT" and &1 =~ "logo_url" and
                   not (&1 =~ "request_logs"))
             )
    end
  end

  # ---------------------------------------------------------------------
  # Legacy implementation (verbatim single-pass query) — parity oracle
  # ---------------------------------------------------------------------

  defp legacy_breakdown(model_id, opts) do
    from = Keyword.get(opts, :from)
    to = Keyword.get(opts, :to)

    query =
      RequestLog
      |> where([rl], rl.model_id == ^model_id)
      |> join(:left, [rl], p in Provider, on: rl.provider_id == p.id)
      |> join(:left, [rl], ak in ProviderApiKey, on: ak.id == rl.credential_id)
      |> join(:left, [rl], mr in ModelRoute, on: mr.id == rl.model_provider_id)
      |> join(:left, [rl, _p, _ak, mr], pm in ProviderModel,
        on: pm.id == fragment("COALESCE(?, ?)", rl.provider_model_id, mr.provider_model_id)
      )
      |> legacy_from(from)
      |> legacy_to(to)
      |> group_by([rl, p, ak, mr, pm], [
        rl.model_provider_id,
        pm.id,
        p.id,
        p.name,
        p.logo_url,
        fragment("COALESCE(?, ?)", pm.upstream_model, rl.model_responded),
        fragment("COALESCE(?, ?)", ak.name, rl.credential_name)
      ])
      |> order_by([rl], desc: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd))
      |> select([rl, p, ak, mr, pm], %{
        model_provider_id: rl.model_provider_id,
        provider_model_id: pm.id,
        provider_id: p.id,
        provider_name: p.name,
        provider_logo_url: p.logo_url,
        provider_model: fragment("COALESCE(?, ?)", pm.upstream_model, rl.model_responded),
        credential_name: fragment("COALESCE(?, ?)", ak.name, rl.credential_name),
        request_count: count(rl.id),
        billable_request_count:
          fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) > 0)", rl.provider_cost_usd),
        zero_cost_request_count:
          fragment(
            "COUNT(*) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_request_count:
          fragment(
            "COUNT(*) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0)",
            rl.cost_source,
            rl.provider_cost_usd
          ),
        billable_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.prompt_tokens,
            rl.provider_cost_usd
          ),
        billable_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE COALESCE(?, 0) > 0), 0)::bigint",
            rl.completion_tokens,
            rl.provider_cost_usd
          ),
        zero_cost_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        zero_cost_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? IN ('upstream', 'manual') AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_prompt_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.prompt_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        unpriced_completion_tokens:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'unpriced' AND COALESCE(?, 0) = 0), 0)::bigint",
            rl.completion_tokens,
            rl.cost_source,
            rl.provider_cost_usd
          ),
        error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
        avg_latency_ms: fragment("AVG(?)", rl.latency_ms),
        avg_ttft_ms: fragment("AVG(?)", rl.ttft_ms)
      })

    Repo.all(query)
    |> Enum.map(fn row ->
      %{
        model_provider_id: row.model_provider_id,
        provider_model_id: row.provider_model_id,
        provider_id: row.provider_id,
        provider_name: row.provider_name || "—",
        provider_logo_url: row.provider_logo_url,
        provider_model: row.provider_model,
        credential_name: row.credential_name,
        request_count: row.request_count,
        billable_request_count: row.billable_request_count || 0,
        zero_cost_request_count: row.zero_cost_request_count || 0,
        unpriced_request_count: row.unpriced_request_count || 0,
        billable_prompt_tokens: row.billable_prompt_tokens || 0,
        billable_completion_tokens: row.billable_completion_tokens || 0,
        zero_cost_prompt_tokens: row.zero_cost_prompt_tokens || 0,
        zero_cost_completion_tokens: row.zero_cost_completion_tokens || 0,
        unpriced_prompt_tokens: row.unpriced_prompt_tokens || 0,
        unpriced_completion_tokens: row.unpriced_completion_tokens || 0,
        error_count: row.error_count || 0,
        error_rate:
          if(row.request_count > 0,
            do: Float.round((row.error_count || 0) / row.request_count, 4),
            else: 0.0
          ),
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        avg_tps: Logs.compute_tps(row.completion_tokens, row.total_latency_ms),
        avg_latency_ms: row.avg_latency_ms && round(to_float!(row.avg_latency_ms)),
        avg_ttft_ms: row.avg_ttft_ms && round(to_float!(row.avg_ttft_ms))
      }
    end)
  end

  defp legacy_from(query, nil), do: query
  defp legacy_from(query, from), do: where(query, [rl], rl.inserted_at >= ^from)

  defp legacy_to(query, nil), do: query
  defp legacy_to(query, to), do: where(query, [rl], rl.inserted_at <= ^to)

  defp to_float!(%Decimal{} = d), do: Decimal.to_float(d)
  defp to_float!(n) when is_integer(n), do: n / 1
  defp to_float!(n) when is_float(n), do: n

  # Deterministic identity of an aggregated row (the ranking itself has no
  # unique tiebreak when costs match).
  defp row_key(row) do
    {
      row.model_provider_id,
      row.provider_model_id,
      row.provider_id,
      row.provider_model,
      row.credential_name
    }
    |> inspect()
  end

  defp sorted_rows(rows) do
    rows
    |> Enum.map(&normalize_row/1)
    |> Enum.sort_by(&inspect/1)
  end

  defp normalize_row(row), do: Map.new(row, fn {key, value} -> {key, normalize_value(value)} end)

  defp normalize_value(%Decimal{} = d), do: Decimal.to_string(d, :normal)

  defp normalize_value(value), do: value

  # ---------------------------------------------------------------------
  # Fixtures and helpers
  # ---------------------------------------------------------------------

  defp offer_fixture(model, provider, upstream) do
    unique = System.unique_integer([:positive])

    {:ok, api_key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "wave-key-#{unique}",
        api_key_encrypted: "sk-wave-#{unique}",
        status: "active"
      })

    {:ok, offer} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: upstream,
          pricing_unit: "per_1m_tokens",
          use_default_api_key: false
        },
        [api_key.id]
      )

    {:ok, route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: offer.id,
        priority: 0,
        enabled: true
      })

    %{id: route.id, offer: offer, api_key: api_key}
  end

  defp member_fixture(tag) do
    {:ok, group} = Accounts.create_group(%{name: "Wave Group #{tag}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "wave-#{tag}-#{System.unique_integer([:positive])}@example.com",
        name: "Wave User #{tag}",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user, group}
  end

  defp log(%{id: member_id}, inserted_at, overrides),
    do: log(member_id, inserted_at, overrides)

  defp log(member_id, inserted_at, overrides) when is_binary(member_id) do
    attrs =
      %{
        subject_type: "user",
        group_member_id: member_id,
        model_requested: "gpt-4",
        model_responded: "gpt-4",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        latency_ms: 100,
        streaming: false,
        provider_cost_usd: Decimal.new("1.000000"),
        inserted_at: inserted_at
      }
      |> Map.merge(Map.new(overrides))

    {:ok, _} = Logs.log_request(attrs)
    :ok
  end

  # A row of the P-DB 2 fixtures: model A, the fixture provider and the fixture
  # member unless the overrides say otherwise.
  defp log_ctx(ctx, inserted_at, overrides) do
    log(
      ctx.member.id,
      inserted_at,
      Map.merge(
        %{
          model_id: ctx.model_a.id,
          provider_id: ctx.provider.id,
          user_id: ctx.user.id
        },
        Map.new(overrides)
      )
    )
  end

  defp hour_ago(h, minute) do
    DateTime.utc_now()
    |> DateTime.add(-h * 3600, :second)
    |> Map.put(:minute, minute)
    |> Map.put(:second, 0)
    |> Map.put(:microsecond, {0, 0})
  end

  defp hours_ago(h),
    do: DateTime.add(DateTime.utc_now(), -h * 3600, :second) |> DateTime.truncate(:second)

  defp minutes_ago(m),
    do: DateTime.add(DateTime.utc_now(), -m * 60, :second) |> DateTime.truncate(:second)

  # Captures every SQL statement Ecto sends while `fun` runs.
  defp capture_sql(fun) do
    test_pid = self()
    handler_id = "model-rollup-perf-wave-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, pid ->
        case Map.get(metadata, :query) do
          query when is_binary(query) -> send(pid, {:statement, query})
          _ -> :ok
        end
      end,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    fun.()
    drain_statements([])
  end

  defp drain_statements(acc) do
    receive do
      {:statement, query} -> drain_statements([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Finds the rollup-half statement (the one that joins the catalog marker) and
  # asserts it bounds `day` as well as `hour_utc`.
  defp assert_rollup_sql_has_day(sqls, marker) do
    rollup_sqls =
      Enum.filter(
        sqls,
        &(&1 =~ "request_metrics_hourly" and &1 =~ marker and &1 =~ "hour_utc")
      )

    assert rollup_sqls != [],
           "no rollup statement with #{marker} captured; got:\n#{Enum.join(sqls, "\n---\n")}"

    Enum.each(rollup_sqls, fn sql ->
      # The quoted column (`r0."day"`), not the `date_trunc('day', …)` literal.
      assert sql =~ ~s("day"),
             "rollup statement is missing the day predicate:\n#{sql}"
    end)
  end

  # Splits the main statement at the closing of the aggregated subquery: the
  # part up to `) AS s0` (or `) AS s1` etc.) is the raw aggregate.
  defp split_subquery(sql) do
    case Regex.run(~r/^(.*?FROM \(SELECT .*?\) AS s\d+)(.*)$/s, sql) do
      [_, subquery, outer] -> {subquery, outer}
      _ -> {sql, sql}
    end
  end
end
