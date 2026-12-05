defmodule Tokengate.Metrics.Activity.Series do
  @moduledoc """
  Served traffic of the last hour, one bucket per minute, split by subject.

  The live dashboard draws one chart per minute: this is its only source. The
  window matches the `Activity.now/1` totals (half-open, `[from, to)`), cut in
  minutes and zero-filled so the axis always renders the full hour: a minute
  without traffic is a bucket of zeros, never a gap.

  Every bucket carries, for users and for services separately:

      * `:requests` — requests served in the minute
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

  # date_trunc('minute') equivalent: drops seconds AND microseconds.
  defp truncate_to_minute(%DateTime{} = dt),
    do: %{dt | second: 0, microsecond: {0, 0}}
end
