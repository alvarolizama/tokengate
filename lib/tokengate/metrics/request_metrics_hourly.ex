defmodule Tokengate.Metrics.RequestMetricsHourly do
  @moduledoc """
  Hourly rollup of `request_logs` — one row per (day, hour_utc, user_id,
  group_member_id, model_id, provider_id, subject_type, service_id,
  request_type, agent_type) dimension bucket.

  Fully derived and rebuildable; `request_logs` remains the source of
  truth. Written by `Tokengate.Metrics.Rollup.HourlyAggregate.aggregate_hours/2`
  via idempotent upserts and kept fresh for recent hours by
  `Tokengate.Metrics.RollupWorker`.

  `cost_micro` stores cost as integer micro-USD (`round(usd * 1_000_000)`)
  so `SUM` is exact integer arithmetic — no Decimal aggregation cost. The
  same convention applies to every `*_cost_micro` measure.

  Buckets aggregated before the FinOps dimensions existed carry NULL in
  `subject_type` / `service_id` / `request_type` / `agent_type`; `Rollup`
  refuses the rollup for any window that still contains one, and
  `HourlyAggregate.backfill_gap/1` re-aggregates those days.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "request_metrics_hourly" do
    field :day, :date

    field :hour_utc, :utc_datetime
    # Identidad durable del gasto (misma que request_logs.user_id): las
    # lecturas por usuario se sirven del rollup sin depender de que la
    # membresía (group_member_id) siga viva. NULL en los buckets de servicio.
    field :user_id, :binary_id
    field :group_member_id, :binary_id
    field :model_id, :binary_id
    field :provider_id, :binary_id

    # FinOps dimensions (`request_logs` columns the /stats FinOps aggregates
    # group or filter by). NULL on rows written before the migration that
    # added them; `HourlyAggregate.backfill_gap/1` re-aggregates those days
    # and `Rollup` refuses the rollup while any bucket in the window is NULL.
    field :subject_type, :string
    field :service_id, :binary_id
    field :request_type, :string
    field :agent_type, :string

    field :request_count, :integer
    field :error_count, :integer
    field :prompt_tokens, :integer
    field :completion_tokens, :integer
    field :cache_read_tokens, :integer
    field :cache_creation_tokens, :integer
    field :cost_micro, :integer
    field :total_latency_ms, :integer
    field :latency_count, :integer

    # TTFT measures. Unlike every other measure in this table they count
    # EVERY sample of the bucket, the classifier's own call included: the
    # published `avg_ttft_ms` is the mean over all samples of the window, so
    # a served-only measure would move that number. NULL on buckets written
    # before the column existed — `HourlyAggregate.ttft_populated?/2` reports
    # the span as stale and the readers keep the raw read.
    field :ttft_count, :integer
    field :ttft_ms_total, :integer

    # FinOps measures. Costs are integer micro-USD like `cost_micro`;
    # `decision_*` buckets the classifier's own billed call (`request_type =
    # 'router_decision'`), whose `request_count` contribution is always 0.
    field :error_cost_micro, :integer
    field :billable_request_count, :integer
    field :billable_prompt_tokens, :integer
    field :billable_completion_tokens, :integer
    field :fallback_recovered_count, :integer
    field :think_count, :integer
    field :think_cost_micro, :integer
    field :think_cost_ok_micro, :integer
    field :think_completion_tokens, :integer
    field :local_cache_hit_count, :integer
    field :topup_count, :integer
    field :topup_cost_micro, :integer
    field :prompt_tokens_saved_est, :integer
    field :decision_count, :integer
    field :decision_cost_micro, :integer
    field :router_decision_cost_micro, :integer

    # Cost-coverage measures, derived from `request_logs.cost_source`:
    # free at a known price (upstream/manual, $0) vs. unpriced (unknown
    # price, $0). `billable_request_count` stays the spent side and
    # `cost_micro` the only sum of money; rows with `cost_source = 'none'`
    # and legacy NULL rows sit in neither bucket.
    field :zero_cost_request_count, :integer
    field :zero_cost_prompt_tokens, :integer
    field :zero_cost_completion_tokens, :integer
    field :unpriced_request_count, :integer
    field :unpriced_prompt_tokens, :integer
    field :unpriced_completion_tokens, :integer

    field :inserted_at, :utc_datetime
    field :updated_at, :utc_datetime
  end

  @fields ~w(day hour_utc user_id group_member_id model_id provider_id
    subject_type service_id request_type agent_type request_count error_count
    prompt_tokens completion_tokens cache_read_tokens cache_creation_tokens cost_micro
    total_latency_ms latency_count ttft_count ttft_ms_total error_cost_micro
    billable_request_count
    billable_prompt_tokens billable_completion_tokens
    fallback_recovered_count think_count think_cost_micro think_cost_ok_micro
    think_completion_tokens local_cache_hit_count topup_count topup_cost_micro
    prompt_tokens_saved_est decision_count decision_cost_micro
    router_decision_cost_micro zero_cost_request_count zero_cost_prompt_tokens
    zero_cost_completion_tokens unpriced_request_count unpriced_prompt_tokens
    unpriced_completion_tokens)a

  @doc """
  Changeset for the idempotent upsert in `Rollup.aggregate_hours/2`.

  Dimension fields (day, hour_utc, and the three nullable ids) come from
  the GROUP BY of the aggregation query; measures are additive counters.
  """
  def changeset(rollup, attrs) do
    import Ecto.Changeset

    rollup
    |> cast(attrs, @fields ++ [:inserted_at, :updated_at])
    |> validate_required([:day, :hour_utc, :request_count])
    |> put_change(:updated_at, DateTime.utc_now() |> DateTime.truncate(:second))
  end
end
