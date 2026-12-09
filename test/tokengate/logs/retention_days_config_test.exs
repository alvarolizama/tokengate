defmodule Tokengate.Logs.RetentionDaysConfigTest do
  @moduledoc """
  The retention window is 60 days and it is configurable.

  It used to be a 90 written twice in the code, read through
  `Application.get_env(:tokengate, :logs_retention_days, 90)` with NOBODY setting
  it: `config/runtime.exs` had no reader and `.env.example` did not list it, so a
  deployment could not change it at all.

  60 is the floor, not a preference: the `30d` selector compares against the
  window before it, which reaches ~60 days back (`application.ex` warns below
  that). The raw partitions and the hourly rollup must age out with the SAME
  cutoff — an asymmetry makes the coverage guard fall back to raw for every
  window that crosses it.
  """

  # DataCase: `Retention.preview/1` reads the partition catalog.
  use Tokengate.DataCase, async: false

  alias Tokengate.Logs.PartitionWorker
  alias Tokengate.Logs.Retention
  alias Tokengate.Metrics.Rollup.HourlyAggregate

  @env_key :logs_retention_days

  setup do
    original = Application.get_env(:tokengate, @env_key)
    on_exit(fn -> Application.put_env(:tokengate, @env_key, original) end)
    :ok
  end

  test "the window is 60 days" do
    assert PartitionWorker.retention_days() == 60
  end

  test "the value comes from the configuration, not from a literal in code" do
    # `runtime.exs` reads TOKENGATE_LOGS_RETENTION_DAYS with default 60. If it
    # stopped doing that, the app env would be nil and every reader would fall
    # back to the module attribute — the exact "nobody can change it from the
    # deploy platform" state this phase fixes.
    assert Application.get_env(:tokengate, @env_key) == 60
  end

  test "the cutoff moves with the window" do
    assert PartitionWorker.cutoff_day() == Date.add(Date.utc_today(), -60)

    Application.put_env(:tokengate, @env_key, 61)
    assert PartitionWorker.cutoff_day() == Date.add(Date.utc_today(), -61)

    Application.put_env(:tokengate, @env_key, 90)
    assert PartitionWorker.cutoff_day() == Date.add(Date.utc_today(), -90)
  end

  test "the raw partitions and the rollup share ONE retention" do
    assert HourlyAggregate.retention_days() == PartitionWorker.retention_days()

    Application.put_env(:tokengate, @env_key, 75)

    assert HourlyAggregate.retention_days() == 75
    assert PartitionWorker.retention_days() == 75
  end

  test "the manual purge uses the same cutoff as the nightly job" do
    Application.put_env(:tokengate, @env_key, 60)

    preview = Retention.preview()

    assert preview.retention_days == 60
    assert preview.cutoff_day == PartitionWorker.cutoff_day()
  end
end
