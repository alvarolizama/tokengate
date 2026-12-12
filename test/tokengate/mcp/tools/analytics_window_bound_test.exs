defmodule Tokengate.MCP.Tools.Analytics.WindowBoundTest do
  @moduledoc """
  Boundary tests for the custom-window retention bound on the analytics MCP
  family (docs/mcp.md §4.2: caps are explicit errors, never silent clamps).

  P1: a `from` older than `Logs.retention_cutoff/0` is rejected with an
  explicit error naming the oldest available instant. P2: a `from` at or after
  the cutoff resolves the custom window with exactly the same limits it had
  before the bound existed — open (from only) and closed (from/to) alike.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Logs
  alias Tokengate.MCP.Tools.Analytics.Common

  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp params_from(from, extra \\ %{}) do
    Map.merge(%{"from" => iso(from), "timezone" => "UTC"}, extra)
  end

  test "a from older than the retention cutoff is an explicit error naming the oldest instant" do
    cutoff = Logs.retention_cutoff()
    older = DateTime.add(cutoff, -86_400)

    assert {:error, message} = Common.resolve_window(params_from(older))

    # The error names the cutoff as the oldest available instant and offers
    # the legal alternatives; it never clamps `from` to the cutoff silently.
    assert message =~ "oldest available instant is #{cutoff}"
    assert message =~ "pass #{cutoff} (or later) as `from`, or use a period label"
  end

  test "a from equal to the retention cutoff resolves the custom window" do
    cutoff = Logs.retention_cutoff()

    assert {:ok, window} = Common.resolve_window(params_from(cutoff))

    assert window.period == "custom"
    assert DateTime.compare(window.from, cutoff) == :eq
    assert window.to == nil
    assert window.timezone == "UTC"
  end

  test "an open legal window (from only, inside retention) resolves as before the bound" do
    cutoff = Logs.retention_cutoff()
    from = DateTime.add(cutoff, 3_600)

    assert {:ok, window} = Common.resolve_window(params_from(from))

    assert window.period == "custom"
    assert DateTime.compare(window.from, from) == :eq
    assert window.to == nil
    assert window.timezone == "UTC"
  end

  test "a closed legal window (from/to, inside retention) resolves as before the bound" do
    cutoff = Logs.retention_cutoff()
    from = DateTime.add(cutoff, 3_600)
    to = DateTime.add(cutoff, 7_200)

    assert {:ok, window} = Common.resolve_window(params_from(from, %{"to" => iso(to)}))

    assert window.period == "custom"
    assert DateTime.compare(window.from, from) == :eq
    assert DateTime.compare(window.to, to) == :eq
    assert window.timezone == "UTC"
  end
end
