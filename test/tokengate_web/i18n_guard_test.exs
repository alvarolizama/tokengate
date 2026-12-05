defmodule TokengateWeb.I18nGuardTest do
  @moduledoc """
  Guard against NEW hardcoded user-facing labels in the templates.

  `lib/tokengate_web` went through a one-off conversion where every
  `label="Something"` on a `<.input>`, `<.kpi_card>`/`<.metric_tile>` call or
  a `<:col>` tag must be wrapped in `gettext/3`. To keep it that way, this
  test scans every `.ex` and `.heex` template under `lib/tokengate_web` for a
  `label="Capitalized..."` attribute that is NOT wrapped in gettext and
  asserts the result equals the allow-list below. A newly added hardcoded
  label fails the test printing the exact `file:line` to wrap.

  The scan is intentionally narrow and deterministic: it matches only the
  literal attribute `label="..."` whose value starts with an ASCII uppercase
  letter. `aria-label`/`data-label` never match (lookbehind excludes a
  preceding word character or `-`), and every match is a string with
  user-facing English in it, so the list cannot silently absorb code that
  happens to look like a label.

  Entries stay on `@translate_or_allow` for one of two reasons — the comment
  on each says which:

    * the file is owned by another concurrent workstream and must not be
      touched here (TODO note for that owner),
    * the term is brand/technical and is not meant to be translated.
  """

  use ExUnit.Case, async: true

  # `label="..."` whose value starts uppercase, BUT the `label` attribute
  # name itself must not be the tail of a longer word (`aria-label`,
  # `data-label`, ...). PCRE lookbehind, as offered by `:re`.
  @label_re ~r/(?<![\w-])label="([A-Z][^"]*)"/

  # Deliberate exceptions: {file under lib/, untranslated label}.
  #
  # TODO(stats owner): `KpiHelpers` belongs to this week's stats KPI
  # conversion — wrap these two in gettext when touching that file next.
  @translate_or_allow [
    {"lib/tokengate_web/kpi_helpers.ex", "Requests"},
    {"lib/tokengate_web/kpi_helpers.ex", "Tokens"},
    # Technical acronyms/metrics the operators read verbatim; no translation.
    {"lib/tokengate_web/live/audit_live.ex", "IP"},
    {"lib/tokengate_web/live/groups_live.ex", "RPM"},
    {"lib/tokengate_web/live/services_live.ex", "RPM"},
    {"lib/tokengate_web/live/users_live.ex", "RPM"},
    # (users_live has the RPM label on two different filters — count both.)
    {"lib/tokengate_web/live/users_live.ex", "RPM"},
    {"lib/tokengate_web/live/observability_live.ex", "URL"},
    # (observability_live lists the URL label on the form AND the table col.)
    {"lib/tokengate_web/live/observability_live.ex", "URL"},
    {"lib/tokengate_web/live/monitoring_live.ex", "TPS"},
    {"lib/tokengate_web/live/monitoring_live.ex", "TTFT"}
  ]

  describe "hardcoded template labels" do
    test "equal the deliberate allow-list" do
      # {file, {line, label}} — the scan result itself, for messages.
      actual = scan("lib/tokengate_web")

      # Compare on {file, label} only: line numbers drift as engineers edit
      # above the label, and the guard must not flake on unrelated edits.
      actual_keys =
        Enum.map(actual, fn {file, {_line, label}} -> {file, label} end) |> Enum.sort()

      # Bag subtraction (`--`): multiset difference, counting duplicates.
      new_offenders = actual_keys -- @translate_or_allow
      stale_entries = @translate_or_allow -- actual_keys

      if new_offenders == [] and stale_entries == [] do
        assert true
      else
        flunk("""
        Hardcoded template labels deviate from the allow-list.

        New/changed offenders — wrap in gettext(…), or, if the term must stay
        verbatim (brand/technical), add it to @translate_or_allow in
        #{Path.expand(__ENV__.file)}:

        #{Enum.map_join(new_offenders, "\n", fn {file, label} -> "  #{detail(actual, file, label)}" end)}

        Allow-list entries no longer present in the tree — REMOVE them from
        @translate_or_allow:

        #{Enum.map_join(stale_entries, "\n", fn {file, label} -> "  #{file} — label=#{inspect(label)}" end)}
        """)
      end
    end
  end

  defp detail(actual, file, label) do
    case Enum.find(actual, fn {f, {_line, l}} -> {f, l} == {file, label} end) do
      {^file, {line, ^label}} -> "#{file}:#{line} — label=#{inspect(label)}"
      _ -> "#{file} — label=#{inspect(label)}"
    end
  end

  # Every `label="Capitalized..."` in the templates that bypasses gettext,
  # as `{file, {line, label}}`, sorted and deduplicated. Files are relative
  # to the repo root (mix test always runs from there).
  def scan(root) do
    root
    |> template_files()
    |> Enum.flat_map(&hardcoded_labels/1)
    |> Enum.sort()
  end

  defp template_files(root) do
    Path.wildcard(root <> "/**/*.{ex,heex}")
  end

  defp hardcoded_labels(path) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {text, line} ->
      Regex.scan(@label_re, text)
      |> Enum.map(fn [_match, label] -> {path, {line, label}} end)
    end)
  end
end
