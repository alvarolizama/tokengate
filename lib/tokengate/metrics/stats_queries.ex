defmodule Tokengate.Metrics.StatsQueries do
  @moduledoc """
  Read facade for the stats dashboards: answers period aggregates from the
  **hourly rollup** (`request_metrics_hourly`) whenever the window allows it,
  falling back to raw `request_logs` for the fresh tail the `RollupWorker`
  has not aggregated yet.

  ## Why hybrid

  The rollup worker re-aggregates the raw tail (`Rollup.reader_tail_hours/0`) every 60s,
  so hours older than that are trustworthy; the tail of the window — anything
  after `now - 3h` — may not be in the rollup yet. Queries here split the
  requested `[from, to]` window at `rollup_cutoff = now - 3h`:

    * rollup part — aggregated integer sums (fast: no partitions to Append,
      no Decimal aggregation, thousands of rows instead of millions);
    * tail part — the same aggregate over raw `request_logs`, bounded to at
      most 3h of data, so it only ever touches today's partitions.

  Both halves are additive counters, so merging is summing. Freshness is
  unchanged: the numbers describe the same instant the raw query would.

  ## Env flag

  `config :tokengate, :stats_rollup, hybrid: false` (the test env) disables
  the split — every query answers from raw `request_logs`, matching the
  pre-rollup behaviour so fixtures with arbitrary historical dates stay
  correct without depending on the worker.

  ## Coverage

  Only aggregates whose dimensions exist in the rollup go hybrid: summary,
  `breakdown_by_model`, `breakdown_by_member`, `breakdown_by_group`,
  `breakdown_by_user`, `breakdown_by_model_and_member`,
  `usage_by_hour_of_day`. Aggregates keyed on `service_id`, `status_code` or
  sub-hour buckets have no rollup counterpart and stay raw (callers keep
  using `Tokengate.Metrics.Rollup` / `Tokengate.Logs` directly for those).
  """

  import Ecto.Query, warn: false

  alias Tokengate.Accounts.GroupMember
  alias Tokengate.Accounts.Service
  alias Tokengate.Accounts.User
  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsMemory
  alias Tokengate.Providers.Model
  alias Tokengate.Providers.Provider
  alias Tokengate.Repo

  # Same budget the heavy reads in `Rollup` get (same env key): the overview
  # cards scan whole windows cold in production.
  @stats_query_timeout 120_000

  defp stats_query_timeout,
    do: Application.get_env(:tokengate, :stats_query_timeout_ms, @stats_query_timeout)

  # Same refresh window the RollupWorker re-aggregates every tick — anything
  # older is immutable in practice (request_logs is append-only).

  # TTL of the rollup-coverage verdict. The span it describes is CLOSED and
  # `request_logs` is append-only, so the only thing that can change the
  # answer mid-TTL is someone repairing the rollup (backfill). 60s keeps that
  # window short while removing the repeated COUNT from every viewer's read —
  # see `rollup_trusted?/3`.
  # TTL of a coverage verdict. It has to be LONGER than the rollup worker's
  # 60s refresh cycle, or the cache never serves and every load re-asks; what
  # keeps it safe is `RollupWatermark.forget/2`, which drops the verdicts of the
  # spans it rewrites instead of waiting for this to expire.
  @guard_cache_ttl_ms 300_000

  # ---------------------------------------------------------------------
  # Summary
  # ---------------------------------------------------------------------

  @doc """
  Period summary (the KPI card numbers): request count, cost, tokens,
  `:error_count`, `:avg_latency_ms`, `:avg_ttft_ms` and `:avg_tps`. Accepts the
  same filter map as `Logs.cost_summary/1`
  (`:from`/`:to`/`:model_id`/`:group_id`/`:service_id`/`:member_ids`/
  `:group_member_ids`) or the equivalent keyword list; extra filter keys
  are passed through to the raw side untouched.

  In the hybrid path the two halves are merged field by field
  (`merge_summaries/2`): counters are summed and every derived value is
  recomputed from the summed inputs, so no half's errors, latency or
  throughput can be dropped by the split.
  """
  def summary(filters \\ []) do
    filters = normalize_filters(filters) |> Logs.ensure_window!("StatsQueries.summary/1")

    case split_summary(filters) do
      {:hybrid, closed} -> Enum.reduce(closed.parts, &merge_summaries/2)
      :raw -> raw_summary(filters)
    end
  end

  # La partición híbrida de una ventana, compartida por `summary/1` y por
  # `provider_metrics/2` (que además lee del tramo cerrado una medida que el
  # merge no puede reconstruir: los samples de TTFT).
  #
  # El rollup sólo puede responder buckets de hora COMPLETOS dentro de la
  # ventana, así que ésta se parte en tres tramos disjuntos:
  #
  #   [from, ceil_hour(from))            — crudo (bucket parcial inicial)
  #   [ceil_hour(from), bound)           — rollup (buckets completos)
  #   [bound, to]                        — crudo (bucket de corte + cola)
  #
  # con `bound = floor_hour(min(to || ahora, corte_fresco))`. Sin esta
  # partición alineada a la hora, una ventana que termina justo en un borde de
  # hora (los períodos anteriores de los deltas terminan en el inicio exacto
  # del actual) se comía el bucket entero que arranca en `to`
  # (`hour_utc <= to`), y un arranque a media hora perdía su bucket parcial:
  # ni rollup (`hour_utc >= from`) ni cola cruda lo cubrían.
  #
  # `:raw` es la respuesta cuando la ventana no es híbrida O cuando el guard de
  # cobertura no vouch por el tramo cerrado: una mitad de rollup vacía o atrasada
  # NO puede responder como "el período casi no tuvo tráfico" — se cae a la
  # ventana cruda completa. Ver `rollup_trusted?/3`.
  defp split_summary(filters) do
    if hybrid?(filters) do
      from = Map.get(filters, :from)
      to = Map.get(filters, :to)
      bound = rollup_bound(to)
      rollup_from = ceil_hour(from)

      # Guard FIRST, exactly like `hybrid_breakdown/3`: the rollup read is
      # thrown away when the guard refuses the span, so asking first keeps the
      # degraded path from paying rollup + full raw window.
      if rollup_trusted?(filters, rollup_from, bound) do
        rollup_summary =
          Rollup.summary_from_rollup(
            member_ids: filters[:member_ids] || filters[:group_member_ids],
            user_ids: filters[:user_ids],
            model_id: filters[:model_id],
            provider_id: filters[:provider_id],
            from: rollup_from,
            to: bound
          )

        {:hybrid,
         %{
           from: rollup_from,
           to: bound,
           rollup: rollup_summary,
           parts: [rollup_summary | raw_edge_summaries(filters, from, rollup_from, bound, to)]
         }}
      else
        :raw
      end
    else
      :raw
    end
  end

  @doc """
  Per-provider metrics for the provider detail page
  (`TokengateWeb.StatsLive` `provider_metrics/2`).

  The served fields (cost, tokens, requests, errors, latency, TPS) answer
  with the same hybrid machinery as `summary/1`: the closed, hour-aligned
  part of the window comes from `request_metrics_hourly` behind the coverage
  guard, and only the raw edges are aggregated.

  `avg_ttft_ms` is served the same way: the closed span's `ttft_count` /
  `ttft_ms_total` (the rollup's two additive TTFT measures) plus the raw
  edges, averaged in ONE step so the value is the mean over every sample the
  window measured. The whole-window raw read survives as the reserve for the
  span the measures cannot answer yet — a bucket written before the columns
  existed (`HourlyAggregate.ttft_populated?/2` answers `false`) or a rollup
  the guard does not vouch for.

  Semantics note: this read answers SERVED traffic, like every other hybrid
  Stats read. The rollup filters the classifier's own billed call
  (`request_type = 'router_decision'`) out of request_count, tokens and
  latency — only `decision_count`/`decision_cost_micro` keep it, and no
  measure keeps its tokens or latency — so a decision-inclusive hybrid is
  impossible. The TTFT measures are the ONE exception: they count every
  sample of the bucket, decisions included, exactly like the raw TTFT read
  they replace (the population `Logs.cost_summary/1` answers), so
  `avg_ttft_ms` never moves. On traffic without router decisions every field
  equals `Logs.cost_summary/1`, which `provider_metrics_parity_test.exs` and
  `ttft_rollup_parity_test.exs` pin.
  """
  @spec provider_metrics(binary(), keyword()) :: map()
  def provider_metrics(provider_id, opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)

    filters =
      %{provider_id: provider_id, from: from, to: to}
      |> normalize_filters()
      |> Logs.ensure_window!("StatsQueries.provider_metrics/2")

    from = Map.get(filters, :from)
    to = Map.get(filters, :to)

    case split_summary(filters) do
      {:hybrid, closed} ->
        merged = Enum.reduce(closed.parts, &merge_summaries/2)

        # With the closed span populated the TTFT answers from the rollup
        # measures plus the raw edges; otherwise the whole-window raw overlay
        # stays, so a stale bucket can never turn the mean into a partial one
        # (or into a zero).
        ttft =
          if probe_populated?(:ttft, closed.from, closed.to, fn ->
               HourlyAggregate.ttft_populated?(closed.from, closed.to)
             end) do
            rollup_provider_ttft(provider_id, closed.rollup, from, closed.from, closed.to, to)
          else
            raw_provider_ttft(provider_id, from, to)
          end

        Map.merge(merged, ttft)

      :raw ->
        Map.merge(raw_summary(filters), raw_provider_ttft(provider_id, from, to))
    end
  end

  # TTFT over the closed span from the rollup's two additive measures plus the
  # SAME raw arms `split_summary/1` carves off the window (partial first hour
  # and fresh tail), each bounded and read with `raw_provider_ttft_totals/3`.
  # Counted over every sample — no decision exclusion — and averaged in one
  # step, which is the rounding `avg_to_float/1` applies to the raw
  # `AVG(ttft_ms)`.
  defp rollup_provider_ttft(provider_id, rollup_summary, from, rollup_from, bound, to) do
    edge_totals =
      from
      |> raw_edge_arms(rollup_from, bound, to)
      |> Enum.map(fn {arm_from, arm_to} ->
        raw_provider_ttft_totals(provider_id, arm_from, arm_to)
      end)

    count = rollup_summary.ttft_count + Enum.sum(Enum.map(edge_totals, & &1.ttft_count))
    total = rollup_summary.ttft_ms_total + Enum.sum(Enum.map(edge_totals, & &1.ttft_ms_total))

    %{ttft_count: count, avg_ttft_ms: ttft_avg(total, count)}
  end

  defp ttft_avg(_total, 0), do: nil

  defp ttft_avg(total, count) when count > 0, do: Float.round(total / count, 1)

  # Whole-window raw TTFT — the reserve this read keeps. No decision
  # exclusion: `avg_ttft_ms` must keep meaning "the mean over every sample
  # the window measured", exactly what `cost_summary/1` answers today.
  defp raw_provider_ttft(provider_id, from, to) do
    result =
      RequestLog
      |> where([rl], rl.provider_id == ^provider_id)
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> select([rl], %{
        ttft_count: fragment("COUNT(ttft_ms)"),
        avg_ttft_ms: fragment("AVG(ttft_ms)")
      })
      |> Repo.one(timeout: stats_query_timeout())

    %{ttft_count: result.ttft_count, avg_ttft_ms: avg_to_float(result.avg_ttft_ms)}
  end

  # One raw arm's TTFT sample count and summed milliseconds. The rollup's
  # `ttft_count`/`ttft_ms_total` mean exactly this over a bucket, so the closed
  # span and the arms add up to the number the whole-window `AVG` would see.
  defp raw_provider_ttft_totals(provider_id, from, to) do
    RequestLog
    |> where([rl], rl.provider_id == ^provider_id)
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> select([rl], %{
      ttft_count: fragment("COUNT(ttft_ms)"),
      ttft_ms_total: fragment("COALESCE(SUM(ttft_ms), 0)::bigint")
    })
    |> Repo.one(timeout: stats_query_timeout())
  end

  # Same conversion `Logs.cost_summary/1` applies to its averages
  # (`avg_to_float/1` is private there): Postgres AVG returns numeric, the
  # maps publish plain floats rounded to one decimal.
  defp avg_to_float(nil), do: nil

  defp avg_to_float(%Decimal{} = d), do: d |> Decimal.to_float() |> Float.round(1)

  defp avg_to_float(n) when is_float(n), do: Float.round(n, 1)
  defp avg_to_float(n) when is_integer(n), do: Float.round(n / 1, 1)

  # Fin de la parte rollup: la ventana acotada al corte fresco y alineada a
  # la hora — los buckets se leen con `<` (ver `maybe_rollup_to`), así que
  # el bucket que arranca exactamente en `bound` queda para el lado crudo.
  # The right edge of the rollup span of a window: the fresh cutoff, or the
  # window's own end when it closes before it. Public so the activity bundle
  # splits a period exactly like `summary/1` does.
  @doc false
  def rollup_bound(nil), do: tail_floor()

  def rollup_bound(%DateTime{} = to) do
    cutoff = tail_floor()

    if DateTime.compare(to, cutoff) == :lt, do: floor_hour(to), else: cutoff
  end

  # Tramos crudos de los bordes de la ventana: el bucket parcial del inicio
  # (sólo cuando `from` no cae en borde de hora) y todo lo posterior al
  # límite del rollup — bucket de corte incluido, que es el que doblaba o
  # se perdía cuando el corte era al segundo y no al borde de hora.
  #
  # Los límites se acotan con min/max contra la ventana: en ventanas más
  # cortas que una hora (rollup_from > bound) el tramo rollup queda vacío
  # y los crudos tienen que repartirse [from, to] sin solaparse ni
  # salirse de la ventana pedida.
  defp raw_edge_summaries(filters, from, rollup_from, bound, to) do
    from
    |> raw_edge_arms(rollup_from, bound, to)
    |> Enum.map(fn {arm_from, arm_to} ->
      raw_summary(Map.merge(filters, %{from: arm_from, to: arm_to}))
    end)
  end

  # The two raw arms of a hybrid window, as `{from, to}` pairs: the partial
  # first hour (only when `from` does not sit on an hour boundary) and
  # everything from `bound` on — the cut bucket included. An arm with
  # `from >= to` has no rows: it is dropped instead of paying a round trip
  # (and, on the `with_sort_budget` paths, 5 statements of transaction) for an
  # empty range — which is exactly what a window ending on an hour boundary
  # (`yesterday`, a delta's previous period) produces.
  defp raw_edge_arms(from, rollup_from, bound, to) do
    start_edge =
      if DateTime.compare(rollup_from, from) == :gt do
        [{from, min_dt(DateTime.add(rollup_from, -1, :second), to)}]
      else
        []
      end

    Enum.filter(start_edge ++ [{max_dt(bound, rollup_from), to}], fn {arm_from, arm_to} ->
      raw_arm?(arm_from, arm_to)
    end)
  end

  # `nil` = "hasta ahora": never empty. The raw reader closes with `<= to`, so
  # an arm `[to, to]` still holds the rows of the exact instant `to` — the
  # hour-boundary window test pins that row. Only a range with `from > to` is
  # truly empty (a window shorter than the gap between `ceil_hour(from)` and
  # `to`, where the start arm already covers the whole window).
  defp raw_arm?(_from, nil), do: true
  defp raw_arm?(from, %DateTime{} = to), do: DateTime.compare(from, to) != :gt

  defp min_dt(%DateTime{} = a, nil), do: a

  defp min_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :lt, do: a, else: b
  end

  defp max_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :gt, do: a, else: b
  end

  # El corte fresco alineado a la hora: los buckets >= este instante se
  # leen de request_logs. Alinear evita el solape/descubrimiento del bucket
  # que contiene el corte cuando éste cae a media hora.
  defp tail_floor, do: Rollup.reader_tail_floor()

  defp floor_hour(%DateTime{} = dt),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  # Start of the first whole hour inside a window. Public for the activity
  # bundle, which must split a period the same way.
  @doc false
  def ceil_hour(%DateTime{} = dt) do
    floored = floor_hour(dt)

    if DateTime.compare(floored, dt) == :eq,
      do: floored,
      else: DateTime.add(floored, 3600, :second)
  end

  # ---------------------------------------------------------------------
  # Breakdowns
  # ---------------------------------------------------------------------

  @doc """
  Per-model breakdown. Same row shape as `Rollup.breakdown_by_model/2`.

  A limit profile has no scope of its own here — `group_id` forces the raw
  path — so a caller with a profile translates it to its LIVE memberships
  (`Accounts.list_member_ids_for_group/1`) and passes them as `:member_ids`:
  that is the population `Rollup.breakdown_by_model/2` resolves through its
  `group_members` join. `StatsLive.group_detail_tasks/4` does exactly that.
  """
  def breakdown_by_model(group_id \\ nil, opts \\ []) do
    if Keyword.get(opts, :include_providers, false) and
         Keyword.get(opts, :group_by, :model) == :model do
      {models, _model_providers} = breakdown_by_model_and_providers(group_id, opts)
      models
    else
      if hybrid?(opts) and is_nil(group_id) do
        hybrid_breakdown(:model, group_id, opts)
      else
        Rollup.breakdown_by_model(group_id, opts)
      end
    end
  end

  @doc """
  Returns `{model_rows, model_provider_rows}` from a single `:model_provider`
  grouped query so callers such as `/stats/models` get both the per-model list
  (with `:providers` attached) and the flat `Model × Provider` cut without
  querying twice.
  """
  def breakdown_by_model_and_providers(group_id \\ nil, opts \\ []) do
    provider_opts =
      opts
      |> Keyword.delete(:include_providers)
      |> Keyword.put(:group_by, :model_provider)

    model_provider_rows =
      if hybrid?(provider_opts) and is_nil(group_id) do
        hybrid_breakdown(:model, group_id, provider_opts)
      else
        Rollup.breakdown_by_model(group_id, provider_opts)
      end

    model_rows = aggregate_models_from_provider_rows(model_provider_rows)

    {model_rows, model_provider_rows}
  end

  @doc """
  Aggregates `:model_provider` breakdown rows into per-model rows with a sorted
  `:providers` list attached. Pure in-memory aggregation; used both by
  `breakdown_by_model_and_providers/2` and by `/stats/models` when filtering by
  `provider_id`.
  """
  def aggregate_models_from_provider_rows(model_provider_rows)
      when is_list(model_provider_rows) do
    model_provider_rows
    |> Enum.group_by(& &1.model_id)
    |> Enum.map(fn {_model_id, rows} ->
      [first | rest] = sort_by_cost(rows)
      merged = Enum.reduce(rest, first, &sum_row(&2, &1))

      providers =
        rows
        |> sort_by_cost()
        |> Enum.map(fn r ->
          total_tokens = (r.prompt_tokens || 0) + (r.completion_tokens || 0)
          paid_tokens = (r.billable_prompt_tokens || 0) + (r.billable_completion_tokens || 0)

          unpriced_tokens =
            (r.unpriced_prompt_tokens || 0) + (r.unpriced_completion_tokens || 0)

          free_tokens = max(total_tokens - paid_tokens - unpriced_tokens, 0)

          %{
            provider_id: r.provider_id,
            provider_name: r.provider_name,
            provider_logo_url: r.provider_logo_url,
            request_count: r.request_count,
            cost_usd: r.cost_usd,
            total_tokens: total_tokens,
            paid_tokens: paid_tokens,
            free_tokens: free_tokens,
            unpriced_tokens: unpriced_tokens
          }
        end)

      merged
      |> Map.drop([:provider_id, :provider_name, :provider_logo_url])
      |> Map.put(:providers, providers)
    end)
    |> sort_by_cost()
  end

  @doc """
  Per-member breakdown. Same row shape as `Rollup.breakdown_by_member/2`.

  A limit profile is translated to its LIVE memberships by the caller and
  passed as `:member_ids` (see `breakdown_by_model/2`).
  """
  def breakdown_by_member(group_id \\ nil, opts \\ []) do
    if hybrid?(opts) and is_nil(group_id) do
      hybrid_breakdown(:member, group_id, opts) |> member_breakdown_rows()
    else
      Rollup.breakdown_by_member(group_id, opts)
    end
  end

  # Both halves of the member hybrid carry the latency SUM only so the merge
  # can re-derive `avg_tps`. `Rollup.breakdown_by_member/2` does not publish
  # it, so it never reaches the returned rows: same row shape as the raw reader.
  defp member_breakdown_rows(rows), do: Enum.map(rows, &Map.delete(&1, :total_latency_ms))

  @doc "Per-group breakdown. Same row shape as `Rollup.breakdown_by_group/1`."
  def breakdown_by_group(opts \\ []) do
    if hybrid?(opts) do
      hybrid_breakdown(:group, nil, opts)
    else
      Rollup.breakdown_by_group(opts)
    end
  end

  @doc """
  Per-user breakdown. Same row shape as `Rollup.breakdown_by_user/1`.

  Attribution is the DURABLE `user_id` column of the bucket (the rollup keeps
  it when the membership is let go), so a member turnover — the old
  `group_member` deleted, a new one created for the same user — still answers
  with one row per user carrying the whole window. `memberships`/`groups` are
  rebuilt from the union of live memberships seen on each half, matching the
  raw aggregation over the full window.
  """
  def breakdown_by_user(opts \\ []) do
    if hybrid?(opts) do
      {from, to} = rollup_window(opts)

      if rollup_trusted?(opts, from, to) and subject_dimensions_ready?(from, to) do
        merge_user_rows(rollup_by_user_rows(opts), raw_user_edges(opts))
      else
        # Rollup without coverage for the closed part: the WHOLE window raw,
        # never just the ≤3h tail (that is the "figures collapse to almost
        # nothing" failure the guard exists for). Still merged, so the rows
        # carry `memberships`/`groups` like the trusted path: the Users table
        # renders `row.groups`, and a bare raw row (only `group_ids`) crashed
        # the LiveView on every period the rollup does not cover (today).
        merge_user_rows(
          [],
          raw_by_user_rows(opts, Keyword.fetch!(opts, :from), Keyword.get(opts, :to))
        )
      end
    else
      Rollup.breakdown_by_user(opts)
    end
  end

  @doc """
  Model + member breakdowns from ONE grouped read per half (rollup + tail) —
  the dashboard's per-viewer batch. Returns `{model_rows, member_rows}` with
  exactly the shapes of `breakdown_by_model/2` and `breakdown_by_member/2`.

  Only used with a NON-EMPTY `:user_ids` scope (the dashboard's shape): the
  shared rows are grouped per (user, membership, group, model) and pivoted in
  the BEAM, so a pure user scope is required — without it the pivot would have
  to carry service traffic too and the member half would not match its raw
  counterpart.
  """
  def breakdown_by_model_and_member(opts \\ []) do
    user_ids = Keyword.get(opts, :user_ids)

    cond do
      not is_list(user_ids) or user_ids == [] ->
        {breakdown_by_model(nil, opts), breakdown_by_member(nil, opts)}

      hybrid?(opts) ->
        {from, to} = rollup_window(opts)

        if rollup_trusted?(opts, from, to) and subject_dimensions_ready?(from, to) do
          model_and_member_rows(rollup_model_member_rows(opts) ++ raw_model_member_edges(opts))
        else
          opts
          |> raw_model_member_rows(Keyword.fetch!(opts, :from), Keyword.get(opts, :to))
          |> model_and_member_rows()
        end

      true ->
        {breakdown_by_model(nil, opts), breakdown_by_member(nil, opts)}
    end
  end

  @doc """
  Perfil hora × proveedor del período. Same shape as
  `Rollup.usage_by_hour_of_day_by_provider/1`.

  Hybrid: the rollup answers the hour buckets (dims `hour_utc` + `provider_id`
  are both in the rollup) and only the fresh tail is raw — in production this
  turns a multi-million-row month scan into a few thousand rollup rows. The
  chart goes through the coverage guard (see `rollup_trusted?/3`): with a
  rollup gap it answers the WHOLE window raw, so a chart can never draw a
  smaller total than the KPI card next to it.
  """
  def usage_by_hour_of_day_by_provider(opts \\ []) do
    cond do
      not hybrid?(opts) ->
        Rollup.usage_by_hour_of_day_by_provider(opts)

      not coverage_ok?(opts) ->
        Rollup.usage_by_hour_of_day_by_provider(opts)

      true ->
        Rollup.hour_provider_profile(
          rollup_hour_provider_rows(opts) ++ tail_hour_provider_rows(opts)
        )
    end
  end

  @doc """
  Gráfica apilada modelo × proveedor. Same shape as
  `Rollup.usage_by_model_provider_stacked/1`. Hybrid — see
  `usage_by_hour_of_day_by_provider/1`, guard included.
  """
  def usage_by_model_provider_stacked(opts \\ []) do
    stacked_opts = Keyword.take(opts, [:sort_by, :limit])

    cond do
      not hybrid?(opts) ->
        Rollup.usage_by_model_provider_stacked(opts)

      not coverage_ok?(opts) ->
        Rollup.usage_by_model_provider_stacked(opts)

      true ->
        rollup_rows = opts |> rollup_model_provider_rows() |> model_provider_names()
        tail_rows = tail_model_provider_rows(opts)

        Rollup.model_provider_stacked(merge_flat_rows(rollup_rows, tail_rows), stacked_opts)
    end
  end

  @doc """
  Hour-bucketed series (requests, cost, tokens, latency) over a window, read
  the hybrid way. Same row shape as `Rollup.hourly_series/2`:

      %{hour: DateTime, request_count: integer, cost_usd: Decimal,
        prompt_tokens: integer, completion_tokens: integer,
        total_latency_ms: integer}

  The closed, hour-aligned span of the window comes from
  `request_metrics_hourly` (`Rollup.hourly_series_from_rollup/1`) behind the
  coverage guard, and only the raw edges are aggregated — the partial first
  hour and the fresh tail, the same partition `summary/1` carves. Without a
  trusted rollup the WHOLE window answers raw, the numbers this reader has
  always published.

  The hybrid series answers SERVED traffic: the rollup keeps the classifier's
  own billed call (`request_type = 'router_decision'`) out of
  `request_count`, cost, tokens and latency, so on a window with router
  decisions it counts one request less per decision. The raw reader counts it.

  ## Options

    * `:from` — window start (DateTime); the hybrid path needs it
    * `:to`   — window end (DateTime)
    * `:timezone` — IANA zone for local-hour bucketing; default `"Etc/UTC"`
    * `:member_ids` / `:user_ids` — restrict to these ids
  """
  @spec hourly_series(keyword()) :: [map()]
  def hourly_series(opts \\ []) do
    if hybrid?(opts) and series_scope?(opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(opts, rollup_from, bound) do
        rollup_rows =
          Rollup.hourly_series_from_rollup(Keyword.merge(opts, from: rollup_from, to: bound))

        start_rows =
          if DateTime.compare(rollup_from, from) == :gt do
            edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
            raw_hourly_series_rows(opts, from, edge_to)
          else
            []
          end

        tail_from = max_dt(bound, rollup_from)

        tail_rows =
          if raw_arm?(tail_from, to),
            do: raw_hourly_series_rows(opts, tail_from, to),
            else: []

        merge_hourly_series(rollup_rows ++ start_rows ++ tail_rows)
      else
        raw_full_window_series(opts)
      end
    else
      raw_full_window_series(opts)
    end
  end

  # Full-window raw reserve of `hourly_series/1`: the reader this series has
  # always published. Without `:from` it keeps the raw reader's own default
  # window. With `:member_ids`/`:user_ids` the reserve must apply the scope
  # too — the raw reader only knows `group_id`, so handing it a member list
  # would answer org-wide and a scoped caller would silently widen (the very
  # leak the coverage guard exists to avoid).
  defp raw_full_window_series(opts) do
    if is_nil(opts[:from]) or (is_nil(opts[:member_ids]) and is_nil(opts[:user_ids])) do
      Rollup.hourly_series(nil, opts)
    else
      raw_hourly_series_rows(opts, Keyword.fetch!(opts, :from), opts[:to])
    end
  end

  # The rollup half of the series only knows the member and user scopes. A
  # filter it cannot express (`provider_id`, `model_id`, …) forces the raw
  # path, or the closed hours would silently answer org-wide.
  @series_keys [:from, :to, :timezone, :member_ids, :user_ids]

  defp series_scope?(opts), do: opts |> Keyword.keys() |> Enum.all?(&(&1 in @series_keys))

  # Raw edge of `hourly_series/1`: the same aggregate as
  # `Rollup.hourly_series/2`, bounded to one arm of the window and accepting
  # the member and user scopes the rollup half honours (the raw reader only
  # knows `group_id`). Duplicated on purpose — `Rollup` is this read's raw
  # reserve, not a module to grow here — and
  # `Tokengate.Metrics.HourlySeriesHybridTest` is what catches the drift: it
  # asserts the hybrid series equals the raw reader over the same window.
  defp raw_hourly_series_rows(opts, from, to) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestLog
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> maybe_member_ids(opts[:member_ids])
      |> maybe_user_ids(opts[:user_ids])
      |> select([rl], %{
        bucket:
          fragment(
            "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
            rl.inserted_at,
            ^timezone,
            ^timezone
          ),
        id: rl.id,
        provider_cost_usd: rl.provider_cost_usd,
        prompt_tokens: rl.prompt_tokens,
        completion_tokens: rl.completion_tokens,
        latency_ms: rl.latency_ms
      })
      |> subquery()

    from(b in bucketed,
      group_by: b.bucket,
      order_by: b.bucket,
      select: %{
        hour: b.bucket,
        request_count: count(b.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", b.provider_cost_usd),
        prompt_tokens: coalesce(sum(b.prompt_tokens), 0),
        completion_tokens: coalesce(sum(b.completion_tokens), 0),
        total_latency_ms: coalesce(sum(b.latency_ms), 0)
      }
    )
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        hour: to_utc_dt(row.hour),
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # Additive merge by hour instant. Every measure is a plain sum; the cost is
  # rounded to six decimals so a bucket answered by the rollup alone carries
  # the SAME Decimal shape the raw reader publishes for a `numeric(12,6)` sum
  # (the rollup stores integer micro-USD, which comes back as "2.5").
  defp merge_hourly_series(rows) do
    rows
    |> Enum.group_by(& &1.hour)
    |> Enum.map(fn {hour, group} ->
      %{
        hour: hour,
        request_count: Enum.sum(Enum.map(group, & &1.request_count)),
        cost_usd:
          group
          |> Enum.map(& &1.cost_usd)
          |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
          |> Decimal.round(6),
        prompt_tokens: Enum.sum(Enum.map(group, & &1.prompt_tokens)),
        completion_tokens: Enum.sum(Enum.map(group, & &1.completion_tokens)),
        total_latency_ms: Enum.sum(Enum.map(group, & &1.total_latency_ms))
      }
    end)
    |> Enum.sort_by(&DateTime.to_unix(&1.hour, :microsecond))
  end

  @doc """
  Serie diaria por proveedor del período (`Rollup.daily_series_by_provider/1`),
  híbrida sobre `request_metrics_hourly` + bordes crudos.
  """
  def daily_series_by_provider(opts \\ []) do
    cond do
      not hybrid?(opts) ->
        Rollup.daily_series_by_provider(opts)

      not coverage_ok?(opts) ->
        Rollup.daily_series_by_provider(opts)

      true ->
        from = Keyword.fetch!(opts, :from)
        to = Keyword.get(opts, :to)
        {rollup_from, rollup_to} = rollup_window(opts)

        rollup_rows =
          if DateTime.compare(rollup_to, rollup_from) == :gt do
            Rollup.daily_series_by_provider_from_rollup(
              Keyword.merge(opts, from: rollup_from, to: rollup_to)
            )
          else
            []
          end

        start_rows =
          if DateTime.compare(rollup_from, from) == :gt do
            edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
            Rollup.daily_series_by_provider(Keyword.merge(opts, from: from, to: edge_to))
          else
            []
          end

        tail_from = raw_tail_start(opts)

        tail_rows =
          if raw_arm?(tail_from, to),
            do: Rollup.daily_series_by_provider(Keyword.merge(opts, from: tail_from, to: to)),
            else: []

        merge_daily_provider_rows(rollup_rows ++ start_rows ++ tail_rows)
    end
  end

  defp merge_daily_provider_rows(rows) do
    rows
    |> Enum.group_by(&{&1.date, &1.provider_id, &1.label})
    |> Enum.map(fn {{date, provider_id, label}, entries} ->
      %{
        date: date,
        provider_id: provider_id,
        label: label,
        label_logo: Enum.find_value(entries, & &1.label_logo),
        request_count: Enum.reduce(entries, 0, &(&1.request_count + &2)),
        total_cost_usd:
          Enum.reduce(entries, Decimal.new(0), fn e, acc ->
            Decimal.add(acc, e.total_cost_usd)
          end),
        prompt_tokens: Enum.reduce(entries, 0, &(&1.prompt_tokens + &2)),
        completion_tokens: Enum.reduce(entries, 0, &(&1.completion_tokens + &2)),
        error_count: Enum.reduce(entries, 0, &((&1.error_count || 0) + &2))
      }
    end)
    |> Enum.sort_by(&{&1.date, &1.label})
  end

  # ---------------------------------------------------------------------
  # Model detail: member / group / service breakdowns and the daily series
  # ---------------------------------------------------------------------
  #
  # The three breakdowns and the daily series of `/stats/models/:id` group by
  # dimensions `request_metrics_hourly` already keeps (`group_member_id`,
  # `service_id`, `provider_id`) filtered by `model_id` — also a rollup
  # dimension — so they answer the closed, hour-aligned span of the window from
  # the rollup and only the raw EDGES from `request_logs`. Each reader keeps
  # the row shape of the raw reader it replaces and keeps that raw reader
  # (`Tokengate.Metrics.Rollup`) as the FULL-window reserve: with the flag off,
  # no `:from`, an option the rollup cannot express, or a guard that does not
  # vouch for the span, the WHOLE window answers raw.
  #
  # Every rollup measure leaves the classifier's own billed call
  # (`request_type = 'router_decision'`) out of `request_count`, cost, tokens
  # and latency, while the raw readers count it. The hybrid readers therefore
  # answer SERVED traffic: on a window with a router decision they count one
  # request less — and that decision's cost less — than the raw reader. The
  # divergence is accepted and pinned by
  # `Tokengate.Metrics.ModelDetailHybridTest`, never hidden.

  @doc """
  Per-member aggregate metrics for one model. Same row shape as
  `Rollup.breakdown_by_member_for_model/2`:

      %{group_member_id: binary, user_id: binary, group_id: binary,
        group_name: String.t(), user_email: String.t(), request_count: integer,
        cost_usd: Decimal, prompt_tokens: integer, completion_tokens: integer,
        avg_tps: float | nil}

  Hybrid — see the section comment above. `model_id` of `nil` answers `[]`.

  ## Options

    * `:from` — window start (DateTime); the hybrid path needs it
    * `:to`   — window end (DateTime)
    * `:member_ids` — restrict to these memberships
  """
  @spec breakdown_by_member_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_member_for_model(nil, _opts), do: []

  def breakdown_by_member_for_model(model_id, opts) when is_binary(model_id) do
    guard_opts = model_scope_opts(opts, model_id)

    if hybrid?(guard_opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(guard_opts, rollup_from, bound) and
           subject_dimensions_ready?(rollup_from, bound) do
        edges =
          model_detail_edges(
            &raw_member_for_model_rows/4,
            model_id,
            opts,
            from,
            rollup_from,
            bound,
            to
          )

        rows = rollup_member_for_model_rows(model_id, rollup_from, bound) ++ edges
        merge_member_for_model_rows(rows)
      else
        Rollup.breakdown_by_member_for_model(model_id, opts)
      end
    else
      Rollup.breakdown_by_member_for_model(model_id, opts)
    end
  end

  @doc """
  Per-group aggregate metrics for one model. Same row shape as
  `Rollup.breakdown_by_group_for_model/2`:

      %{group_id: binary, group_name: String.t(), request_count: integer,
        cost_usd: Decimal, prompt_tokens: integer, completion_tokens: integer,
        avg_tps: float | nil}

  Hybrid — see the section comment above. `model_id` of `nil` answers `[]`.
  """
  @spec breakdown_by_group_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_group_for_model(nil, _opts), do: []

  def breakdown_by_group_for_model(model_id, opts) when is_binary(model_id) do
    guard_opts = model_scope_opts(opts, model_id)

    if hybrid?(guard_opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(guard_opts, rollup_from, bound) do
        edges =
          model_detail_edges(
            &raw_group_for_model_rows/4,
            model_id,
            opts,
            from,
            rollup_from,
            bound,
            to
          )

        rows = rollup_group_for_model_rows(model_id, rollup_from, bound) ++ edges
        merge_group_for_model_rows(rows)
      else
        Rollup.breakdown_by_group_for_model(model_id, opts)
      end
    else
      Rollup.breakdown_by_group_for_model(model_id, opts)
    end
  end

  @doc """
  Per-service aggregate metrics for one model. Same row shape as
  `Rollup.breakdown_by_service_for_model/2`:

      %{service_id: binary, service_name: String.t(), request_count: integer,
        error_count: integer, cost_usd: Decimal, prompt_tokens: integer,
        completion_tokens: integer, cache_read_tokens: integer,
        avg_tps: float | nil}

  Hybrid — see the section comment above. `model_id` of `nil` answers `[]`.
  """
  @spec breakdown_by_service_for_model(String.t() | nil, keyword()) :: [map()]
  def breakdown_by_service_for_model(nil, _opts), do: []

  def breakdown_by_service_for_model(model_id, opts) when is_binary(model_id) do
    guard_opts = model_scope_opts(opts, model_id)

    if hybrid?(guard_opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(guard_opts, rollup_from, bound) do
        edges =
          model_detail_edges(
            &raw_service_for_model_rows/4,
            model_id,
            opts,
            from,
            rollup_from,
            bound,
            to
          )

        rows = rollup_service_for_model_rows(model_id, rollup_from, bound) ++ edges
        merge_service_for_model_rows(rows)
      else
        Rollup.breakdown_by_service_for_model(model_id, opts)
      end
    else
      Rollup.breakdown_by_service_for_model(model_id, opts)
    end
  end

  @doc """
  Daily series by provider for one model. Same row shape as
  `Rollup.daily_series_by_provider_for_model/2`:

      %{date: DateTime, label: String.t(), label_logo: String.t() | nil,
        request_count: integer, total_cost_usd: Decimal}

  Hybrid — see the section comment above: the closed days come from the rollup
  grouped by LOCAL day and `provider_id`, with the provider label resolved by
  the join, and the raw edges are the raw reader bounded to each arm.
  `model_id` of `nil` answers `[]`.
  """
  @spec daily_series_by_provider_for_model(String.t() | nil, keyword()) :: [map()]
  def daily_series_by_provider_for_model(nil, _opts), do: []

  def daily_series_by_provider_for_model(model_id, opts) when is_binary(model_id) do
    guard_opts = model_scope_opts(opts, model_id)

    if hybrid?(guard_opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(guard_opts, rollup_from, bound) do
        edges =
          model_detail_edges(
            &raw_daily_provider_for_model_rows/4,
            model_id,
            opts,
            from,
            rollup_from,
            bound,
            to
          )

        rows = rollup_daily_provider_for_model_rows(model_id, rollup_from, bound, opts) ++ edges
        merge_daily_provider_for_model_rows(rows)
      else
        Rollup.daily_series_by_provider_for_model(model_id, opts)
      end
    else
      Rollup.daily_series_by_provider_for_model(model_id, opts)
    end
  end

  # The coverage guard keys its verdict (and its watermarks) by the scope it is
  # asked about, and `model_id` is a rollup dimension: without it the closed
  # span would be verified — and stamped — as an org-wide hour, and a model
  # drill-down would inherit a verdict that was never about it.
  defp model_scope_opts(opts, model_id), do: Keyword.put(opts, :model_id, model_id)

  # Raw edges of a model detail reader: the partial first hour (only when
  # `from` is not hour-aligned) and the fresh tail, each one the raw reserve
  # bounded to that arm. Clamped with min/max against the window so a window
  # shorter than one hour partitions `[from, to]` without overlap or spill.
  defp model_detail_edges(raw_fun, model_id, opts, from, rollup_from, bound, to) do
    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_fun.(model_id, opts, from, edge_to)
      else
        []
      end

    tail_from = max_dt(bound, rollup_from)

    start_rows ++
      if(raw_arm?(tail_from, to), do: raw_fun.(model_id, opts, tail_from, to), else: [])
  end

  # -----------------------------------------------------------------------
  # Rollup halves
  # -----------------------------------------------------------------------

  # Mirrors `Rollup.breakdown_by_member_for_model/2` on the rollup side: same
  # served-only population and `subject_type == "user"` rule as the raw reader,
  # and the same INNER JOINs so a bucket whose membership, group or user no
  # longer exists is dropped exactly like the raw row it stands for.
  defp rollup_member_for_model_rows(model_id, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], m.model_id == ^model_id)
    |> where([m], is_nil(m.request_type) or m.request_type != "router_decision")
    |> where([m], m.subject_type == "user")
    # `day` is the UTC date of `hour_utc` and leads `request_metrics_hourly_model_idx`
    # (day, hour_utc, model_id): without it the model filter cannot seek and the
    # read scans every bucket of the window.
    |> rollup_day_bounds(from, to)
    |> join(:inner, [m], tm in GroupMember, on: m.group_member_id == tm.id)
    |> join(:inner, [m, tm], g in assoc(tm, :group))
    |> join(:inner, [m, tm, g], u in assoc(tm, :user))
    |> group_by([_m, tm, g, u], [tm.id, g.id, u.id])
    |> select([m, tm, g, u], %{
      group_member_id: tm.id,
      user_id: u.id,
      group_id: g.id,
      group_name: g.name,
      user_email: u.email,
      request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
      cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_id: row.group_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_micro),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # Same population as `Rollup.breakdown_by_group_for_model/2`: the membership
  # and its group, no user join (a membership keeps counting for its profile).
  defp rollup_group_for_model_rows(model_id, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], m.model_id == ^model_id)
    |> where([m], is_nil(m.request_type) or m.request_type != "router_decision")
    |> rollup_day_bounds(from, to)
    |> join(:inner, [m], tm in GroupMember, on: m.group_member_id == tm.id)
    |> join(:inner, [m, tm], g in assoc(tm, :group))
    |> group_by([_m, _tm, g], [g.id])
    |> select([m, _tm, g], %{
      group_id: g.id,
      group_name: g.name,
      request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
      cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        group_id: row.group_id,
        group_name: row.group_name,
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_micro),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # `service_id` is a rollup column: same INNER JOIN onto the service row the
  # raw reader uses, so a bucket of a deleted service drops on both sides.
  defp rollup_service_for_model_rows(model_id, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> where([m], m.model_id == ^model_id)
    |> where([m], is_nil(m.request_type) or m.request_type != "router_decision")
    |> rollup_day_bounds(from, to)
    |> join(:inner, [m], s in Service, on: m.service_id == s.id)
    |> group_by([_m, s], [s.id])
    |> select([m, s], %{
      service_id: s.id,
      service_name: s.name,
      request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
      error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
      cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        service_name: row.service_name,
        request_count: row.request_count,
        error_count: row.error_count,
        cost_usd: micro_to_decimal(row.cost_micro),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # Closed days of `daily_series_by_provider_for_model/2`: the LOCAL-day bucket
  # of every rollup hour (the UTC hour is the instant; the shift happens in the
  # same `date_trunc('day', ... AT TIME ZONE ...)` the raw reader uses) grouped
  # by `provider_id`. The label and its logo come from the LEFT JOIN — a bucket
  # without a provider row answers the same "—" the raw reader publishes — and
  # never from the GROUP BY.
  defp rollup_daily_provider_for_model_rows(model_id, from, to, opts) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")

    bucketed =
      RequestMetricsHourly
      |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
      |> where([m], m.model_id == ^model_id)
      |> rollup_day_bounds(from, to)
      |> select([m], %{
        bucket:
          fragment(
            "date_trunc('day', ? AT TIME ZONE ?) AT TIME ZONE ?",
            m.hour_utc,
            ^timezone,
            ^timezone
          ),
        provider_id: m.provider_id,
        request_count: m.request_count,
        cost_micro: m.cost_micro
      })
      |> subquery()

    from(b in bucketed,
      left_join: p in Provider,
      on: b.provider_id == p.id,
      group_by: [b.bucket, p.id],
      order_by: [b.bucket, p.id],
      select: %{
        date: b.bucket,
        provider_id: p.id,
        label: p.name,
        label_logo: p.logo_url,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_micro)
      }
    )
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        date: to_utc_dt(row.date),
        # The raw reader's own fallback (`Rollup.daily_series_by_provider_for_model/2`):
        # a bucket with no provider row answers the em dash, not a name.
        label: row.label || "—",
        label_logo: row.label_logo,
        request_count: row.request_count,
        total_cost_usd: micro_to_decimal(row.cost_micro)
      }
    end)
  end

  # -----------------------------------------------------------------------
  # Raw halves — the reserve bounded to one arm
  # -----------------------------------------------------------------------

  # Duplicated on purpose, like `raw_hourly_series_rows/3`: `Rollup` is this
  # read's raw reserve, not a module to grow here, and the merge needs the
  # LATENCY SUM the raw reader does not publish (it publishes `avg_tps`, and an
  # average cannot be re-summed). `Tokengate.Metrics.ModelDetailHybridTest`
  # asserts each hybrid breakdown equals the raw reader over the same window,
  # so a drift between the two is caught rather than published.
  defp raw_member_for_model_rows(model_id, opts, from, to) do
    RequestLog
    |> served_only()
    |> where([rl], rl.model_id == ^model_id)
    |> where([rl], rl.subject_type == "user")
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
    |> join(:inner, [_, tm], g in assoc(tm, :group))
    |> join(:inner, [_, tm], u in assoc(tm, :user))
    |> group_by([rl, tm, g, u], [tm.id, g.id, u.id])
    |> select([rl, tm, g, u], %{
      group_member_id: tm.id,
      user_id: u.id,
      group_id: g.id,
      group_name: g.name,
      user_email: u.email,
      request_count: count(rl.id),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_id: row.group_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  defp raw_group_for_model_rows(model_id, opts, from, to) do
    RequestLog
    |> served_only()
    |> where([rl], rl.model_id == ^model_id)
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> join(:inner, [rl], tm in GroupMember, on: rl.group_member_id == tm.id)
    |> join(:inner, [_, tm], g in assoc(tm, :group))
    |> group_by([rl, _tm, g], g.id)
    |> select([rl, _tm, g], %{
      group_id: g.id,
      group_name: g.name,
      request_count: count(rl.id),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        group_id: row.group_id,
        group_name: row.group_name,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  defp raw_service_for_model_rows(model_id, opts, from, to) do
    RequestLog
    |> served_only()
    |> where([rl], rl.model_id == ^model_id)
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> join(:inner, [rl], s in Service, on: rl.service_id == s.id)
    |> group_by([rl, s], s.id)
    |> select([rl, s], %{
      service_id: s.id,
      service_name: s.name,
      request_count: count(rl.id),
      error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        service_name: row.service_name,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  # The daily series' raw arm IS the raw reader bounded to the arm: its row
  # carries no latency, so nothing has to be re-derived.
  defp raw_daily_provider_for_model_rows(model_id, opts, from, to) do
    Rollup.daily_series_by_provider_for_model(model_id, Keyword.merge(opts, from: from, to: to))
  end

  # -----------------------------------------------------------------------
  # Merges — additive in every measure, derived values re-derived
  # -----------------------------------------------------------------------

  # Sums the measures of the rows of one identity. `avg_tps` is recomputed
  # from the summed completion tokens and latency (never averaged), and the
  # cost is rounded to six decimals so a row answered by the rollup alone
  # carries the SAME Decimal struct a raw `numeric(12,6)` sum publishes.
  defp sum_model_detail_rows(rows) do
    Enum.reduce(
      rows,
      %{
        request_count: 0,
        error_count: 0,
        cost_usd: Decimal.new(0),
        prompt_tokens: 0,
        completion_tokens: 0,
        cache_read_tokens: 0,
        total_latency_ms: 0
      },
      fn row, acc ->
        %{
          request_count: acc.request_count + row.request_count,
          error_count: acc.error_count + (row[:error_count] || 0),
          cost_usd: Decimal.add(acc.cost_usd, row.cost_usd),
          prompt_tokens: acc.prompt_tokens + (row[:prompt_tokens] || 0),
          completion_tokens: acc.completion_tokens + (row[:completion_tokens] || 0),
          cache_read_tokens: acc.cache_read_tokens + (row[:cache_read_tokens] || 0),
          total_latency_ms: acc.total_latency_ms + (row[:total_latency_ms] || 0)
        }
      end
    )
  end

  defp merge_member_for_model_rows(rows) do
    rows
    |> Enum.group_by(&{&1.group_member_id, &1.group_id, &1.user_id})
    |> Enum.map(fn {_identity, group} ->
      agg = sum_model_detail_rows(group)
      [first | _] = group

      %{
        group_member_id: first.group_member_id,
        user_id: first.user_id,
        group_id: first.group_id,
        group_name: first.group_name,
        user_email: first.user_email,
        request_count: agg.request_count,
        cost_usd: Decimal.round(agg.cost_usd, 6),
        prompt_tokens: agg.prompt_tokens,
        completion_tokens: agg.completion_tokens,
        avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
      }
    end)
    |> sort_by_cost()
  end

  defp merge_group_for_model_rows(rows) do
    rows
    |> Enum.group_by(& &1.group_id)
    |> Enum.map(fn {_identity, group} ->
      agg = sum_model_detail_rows(group)
      [first | _] = group

      %{
        group_id: first.group_id,
        group_name: first.group_name,
        request_count: agg.request_count,
        cost_usd: Decimal.round(agg.cost_usd, 6),
        prompt_tokens: agg.prompt_tokens,
        completion_tokens: agg.completion_tokens,
        avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
      }
    end)
    |> sort_by_cost()
  end

  defp merge_service_for_model_rows(rows) do
    rows
    |> Enum.group_by(& &1.service_id)
    |> Enum.map(fn {_identity, group} ->
      agg = sum_model_detail_rows(group)
      [first | _] = group

      %{
        service_id: first.service_id,
        service_name: first.service_name,
        request_count: agg.request_count,
        error_count: agg.error_count,
        cost_usd: Decimal.round(agg.cost_usd, 6),
        prompt_tokens: agg.prompt_tokens,
        completion_tokens: agg.completion_tokens,
        cache_read_tokens: agg.cache_read_tokens,
        avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
      }
    end)
    |> sort_by_cost()
  end

  # Keyed by the same tuple the raw reader groups by (local day, label, logo):
  # two providers that share a name merge into one row on both sides.
  defp merge_daily_provider_for_model_rows(rows) do
    rows
    |> Enum.group_by(&{&1.date, &1.label, &1.label_logo})
    |> Enum.map(fn {{date, label, logo}, entries} ->
      %{
        date: date,
        label: label,
        label_logo: logo,
        request_count: Enum.reduce(entries, 0, &(&1.request_count + &2)),
        total_cost_usd:
          entries
          |> Enum.map(& &1.total_cost_usd)
          |> Enum.reduce(Decimal.new(0), &Decimal.add/2)
          |> Decimal.round(6)
      }
    end)
    |> Enum.sort_by(&{&1.date, &1.label})
  end

  # ---------------------------------------------------------------------
  # Efficiency summary and per-service summaries
  # ---------------------------------------------------------------------
  #
  # Both are the same hybrid split as the readers above: the closed,
  # hour-aligned span of the window from `request_metrics_hourly`, the raw
  # EDGES of `request_logs` bounded to each arm, the additive measures summed
  # and the derived values built ONCE from the total by the raw reader's own
  # builder (`Rollup.build_efficiency_summary/1`), so the published map cannot
  # drift between the two paths.
  #
  # Served traffic: every rollup measure leaves `request_type =
  # 'router_decision'` out, while both raw readers count it. Pinned by
  # `Tokengate.Metrics.EfficiencyHybridTest`.

  @doc """
  Efficiency summary of the period: exactly the map
  `Rollup.efficiency_summary/1` publishes (errors and their cost, recovered
  fallbacks, local cache hits, thinking tax, human-versus-service split).

  Hybrid — the closed part of the window answers from the rollup and only the
  raw edges are aggregated; the raw reader over the WHOLE window is the reserve
  when the hybrid is off or the guard does not vouch for the span.

  ## Readiness

  The rollup half sums `error_cost_micro`, `fallback_recovered_count`,
  `think_count`, `think_cost_micro`, `think_completion_tokens` and
  `local_cache_hit_count` — all added by the FinOps migration as `NOT NULL
  DEFAULT 0`, so a bucket written before it holds 0 and a SUM would undercount
  it in silence. Those buckets are EXACTLY the ones carrying a NULL
  `subject_type` (same migration), which `subject_dimensions_ready?/2` already
  refuses; the split by `subject_type` needs that probe anyway.
  """
  @spec efficiency_summary(keyword()) :: map()
  def efficiency_summary(opts \\ []) do
    if hybrid?(opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(opts, rollup_from, bound) and
           subject_dimensions_ready?(rollup_from, bound) do
        [
          rollup_efficiency_measures(opts, rollup_from, bound)
          | efficiency_raw_edges(opts, from, rollup_from, bound, to)
        ]
        |> sum_efficiency_measures()
        |> Rollup.build_efficiency_summary()
      else
        Rollup.efficiency_summary(opts)
      end
    else
      Rollup.efficiency_summary(opts)
    end
  end

  @doc """
  Per-service aggregate metrics for a window: exactly the map
  `Rollup.service_summaries/2` publishes, keyed by `service_id` (`:cost_usd`,
  `:request_count`, `:error_count`, `:prompt_tokens`, `:completion_tokens`,
  `:cache_read_tokens`, `:avg_latency_ms`, `:avg_tps`).

  `service_id` IS a rollup dimension (added with the FinOps dimensions), so the
  closed, hour-aligned span answers from `request_metrics_hourly` behind the
  coverage guard and only the raw edges are aggregated. `avg_latency_ms` and
  `avg_tps` are recomputed from the summed latency/count and
  completion-token totals, never averaged. Services without traffic in the
  window are absent, exactly like the raw reader.
  """
  @spec service_summaries([binary()], keyword()) :: %{binary() => map()}
  def service_summaries(service_ids, opts \\ [])

  def service_summaries([], _opts), do: %{}

  def service_summaries(service_ids, opts) when is_list(service_ids) do
    if hybrid?(opts) do
      {rollup_from, bound} = rollup_window(opts)
      from = Keyword.fetch!(opts, :from)
      to = Keyword.get(opts, :to)

      if rollup_trusted?(opts, rollup_from, bound) do
        rows =
          rollup_service_summary_rows(service_ids, rollup_from, bound) ++
            service_summary_edges(service_ids, opts, from, rollup_from, bound, to)

        merge_service_summary_rows(rows)
      else
        Rollup.service_summaries(service_ids, opts)
      end
    else
      Rollup.service_summaries(service_ids, opts)
    end
  end

  # -----------------------------------------------------------------------
  # Efficiency summary: rollup half, raw arms and the additive merge
  # -----------------------------------------------------------------------

  # Mirrors `Rollup.efficiency_measures/1` on the rollup side: the same
  # measures, filter for filter, over `[from, to)`. Every measure already
  # excludes the classifier's own billed call, and the human/service split reads
  # the bucket's `subject_type` dimension.
  defp rollup_efficiency_measures(opts, from, to) do
    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      select: %{
        total_requests: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        total_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        error_requests: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        error_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.error_cost_micro),
        fallback_recovered_count:
          fragment("COALESCE(SUM(?), 0)::bigint", m.fallback_recovered_count),
        local_cache_hits: fragment("COALESCE(SUM(?), 0)::bigint", m.local_cache_hit_count),
        think_requests: fragment("COALESCE(SUM(?), 0)::bigint", m.think_count),
        think_cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.think_cost_micro),
        think_completion_tokens:
          fragment("COALESCE(SUM(?), 0)::bigint", m.think_completion_tokens),
        human_requests:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'user'), 0)::bigint",
            m.request_count,
            m.subject_type
          ),
        human_cost_micro:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'user'), 0)::bigint",
            m.cost_micro,
            m.subject_type
          ),
        service_requests:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'service'), 0)::bigint",
            m.request_count,
            m.subject_type
          ),
        service_cost_micro:
          fragment(
            "COALESCE(SUM(?) FILTER (WHERE ? = 'service'), 0)::bigint",
            m.cost_micro,
            m.subject_type
          )
      }
    )
    |> rollup_day_bounds(from, to)
    |> maybe_rollup_scope(opts)
    |> Repo.one(timeout: stats_query_timeout())
    |> then(fn row ->
      %{
        total_requests: row.total_requests,
        total_cost_usd: micro_to_decimal(row.total_cost_micro),
        error_requests: row.error_requests,
        error_cost_usd: micro_to_decimal(row.error_cost_micro),
        fallback_recovered_count: row.fallback_recovered_count,
        local_cache_hits: row.local_cache_hits,
        think_requests: row.think_requests,
        think_cost_usd: micro_to_decimal(row.think_cost_micro),
        think_completion_tokens: row.think_completion_tokens,
        human_requests: row.human_requests,
        human_cost_usd: micro_to_decimal(row.human_cost_micro),
        service_requests: row.service_requests,
        service_cost_usd: micro_to_decimal(row.service_cost_micro)
      }
    end)
  end

  # The raw edges of the efficiency summary: the partial first hour (only when
  # `from` is not hour-aligned) plus everything from the end of the rollup span,
  # each one the raw measure pass bounded to that arm.
  defp efficiency_raw_edges(opts, from, rollup_from, bound, to) do
    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        [raw_efficiency_measures(opts, from, edge_to)]
      else
        []
      end

    tail_from = max_dt(bound, rollup_from)

    start_rows ++
      if(raw_arm?(tail_from, to), do: [raw_efficiency_measures(opts, tail_from, to)], else: [])
  end

  defp raw_efficiency_measures(opts, from, to) do
    Rollup.efficiency_measures(opts |> Keyword.put(:from, from) |> Keyword.put(:to, to))
  end

  @efficiency_measure_keys [
    :total_requests,
    :total_cost_usd,
    :error_requests,
    :error_cost_usd,
    :fallback_recovered_count,
    :local_cache_hits,
    :think_requests,
    :think_cost_usd,
    :think_completion_tokens,
    :human_requests,
    :human_cost_usd,
    :service_requests,
    :service_cost_usd
  ]

  # Every measure is additive: the halves are summed key by key and the money
  # (`Decimal`) with `Decimal.add/2`. The published map is built ONCE from the
  # total, so no half can drop a counter the other one carries.
  #
  # The summed money is re-scaled to the six decimals of the raw reader's
  # `SUM(numeric(12,6))` so a hybrid total carries the SAME Decimal struct a raw
  # total publishes (the rollup stores micro-USD, and `Decimal.add/2` keeps
  # whichever scale the operands had).
  @efficiency_cost_keys [
    :total_cost_usd,
    :error_cost_usd,
    :think_cost_usd,
    :human_cost_usd,
    :service_cost_usd
  ]

  defp sum_efficiency_measures([first | rest]) do
    Enum.reduce(rest, first, fn row, acc ->
      Map.new(@efficiency_measure_keys, fn key -> {key, add_measure(acc[key], row[key])} end)
    end)
    |> Map.new(fn {key, value} ->
      if key in @efficiency_cost_keys, do: {key, Decimal.round(value, 6)}, else: {key, value}
    end)
  end

  defp add_measure(%Decimal{} = a, %Decimal{} = b), do: Decimal.add(a, b)
  defp add_measure(a, b), do: a + b

  # -----------------------------------------------------------------------
  # Service summaries: rollup half, raw arms and the additive merge
  # -----------------------------------------------------------------------

  # `service_id` is a rollup column, so the closed span is one grouped read.
  # `latency_count` rides along because `avg_latency_ms` is a mean over the
  # requests that actually measured it.
  defp rollup_service_summary_rows(service_ids, from, to) do
    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      where: m.service_id in ^service_ids,
      where: is_nil(m.request_type) or m.request_type != "router_decision",
      group_by: [m.service_id],
      select: %{
        service_id: m.service_id,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
        latency_count: fragment("COALESCE(SUM(?), 0)::bigint", m.latency_count)
      }
    )
    |> rollup_day_bounds(from, to)
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        request_count: row.request_count,
        error_count: row.error_count,
        cost_usd: micro_to_decimal(row.cost_micro),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        total_latency_ms: row.total_latency_ms,
        latency_count: row.latency_count
      }
    end)
  end

  # A copy of `Rollup.service_summaries/2` bounded to one arm. Duplicated on
  # purpose, like the other raw arms in this module: the merge needs the
  # `total_latency_ms`/`latency_count` pair the reader folds into
  # `avg_latency_ms`, and an average cannot be re-summed.
  defp raw_service_summary_rows(service_ids, _opts, from, to) do
    RequestLog
    |> served_only()
    |> where([rl], rl.service_id in ^service_ids)
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> group_by([rl], rl.service_id)
    |> select([rl], %{
      service_id: rl.service_id,
      request_count: count(rl.id),
      error_count: fragment("SUM(CASE WHEN ? >= 400 THEN 1 ELSE 0 END)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms),
      latency_count: fragment("COUNT(?)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        service_id: row.service_id,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        total_latency_ms: row.total_latency_ms,
        latency_count: row.latency_count
      }
    end)
  end

  defp service_summary_edges(service_ids, opts, from, rollup_from, bound, to) do
    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_service_summary_rows(service_ids, opts, from, edge_to)
      else
        []
      end

    tail_from = max_dt(bound, rollup_from)

    start_rows ++
      if(raw_arm?(tail_from, to),
        do: raw_service_summary_rows(service_ids, opts, tail_from, to),
        else: []
      )
  end

  defp merge_service_summary_rows(rows) do
    rows
    |> Enum.group_by(& &1.service_id)
    |> Map.new(fn {service_id, group} ->
      agg =
        Enum.reduce(
          group,
          %{
            request_count: 0,
            error_count: 0,
            cost_usd: Decimal.new(0),
            prompt_tokens: 0,
            completion_tokens: 0,
            cache_read_tokens: 0,
            total_latency_ms: 0,
            latency_count: 0
          },
          fn row, acc ->
            %{
              request_count: acc.request_count + row.request_count,
              error_count: acc.error_count + row.error_count,
              cost_usd: Decimal.add(acc.cost_usd, row.cost_usd),
              prompt_tokens: acc.prompt_tokens + row.prompt_tokens,
              completion_tokens: acc.completion_tokens + row.completion_tokens,
              cache_read_tokens: acc.cache_read_tokens + row.cache_read_tokens,
              total_latency_ms: acc.total_latency_ms + row.total_latency_ms,
              latency_count: acc.latency_count + row.latency_count
            }
          end
        )

      {service_id,
       %{
         service_id: service_id,
         request_count: agg.request_count,
         error_count: agg.error_count,
         cost_usd: Decimal.round(agg.cost_usd, 6),
         prompt_tokens: agg.prompt_tokens,
         completion_tokens: agg.completion_tokens,
         cache_read_tokens: agg.cache_read_tokens,
         avg_latency_ms: service_avg_latency(agg.total_latency_ms, agg.latency_count),
         avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
       }}
    end)
  end

  # Same formula as the private `Rollup.compute_avg_latency/2`: the mean over
  # the requests that measured a latency, `nil` when there are none.
  defp service_avg_latency(_total_ms, 0), do: nil
  defp service_avg_latency(total_ms, count) when count > 0, do: Float.round(total_ms / count, 1)

  @doc "Top N horas con más requests o costo. Same shape as `Rollup.busiest_hours/2`."
  def busiest_hours(group_id \\ nil, opts \\ [])

  def busiest_hours(group_id, opts) when not is_nil(group_id),
    do: Rollup.busiest_hours(group_id, opts)

  def busiest_hours(nil, opts) do
    cond do
      not hybrid?(opts) ->
        Rollup.busiest_hours(nil, opts)

      # El bucket local del rollup es el bucket UTC: sólo coincide con la
      # hora local cuando el offset de la zona es de horas enteras (LatAm,
      # Europa). Con offsets :30/:45 la respuesta exacta exige el crudo.
      not whole_hour_zone?(opts) ->
        Rollup.busiest_hours(nil, opts)

      # Mismo guard que el resto de las gráficas híbridas: con un hueco en el
      # rollup el top saldría subcontado en silencio.
      not coverage_ok?(opts) ->
        Rollup.busiest_hours(nil, opts)

      true ->
        # Rollup: buckets UTC enteros → key = instante (para zonas de hora
        # entera el bucket UTC ES la hora local). Cola cruda: el mismo
        # date_trunc local del lado completo, que aterriza en el mismo
        # instante. Merge aditivo por key y top-N en memoria.
        counts =
          Enum.reduce(tail_hour_buckets(opts), rollup_hour_buckets(opts), fn {bucket, vals},
                                                                             acc ->
            Map.update(acc, bucket, vals, fn cur ->
              %{
                request_count: cur.request_count + vals.request_count,
                cost_usd: Decimal.add(cur.cost_usd, vals.cost_usd)
              }
            end)
          end)

        limit = Keyword.get(opts, :limit, 5)
        metric = Keyword.get(opts, :metric, :requests)

        # Tie-break: on equal cost/count the EARLIER bucket wins, so the top-N
        # is deterministic run to run. The old `:cost` branch compared a
        # transposed tuple (`{v1.request_count, b2} >= {v2.request_count, b1}`),
        # i.e. count ascending against a bucket from the OTHER row — neither
        # antisymmetric nor stable, so the chart could reshuffle between two
        # identical reads.
        sorted =
          case metric do
            :cost ->
              Enum.sort(counts, fn {b1, v1}, {b2, v2} ->
                case Decimal.compare(v1.cost_usd, v2.cost_usd) do
                  :eq -> {-v1.request_count, b1} <= {-v2.request_count, b2}
                  order -> order == :gt
                end
              end)

            _ ->
              Enum.sort_by(counts, fn {bucket, vals} -> {-vals.request_count, bucket} end)
          end

        sorted
        |> Enum.take(limit)
        |> Enum.map(fn {bucket, vals} ->
          %{bucket: bucket, request_count: vals.request_count, cost_usd: vals.cost_usd}
        end)
    end
  end

  # Coverage verdict for the closed span of a hybrid read — one call site per
  # aggregate, cached per (scope, span) inside `rollup_trusted?/3`.
  defp coverage_ok?(opts) do
    {from, to} = rollup_window(opts)
    rollup_trusted?(opts, from, to)
  end

  # The per-user and per-member rollup halves keep only `subject_type = 'user'`
  # buckets (a SERVICE row can carry a `user_id`). A bucket aggregated before
  # the rollup carried the subject has it NULL and would be dropped by that
  # filter, so a window holding one answers from the raw logs until
  # `HourlyAggregate.repair_dimensions/1` re-aggregates its day.
  defp subject_dimensions_ready?(from, to) do
    probe_populated?(:dimensions, from, to, fn ->
      HourlyAggregate.dimensions_populated?(from, to)
    end)
  end

  # El offset de la zona en `from` y en el corte del rollup debe ser de
  # horas enteras (un DST que cae dentro de la ventana mueve el offset, no
  # lo vuelve fraccionario — se revisa en ambos extremos).
  defp whole_hour_zone?(opts) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    from = Keyword.fetch!(opts, :from)

    Enum.all?([from, tail_floor()], fn instant ->
      shifted = DateTime.shift_zone!(instant, timezone)
      rem(DateTime.diff(shifted, DateTime.shift_zone!(instant, "Etc/UTC")), 3600) == 0
    end)
  end

  # Suma filas planas idénticas ({model_id, provider_stats_id}) — rollup y
  # cola cruda pueden traer la misma pareja. `Enum.group_by` + un reduce por
  # grupo: O(n) en lugar del `Enum.find_index` + `List.update_at` (O(n²) con
  # una lista que además se reconstruía entera en cada fila de la cola).
  defp merge_flat_rows(rollup_rows, tail_rows) do
    (rollup_rows ++ tail_rows)
    |> Enum.group_by(&{&1.model_id, &1.provider_stats_id})
    |> Enum.map(fn {_key, [row | rest]} ->
      Enum.reduce(rest, row, fn other, acc ->
        %{
          acc
          | request_count: acc.request_count + other.request_count,
            cost_usd: Decimal.add(acc.cost_usd, other.cost_usd)
        }
      end)
    end)
  end

  # ---------------------------------------------------------------------
  # Rollup-side queries
  # ---------------------------------------------------------------------

  # Los breakdowns híbridos parten la ventana en el MISMO corte alineado a
  # la hora que el summary: el rollup responde [from, tail_floor) con
  # buckets completos (semántica `<`) y el crudo [tail_floor, to]. El corte
  # anterior era al segundo (`tail_from/0`): el bucket que contiene el corte
  # quedaba a caballo de los dos lados — contado doble o descubierto según
  # `<=`/`<` — y un arranque de ventana a media hora perdía su bucket
  # parcial en el lado rollup.
  # Same time partition as `summary/2` for every hybrid aggregate. In a closed
  # window (last month, previous period) the cutoff MUST honor its `to`: the
  # fresh-tail floor alone would fold current-month rollup buckets into an old
  # month, while the raw tail would (correctly) return empty and not catch it.
  defp rollup_window(opts) do
    {ceil_hour(Keyword.fetch!(opts, :from)), rollup_bound(Keyword.get(opts, :to))}
  end

  defp raw_tail_start(opts) do
    {rollup_from, rollup_to} = rollup_window(opts)
    max_dt(rollup_to, rollup_from)
  end

  defp rollup_breakdown(:model, opts) do
    {from, to} = rollup_window(opts)

    Rollup.breakdown_by_model_from_rollup(
      from: from,
      to: to,
      # Member scope is a rollup column (`group_member_id`) and the raw half
      # filters on it too — dropping it here made a member-scoped viewer see
      # org-wide model rows on the closed part of the window.
      member_ids: opts[:member_ids],
      user_ids: opts[:user_ids],
      model_id: opts[:model_id],
      provider_id: opts[:provider_id],
      group_by: Keyword.get(opts, :group_by, :model)
    )
  end

  defp rollup_breakdown(:member, opts) do
    {from, to} = rollup_window(opts)

    Rollup.breakdown_by_member_from_rollup(
      from: from,
      to: to,
      member_ids: opts[:member_ids],
      user_ids: opts[:user_ids],
      model_id: opts[:model_id],
      provider_id: opts[:provider_id]
    )
  end

  defp rollup_breakdown(:group, opts) do
    {from, to} = rollup_window(opts)

    Rollup.breakdown_by_group_from_rollup(
      from: from,
      to: to,
      member_ids: opts[:member_ids],
      user_ids: opts[:user_ids],
      model_id: opts[:model_id],
      provider_id: opts[:provider_id]
    )
  end

  # ---------------------------------------------------------------------
  # Per-user reads (hybrid: rollup closed buckets + raw tail)
  # ---------------------------------------------------------------------

  # Rollup half of `breakdown_by_user/1`. Mirrors `Rollup.breakdown_by_user/1`
  # exactly — the durable identity is the bucket's own `user_id` column, the
  # membership context is LEFT joined (a rotated membership leaves the bucket
  # alive with a NULL `group_member_id`), and `membership_ids`/`group_ids` ride
  # along so the tail merge can rebuild `memberships`/`groups` as the UNION
  # seen over the whole window instead of approximating with a max.
  defp rollup_by_user_rows(opts) do
    {from, to} = rollup_window(opts)

    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      # Same rule as the raw half (`subject_type = 'user'`): a SERVICE row
      # can carry `user_id`, and without the filter the user ranking summed
      # service traffic. Stale (NULL subject) buckets are kept out of the
      # window by `subject_dimensions_ready?/2`, never silently dropped here.
      where: m.subject_type == "user",
      left_join: tm in GroupMember,
      on: m.group_member_id == tm.id,
      as: :member,
      left_join: u in User,
      on: m.user_id == u.id,
      as: :user,
      where: not is_nil(u.id),
      group_by: [m.user_id, u.id],
      select: %{
        user_id: u.id,
        user_name: u.name,
        user_email: u.email,
        membership_ids: fragment("ARRAY_AGG(DISTINCT ?::text)", tm.id),
        group_ids: fragment("ARRAY_AGG(DISTINCT ?::text)", tm.group_id),
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        error_count: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
        cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_creation_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
      }
    )
    |> rollup_day_bounds(from, to)
    |> maybe_rollup_scope(opts)
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(&by_user_row/1)
  end

  # Raw side of `breakdown_by_user/1`: a copy of `Rollup.breakdown_by_user/1`
  # bounded to the arm being read. It is duplicated here on purpose (rollup
  # module is not ours to change) — if `Rollup.breakdown_by_user/1` gains or
  # renames a dimension, this must follow, and the parity test in
  # `stats_queries_test.exs` is what catches the drift: it asserts the hybrid
  # result equals the raw aggregation over the same window.
  #
  # `subject_type = 'user'` mirrors `Rollup.breakdown_by_user/1`: a SERVICE row
  # can carry `user_id` (attribution/top-ups populate it), and without the
  # filter the user ranking summed service traffic — and drifted from
  # `breakdown_by_service/1` by exactly the rows that carry both ids.
  # Served traffic only, like the rollup half: a `router_decision` row is the
  # classifier's own call, and counting it here but not there made a user's
  # figures change the moment the rollup covered the window.
  defp raw_by_user_rows(opts, from, to) do
    RequestLog
    |> where([rl], rl.subject_type == "user")
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> maybe_user_ids(opts[:user_ids])
    |> maybe_provider_id(opts[:provider_id])
    |> join(:left, [rl], tm in GroupMember, on: rl.group_member_id == tm.id, as: :member)
    |> join(:left, [rl], u in User, on: rl.user_id == u.id, as: :user)
    |> where([user: u], not is_nil(u.id))
    |> group_by([user: u], u.id)
    |> select([rl, user: u, member: tm], %{
      user_id: u.id,
      user_name: u.name,
      user_email: u.email,
      membership_ids: fragment("ARRAY_AGG(DISTINCT ?::text)", tm.id),
      group_ids: fragment("ARRAY_AGG(DISTINCT ?::text)", tm.group_id),
      request_count: count(rl.id),
      error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
      cache_creation_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_creation_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        user_id: row.user_id,
        user_name: row.user_name,
        user_email: row.user_email,
        membership_ids: row.membership_ids,
        group_ids: row.group_ids,
        request_count: row.request_count,
        error_count: row.error_count || 0,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        cache_creation_tokens: row.cache_creation_tokens,
        total_latency_ms: row.total_latency_ms
      }
    end)
  end

  defp by_user_row(row) do
    %{
      user_id: row.user_id,
      user_name: row.user_name,
      user_email: row.user_email,
      membership_ids: row.membership_ids,
      group_ids: row.group_ids,
      request_count: row.request_count,
      error_count: row.error_count || 0,
      cost_usd: micro_to_decimal(row.cost_usd_raw),
      prompt_tokens: row.prompt_tokens,
      completion_tokens: row.completion_tokens,
      cache_read_tokens: row.cache_read_tokens,
      cache_creation_tokens: row.cache_creation_tokens,
      total_latency_ms: row.total_latency_ms
    }
  end

  # Raw arms of the per-user hybrid: the partial first hour (when `from` is
  # not hour-aligned) plus everything from the rollup's end of window. Same
  # partition as `raw_breakdown/3`.
  defp raw_user_edges(opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    rollup_from = ceil_hour(from)

    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_by_user_rows(opts, from, edge_to)
      else
        []
      end

    tail_from = raw_tail_start(opts)

    start_rows ++
      if(raw_arm?(tail_from, to), do: raw_by_user_rows(opts, tail_from, to), else: [])
  end

  # Merges the two halves per user: additive counters summed, `memberships`
  # and `groups` rebuilt from the union of the live memberships each half saw.
  defp merge_user_rows(rollup_rows, raw_rows) do
    rows = rollup_rows ++ raw_rows
    # Labels are resolved ONCE per read (never per row) and not at all for an
    # empty window — an empty period used to pay a `groups` query whose result
    # was never printed.
    group_names = if rows == [], do: %{}, else: Tokengate.Accounts.group_names_by_id()

    rows
    |> Enum.group_by(& &1.user_id)
    |> Enum.map(fn {_user_id, [first | rest]} ->
      member_ids = union_ids([first | rest], :membership_ids)
      group_ids = union_ids([first | rest], :group_ids)

      merged = Enum.reduce(rest, first, &sum_row/2)

      %{
        user_id: merged.user_id,
        user_name: merged.user_name,
        user_email: merged.user_email,
        memberships: length(member_ids),
        groups:
          group_ids
          |> Enum.map(&%{id: &1, name: Map.get(group_names, &1, "—")})
          |> Enum.sort_by(& &1.name),
        request_count: merged.request_count,
        error_count: Map.get(merged, :error_count, 0),
        cost_usd: merged.cost_usd,
        prompt_tokens: merged.prompt_tokens,
        completion_tokens: merged.completion_tokens,
        cache_read_tokens: Map.get(merged, :cache_read_tokens, 0),
        cache_creation_tokens: Map.get(merged, :cache_creation_tokens, 0),
        # A single-row group never went through `sum_row/2`, so derive the
        # ratio here (same formula) instead of reading a missing key.
        avg_tps: compute_tps(merged.completion_tokens, merged[:total_latency_ms] || 0)
      }
    end)
    |> sort_by_cost()
  end

  defp union_ids(rows, key) do
    rows
    |> Enum.flat_map(&(Map.get(&1, key) || []))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # ---------------------------------------------------------------------
  # Model + member batch (dashboard): ONE grouped read per half
  # ---------------------------------------------------------------------

  # Flat rows keyed by (user, membership, group, model). Both the per-model and
  # the per-member tables are pivots of this SAME result, so the dashboard pays
  # one scan per half instead of two.
  #
  # TWO passes over two very different row counts: the aggregate runs on the
  # bucket columns alone (`user_id`, `group_member_id`, `model_id`) and the
  # joins that turn those ids into names are applied to its OUTPUT. Grouping by
  # `u.id`/`tm.id`/`t.id`/`ma.id` (both sides of every join) instead made the
  # planner hash-join the whole window before aggregating, and the six-uuid
  # sort key spilled to disk — `Sort Method: external merge  Disk: 17432kB`
  # for 125 output rows, over half the query's time. The names cannot ride in
  # the first pass either: a `MAX()` on them still joins every input row.
  # Measured (2M logs, 25 users): 210 → 79 ms over 7 days and 6.7 → 4.9 ms in
  # the 3h window this reader actually asks for.
  #
  # The outer GROUP BY is deliberate, not redundant: `request_metrics_hourly`
  # has NO foreign key on `group_member_id` (unlike `request_logs`, whose FK is
  # `ON DELETE SET NULL`), so a rollup bucket keeps the id of a membership that
  # no longer exists. Skipping the aggregate would hand the pivots N rows that
  # all resolve to the same NULL membership instead of the one row the single
  # GROUP BY produced.
  defp rollup_model_member_rows(opts) do
    {from, to} = rollup_window(opts)

    buckets =
      from(m in RequestMetricsHourly,
        where: m.hour_utc >= ^from and m.hour_utc < ^to,
        # The subject rides along so `member_rows/1` can keep user traffic
        # only; the model rows sum both subjects, like the raw breakdown.
        group_by: [m.user_id, m.group_member_id, m.model_id, m.subject_type],
        select: %{
          user_id: m.user_id,
          group_member_id: m.group_member_id,
          model_id: m.model_id,
          subject_type: m.subject_type,
          request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
          cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro),
          prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
          completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
          cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
          total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms)
        }
      )
      |> rollup_day_bounds(from, to)
      |> maybe_rollup_scope(opts)
      |> subquery()

    from(b in buckets,
      left_join: ma in Model,
      on: b.model_id == ma.id,
      as: :model,
      left_join: u in User,
      on: b.user_id == u.id,
      as: :user,
      left_join: tm in GroupMember,
      on: b.group_member_id == tm.id,
      as: :member,
      left_join: t in assoc(tm, :group),
      as: :group,
      group_by: [b.user_id, u.id, tm.id, t.id, ma.id, b.subject_type],
      select: %{
        user_id: b.user_id,
        user_email: u.email,
        group_member_id: tm.id,
        group_name: t.name,
        model_id: ma.id,
        model_name: ma.name,
        subject_type: b.subject_type,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", b.cost_usd_raw),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", b.total_latency_ms)
      }
    )
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row -> Map.put(row, :cost_usd, micro_to_decimal(row.cost_usd_raw)) end)
  end

  defp raw_model_member_rows(opts, from, to) do
    # Same two-pass shape as `rollup_model_member_rows/1`; the names are joined
    # onto the aggregate instead of into it.
    buckets =
      RequestLog
      |> where([rl], rl.inserted_at >= ^from)
      |> maybe_to(to)
      |> maybe_member_ids(opts[:member_ids])
      |> maybe_user_ids(opts[:user_ids])
      |> maybe_provider_id(opts[:provider_id])
      |> group_by([rl], [rl.user_id, rl.group_member_id, rl.model_id, rl.subject_type])
      |> select([rl], %{
        user_id: rl.user_id,
        group_member_id: rl.group_member_id,
        model_id: rl.model_id,
        subject_type: rl.subject_type,
        request_count: count(),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
      })
      |> subquery()

    from(b in buckets,
      left_join: ma in Model,
      on: b.model_id == ma.id,
      as: :model,
      left_join: u in User,
      on: b.user_id == u.id,
      as: :user,
      left_join: tm in GroupMember,
      on: b.group_member_id == tm.id,
      as: :member,
      left_join: t in assoc(tm, :group),
      as: :group,
      group_by: [b.user_id, u.id, tm.id, t.id, ma.id, b.subject_type],
      select: %{
        user_id: b.user_id,
        user_email: u.email,
        group_member_id: tm.id,
        group_name: t.name,
        model_id: ma.id,
        model_name: ma.name,
        subject_type: b.subject_type,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", b.request_count),
        cost_usd: fragment("COALESCE(SUM(?), 0)", b.cost_usd),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.completion_tokens),
        cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", b.cache_read_tokens),
        total_latency_ms: fragment("COALESCE(SUM(?), 0)::bigint", b.total_latency_ms)
      }
    )
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row -> Map.put(row, :cost_usd, Decimal.new(to_string(row.cost_usd))) end)
  end

  defp raw_model_member_edges(opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    rollup_from = ceil_hour(from)

    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_model_member_rows(opts, from, edge_to)
      else
        []
      end

    tail_from = raw_tail_start(opts)

    start_rows ++
      if(raw_arm?(tail_from, to), do: raw_model_member_rows(opts, tail_from, to), else: [])
  end

  defp model_and_member_rows(flat_rows) do
    {model_rows(flat_rows), member_rows(flat_rows)}
  end

  defp model_rows(flat_rows) do
    flat_rows
    |> Enum.group_by(& &1.model_id)
    |> Enum.map(fn {model_id, rows} ->
      agg = aggregate_flat(rows)
      [first | _] = rows

      %{
        model_id: model_id,
        model_name: first.model_name || "—",
        request_count: agg.request_count,
        cost_usd: agg.cost_usd,
        prompt_tokens: agg.prompt_tokens,
        completion_tokens: agg.completion_tokens,
        cache_read_tokens: agg.cache_read_tokens,
        avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
      }
    end)
    |> sort_by_cost()
  end

  # Member rows follow `Rollup.breakdown_by_member/1`: one row per
  # (user, live membership, group) and only rows whose user still resolves
  # (the raw aggregation joins the user table, so a deleted user's traffic is
  # absent from the member table even though it stays in the model table).
  defp member_rows(flat_rows) do
    flat_rows
    # Same rule as `Rollup.breakdown_by_member/2`: a SERVICE row can carry a
    # `user_id` and must not land in the member ranking.
    |> Enum.reject(&(&1.subject_type != "user"))
    |> Enum.reject(&is_nil(&1.user_email))
    |> Enum.group_by(&{&1.user_id, &1.group_member_id, &1.group_name})
    |> Enum.map(fn {_identity, rows} ->
      agg = aggregate_flat(rows)
      [first | _] = rows

      %{
        group_member_id: first.group_member_id,
        user_id: first.user_id,
        group_name: first.group_name,
        user_email: first.user_email,
        request_count: agg.request_count,
        cost_usd: agg.cost_usd,
        prompt_tokens: agg.prompt_tokens,
        completion_tokens: agg.completion_tokens,
        cache_read_tokens: agg.cache_read_tokens,
        avg_tps: compute_tps(agg.completion_tokens, agg.total_latency_ms)
      }
    end)
    |> sort_by_cost()
  end

  defp aggregate_flat(rows) do
    Enum.reduce(
      rows,
      %{
        request_count: 0,
        cost_usd: Decimal.new(0),
        prompt_tokens: 0,
        completion_tokens: 0,
        cache_read_tokens: 0,
        total_latency_ms: 0
      },
      fn row, acc ->
        %{
          request_count: acc.request_count + row.request_count,
          cost_usd: Decimal.add(acc.cost_usd, row.cost_usd),
          prompt_tokens: acc.prompt_tokens + (row.prompt_tokens || 0),
          completion_tokens: acc.completion_tokens + (row.completion_tokens || 0),
          cache_read_tokens: acc.cache_read_tokens + (row.cache_read_tokens || 0),
          total_latency_ms: acc.total_latency_ms + (row.total_latency_ms || 0)
        }
      end
    )
  end

  # ---------------------------------------------------------------------
  # Raw-side queries (the fresh ≤3h tail — same shapes as the full versions)
  # ---------------------------------------------------------------------

  defp normalize_filters([]), do: %{}

  defp normalize_filters(filters) when is_list(filters), do: Map.new(filters)

  defp normalize_filters(filters) when is_map(filters), do: filters

  defp served_only(query) do
    where(query, [rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
  end

  defp raw_summary(filters) do
    StatsMemory.with_sort_budget(fn ->
      filters
      |> Map.drop([:timezone])
      |> Map.put(:exclude_router_decision, true)
      |> Logs.cost_summary()
    end)
  end

  # The per-member arm of a hybrid merge is NOT `Rollup.breakdown_by_member/2`:
  # the merge re-derives `avg_tps` from the summed completion tokens and the
  # summed latency, and that reader publishes only the average. Same population
  # and same predicates, duplicated on purpose (like `raw_member_for_model_rows/4`)
  # with the latency sum added — `Tokengate.Metrics.GroupDetailHybridTest` pins
  # the parity against the raw reader it stands for.
  defp raw_breakdown(:member, _group_id, opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    rollup_from = ceil_hour(from)

    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_member_breakdown_rows(opts, from, edge_to)
      else
        []
      end

    tail_from = raw_tail_start(opts)

    tail_rows =
      if raw_arm?(tail_from, to), do: raw_member_breakdown_rows(opts, tail_from, to), else: []

    merge_rows(start_rows, tail_rows)
  end

  defp raw_breakdown(kind, group_id, opts) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)
    rollup_from = ceil_hour(from)

    # Mismo particionado que el summary: bucket parcial inicial crudo +
    # cola desde el corte alineado. En ventanas cortas el tramo rollup
    # queda vacío y los crudos se reparten la ventana completa.
    start_rows =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_breakdown_query(kind, group_id, opts, from, edge_to)
      else
        []
      end

    tail_from = raw_tail_start(opts)

    tail_rows =
      if raw_arm?(tail_from, to),
        do: raw_breakdown_query(kind, group_id, opts, tail_from, to),
        else: []

    merge_rows(start_rows, tail_rows)
  end

  defp raw_breakdown_query(:model, group_id, opts, from, to) do
    Rollup.breakdown_by_model(group_id, Keyword.merge(opts, from: from, to: to))
  end

  defp raw_breakdown_query(:member, group_id, opts, from, to) do
    Rollup.breakdown_by_member(group_id, Keyword.merge(opts, from: from, to: to))
  end

  defp raw_breakdown_query(:group, _group_id, opts, from, to) do
    Rollup.breakdown_by_group(Keyword.merge(opts, from: from, to: to))
  end

  # Same population, predicates and row shape as `Rollup.breakdown_by_member/2`
  # (live membership/group/user LEFT joined, `subject_type = 'user'`, served
  # traffic only) plus the LATENCY SUM the merge needs to re-derive `avg_tps`.
  defp raw_member_breakdown_rows(opts, from, to) do
    RequestLog
    |> where([rl], rl.subject_type == "user")
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> maybe_user_ids(opts[:user_ids])
    |> maybe_provider_id(opts[:provider_id])
    |> maybe_member_model_id(opts[:model_id])
    |> join(:left, [rl], tm in GroupMember, on: rl.group_member_id == tm.id, as: :member)
    |> join(:left, [member: tm], g in assoc(tm, :group), as: :group)
    |> join(:left, [rl], u in User, on: rl.user_id == u.id, as: :user)
    |> group_by([rl, member: tm, group: g, user: u], [u.id, tm.id, g.id])
    |> select([rl, member: tm, group: g, user: u], %{
      group_member_id: tm.id,
      user_id: u.id,
      group_name: g.name,
      user_email: u.email,
      request_count: count(rl.id),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)", rl.cache_read_tokens),
      total_latency_ms: fragment("COALESCE(SUM(?), 0)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        group_member_id: row.group_member_id,
        user_id: row.user_id,
        group_name: row.group_name,
        user_email: row.user_email,
        request_count: row.request_count,
        cost_usd: Decimal.new(to_string(row.cost_usd)),
        prompt_tokens: row.prompt_tokens,
        completion_tokens: row.completion_tokens,
        cache_read_tokens: row.cache_read_tokens,
        total_latency_ms: row.total_latency_ms,
        avg_tps: compute_tps(row.completion_tokens, row.total_latency_ms)
      }
    end)
  end

  defp maybe_member_model_id(query, nil), do: query

  defp maybe_member_model_id(query, model_id) when is_binary(model_id),
    do: where(query, [rl], rl.model_id == ^model_id)

  # Hybrid read for one breakdown kind with the ROLLUP-COVERAGE GUARD: the
  # rollup half is only merged when it actually covers the closed part of the
  # window. Without the guard an empty/behind rollup (fresh deploy before
  # `mix tokengate.rollup.backfill`, or a worker down >3h — its re-aggregation
  # only reaches 3h back, so the gap is permanent) silently answers with the
  # ≤3h tail only, i.e. figures that "collapsed to nothing" with no error.
  defp hybrid_breakdown(kind, group_id, opts) do
    {from, to} = rollup_window(opts)

    # Guard FIRST: the reconciliation is two small queries, while the rollup
    # aggregate is the heavy half. Running it only when the closed span is
    # provably covered avoids paying for a read whose result would be thrown
    # away on the fallback.
    # The member half keeps only `subject_type = 'user'` buckets (see
    # `Rollup.breakdown_by_member_from_rollup/1`), so it also needs every
    # bucket in the span to carry the subject.
    if rollup_trusted?(opts, from, to) and
         (kind != :member or subject_dimensions_ready?(from, to)) and
         (kind != :model or
            probe_populated?(:billable, from, to, fn ->
              HourlyAggregate.billable_tokens_populated?(from, to)
            end)) do
      merge_rows(rollup_breakdown(kind, opts), raw_breakdown(kind, group_id, opts))
    else
      # Full raw over the requested window — INCLUDING the tail — never just
      # the closed arms (that would double-count the tail rows).
      raw_breakdown_query(
        kind,
        group_id,
        opts,
        Keyword.fetch!(opts, :from),
        Keyword.get(opts, :to)
      )
    end
  end

  # ---------------------------------------------------------------------
  # Rollup coverage guard
  # ---------------------------------------------------------------------

  # Decides whether the rollup half of a hybrid read may be trusted for the
  # closed span `[rollup_from, rollup_to)` (both bounds hour-aligned, so the
  # raw rows and the rollup buckets cover the SAME instants).
  #
  # The check is an EXACT reconciliation, not a presence probe:
  #
  #     count(request_logs   in the closed span, same scope) ==
  #     sum(request_metrics_hourly.request_count in the same span)
  #
  # Equal counts mean every row of the closed span is aggregated, so the
  # rollup half + raw tail is the whole window. Any mismatch — empty rollup
  # (fresh deploy before the backfill), a worker down long enough that the gap
  # left its 3h re-aggregation window (permanent), an interior day a backfill
  # skipped, or rollup rows whose raw rows were dropped by retention — falls
  # back to the WHOLE window raw, which is exact by construction and cannot
  # double count (the tail is not merged on top).
  #
  # Cost: a primary-key range read over `rollup_watermarks` — one row per hour
  # of the span — plus, ONLY for the hours that have no watermark yet, one
  # grouped pass on each side (raw and rollup) to reconcile them hour by hour.
  # The first verification of a span therefore costs what the old
  # `COUNT(id)`-over-the-whole-span did (~500MB of buffers on a 30-day window at
  # production volume); every read after it is O(hours). A closed hour of an
  # append-only table cannot change its count, so a stamp never goes stale.
  # The verdict is also memoized per (scope, closed span) for
  # `@guard_cache_ttl_ms`: two viewers or four graph cards behind one bundle pay
  # even the cheap path once.
  #
  # Why per-hour attribution and not one total per span: with a single total, two
  # hours that drift in opposite directions cancel out, the span passes, and
  # every later SUB-span read inherits a verdict that was never true. Stamping
  # only the hours whose count matched keeps each watermark a fact about that
  # hour. Public so the activity bundle asks the same question before trusting a
  # rollup span.
  @doc false
  def rollup_trusted?(opts, rollup_from, rollup_to) do
    case pre_resolved_coverage(opts, rollup_from, rollup_to) do
      {:ok, verdict} ->
        # The bundle already answered this span: no reconciliation, no cache.
        emit_coverage_ask(false, rollup_from, rollup_to)
        verdict

      :miss ->
        verdict = ask_coverage(opts, rollup_from, rollup_to)
        emit_coverage_ask(true, rollup_from, rollup_to)
        verdict
    end
  end

  # The verdict a bundle resolved ONCE for this exact span
  # (`resolve_coverage/2`), or `:miss` when this caller has to ask. The map is
  # keyed by the guard's own span, so a caller whose window is different cannot
  # inherit an answer that was never about it.
  defp pre_resolved_coverage(opts, from, to) do
    with %{} = resolved <- coverage_opt(opts),
         {:ok, verdict} <- Map.fetch(resolved, {from, to}) do
      {:ok, verdict}
    else
      _ -> :miss
    end
  end

  defp ask_coverage(opts, rollup_from, rollup_to) do
    if DateTime.compare(rollup_to, rollup_from) != :gt do
      true
    else
      cached_verdict(guard_cache_key(opts, rollup_from, rollup_to), fn ->
        verify_coverage(opts, rollup_from, rollup_to)
      end)
    end
  end

  @coverage_event [:tokengate, :metrics, :rollup_coverage]
  # Emitted only when a reconciliation actually runs, with how many hours it
  # looked at and how many grouped passes that took. Two loads of the same span
  # must emit it once.
  @reconcile_event [:tokengate, :metrics, :rollup_coverage_reconcile]

  # Instrumentation only: `asked: false` is a section that reused the bundle's
  # verdict, `asked: true` is a real reconciliation. One load should emit two
  # `asked: true` (one per span) and a `false` for every section that consumed
  # them.
  defp emit_coverage_ask(asked?, from, to) do
    :telemetry.execute(@coverage_event, %{count: 1}, %{span: {from, to}, asked: asked?})
  end

  @doc """
  Resolves the coverage of every window of a bundle ONCE and returns the map a
  caller hands down as `:coverage`.

  A 30-day bundle used to ask the guard once per section — twice for the totals
  (current and previous window), twice for the series and once more for every
  consumer breakdown — and each ask that missed could fall back to reconciling
  the whole span against the raw logs. With the map resolved here, every
  section reads the same verdict and the guard answers once per window.

  Windows outside the hybrid regime are left out: they never reach the guard.
  """
  @spec resolve_coverage(keyword() | map(), [{DateTime.t(), DateTime.t() | nil}]) :: map()
  def resolve_coverage(opts, windows) do
    base =
      opts
      |> coverage_opt_list()
      |> Keyword.delete(:coverage)

    Enum.reduce(windows, %{}, fn {from, to}, acc ->
      if hybrid?(Keyword.put(base, :from, from)) do
        rollup_from = ceil_hour(from)
        bound = rollup_bound(to)
        Map.put(acc, {rollup_from, bound}, rollup_trusted?(base, rollup_from, bound))
      else
        acc
      end
    end)
  end

  defp coverage_opt(opts) when is_list(opts), do: Keyword.get(opts, :coverage)
  defp coverage_opt(opts) when is_map(opts), do: Map.get(opts, :coverage)

  defp coverage_opt_list(opts) when is_list(opts), do: opts
  defp coverage_opt_list(opts) when is_map(opts), do: Map.to_list(opts)

  defp verify_coverage(opts, rollup_from, rollup_to) do
    scope = guard_scope_key(opts)
    stamps = span_stamps(scope, rollup_from, rollup_to)

    cond do
      # A stamped mismatch is a fact about a closed hour, exactly like a stamp
      # that matched: looking again cannot change it, and `forget/2` drops the
      # stamp the moment the rollup rows of that hour are rewritten.
      Enum.any?(stamps, fn {_hour, matches?} -> not matches? end) ->
        false

      true ->
        case missing_hours(stamps, rollup_from, rollup_to) do
          # Every hour of the span was already reconciled: a primary-key read.
          [] -> true
          hours -> verify_hours(opts, scope, hours)
        end
    end
  end

  # The stamps of the span in ONE primary-key range read: `{hour, matched?}`.
  #
  # The two questions the guard asks about a closed span — "is any hour stamped
  # as a disagreement?" and "which hours have no stamp yet?" — used to be two
  # separate passes over this table, so every verification paid the probe twice.
  # The row already carries both counts, so one read answers both.
  # Public for the FinOps guard, which reuses the same stamp mechanics over its
  # OWN scope string and never reads the Stats guard's stamps.
  @doc false
  def span_stamps(scope, from, to) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT hour_utc, raw_count, rollup_count
        FROM rollup_watermarks
        WHERE scope = $1 AND hour_utc >= $2 AND hour_utc < $3
        """,
        [scope, to_naive(from), to_naive(to)],
        timeout: stats_query_timeout()
      )

    Map.new(rows, fn [hour, raw, rollup] -> {hour_key(hour), raw == rollup} end)
  end

  # The hours of `[from, to)` this scope has no watermark for, ascending.
  #
  # The hour arithmetic now happens here and not in a `generate_series` on the
  # server: the span is bounded by the guard's own window (2160 hours for a
  # 90-day read, and the rollup bound keeps it well under that), which is the
  # same bound the series had. Public for the FinOps guard, which reconciles
  # the same way over its own scope.
  @doc false
  def missing_hours(stamps, from, to) do
    from
    |> hours_until(to)
    # `hour_key/1`, not the raw value: the timestamps the two count maps are
    # keyed by are truncated to seconds. Without this, every lookup misses on
    # BOTH sides, every hour compares 0 == 0, and the guard stamps the whole
    # span as covered.
    |> Enum.reject(&Map.has_key?(stamps, &1))
  end

  defp hours_until(from, to, acc \\ []) do
    if DateTime.compare(from, to) == :lt do
      hours_until(DateTime.add(from, 3600, :second), to, [hour_key(from) | acc])
    else
      Enum.reverse(acc)
    end
  end

  # Verifies the missing hours ONE BY ONE (attribution) and stamps the ones that
  # matched. One grouped pass per side over the missing range — not a scan per
  # hour, and not a single span total that two offsetting hours could fake.
  #
  # Returns true only when every hour of the span now has a watermark.
  defp verify_hours(opts, scope, hours) do
    verify_hours(scope, hours, fn from, to -> raw_counts_by_hour(opts, from, to) end, fn from,
                                                                                         to ->
      rollup_counts_by_hour(opts, from, to)
    end)
  end

  # The reconciliation itself, shared by both guards. The count funs carry each
  # guard's OWN scope and served-rows predicate — Stats filters members/users/
  # model/provider, FinOps adds `service_id` — so what is shared here is the
  # hour-by-hour mechanics (runs, stamping, attribution), never the scope or
  # the verdict. The stamps go under the caller's scope string, so one guard
  # can never answer from the other's hours.
  @doc false
  def verify_hours(scope, hours, raw_counts, rollup_counts) do
    runs = contiguous_runs(hours)

    unverified =
      Enum.reduce(runs, [], fn run, acc ->
        first = hd(run)
        last = run |> List.last() |> NaiveDateTime.add(3600, :second)

        raw = raw_counts.(first, last)
        rollup = rollup_counts.(first, last)

        # EVERY hour is stamped, the matching ones AND the mismatching ones: the
        # row already carries both counts, so a disagreement is recorded as the
        # fact it is and `mismatched_hours?/3` answers `false` from the table on
        # the next ask. Stamping only the good hours is what made a single bad
        # hour re-scan the span on every load.
        stamp_watermarks(scope, run, raw, rollup)

        Enum.reject(run, fn hour -> Map.get(raw, hour, 0) == Map.get(rollup, hour, 0) end) ++ acc
      end)

    :telemetry.execute(
      @reconcile_event,
      %{hours: length(hours), scans: length(runs)},
      %{}
    )

    unverified == []
  end

  # Ascending hours folded into the runs where each hour follows the previous
  # one. The scan is bounded to each run: two unverified hours far apart used to
  # make ONE grouped pass cover everything between them. Public for the FinOps
  # guard, which bounds its own scans with the same runs.
  @doc false
  def contiguous_runs([first | rest]) do
    {runs, current} =
      Enum.reduce(rest, {[], [first]}, fn hour, {runs, [previous | _] = current} ->
        if NaiveDateTime.diff(hour, previous, :second) == 3600 do
          {runs, [hour | current]}
        else
          {[Enum.reverse(current) | runs], [hour]}
        end
      end)

    Enum.reverse([Enum.reverse(current) | runs])
  end

  # Writes one stamp per hour, in the caller's scope: the raw and rollup counts
  # of that hour, so the next ask answers from the table. `ON CONFLICT DO
  # NOTHING` — the first verification of an hour wins, and the writer's
  # `RollupWatermark.forget/2` is the only thing that ever drops one. Public
  # because the FinOps guard stamps its own hours under its own scope.
  @doc false
  def stamp_watermarks(scope, hours, raw, rollup) do
    rows =
      Enum.map(hours, fn hour ->
        {scope, hour, Map.get(raw, hour, 0), Map.get(rollup, hour, 0)}
      end)

    {count, _} =
      Repo.insert_all(
        "rollup_watermarks",
        Enum.map(rows, fn {scope, hour, raw_count, rollup_count} ->
          %{
            scope: scope,
            hour_utc: hour,
            raw_count: raw_count,
            rollup_count: rollup_count,
            verified_at: DateTime.utc_now()
          }
        end),
        on_conflict: :nothing,
        conflict_target: [:scope, :hour_utc],
        timeout: stats_query_timeout()
      )

    count
  end

  # `to_naive/1` for the raw SQL: the watermark column and the hourly buckets are
  # both `timestamp without time zone` (UTC), and handing a `DateTime` to
  # `Repo.query!/3` would send a `timestamptz` and lean on the session TimeZone.
  defp to_naive(%DateTime{} = datetime), do: DateTime.to_naive(datetime)
  defp to_naive(%NaiveDateTime{} = datetime), do: datetime

  # The scope as a stable string key: sorted ids, options in a fixed order, so
  # two callers asking the same question produce the same watermark.
  defp guard_scope_key(opts) do
    {members, users, model_id, provider_id} = guard_scope(opts)

    [
      "members=" <> scope_ids_key(members),
      "users=" <> scope_ids_key(users),
      "model=" <> scope_value_key(model_id),
      "provider=" <> scope_value_key(provider_id)
    ]
    |> Enum.join("|")
  end

  defp scope_ids_key(nil), do: "-"

  defp scope_ids_key(ids) when is_list(ids) do
    ids |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(",")
  end

  defp scope_value_key(nil), do: "-"
  defp scope_value_key(value), do: to_string(value)

  # Scope + closed span. Both bounds are hour-aligned absolute instants, so
  # the key rotates by itself as the window advances; the TTL bounds the key
  # space (two per hour per scope at most).
  defp guard_cache_key(opts, from, to) do
    {:stats_rollup_guard, guard_scope(opts), from, to}
  end

  defp guard_scope(opts) do
    {filter_value(opts, :member_ids) || filter_value(opts, :group_member_ids),
     filter_value(opts, :user_ids), filter_value(opts, :model_id),
     filter_value(opts, :provider_id)}
  end

  # Same switch the stats surface uses to disable its caches in the test env:
  # specs share one ETS table, so a verdict cached by one test must never
  # answer another.
  defp verdict_cache_enabled?,
    do: Application.get_env(:tokengate, :stats_structural_cache, enabled: true)[:enabled] != false

  # Las sondas `*_populated?/2` son hechos sobre horas CERRADAS: un bucket con
  # su medida puesta no vuelve a NULL (las reparaciones existen para llenarlo).
  # Cada lector híbrido las preguntaba en cada carga — una ida y vuelta por
  # sonda por página. Van por la misma caché y el mismo interruptor
  # (`:stats_structural_cache`) que el veredicto de cobertura.
  @probe_cache_ttl_ms 60_000
  @doc false
  def probe_populated?(kind, from, to, probe_fun) do
    if verdict_cache_enabled?() and DashboardCache.available?() do
      key = {:rollup_probe, kind, from, to}

      case DashboardCache.fetch(key) do
        {:ok, verdict} ->
          verdict

        :miss ->
          verdict = probe_fun.()
          DashboardCache.put(key, verdict, @probe_cache_ttl_ms)
          verdict
      end
    else
      probe_fun.()
    end
  end

  # The verdict of a (scope, closed span), reconciled at most ONCE per TTL —
  # even by concurrent viewers. `DashboardCache.fetch_or_compute/3` single-
  # flights the miss: the first caller reconciles the span against
  # `request_logs` and publishes, every other one waits for that answer
  # instead of running the identical grouped pass. A reader that arrived on a
  # cold span used to multiply the raw reconciliation by the number of
  # viewers.
  defp cached_verdict(key, compute) do
    if verdict_cache_enabled?() and DashboardCache.available?() do
      DashboardCache.fetch_or_compute(key, compute, ttl: @guard_cache_ttl_ms)
    else
      compute.()
    end
  end

  # Per-hour request counts on the raw side, one grouped pass.
  #
  # Same filter as `HourlyAggregate` and `Rollup.finops_*`: the classifier's
  # rows are NOT served traffic. Without it the guard compares the rollup
  # (without decisions) against raw (with them), always fails, and falls back to
  # the raw window that does count them — inflating requests and cost on every
  # window that saw the router.
  defp raw_counts_by_hour(opts, from, to) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> maybe_guard_member_ids(opts)
    |> maybe_user_ids(filter_value(opts, :user_ids))
    |> maybe_guard_model_id(opts)
    |> maybe_guard_provider_id(opts)
    |> group_by([rl], fragment("date_trunc('hour', ?)", rl.inserted_at))
    |> select([rl], {fragment("date_trunc('hour', ?)", rl.inserted_at), count(rl.id)})
    |> Repo.all(timeout: stats_query_timeout())
    |> Map.new(fn {hour, n} -> {hour_key(hour), n} end)
  end

  defp rollup_counts_by_hour(opts, from, to) do
    RequestMetricsHourly
    |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
    |> maybe_rollup_scope(normalize_guard_scope(opts))
    |> group_by([m], m.hour_utc)
    |> select([m], {m.hour_utc, fragment("COALESCE(SUM(?), 0)::bigint", m.request_count)})
    |> Repo.all(timeout: stats_query_timeout())
    |> Map.new(fn {hour, n} -> {hour_key(hour), n} end)
  end

  # One canonical key per hour. The three sources disagree on precision — the
  # `timestamp` of a `date_trunc` and of a `generate_series` come back with
  # microsecond precision 6, while `hour_utc` read through Ecto's `:utc_datetime`
  # is truncated to seconds — and two NaiveDateTimes with different precision
  # are different keys in a map. Public because every guard's per-hour count
  # maps must be keyed the same way the stamps and `missing_hours/3` are.
  @doc false
  def hour_key(%NaiveDateTime{} = hour), do: NaiveDateTime.truncate(hour, :second)

  def hour_key(%DateTime{} = hour),
    do: hour |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)

  # `filter_value/2` reads the same key off the map form (`summary/1`) and the
  # keyword form (breakdowns). Member scope arrives as `:member_ids` on the
  # breakdowns and as `:group_member_ids` from `StatsLive.fetch_summary/2` —
  # both are the same rollup column, so the guard accepts either.
  defp filter_value(filters, key) when is_map(filters), do: Map.get(filters, key)
  defp filter_value(opts, key) when is_list(opts), do: Keyword.get(opts, key)

  defp maybe_guard_member_ids(query, opts) do
    case filter_value(opts, :member_ids) || filter_value(opts, :group_member_ids) do
      nil -> query
      ids -> maybe_member_ids(query, ids)
    end
  end

  defp maybe_guard_model_id(query, opts) do
    case filter_value(opts, :model_id) do
      nil -> query
      model_id -> where(query, [rl], rl.model_id == ^model_id)
    end
  end

  defp maybe_guard_provider_id(query, opts) do
    case filter_value(opts, :provider_id) do
      nil -> query
      provider_id -> where(query, [rl], rl.provider_id == ^provider_id)
    end
  end

  # `maybe_rollup_scope/2` reads keyword keys; the summary's map form gets the
  # member scope translated to its rollup column name first.
  defp normalize_guard_scope(filters) when is_map(filters) do
    case Map.get(filters, :group_member_ids) do
      nil ->
        Map.to_list(filters)

      ids ->
        filters |> Map.delete(:group_member_ids) |> Map.put(:member_ids, ids) |> Map.to_list()
    end
  end

  defp normalize_guard_scope(opts) when is_list(opts), do: opts

  defp maybe_member_ids(query, nil), do: query

  defp maybe_member_ids(query, ids),
    do: where(query, [rl], rl.group_member_id in ^ids)

  defp maybe_user_ids(query, nil), do: query

  defp maybe_user_ids(query, ids),
    do: where(query, [rl], rl.user_id in ^ids)

  defp maybe_provider_id(query, nil), do: query

  defp maybe_provider_id(query, provider_id) when is_binary(provider_id),
    do: where(query, [rl], rl.provider_id == ^provider_id)

  defp maybe_to(query, nil), do: query
  defp maybe_to(query, %DateTime{} = to), do: where(query, [rl], rl.inserted_at <= ^to)

  # ---------------------------------------------------------------------
  # Agent ranking
  # ---------------------------------------------------------------------

  @doc """
  Ranking of coding agents over the period: one row per RAW identity bucket
  `(agent_type, client_agent)`.

  `request_logs` stores the client identity as it arrived (the `X-Agent-Type`
  header plus `X-Title` → `User-Agent`), not a canonical agent, and the rollup
  has no agent dimension — so this is a raw read bounded by the period. The
  caller normalizes each bucket with `Tokengate.Agents.identify/2` and merges
  by key: the same agent reaching the proxy through two headers (or through
  the historical `agent_type: "api"`) must collapse into ONE row.

  `avg_latency_ms` travels with `latency_count` (rows that actually carry a
  latency): merging averages without that weight would let a 1-request bucket
  weigh as much as a 10k-request one.
  """
  @spec agent_ranking(keyword()) :: [map()]
  def agent_ranking(opts \\ []) do
    from = Keyword.fetch!(opts, :from)
    to = Keyword.get(opts, :to)

    RequestLog
    |> where([rl], rl.inserted_at >= ^from)
    |> maybe_to(to)
    |> maybe_member_ids(opts[:member_ids])
    |> group_by([rl], [rl.agent_type, rl.client_agent])
    |> select([rl], %{
      agent_type: rl.agent_type,
      client_agent: rl.client_agent,
      request_count: count(rl.id),
      error_count: fragment("COUNT(*) FILTER (WHERE ? >= 400)", rl.status_code),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
      cache_creation_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_creation_tokens),
      avg_latency_ms: fragment("AVG(?)", rl.latency_ms),
      latency_count: fragment("COUNT(?)", rl.latency_ms)
    })
    |> Repo.all(timeout: stats_query_timeout())
  end

  # ---------------------------------------------------------------------
  # Rollup-side reads for the overview's heavy cards
  # ---------------------------------------------------------------------

  # Perfil hora × proveedor: buckets completos [ceil_hour(from), tail_floor).
  # La hora LOCAL sale del mismo EXTRACT que `rollup_hour_counts/1` — el
  # bias de zonas con offset no-entero (:30/:45) es el aceptado ahí.
  defp rollup_hour_provider_rows(opts) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    {from, to} = rollup_window(opts)

    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      group_by: [fragment("1"), m.provider_id],
      select: %{
        hour:
          type(
            fragment(
              "EXTRACT(hour FROM (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?)",
              m.hour_utc,
              ^timezone
            ),
            :integer
          ),
        provider_id: m.provider_id,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro)
      }
    )
    |> rollup_day_bounds(from, to)
    |> maybe_rollup_scope(opts)
    |> Repo.all(timeout: stats_query_timeout())
    |> Enum.map(fn row ->
      %{
        hour: row.hour,
        provider_id: row.provider_id,
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_usd_raw)
      }
    end)
  end

  # La cola cruda (≤3h) del perfil hora × proveedor: misma forma de fila.
  defp tail_hour_provider_rows(opts) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    to = Keyword.get(opts, :to)
    tail_from = raw_tail_start(opts)

    if raw_arm?(tail_from, to) do
      RequestLog
      |> where([rl], rl.inserted_at >= ^tail_from)
      |> maybe_to(to)
      |> group_by([rl], [fragment("1"), rl.provider_id])
      |> select([rl], %{
        hour:
          type(
            fragment(
              "EXTRACT(hour FROM (? AT TIME ZONE 'Etc/UTC') AT TIME ZONE ?)",
              rl.inserted_at,
              ^timezone
            ),
            :integer
          ),
        provider_id: rl.provider_id,
        request_count: count(rl.id),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })
      |> maybe_member_ids(opts[:member_ids])
      |> maybe_user_ids(opts[:user_ids])
      |> Repo.all(timeout: stats_query_timeout())
    else
      []
    end
  end

  # Modelo × proveedor desde el rollup: `provider_stats_id` es el id del
  # PROVEEDOR (dimensión del rollup) — el mismo que abre el detalle.
  defp rollup_model_provider_rows(opts) do
    {from, to} = rollup_window(opts)

    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      group_by: [m.model_id, m.provider_id],
      select: %{
        model_id: m.model_id,
        provider_id: m.provider_id,
        request_count: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        cost_usd_raw: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro)
      }
    )
    |> rollup_day_bounds(from, to)
    |> maybe_rollup_scope(opts)
    |> Repo.all(timeout: stats_query_timeout())
  end

  # La cola cruda (≤3h) del stacked: la misma query plana del lado completo,
  # acotada al corte — reusa `Rollup.model_provider_flat_rows/1`.
  defp tail_model_provider_rows(opts) do
    tail_from = raw_tail_start(opts)
    to = Keyword.get(opts, :to)

    if raw_arm?(tail_from, to) do
      Rollup.model_provider_flat_rows(from: tail_from, to: to, member_ids: opts[:member_ids])
    else
      []
    end
  end

  # Nombres y logos del catálogo para las filas planas del rollup (una query
  # por tabla, sobre ids del resultado — nunca joins por fila agregada).
  defp model_provider_names(rollup_rows) do
    model_ids = rollup_rows |> Enum.map(& &1.model_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    provider_ids =
      rollup_rows |> Enum.map(& &1.provider_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    model_names =
      from(ma in Model, where: ma.id in ^model_ids, select: {ma.id, ma.name})
      |> Repo.all(timeout: stats_query_timeout())
      |> Map.new()

    provider_identities =
      from(p in Provider, where: p.id in ^provider_ids, select: {p.id, p.name, p.logo_url})
      |> Repo.all(timeout: stats_query_timeout())
      |> Map.new(fn {id, name, logo} -> {id, {name, logo}} end)

    Enum.map(rollup_rows, fn row ->
      {provider_name, provider_logo} =
        Map.get(provider_identities, row.provider_id, {nil, nil})

      %{
        model_id: row.model_id,
        model_name: Map.get(model_names, row.model_id) || "—",
        provider_id: row.provider_id,
        provider_stats_id: row.provider_id,
        provider_name: provider_name || "—",
        provider_logo_url: provider_logo,
        request_count: row.request_count,
        cost_usd: micro_to_decimal(row.cost_usd_raw)
      }
    end)
  end

  # Scoping del rollup: member_ids cubre memberships vivas, user_ids el
  # histórico post-rotación (misma convención que los breakdowns híbridos).
  defp maybe_rollup_scope(query, opts) do
    query
    |> maybe_rollup_member_ids(opts[:member_ids])
    |> maybe_rollup_user_ids(opts[:user_ids])
    |> maybe_rollup_model_id(opts[:model_id])
    |> maybe_rollup_provider_id(opts[:provider_id])
  end

  # The rollup's indexes are prefixed by `day` (the UTC date of `hour_utc`),
  # so an `hour_utc`-only window forces a seq scan over the whole table.
  # Bounding `day` too lets PG use the index prefix: `day >= date(from)` and
  # `day <= date(to)` are a superset of the hour window, so the result set
  # is unchanged (day and hour_utc are correlated, never contradictory).
  defp rollup_day_bounds(query, %DateTime{} = from, to) do
    query
    |> where([m], m.day >= ^DateTime.to_date(from))
    |> rollup_day_upper(to)
  end

  defp rollup_day_upper(query, nil), do: query

  defp rollup_day_upper(query, %DateTime{} = to),
    do: where(query, [m], m.day <= ^DateTime.to_date(to))

  defp maybe_rollup_model_id(query, nil), do: query

  defp maybe_rollup_model_id(query, model_id) when is_binary(model_id),
    do: where(query, [m], m.model_id == ^model_id)

  defp maybe_rollup_provider_id(query, nil), do: query

  defp maybe_rollup_provider_id(query, provider_id) when is_binary(provider_id),
    do: where(query, [m], m.provider_id == ^provider_id)

  defp maybe_rollup_member_ids(query, nil), do: query

  defp maybe_rollup_member_ids(query, member_ids) when is_list(member_ids),
    do: where(query, [m], m.group_member_id in ^member_ids)

  defp maybe_rollup_user_ids(query, nil), do: query

  defp maybe_rollup_user_ids(query, user_ids) when is_list(user_ids),
    do: where(query, [m], m.user_id in ^user_ids)

  defp micro_to_decimal(micro) when is_integer(micro) do
    micro |> Decimal.new() |> Decimal.div(Decimal.new(1_000_000))
  end

  defp micro_to_decimal(nil), do: Decimal.new(0)

  # Busiest hours: buckets de hora local. El rollup trae buckets UTC enteros
  # — el bucket local se obtiene desplazando el instante (los offsets de hora
  # entera hacen que el bucket UTC ≡ bucket local); la cola cruda agrupa con
  # el mismo date_trunc local del lado completo. Ambos lados normalizan el
  # key a UTC para que el merge sea por instante.
  defp rollup_hour_buckets(opts) do
    {from, to} = rollup_window(opts)

    from(m in RequestMetricsHourly,
      where: m.hour_utc >= ^from and m.hour_utc < ^to,
      group_by: m.hour_utc,
      select: %{
        hour_utc: m.hour_utc,
        n: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        cost_micro: fragment("COALESCE(SUM(?), 0)::bigint", m.cost_micro)
      }
    )
    |> rollup_day_bounds(from, to)
    |> maybe_rollup_scope(opts)
    |> Repo.all(timeout: stats_query_timeout())
    |> Map.new(fn row ->
      {to_utc_dt(row.hour_utc),
       %{request_count: row.n, cost_usd: micro_to_decimal(row.cost_micro)}}
    end)
  end

  defp tail_hour_buckets(opts) do
    timezone = Keyword.get(opts, :timezone, "Etc/UTC")
    to = Keyword.get(opts, :to)
    tail_from = raw_tail_start(opts)

    if raw_arm?(tail_from, to) do
      bucketed =
        RequestLog
        |> where([rl], rl.inserted_at >= ^tail_from)
        |> maybe_to(to)
        |> select([rl], %{
          bucket:
            fragment(
              "date_trunc('hour', ? AT TIME ZONE ?) AT TIME ZONE ?",
              rl.inserted_at,
              ^timezone,
              ^timezone
            ),
          id: rl.id,
          spend: rl.provider_cost_usd
        })
        |> subquery()

      from(b in bucketed,
        group_by: b.bucket,
        select: %{
          bucket: b.bucket,
          n: count(b.id),
          cost_usd: fragment("COALESCE(SUM(?), 0)", b.spend)
        }
      )
      |> maybe_member_ids(opts[:member_ids])
      |> maybe_user_ids(opts[:user_ids])
      |> Repo.all(timeout: stats_query_timeout())
      |> Map.new(fn row ->
        {to_utc_dt(row.bucket),
         %{request_count: row.n, cost_usd: Decimal.new(to_string(row.cost_usd))}}
      end)
    else
      %{}
    end
  end

  defp to_utc_dt(%DateTime{} = dt), do: dt

  defp to_utc_dt(%NaiveDateTime{} = ndt),
    do: DateTime.from_naive!(ndt, "Etc/UTC")

  # ---------------------------------------------------------------------
  # Merging
  # ---------------------------------------------------------------------

  # Sums the additive counters of two Logs.cost_summary/1-shaped maps.
  #
  # Every derived value is RE-derived from summed inputs instead of being
  # dropped or averaged:
  #
  #   * `error_count` — both halves publish it (`cost_summary/1` counts the
  #     >= 400 rows); the old merge dropped the key entirely, so a hybrid KPI
  #     card lost the errors of the period.
  #   * `avg_latency_ms` — weighted by each half's own `latency_count`, i.e.
  #     total latency over total samples. Averaging the two averages gave a
  #     1-request tail the same weight as 10k rollup requests.
  #   * `avg_ttft_ms` — same weighting over `ttft_count` (the rollup has no
  #     TTFT column, so it contributes samples=0 and a raw-only tail wins).
  #   * `avg_tps` — from the summed completion tokens and total latency, the
  #     one shared formula (`Logs.compute_tps/2`).
  defp merge_summaries(a, b) do
    total_latency_ms = (Map.get(a, :total_latency_ms) || 0) + (Map.get(b, :total_latency_ms) || 0)
    latency_count = (Map.get(a, :latency_count) || 0) + (Map.get(b, :latency_count) || 0)
    completion_tokens = a.total_completion_tokens + b.total_completion_tokens

    %{
      total_cost_usd: Decimal.add(a.total_cost_usd, b.total_cost_usd),
      total_prompt_tokens: a.total_prompt_tokens + b.total_prompt_tokens,
      total_completion_tokens: completion_tokens,
      total_cache_read_tokens: a.total_cache_read_tokens + b.total_cache_read_tokens,
      total_cache_creation_tokens: a.total_cache_creation_tokens + b.total_cache_creation_tokens,
      request_count: a.request_count + b.request_count,
      error_count: (Map.get(a, :error_count) || 0) + (Map.get(b, :error_count) || 0),
      total_latency_ms: total_latency_ms,
      latency_count: latency_count,
      ttft_count: (Map.get(a, :ttft_count) || 0) + (Map.get(b, :ttft_count) || 0),
      avg_latency_ms: weighted_avg(total_latency_ms, latency_count),
      avg_ttft_ms: weighted_ttft(a, b),
      avg_tps: compute_tps(completion_tokens, total_latency_ms)
    }
  end

  # Mean over the samples that actually measured the metric; `nil` when there
  # are none (never an invented 0).
  defp weighted_avg(_total, 0), do: nil

  defp weighted_avg(total, count) when is_integer(count) and count > 0,
    do: Float.round(total / count, 1)

  # `avg_ttft_ms` is a mean, not a sum: rebuild it as
  # `(avg_a * count_a + avg_b * count_b) / (count_a + count_b)` so a half that
  # measured nothing cannot dilute the other.
  defp weighted_ttft(a, b) do
    a_count = Map.get(a, :ttft_count) || 0
    b_count = Map.get(b, :ttft_count) || 0
    a_avg = Map.get(a, :avg_ttft_ms)
    b_avg = Map.get(b, :avg_ttft_ms)

    cond do
      a_avg == nil and b_avg == nil -> nil
      b_avg == nil -> a_avg
      a_avg == nil -> b_avg
      a_count + b_count == 0 -> nil
      true -> Float.round((a_avg * a_count + b_avg * b_count) / (a_count + b_count), 1)
    end
  end

  # Merges two breakdown row lists (rollup half + raw-tail half) by identity
  # key, summing additive counters. `Enum.group_by/2` + one `sum_row/2` per
  # group keeps this O(n) instead of the old O(n²) `List.update_at` scan;
  # avg_tps is recomputed from the summed inputs.
  defp merge_rows(rollup_rows, raw_rows) do
    (rollup_rows ++ raw_rows)
    |> Enum.group_by(&row_identity/1)
    |> Enum.map(fn {_key, [row | rest]} ->
      Enum.reduce(rest, row, fn other, acc ->
        # `group_by` already guarantees same row, but keep the guard so a
        # future identity change can never sum unrelated rows.
        if same_row?(acc, other), do: sum_row(acc, other), else: acc
      end)
    end)
    |> Enum.sort(fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.request_count > b.request_count
        :lt -> false
        :gt -> true
      end
    end)
  end

  # Ranking shared by every breakdown: real cost first, then volume. Same
  # order the raw aggregates publish (`ORDER BY SUM(provider_cost_usd) DESC`).
  defp sort_by_cost(rows) do
    Enum.sort(rows, fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.request_count > b.request_count
        :lt -> false
        :gt -> true
      end
    end)
  end

  # Row identity is EVERY breakdown dimension, not "any of them": two rows
  # are the same row only when all four ids match (nil == nil counts). The
  # old `Enum.any?` collapsed a model row with an unrelated user row whenever
  # one id happened to coincide.
  @row_identity_keys [:model_id, :provider_id, :user_id, :group_member_id, :group_id]

  defp same_row?(a, b),
    do: Enum.all?(@row_identity_keys, fn key -> a[key] == b[key] end)

  defp row_identity(row), do: Enum.map(@row_identity_keys, &row[&1])

  defp sum_row(a, b) do
    tokens = (a.completion_tokens || 0) + (b.completion_tokens || 0)
    latency = (a[:total_latency_ms] || 0) + (b[:total_latency_ms] || 0)

    # `Map.get` for the optional counters: the per-user rows (and any caller
    # that does not publish `cache_read_tokens`) simply have no such key, and
    # dot access on a missing key raises.
    merged =
      a
      |> Map.put(:request_count, a.request_count + b.request_count)
      |> Map.put(:error_count, Map.get(a, :error_count, 0) + Map.get(b, :error_count, 0))
      |> Map.put(:cost_usd, Decimal.add(a.cost_usd, b.cost_usd))
      # Cubos de cobertura de coste (`Rollup.breakdown_by_model` y su mitad
      # rollup los publican con la MISMA población que su request_count): sin
      # este merge, la mitad rollup o la cola cruda descartaba el cubo cuando
      # la otra mitad no traía la llave.
      |> Map.put(
        :billable_request_count,
        Map.get(a, :billable_request_count, 0) + Map.get(b, :billable_request_count, 0)
      )
      |> Map.put(
        :zero_cost_request_count,
        Map.get(a, :zero_cost_request_count, 0) + Map.get(b, :zero_cost_request_count, 0)
      )
      |> Map.put(
        :unpriced_request_count,
        Map.get(a, :unpriced_request_count, 0) + Map.get(b, :unpriced_request_count, 0)
      )
      |> Map.put(
        :billable_prompt_tokens,
        Map.get(a, :billable_prompt_tokens, 0) + Map.get(b, :billable_prompt_tokens, 0)
      )
      |> Map.put(
        :billable_completion_tokens,
        Map.get(a, :billable_completion_tokens, 0) + Map.get(b, :billable_completion_tokens, 0)
      )
      |> Map.put(
        :zero_cost_prompt_tokens,
        Map.get(a, :zero_cost_prompt_tokens, 0) + Map.get(b, :zero_cost_prompt_tokens, 0)
      )
      |> Map.put(
        :zero_cost_completion_tokens,
        Map.get(a, :zero_cost_completion_tokens, 0) + Map.get(b, :zero_cost_completion_tokens, 0)
      )
      |> Map.put(
        :unpriced_prompt_tokens,
        Map.get(a, :unpriced_prompt_tokens, 0) + Map.get(b, :unpriced_prompt_tokens, 0)
      )
      |> Map.put(
        :unpriced_completion_tokens,
        Map.get(a, :unpriced_completion_tokens, 0) + Map.get(b, :unpriced_completion_tokens, 0)
      )
      |> Map.put(:total_latency_ms, latency)
      |> Map.put(:prompt_tokens, (a.prompt_tokens || 0) + (b.prompt_tokens || 0))
      |> Map.put(:completion_tokens, tokens)
      |> Map.put(
        :cache_read_tokens,
        Map.get(a, :cache_read_tokens, 0) + Map.get(b, :cache_read_tokens, 0)
      )
      |> Map.put(
        :cache_creation_tokens,
        Map.get(a, :cache_creation_tokens, 0) + Map.get(b, :cache_creation_tokens, 0)
      )
      |> Map.put(:avg_tps, compute_tps(tokens, latency))

    drop_unpublished(merged, a, b)
  end

  # Counters the merge sums only when a half actually publishes them. Without
  # this, a MERGED row (rollup half + raw edge of the same identity) carried
  # keys neither half has — the model coverage cubes stamped as zeros on a
  # member or group row — and answered with a different shape than the
  # unmerged rows and than the raw reader it replaces.
  @merge_optional_keys [
    :error_count,
    :cache_read_tokens,
    :cache_creation_tokens,
    :total_latency_ms,
    :billable_request_count,
    :zero_cost_request_count,
    :unpriced_request_count,
    :billable_prompt_tokens,
    :billable_completion_tokens,
    :zero_cost_prompt_tokens,
    :zero_cost_completion_tokens,
    :unpriced_prompt_tokens,
    :unpriced_completion_tokens
  ]

  defp drop_unpublished(merged, a, b) do
    Enum.reduce(@merge_optional_keys, merged, fn key, acc ->
      if Map.has_key?(a, key) or Map.has_key?(b, key), do: acc, else: Map.delete(acc, key)
    end)
  end

  # Same shared formula as `Rollup` / `Logs` — see `Logs.compute_tps/2` for the
  # nil/0.0 contract. Keeping a local copy is what let the three modules drift.
  defp compute_tps(tokens, latency), do: Logs.compute_tps(tokens, latency)

  # ---------------------------------------------------------------------
  # Hybrid gating
  # ---------------------------------------------------------------------

  # Hybrid only when: flag on, the window has a `:from`, and the window
  # reaches beyond the fresh tail (recent-only windows answer raw anyway).
  #
  # `from` must be EARLIER than the tail cutoff, so the rollup half covers
  # `[from, tail_from)` and the raw half covers `[tail_from, to]` — disjoint,
  # together the requested window. The comparison was inverted (it read
  # `tail_from < from`), which (a) answered every multi-hour window fully raw
  # and (b) for windows starting inside the last 3h made the raw half start at
  # `tail_from`, folding up to 3h of pre-window rows into the KPI.
  #
  # The rollup only carries `(hour, group_member_id, model_id, provider_id)`
  # dimensions, so any filter it cannot express (`service_id`, `model_id`,
  # `group_id`, `provider_id`, …) forces the raw path — otherwise the rollup
  # half would silently ignore the filter and answer org-wide.
  # half would silently ignore the filter and answer org-wide.
  # Public so the activity bundle follows the same switch.
  @doc false
  def hybrid?(filters_or_opts) do
    from = get_from(filters_or_opts)

    hybrid_enabled?() and is_struct(from, DateTime) and
      DateTime.compare(from, tail_from()) == :lt and
      rollup_scope?(filters_or_opts)
  end

  # `model_id` / `provider_id` are real rollup dimensions, so those filters
  # can answer from the rollup half. `service_id`, `api_key_id` and
  # `status_code` have NO rollup counterpart (`request_metrics_hourly` has no
  # such columns): keeping them out forces the raw path — letting them in
  # would make the rollup half ignore the filter and answer org-wide.
  @rollup_keys [
    :from,
    :to,
    :timezone,
    :member_ids,
    :group_member_ids,
    :user_ids,
    :model_id,
    :provider_id,
    :sort_by,
    :limit,
    :metric,
    # Pass-through, not a filter: the pre-resolved coverage verdict a bundle
    # hands down. Leaving it out of the allowlist made every caller that passes
    # it fail `rollup_scope?` and drop silently to the raw path — the whole
    # window re-scanned with no error anywhere.
    :coverage
  ]

  defp rollup_scope?(filters) when is_map(filters),
    do: filters |> Map.keys() |> Enum.all?(&(&1 in @rollup_keys))

  defp rollup_scope?(opts) when is_list(opts),
    do: opts |> Keyword.keys() |> Enum.all?(&(&1 in @rollup_keys))

  defp get_from(filters) when is_map(filters), do: Map.get(filters, :from)
  defp get_from(opts) when is_list(opts), do: Keyword.get(opts, :from)

  defp hybrid_enabled? do
    Application.get_env(:tokengate, :stats_rollup, hybrid: true)[:hybrid] != false
  end

  defp tail_from, do: Rollup.reader_tail_floor()
end
