defmodule Tokengate.Metrics.Activity.Subject do
  @moduledoc """
  One activity bundle for ONE subject: a user or a service.

  `Activity.period/1` answers the whole instance; this module answers the same
  questions for a single subject and adds the comparison that only makes sense
  per subject: its position among its peers, its share of the instance and its
  rank inside each model it used. The shapes are the ones the Live and
  Overview components already consume (`Totals`, `Delta`, `Series`,
  `Activity.Consumer`), so the personal dashboard and the supervised-service
  page render it with the same components.

  ## What is read

  * `totals` / `previous` / `series` / `models` / `position` follow the same
    hybrid rule as the rest of Stats: the closed, hour-aligned span of the
    window comes from the hourly rollup when its coverage is trusted (the
    exact guard `Activity.Period.window_source/3` asks), and the partial edges
    — or the whole window when the rollup is not trusted — from the raw logs.
    The decision is made **once** for the current window and every part reads
    the same source, so totals, series and models can never disagree about
    which half answered.
  * `keys` ALWAYS comes from the raw logs: the rollup has no API key column.
    When the window reaches further back than the logs' retention, `keys`
    covers only what the logs still hold, while `totals` still covers the whole
    window through the rollup. That is the one part of the bundle that can be
    narrower than the window, and it is deliberate: a rollup cannot invent a
    key.
  * `top` and `position` rank peers out of the same grouped read as the
    totals — one statement per window half, never one per peer or per model.
    That grouped read is org-wide, so it is cached by SPAN and shared by every
    subject of the window (`shared_cube/2`): the subject's own figures are a
    pivot of the shared rows, never a statement of their own.

  ## Who is who

  A user's figures are the served rows carrying that `user_id`; service
  traffic is never counted as its supervisor's. A service's figures are the
  rows carrying its `service_id`. Peers are the subjects of the same kind with
  traffic in the window: every `user_id` for a user, every `service_id` for a
  service. `position.instance` counts every served row of the window — user
  traffic, service traffic and anything else — so it equals what
  `Activity.Period.totals/1` reports for the same window.

  Every window is half-open, `[from, to)`, and `router_decision` rows are
  never served traffic, like everywhere else in Stats.

  Ranks follow the competition convention: ties share the rank and the next
  rank skips (costs 3, 3, 1 give ranks 1, 1, 3). A rank is `nil` when the
  subject had no requests (or no cost) in the window.
  """

  import Ecto.Query

  alias Tokengate.Accounts.ApiKey
  alias Tokengate.Accounts.Service
  alias Tokengate.Accounts.User
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Metrics.Activity.Consumer
  alias Tokengate.Metrics.Activity.Delta
  alias Tokengate.Metrics.Activity.Period
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.RequestMetricsHourly
  alias Tokengate.Metrics.StatsMemory
  alias Tokengate.Providers
  alias Tokengate.Repo

  @top_limit 10

  # TTL of the shared org-wide cube (see `shared_cube/2`). It must stay ABOVE
  # the reload cadence of the subject pages (`DashboardLive`'s
  # `@reload_interval_ms`, 5 s): a TTL equal to the cadence makes every tick a
  # miss, which is exactly what turned N dashboards into N org-wide aggregates
  # of the same window every 5 s.
  @cube_ttl_ms 15_000

  # Same bucket rule as `Activity.Series.fetch_period/1`: hours up to a week,
  # days beyond it.
  @hourly_max_seconds 7 * 86_400

  # Same pool budget as `Activity.period/1`.
  @max_concurrency 3

  @type subject :: {:user, binary()} | {:service, binary()}

  @type rank :: {pos_integer(), non_neg_integer()} | nil

  @doc """
  The activity bundle of one subject over `[from, to)` and the window of the
  same length right before it.

  Options:

      * `:from` (required) — left edge of the window
      * `:to` — right edge (default the current UTC time)
      * `:previous_from` / `:previous_to` — the comparison window; by default
        the window of the same length right before

  Returns the map described in the moduledoc of `Activity.for_subject/2`.
  """
  @spec for_subject(subject(), keyword()) :: map()
  def for_subject(subject, opts \\ []) do
    subject = validate_subject!(subject)
    {_kind, id} = subject

    from = opts |> Keyword.fetch!(:from) |> to_utc()
    now = default_now()
    to = opts |> Keyword.get(:to, now) |> to_utc()
    window_opts = Keyword.merge(opts, from: from, to: to)
    previous = Period.previous_window(window_opts, from, to)

    parts =
      [
        {:current, fn -> current_window(subject, from, to) end},
        {:previous, fn -> window_totals(subject, previous.from, previous.to) end},
        {:keys, fn -> keys(subject, from, to) end}
      ]
      |> run_parallel()

    current = parts.current
    totals = current.totals
    previous_totals = parts.previous
    kind = kind(subject)
    models = models(current.rows, subject)
    peers = peer_figures(current.rows, kind)

    %{
      mode: :period,
      window: %{from: from, to: to, seconds: nil},
      generated_at: now,
      subject: subject,
      totals: totals,
      previous: previous_totals,
      deltas: Delta.between(totals, previous_totals),
      series: current.series,
      models: models,
      keys: parts.keys,
      position: position(kind, id, current, models, peers),
      top: top(current.rows, subject, kind, id, peers),
      source: current.source
    }
  end

  # ---------------------------------------------------------------------
  # One window: the source decision and its rows
  # ---------------------------------------------------------------------

  defp current_window(subject, from, to) do
    decision = decide(from, to)
    rows = window_rows(decision, from, to)

    %{
      source: source_of(decision),
      rows: rows,
      instance: Totals.from_rows(rows),
      totals: rows |> subject_rows(subject) |> Totals.from_rows(),
      series: series(subject, from, to, decision)
    }
  end

  defp window_totals(subject, from, to) do
    from
    |> decide_window(to)
    |> window_rows(from, to)
    |> subject_rows(subject)
    |> Totals.from_rows()
  end

  defp decide_window(from, to) do
    if DateTime.compare(from, to) == :lt, do: decide(from, to), else: :raw
  end

  # The same decision `Activity.Period.window_source/3` makes: a trusted,
  # hour-aligned closed span answers from the rollup, anything else from the
  # raw logs. The rollup rows are read first because the guard reconciles the
  # rollup against the logs by their request sums (the guard is memoized per
  # scope and span, so a second reader of the same window pays nothing).
  defp decide(from, to) do
    opts = [from: from, to: to]

    case Period.trusted_span(opts, from, to) do
      {:rollup, rollup_from, bound} ->
        {:rollup, rollup_from, bound, rollup_rows(rollup_from, bound)}

      :raw ->
        :raw
    end
  end

  defp source_of({:rollup, _rollup_from, _bound, _rows}), do: :rollup
  defp source_of(:raw), do: :raw

  defp window_rows(:raw, from, to), do: raw_rows(from, to)

  defp window_rows({:rollup, rollup_from, bound, rows}, from, to) do
    rows ++ edge_rows(from, rollup_from, bound, to)
  end

  # The partial edges of the window, split exactly like
  # `Activity.Period.totals/1`: the partial first hour (only when `from` is not
  # hour-aligned) and everything from the rollup's cutoff on.
  defp edge_rows(from, rollup_from, bound, to) do
    head =
      if DateTime.compare(rollup_from, from) == :gt do
        edge_to = min_dt(DateTime.add(rollup_from, -1, :second), to)
        raw_rows(from, edge_to)
      else
        []
      end

    head ++ raw_rows(max_dt(bound, rollup_from), to)
  end

  # One grouped statement per half: the database sums each
  # (subject_type, user_id, service_id, model_id) bucket and nothing else is
  # read. Every part of the bundle — totals, peers, models and the per-model
  # ranking — is a pivot of these rows, so the call never loops per peer or
  # per model.
  #
  # The human-readable labels are NOT part of the aggregate: joining `users`
  # and `services` before the GROUP BY widened every input row and turned the
  # three names into three `MAX(...)` aggregates per bucket. Measured on a
  # 30-day window (~1.2M rows, 24.657 buckets): 953ms with the joins and the
  # MAXes, 229ms without them, same numbers out — the names are resolved
  # afterwards against tables of 15 and 3 rows (see `label_user_rows/1`).
  #
  # The statement answers the INSTANCE, so it is shared by span and never by
  # subject (`shared_cube/2`).
  defp raw_rows(from, to) do
    if DateTime.compare(from, to) == :lt do
      shared_cube({:subject_cube, :raw, from, to}, fn ->
        rows =
          StatsMemory.with_sort_budget(fn ->
            RequestLog
            |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
            |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
            |> group_by([rl], [rl.subject_type, rl.user_id, rl.service_id, rl.model_id])
            |> select([rl], %{
              subject_type: rl.subject_type,
              user_id: rl.user_id,
              service_id: rl.service_id,
              model_id: rl.model_id,
              requests: fragment("COUNT(*)::bigint"),
              errors:
                fragment(
                  "COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400)::bigint",
                  rl.status_code
                ),
              prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
              completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
              cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.cache_read_tokens),
              cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd),
              latency_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", rl.latency_ms),
              latency_samples: fragment("COUNT(?)::bigint", rl.latency_ms)
            })
            |> Repo.all(timeout: stats_timeout())
          end)

        label_user_rows(rows)
      end)
    else
      []
    end
  end

  # The rollup half mirrors `Activity.Period`'s grouped read (same window and
  # day predicate) with the subject dimensions added, so summing these rows
  # gives exactly the instance totals the period bundle reports. Labels are
  # resolved outside the aggregate for the same reason as `raw_rows/2`.
  #
  # The span is the closed, hour-aligned part of a window: it is the same for
  # every subject of that window and stable for as long as the window's right
  # edge stays inside the rollup's cutoff, so it is the cube that travels best
  # between the subject pages (`shared_cube/2`).
  defp rollup_rows(from, to) do
    if DateTime.compare(from, to) == :lt do
      shared_cube({:subject_cube, :rollup, from, to}, fn ->
        rows =
          StatsMemory.with_sort_budget(fn ->
            RequestMetricsHourly
            |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
            |> where([m], m.day >= ^DateTime.to_date(from))
            |> where([m], m.day <= ^DateTime.to_date(to))
            |> group_by([m], [m.subject_type, m.user_id, m.service_id, m.model_id])
            |> select([m], %{
              subject_type: m.subject_type,
              user_id: m.user_id,
              service_id: m.service_id,
              model_id: m.model_id,
              requests: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
              errors: fragment("COALESCE(SUM(?), 0)::bigint", m.error_count),
              prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
              completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
              cache_read_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.cache_read_tokens),
              cost_usd: fragment("COALESCE(SUM(?), 0)::numeric / 1000000", m.cost_micro),
              latency_sum_ms: fragment("COALESCE(SUM(?), 0)::bigint", m.total_latency_ms),
              latency_samples: fragment("COALESCE(SUM(?), 0)::bigint", m.latency_count)
            })
            |> Repo.all(timeout: stats_timeout())
          end)

        label_user_rows(rows)
      end)
    else
      []
    end
  end

  # The org-wide cube of a span, shared by every subject that reads it.
  #
  # Both grouped statements above answer the INSTANCE, not one subject: every
  # part of the bundle except `series` and `keys` — `totals`, `previous`,
  # `instance`, `models`, `position` and `top` — is a pivot of the rows they
  # return, cut in memory by `subject_rows/2`. Keying the cube by SPAN instead
  # of by subject is what turns N subject pages of the same window into ONE
  # aggregate per TTL instead of N.
  #
  # The key carries the EXACT span, so a hit answers with the rows of that very
  # window: the same numbers the statement would return, only up to
  # `@cube_ttl_ms` old — the same trade the subject bundles already make.
  # `DashboardCache.fetch_or_compute/3` is single-flighted, so concurrent
  # readers of a cold span never fan out onto Postgres.
  #
  # Callers that run without the supervision tree (release tasks, `with_repo`
  # scripts) have no ETS table to read: there the cube is simply computed.
  defp shared_cube(key, compute_fn) do
    if DashboardCache.available?() do
      DashboardCache.fetch_or_compute(key, compute_fn, ttl: @cube_ttl_ms)
    else
      compute_fn.()
    end
  end

  # Fills `user_name`, `user_email` and `service_name` on already-grouped rows.
  #
  # A keyed lookup against `users` (a handful of rows) and `services` (a few),
  # run once per half instead of once per bucket: the aggregate returns at most
  # one entry per distinct id, so this is two `WHERE id IN (...)` reads no
  # matter how wide the window is.
  defp label_user_rows(rows) do
    users =
      rows
      |> Enum.map(& &1.user_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> fetch_users()

    services =
      rows
      |> Enum.map(& &1.service_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> fetch_services()

    Enum.map(rows, fn row ->
      user = Map.get(users, row.user_id)

      Map.merge(row, %{
        user_name: user && user.name,
        user_email: user && user.email,
        service_name: Map.get(services, row.service_id)
      })
    end)
  end

  defp fetch_users([]), do: %{}

  defp fetch_users(ids) do
    User
    |> where([u], u.id in ^ids)
    |> select([u], {u.id, u.name, u.email})
    |> Repo.all()
    |> Map.new(fn {id, name, email} -> {id, %{name: name, email: email}} end)
  end

  defp fetch_services([]), do: %{}

  defp fetch_services(ids) do
    Service
    |> where([s], s.id in ^ids)
    |> select([s], {s.id, s.name})
    |> Repo.all()
    |> Map.new()
  end

  # ---------------------------------------------------------------------
  # Series, scoped to the subject
  # ---------------------------------------------------------------------

  defp series(subject, from, to, decision) do
    interval = if DateTime.diff(to, from) <= @hourly_max_seconds, do: :hour, else: :day
    rows = series_rows(subject, from, to, interval, decision)
    kind = kind(subject)

    from
    |> period_starts(to, interval)
    |> Enum.map(fn at ->
      figures = Map.get(rows, bucket_key(at, interval), zero_figures())

      %{
        at: at,
        interval: interval,
        by_subject: fill_subjects(kind, figures)
      }
    end)
  end

  defp series_rows(subject, from, to, interval, :raw) do
    raw_series_rows(subject, from, to, interval)
  end

  defp series_rows(subject, from, to, interval, {:rollup, rollup_from, bound, _rows}) do
    raw_series_rows(subject, from, min_dt(rollup_from, to), interval)
    |> merge_series(raw_series_rows(subject, max_dt(bound, rollup_from), to, interval))
    |> merge_series(rollup_series_rows(subject, rollup_from, bound, interval))
  end

  defp raw_series_rows(subject, from, to, :hour) do
    if DateTime.compare(from, to) == :lt do
      RequestLog
      |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
      |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
      |> scope_subject(subject)
      |> group_by([rl], fragment("date_trunc('hour', ?)", rl.inserted_at))
      |> select([rl], %{
        at: fragment("date_trunc('hour', ?)", rl.inserted_at),
        requests: fragment("COUNT(*)::bigint"),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })
      |> Repo.all(timeout: stats_timeout())
      |> reduce_series(:hour)
    else
      %{}
    end
  end

  defp raw_series_rows(subject, from, to, :day) do
    if DateTime.compare(from, to) == :lt do
      RequestLog
      |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
      |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
      |> scope_subject(subject)
      |> group_by([rl], fragment("date_trunc('day', ?)", rl.inserted_at))
      |> select([rl], %{
        at: fragment("date_trunc('day', ?)", rl.inserted_at),
        requests: fragment("COUNT(*)::bigint"),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })
      |> Repo.all(timeout: stats_timeout())
      |> reduce_series(:day)
    else
      %{}
    end
  end

  defp rollup_series_rows(subject, from, to, :hour) do
    if DateTime.compare(from, to) == :lt do
      RequestMetricsHourly
      |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
      |> where([m], m.day >= ^DateTime.to_date(from) and m.day <= ^DateTime.to_date(to))
      |> where([m], is_nil(m.request_type) or m.request_type != "router_decision")
      |> scope_subject(subject)
      |> group_by([m], fragment("date_trunc('hour', ?)", m.hour_utc))
      |> select([m], %{
        at: fragment("date_trunc('hour', ?)", m.hour_utc),
        requests: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cost_usd: fragment("COALESCE(SUM(?), 0)::numeric / 1000000", m.cost_micro)
      })
      |> Repo.all(timeout: stats_timeout())
      |> reduce_series(:hour)
    else
      %{}
    end
  end

  defp rollup_series_rows(subject, from, to, :day) do
    if DateTime.compare(from, to) == :lt do
      RequestMetricsHourly
      |> where([m], m.hour_utc >= ^from and m.hour_utc < ^to)
      |> where([m], m.day >= ^DateTime.to_date(from) and m.day <= ^DateTime.to_date(to))
      |> where([m], is_nil(m.request_type) or m.request_type != "router_decision")
      |> scope_subject(subject)
      |> group_by([m], fragment("date_trunc('day', ?)", m.hour_utc))
      |> select([m], %{
        at: fragment("date_trunc('day', ?)", m.hour_utc),
        requests: fragment("COALESCE(SUM(?), 0)::bigint", m.request_count),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", m.completion_tokens),
        cost_usd: fragment("COALESCE(SUM(?), 0)::numeric / 1000000", m.cost_micro)
      })
      |> Repo.all(timeout: stats_timeout())
      |> reduce_series(:day)
    else
      %{}
    end
  end

  defp reduce_series(rows, interval) do
    Enum.reduce(rows, %{}, fn row, acc ->
      figures = %{
        requests: row.requests,
        tokens: row.prompt_tokens + row.completion_tokens,
        cost_usd: to_decimal(row.cost_usd)
      }

      Map.update(acc, bucket_key(row.at, interval), figures, &add_series(&1, figures))
    end)
  end

  defp merge_series(left, right) do
    Map.merge(left, right, fn _key, a, b -> add_series(a, b) end)
  end

  defp add_series(left, right) do
    %{
      requests: left.requests + right.requests,
      tokens: left.tokens + right.tokens,
      cost_usd: Decimal.add(left.cost_usd, right.cost_usd)
    }
  end

  # Every bucket carries both keys, like `Activity.Series`: the subject's kind
  # carries its figures and the other one zeros, so the chart component reads
  # the same map it always does.
  defp fill_subjects(kind, figures) do
    Map.new([:user, :service], fn subject ->
      {subject, if(subject == kind, do: figures, else: zero_figures())}
    end)
  end

  defp zero_figures, do: %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}

  defp period_starts(from, to, interval) do
    first = truncate_to_step(from, interval)
    last = truncate_to_step(DateTime.add(to, -1, :second), interval)
    step = step_seconds(interval)

    Stream.unfold(first, fn
      %DateTime{} = current ->
        if DateTime.compare(current, last) == :gt do
          nil
        else
          {DateTime.to_naive(current), DateTime.add(current, step, :second)}
        end
    end)
    |> Enum.to_list()
  end

  defp bucket_key(%NaiveDateTime{} = at, :hour), do: Calendar.strftime(at, "%Y-%m-%d %H")
  defp bucket_key(%NaiveDateTime{} = at, :day), do: Calendar.strftime(at, "%Y-%m-%d")

  defp step_seconds(:hour), do: 3_600
  defp step_seconds(:day), do: 86_400

  defp truncate_to_step(%DateTime{} = dt, :hour),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp truncate_to_step(%DateTime{} = dt, :day),
    do: %{dt | hour: 0, minute: 0, second: 0, microsecond: {0, 0}}

  # ---------------------------------------------------------------------
  # Rows of one subject
  # ---------------------------------------------------------------------

  defp subject_rows(rows, {:user, id}) do
    Enum.filter(rows, &(&1.user_id == id and &1.subject_type != "service"))
  end

  defp subject_rows(rows, {:service, id}) do
    Enum.filter(rows, &(&1.service_id == id))
  end

  defp scope_subject(query, {:user, id}) do
    where(
      query,
      [r],
      r.user_id == ^id and (is_nil(r.subject_type) or r.subject_type != "service")
    )
  end

  defp scope_subject(query, {:service, id}) do
    where(query, [r], r.service_id == ^id)
  end

  # ---------------------------------------------------------------------
  # Models and peers, out of the same rows
  # ---------------------------------------------------------------------

  defp models(rows, subject) do
    grouped =
      rows
      |> subject_rows(subject)
      |> Enum.reject(&is_nil(&1.model_id))
      |> Enum.group_by(& &1.model_id)

    names =
      grouped
      |> Map.keys()
      |> Providers.models_by_ids()
      |> Map.new(&{&1.id, &1.name})

    grouped
    |> Enum.map(fn {model_id, model_rows} ->
      consumer(:models, model_id, Map.get(names, model_id), nil, nil, merge_rows(model_rows))
    end)
    |> sort_by_cost()
  end

  defp peer_figures(rows, kind) do
    rows
    |> peer_rows(kind)
    |> Enum.group_by(&peer_id(&1, kind))
    |> Map.new(fn {id, peer_rows} ->
      figures = merge_rows(peer_rows)
      {id, Map.merge(figures, peer_label(peer_rows, kind))}
    end)
  end

  defp peer_rows(rows, :user),
    do: Enum.filter(rows, &(&1.user_id != nil and &1.subject_type != "service"))

  defp peer_rows(rows, :service), do: Enum.filter(rows, &(&1.service_id != nil))

  defp peer_id(row, :user), do: row.user_id
  defp peer_id(row, :service), do: row.service_id

  defp peer_label(rows, :user) do
    %{
      label: Enum.find_value(rows, & &1.user_name),
      sublabel: Enum.find_value(rows, & &1.user_email)
    }
  end

  defp peer_label(rows, :service) do
    %{label: Enum.find_value(rows, & &1.service_name), sublabel: nil}
  end

  defp merge_rows(rows) do
    %{
      requests: Enum.sum(Enum.map(rows, & &1.requests)),
      errors: Enum.sum(Enum.map(rows, & &1.errors)),
      prompt_tokens: Enum.sum(Enum.map(rows, & &1.prompt_tokens)),
      completion_tokens: Enum.sum(Enum.map(rows, & &1.completion_tokens)),
      cache_read_tokens: Enum.sum(Enum.map(rows, & &1.cache_read_tokens)),
      cost_usd: Enum.reduce(rows, Decimal.new(0), &Decimal.add(&2, to_decimal(&1.cost_usd))),
      latency_sum_ms: Enum.sum(Enum.map(rows, & &1.latency_sum_ms)),
      latency_samples: Enum.sum(Enum.map(rows, & &1.latency_samples))
    }
  end

  # ---------------------------------------------------------------------
  # Position
  # ---------------------------------------------------------------------

  defp position(kind, id, current, models, peers) do
    totals = current.totals
    instance = current.instance

    %{
      peers: if(kind == :user, do: :users, else: :services),
      rank_requests: Map.get(rank_requests(peers), id),
      rank_cost: Map.get(rank_cost(peers), id),
      instance: %{requests: instance.requests, cost_usd: instance.cost_usd},
      share_requests: share_requests(totals.requests, instance.requests),
      share_cost: share_cost(totals.cost_usd, instance.cost_usd),
      models: Enum.map(models, &model_position(&1, id, kind, current.rows))
    }
  end

  defp model_position(%Consumer{id: model_id} = model, subject_id, kind, rows) do
    model_rows = Enum.filter(rows, &(&1.model_id == model_id))
    peers = peer_figures(model_rows, kind)
    instance = merge_rows(model_rows)

    %{
      model_id: model_id,
      rank_requests: Map.get(rank_requests(peers), subject_id),
      rank_cost: Map.get(rank_cost(peers), subject_id),
      share_requests: share_requests(model.requests, instance.requests),
      share_cost: share_cost(model.cost_usd, instance.cost_usd)
    }
  end

  defp rank_requests(figures) do
    figures
    |> Enum.filter(fn {_id, row} -> row.requests > 0 end)
    |> Enum.map(fn {id, row} -> {id, row.requests} end)
    |> rank_positions()
  end

  defp rank_cost(figures) do
    figures
    |> Enum.filter(fn {_id, row} -> not zero?(row.cost_usd) end)
    |> Enum.map(fn {id, row} -> {id, row.cost_usd} end)
    |> rank_positions()
  end

  # Competition ranking: ties share the rank and the next one skips, so the
  # rank of an entry is its position among the sorted entries (1-based), not
  # the number of entries strictly above it plus one.
  defp rank_positions(entries) do
    count = length(entries)

    {ranks, _last} =
      entries
      |> Enum.sort(fn {_, a}, {_, b} -> compare_measures(a, b) != :lt end)
      |> Enum.with_index(1)
      |> Enum.reduce({%{}, nil}, fn {{id, value}, index}, {acc, last} ->
        rank =
          case last do
            nil ->
              index

            {previous, previous_rank} ->
              if compare_measures(value, previous) == :eq, do: previous_rank, else: index
          end

        {Map.put(acc, id, {rank, count}), {value, rank}}
      end)

    ranks
  end

  defp compare_measures(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b)

  defp compare_measures(a, b) when is_number(a) and is_number(b) do
    cond do
      a > b -> :gt
      a < b -> :lt
      true -> :eq
    end
  end

  defp share_requests(_part, 0), do: nil

  defp share_requests(part, whole) do
    part / whole
  end

  defp share_cost(part, whole) do
    if zero?(whole) do
      nil
    else
      part |> Decimal.div(whole) |> Decimal.to_float()
    end
  end

  # ---------------------------------------------------------------------
  # Top peers
  # ---------------------------------------------------------------------

  defp top(rows, subject, kind, id, peers) do
    dimension = if kind == :user, do: :users, else: :services

    ranked =
      peers
      |> Enum.map(fn {peer_id, figures} ->
        consumer(dimension, peer_id, figures.label, figures.sublabel, kind, figures)
      end)
      |> sort_by_cost()
      |> Enum.take(@top_limit)

    if Enum.any?(ranked, &(&1.id == id)) do
      Enum.map(ranked, &%{&1 | subject?: &1.id == id})
    else
      own_rows = subject_rows(rows, subject)

      own =
        consumer(
          dimension,
          id,
          Enum.find_value(own_rows, &(&1.user_name || &1.service_name)),
          Enum.find_value(own_rows, & &1.user_email),
          kind,
          merge_rows(own_rows)
        )

      ranked ++ [%{own | subject?: true}]
    end
  end

  # ---------------------------------------------------------------------
  # Keys — always the raw logs
  # ---------------------------------------------------------------------

  defp keys(subject, from, to) do
    if DateTime.compare(from, to) == :lt do
      RequestLog
      |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
      |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
      |> scope_subject(subject)
      |> group_by([rl], rl.api_key_id)
      |> select([rl], %{
        id: rl.api_key_id,
        log_prefix: fragment("MAX(?)", rl.api_key_prefix),
        requests: fragment("COUNT(*)::bigint"),
        errors: fragment("COUNT(*) FILTER (WHERE COALESCE(?, 0) >= 400)::bigint", rl.status_code),
        prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
        completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
        cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
      })
      |> Repo.all(timeout: stats_timeout())
      |> label_key_rows()
      |> Enum.map(fn row ->
        %{
          id: row.id,
          name: row.label || row.log_prefix || row.key_prefix || "—",
          requests: row.requests,
          errors: row.errors,
          cost_usd: to_decimal(row.cost_usd),
          total_tokens: row.prompt_tokens + row.completion_tokens
        }
      end)
      |> sort_by_cost()
    else
      []
    end
  end

  # Same treatment as `label_user_rows/1`: the key's label and prefix come from
  # `api_keys` (a couple dozen rows) AFTER the aggregate, not as two more
  # `MAX(...)` aggregates over a join with it. `MAX(api_key_prefix)` stays
  # inside the group because it is a column of `request_logs` itself — it is the
  # fallback name for keys that were deleted and survive only as a prefix.
  defp label_key_rows(rows) do
    keys =
      rows
      |> Enum.map(& &1.id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> fetch_keys()

    Enum.map(rows, fn row ->
      key = Map.get(keys, row.id)
      Map.merge(row, %{label: key && key.label, key_prefix: key && key.key_prefix})
    end)
  end

  defp fetch_keys([]), do: %{}

  defp fetch_keys(ids) do
    ApiKey
    |> where([k], k.id in ^ids)
    |> select([k], {k.id, k.label, k.key_prefix})
    |> Repo.all()
    |> Map.new(fn {id, label, prefix} -> {id, %{label: label, key_prefix: prefix}} end)
  end

  # ---------------------------------------------------------------------
  # Shared helpers
  # ---------------------------------------------------------------------

  defp consumer(dimension, id, label, sublabel, kind, figures) do
    %Consumer{
      dimension: dimension,
      id: id,
      label: label,
      sublabel: sublabel,
      subject_type: kind,
      requests: figures.requests,
      errors: figures.errors,
      error_rate: Totals.error_rate(figures.errors, figures.requests),
      prompt_tokens: figures.prompt_tokens,
      completion_tokens: figures.completion_tokens,
      cache_read_tokens: figures.cache_read_tokens,
      cost_usd: figures.cost_usd,
      avg_latency_ms: avg_latency(figures),
      previous: nil,
      deltas: nil,
      subject?: false
    }
  end

  defp avg_latency(%{latency_samples: 0}), do: nil

  defp avg_latency(%{latency_sum_ms: sum, latency_samples: samples}),
    do: sum / samples

  defp avg_latency(_figures), do: nil

  defp sort_by_cost(rows) do
    Enum.sort(rows, fn a, b ->
      case Decimal.compare(a.cost_usd, b.cost_usd) do
        :eq -> a.requests >= b.requests
        :gt -> true
        :lt -> false
      end
    end)
  end

  defp kind({:user, _id}), do: :user
  defp kind({:service, _id}), do: :service

  defp validate_subject!({:user, id}) when is_binary(id), do: {:user, id}
  defp validate_subject!({:service, id}) when is_binary(id), do: {:service, id}

  defp validate_subject!(other) do
    raise ArgumentError,
          "expected {:user, id} or {:service, id}, got: #{inspect(other)}"
  end

  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp to_decimal(value) when is_binary(value), do: Decimal.new(value)

  defp zero?(%Decimal{} = value), do: Decimal.equal?(value, Decimal.new(0))
  defp zero?(value) when is_number(value), do: value == 0

  defp to_utc(%DateTime{} = dt) do
    dt
    |> DateTime.truncate(:second)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp min_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :lt, do: a, else: b
  end

  defp max_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :gt, do: a, else: b
  end

  defp stats_timeout, do: Application.get_env(:tokengate, :stats_query_timeout_ms, 120_000)

  defp default_now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp run_parallel(jobs) do
    jobs
    |> Task.async_stream(fn {key, job} -> {key, job.()} end,
      max_concurrency: @max_concurrency,
      timeout: :infinity,
      on_timeout: :kill_task
    )
    |> Map.new(fn {:ok, {key, value}} -> {key, value} end)
  end
end
