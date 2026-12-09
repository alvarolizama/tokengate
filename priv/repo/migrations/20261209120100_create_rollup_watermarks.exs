defmodule Tokengate.Repo.Migrations.CreateRollupWatermarks do
  use Ecto.Migration

  @moduledoc """
  Coverage watermarks for the hybrid reader's guard.

  The guard asks one question before trusting the hourly rollup for a closed,
  hour-aligned span: *does the rollup have exactly the requests the raw logs
  have?* It answered it with a `COUNT(id)` over `request_logs` for the whole
  span, which at production volume (72k rows/day, 30-day window) is 2.2M rows
  and ~500MB of buffers per verification, once per viewer per minute.

  This table turns that into an O(hours) primary-key read. One row per
  `(scope, hour)` says "this hour, for this filter scope, was reconciled:
  raw had `raw_count` requests and the rollup has `rollup_count`".

  ## Why the scope is part of the key

  The same hour reconciles differently for "the whole instance" and for "user
  X": the guard applies member/user/model/provider filters before counting. A
  watermark without its scope would let a verified org-wide hour vouch for a
  filtered scope that was never checked.

  ## Why one row per hour and not per span

  Stamping a whole span after a single total comparison would let two hours
  cancel out (one over-counting, the other under) and still pass, poisoning
  every later sub-span read. Attribution is per hour: only the hours whose
  count matched are stamped, and the ones that did not match keep the span
  untrusted (the reader then falls back to the raw window, exactly as before).

  The table is not pruned: it grows by ~24 rows per scope per day (a few
  thousand rows for a full retention window) and its only access path is the
  primary key.
  """

  def change do
    create table(:rollup_watermarks, primary_key: false) do
      add :scope, :string, primary_key: true
      add :hour_utc, :utc_datetime_usec, primary_key: true
      add :raw_count, :bigint, null: false, default: 0
      add :rollup_count, :bigint, null: false, default: 0
      add :verified_at, :utc_datetime_usec, null: false
    end
  end
end
