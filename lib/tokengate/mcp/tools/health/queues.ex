defmodule Tokengate.MCP.Tools.Health.Queues do
  @moduledoc """
  Oban queues: running, available, failed and retrying jobs per queue.

  This is the ONLY tool in the catalog without a pre-existing reader, and the
  reason is worth stating: the queues live in `oban_jobs`, which is
  infrastructure, not business metrics — `Tokengate.Observability` only exposes
  delivery stats for its webhook worker, and nothing in `Tokengate.Metrics`
  owns this table. Rather than leave the tool unable to answer (or invent a
  reader in a module that does not belong), the aggregate lives here, grouped
  by (queue, state), with no joins and no filters the caller cannot see.
  """

  use Anubis.Server.Component, type: :tool

  import Ecto.Query

  alias Oban.Job
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Repo

  schema do
    field(:queue, :string, description: "only this queue")
  end

  @impl true
  def execute(params, frame) do
    queue = Common.param(params, :queue)

    rows =
      Job
      |> filter_queue(queue)
      |> group_by([j], [j.queue, j.state])
      |> select([j], %{queue: j.queue, state: j.state, count: count(j.id)})
      |> Repo.all()

    Common.reply(
      %{
        queue: queue,
        rows: Common.serialize(rows),
        totals: totals(rows)
      },
      frame
    )
  end

  defp filter_queue(query, nil), do: query
  defp filter_queue(query, queue), do: where(query, [j], j.queue == ^queue)

  # Suma por estado a través de las colas: es lo primero que mira un operador
  # («¿hay algo atorado?») y ahorra que el agente lo sume en su cabeza.
  defp totals(rows) do
    rows
    |> Enum.group_by(& &1.state)
    |> Map.new(fn {state, entries} -> {state, Enum.reduce(entries, 0, &(&1.count + &2))} end)
    |> Common.serialize()
  end
end
