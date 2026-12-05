defmodule Tokengate.Metrics.Activity.Series do
  @moduledoc """
  Served traffic as a series of buckets, split by subject.

  Two time scales share this shape:

      * `fetch/1` — the last hour, one bucket per minute. The live dashboard
        draws one chart per minute: this is its only source.
      * `fetch_period/1` — a whole period, one bucket per hour when it is at
        most seven days long and one bucket per day beyond that. Overview
        draws it with the previous period over it.

  Both windows match the bundle totals (half-open, `[from, to)`), are cut in
  the same steps and are zero-filled so the axis always renders the full
  window: a bucket without traffic is a bucket of zeros, never a gap.

  Every bucket carries, for users and for services separately:

      * `:requests` — requests served in the bucket
      * `:tokens` — prompt + completion tokens, the same definition the bundle
        totals use
      * `:cost_usd` — provider-reported cost (`Decimal`)

  Every read counts served traffic only: a `router_decision` row is the
  classifier's own call and is never a user's or a service's request.

  Cheap by design: ONE grouped range scan over `inserted_at`, no joins and no
  per-bucket queries.
  """

  import Ecto.Query

  alias Tokengate.Logs.RequestLog
  alias Tokengate.Repo

  @minutes 60

  # A period of a week or less still reads as hours; beyond that the day is
  # the only bucket that keeps the axis legible (and the scan cheap).
  @hourly_max_seconds 7 * 86_400

  @type subject :: :user | :service

  @type subject_series :: %{
          requests: non_neg_integer(),
          tokens: non_neg_integer(),
          cost_usd: Decimal.t()
        }

  @type bucket :: %{
          minute: NaiveDateTime.t(),
          by_subject: %{optional(subject()) => subject_series()}
        }

  @typedoc """
  One bucket of a period series: its start in UTC and the step it covers.
  `:hour` and `:day` are the only steps `fetch_period/1` produces.
  """
  @type period_bucket :: %{
          at: NaiveDateTime.t(),
          interval: :hour | :day,
          by_subject: %{optional(subject()) => subject_series()}
        }

  @doc """
  The last `:minutes` minutes as one bucket per minute, oldest first.

  Options:

      * `:now` — right edge of the window (default the current UTC time)
      * `:minutes` — length of the window in minutes (default 60)

  Every bucket carries both subjects; one without traffic carries zeros.
  """
  @spec fetch(keyword()) :: [bucket()]
  def fetch(opts \\ []) do
    minutes = Keyword.get(opts, :minutes, @minutes)

    now =
      opts
      |> Keyword.get(:now, DateTime.utc_now())
      |> DateTime.truncate(:second)
      |> DateTime.shift_zone!("Etc/UTC")

    if minutes > 0, do: buckets(minutes, now), else: []
  end

  defp buckets(minutes, now) do
    first_minute = now |> truncate_to_minute() |> DateTime.add(-(minutes - 1) * 60, :second)
    rows = grouped_rows(first_minute, now)

    for step <- (minutes - 1)..0//-1 do
      minute =
        now
        |> truncate_to_minute()
        |> DateTime.add(-step * 60, :second)
        |> DateTime.to_naive()

      rows
      |> Map.get(minute_key(minute), %{by_subject: %{}})
      |> Map.put(:minute, minute)
      |> fill_missing_subjects()
    end
  end

  @doc """
  A whole period as one bucket per hour, or per day when it is longer than a
  week.

  The step settles the design question of how Overview draws a period: hours
  while a week still reads as hours, days beyond that, so a 30 day window is
  ~30 bars instead of 720 and the scan stays one grouped range read.

  Options:

      * `:from` (required) — left edge of the window
      * `:to` — right edge of the window (default the current UTC time)

  Buckets are zero-filled and always carry both subjects; `:at` is the UTC
  start of the bucket and `:interval` the step it covers.
  """
  @spec fetch_period(keyword()) :: [period_bucket()]
  def fetch_period(opts) do
    from = opts |> Keyword.fetch!(:from) |> to_utc()
    to = opts |> Keyword.get(:to, DateTime.utc_now()) |> to_utc()

    if DateTime.compare(to, from) == :gt do
      interval = if DateTime.diff(to, from) <= @hourly_max_seconds, do: :hour, else: :day
      period_buckets(from, to, interval)
    else
      []
    end
  end

  defp period_buckets(from, to, interval) do
    rows = period_rows(from, to, interval)

    from
    |> period_starts(to, interval)
    |> Enum.map(fn at ->
      rows
      |> Map.get(period_key(at, interval), %{by_subject: %{}})
      |> Map.put(:at, at)
      |> Map.put(:interval, interval)
      |> fill_missing_subjects()
    end)
  end

  # Every bucket start the half-open window touches, oldest first: the last
  # instant of the window (`to - 1s`) decides which bucket closes it, so a
  # closed day ending at midnight still renders its 24 hours.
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

  # One grouped scan over the whole period: the database sums each
  # (bucket, subject) pair and nothing else is read. The group by repeats the
  # exact fragment text of the select: Postgres matches the two expressions
  # by text, so a second parameter for the same expression would be a
  # different expression and the query would be rejected.
  defp period_rows(from, to, :hour) do
    RequestLog
    |> period_window(from, to)
    |> group_by([rl], [fragment("date_trunc('hour', ?)", rl.inserted_at), rl.subject_type])
    |> select([rl], %{
      at: fragment("date_trunc('hour', ?)", rl.inserted_at),
      subject_type: rl.subject_type,
      requests: fragment("COUNT(*)::bigint"),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
    })
    |> Repo.all()
    |> reduce_rows(:hour)
  end

  defp period_rows(from, to, :day) do
    RequestLog
    |> period_window(from, to)
    |> group_by([rl], [fragment("date_trunc('day', ?)", rl.inserted_at), rl.subject_type])
    |> select([rl], %{
      at: fragment("date_trunc('day', ?)", rl.inserted_at),
      subject_type: rl.subject_type,
      requests: fragment("COUNT(*)::bigint"),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
    })
    |> Repo.all()
    |> reduce_rows(:day)
  end

  defp period_window(query, from, to) do
    query
    |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
  end

  defp reduce_rows(rows, interval) do
    Enum.reduce(rows, %{}, fn row, acc ->
      key = period_key(row.at, interval)
      subject = normalize_subject(row.subject_type)
      series = subject_series(row)

      Map.update(acc, key, %{by_subject: %{subject => series}}, fn bucket ->
        %{bucket | by_subject: Map.put(bucket.by_subject, subject, series)}
      end)
    end)
  end

  # One grouped scan: the database sums each (minute, subject) pair and nothing
  # else is read.
  defp grouped_rows(from, to) do
    RequestLog
    |> where([rl], rl.inserted_at >= ^from and rl.inserted_at < ^to)
    |> where([rl], is_nil(rl.request_type) or rl.request_type != "router_decision")
    |> group_by([rl], [fragment("date_trunc('minute', ?)", rl.inserted_at), rl.subject_type])
    |> select([rl], %{
      minute: fragment("date_trunc('minute', ?)", rl.inserted_at),
      subject_type: rl.subject_type,
      requests: fragment("COUNT(*)::bigint"),
      prompt_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.prompt_tokens),
      completion_tokens: fragment("COALESCE(SUM(?), 0)::bigint", rl.completion_tokens),
      cost_usd: fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)
    })
    |> Repo.all()
    |> Enum.reduce(%{}, fn row, acc ->
      key = minute_key(row.minute)
      subject = normalize_subject(row.subject_type)
      series = subject_series(row)

      Map.update(acc, key, %{by_subject: %{subject => series}}, fn bucket ->
        %{bucket | by_subject: Map.put(bucket.by_subject, subject, series)}
      end)
    end)
  end

  defp subject_series(row) do
    %{
      requests: row.requests,
      tokens: row.prompt_tokens + row.completion_tokens,
      cost_usd: to_decimal(row.cost_usd)
    }
  end

  # Every bucket has the same shape: both subjects, zeros when there was no
  # traffic, so the chart never has to guess.
  defp fill_missing_subjects(bucket) do
    by_subject =
      Map.new([:user, :service], fn subject ->
        {subject, Map.get(bucket.by_subject, subject, empty_subject())}
      end)

    %{bucket | by_subject: by_subject}
  end

  defp empty_subject do
    %{requests: 0, tokens: 0, cost_usd: Decimal.new(0)}
  end

  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_number(value), do: Decimal.new(to_string(value))

  # Rows predating the subject dimension carry NULL: they were user traffic.
  defp normalize_subject(nil), do: :user
  defp normalize_subject("user"), do: :user
  defp normalize_subject("service"), do: :service

  # Canonical map key for a minute bucket. Postgres returns `date_trunc` with
  # microsecond precision `{0, 6}` while the zero-fill builds `{0, 0}`, and
  # `NaiveDateTime` keys compare structurally — so both sides are folded onto
  # the same representation or every lookup misses.
  defp minute_key(%NaiveDateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")

  # Same folding for the period buckets: `%Y-%m-%d %H` for hours and
  # `%Y-%m-%d` for days, so one number of a date_trunc row is the same key as
  # the zero-filled bucket it belongs to.
  defp period_key(%NaiveDateTime{} = dt, :hour), do: Calendar.strftime(dt, "%Y-%m-%d %H")
  defp period_key(%NaiveDateTime{} = dt, :day), do: Calendar.strftime(dt, "%Y-%m-%d")

  defp step_seconds(:hour), do: 3_600
  defp step_seconds(:day), do: 86_400

  # date_trunc('hour'|'day') equivalent: drops minutes, seconds AND
  # microseconds of the UTC instant.
  defp truncate_to_step(%DateTime{} = dt, :hour),
    do: %{dt | minute: 0, second: 0, microsecond: {0, 0}}

  defp truncate_to_step(%DateTime{} = dt, :day),
    do: %{dt | hour: 0, minute: 0, second: 0, microsecond: {0, 0}}

  defp to_utc(%DateTime{} = dt) do
    dt
    |> DateTime.truncate(:second)
    |> DateTime.shift_zone!("Etc/UTC")
  end

  # date_trunc('minute') equivalent: drops seconds AND microseconds.
  defp truncate_to_minute(%DateTime{} = dt),
    do: %{dt | second: 0, microsecond: {0, 0}}
end
