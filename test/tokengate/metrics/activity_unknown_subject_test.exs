defmodule Tokengate.Metrics.ActivityUnknownSubjectTest do
  @moduledoc """
  A subject_type outside the vocabulary must not take the page down.

  `request_logs.subject_type` is `varchar(255) NOT NULL DEFAULT 'user'` with NO
  check constraint, and the writer copies whatever the proxy hands it
  (`Logs.WriteWorker`: `args["subject_type"] || "user"`). The code that splits
  the activity bundle only knew `nil | "user" | "service"`, so ONE row carrying
  anything else raised `FunctionClauseError` inside `Totals.normalize_subject/1`
  and `Series.normalize_subject/1` — inside the `activity_bundle` part.

  That part dying is exactly the production symptom: the KPI cards and the cost
  coverage keep rendering (they never group by subject), and `/stats/overview`
  30d shows "Could not load this period" while the totals, the chart, "what
  changed" and the activity tabs are frozen.

  The split is binary by design and the column defaults to `'user'`, so an
  unknown value is kept as user traffic instead of crashing the bundle.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.Activity.Totals
  alias Tokengate.Repo

  defp row(subject_type, requests) do
    %{
      subject_type: subject_type,
      requests: requests,
      errors: 0,
      latency_samples: 1,
      latency_sum_ms: 100,
      prompt_tokens: 10,
      completion_tokens: 5,
      cache_read_tokens: 0,
      cost_usd: Decimal.new("0.01")
    }
  end

  test "Totals.from_rows/1 survives a subject_type outside the vocabulary" do
    totals = Totals.from_rows([row("member", 3), row("user", 2), row(nil, 1)])

    assert totals.requests == 6
    # `member` and the legacy NULL both land on the user side: the split is
    # binary and the column's own default is 'user'.
    assert totals.by_subject.user.requests == 6
    refute Map.has_key?(totals.by_subject, :service)
  end

  test "the activity bundle of a window holding such a row reports no failure" do
    # A raw row 1h ago, in the vocabulary the writer would never produce but the
    # database accepts. `build_period_bundle/4` must not lose the whole part
    # because of it.
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    inserted_at = DateTime.add(now, -3600, :second)

    Repo.query!(
      """
      INSERT INTO request_logs (id, model_requested, inserted_at, subject_type, prompt_tokens, completion_tokens)
      VALUES ($1, 'unknown-subject-test', $2, 'member', 10, 5)
      """,
      [Ecto.UUID.dump!(Ecto.UUID.generate()), DateTime.to_naive(inserted_at)]
    )

    opts = [
      from: DateTime.add(now, -2 * 3600, :second),
      to: now,
      timezone: "Etc/UTC"
    ]

    {activity, _previous_series} = Activity.period_with_previous_series(opts)

    assert activity.failed == []
    assert activity.totals.requests >= 1
  end
end
