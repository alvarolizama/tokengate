defmodule Tokengate.MCP.Resources.MetricsGlossary do
  @moduledoc """
  The dictionary an agent needs BEFORE it reads a number: what `cost_source`
  means, what `unpriced` is, which tokens are billable, what cost coverage
  measures and why a `$0` can still be honest.

  Static content by design — the same text every time, no query. Reading it
  costs no tool call, which is the point: a wrong reading of `unpriced` turns
  an honest zero into a lie about spend.
  """

  use Anubis.Server.Component,
    type: :resource,
    uri: "tg://glossary/metrics",
    name: "Metrics glossary",
    mime_type: "text/markdown"

  alias Anubis.Server.Response

  @impl true
  def read(_params, frame) do
    {:reply, Response.text(Response.resource(), glossary(), mime_type: "text/markdown"), frame}
  end

  defp glossary do
    """
    # TokenGate metrics glossary

    ## cost_source — where the price of a row came from

    Every `request_logs` row carries `cost_source`, one of:

    * `upstream` — the provider reported the cost (its own billing figure).
    * `manual`   — the price came from a configured model price in the catalog.
    * `unpriced` — the row has tokens but NO known price. Its cost is 0 **for
      lack of a price**, not because it was free.
    * `none`     — the row served nothing billable (cache hit, rejected call).

    `unpriced` is the important one: summing a window that is mostly `unpriced`
    gives a total that is structurally too low.

    ## Cost coverage

    `cost_coverage` answers «what share of this window has a known price», as a
    request count and a share of spend. It is measured over the SAME population
    (same filters, same window) as the figure it rides with.

    Rule of the whole catalog: **every response that reports money carries
    coverage**. A `$0` with no coverage is the easiest lie to read; a `$0` with
    `unpriced` at 100 % is an honest "we do not know".

    ## billable tokens

    `billable_prompt_tokens` / `billable_completion_tokens` count only the
    tokens of requests whose provider cost was greater than zero — i.e. the
    tokens someone actually paid for. They are NOT `prompt_tokens`: a cached or
    free request has tokens but is not billable. When comparing paid vs free
    traffic, use the billable pair, and read `unpriced_*` for the third bucket
    (tokens whose price is unknown, which belong to neither).

    ## Windows

    `period` is resolved by `Tokengate.Periods` — never computed by a tool. Every
    tool answers `period_resolved` with the `from`/`to`/`timezone` that actually
    responded, so a caller never has to guess which window it got.

    Rolling periods (`30d`, `7d`) are the last N days, and their comparison
    window is the same span immediately before it — not a calendar bucket.

    ## Hybrid reads

    Stats read the hourly rollup for closed hours and the raw logs for the fresh
    tail, behind an exact coverage guard. When the guard fails (a backfill gap, a
    worker down), the read falls back to the raw logs for the WHOLE window: exact
    by construction, never a partial answer that looks complete.

    ## What never leaves through MCP

    User emails, prompt or response bodies (`request_logs` does not store them),
    provider API-key secrets and their hashes. A credential answers as
    `id` + label + status only.
    """
  end
end
