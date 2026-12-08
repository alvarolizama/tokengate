defmodule Tokengate.MCP.Tools.HealthStatus do
  @moduledoc """
  Report the deployment's health: database reachability, background job counts by
  state, the application version and how long the VM has been up.

  Read-only and cheap — it is the tool an agent calls before anything else to
  confirm it is talking to a live installation.

  The three possible values of `oban` are deliberately distinct so a caller
  never has to guess: a map means the queues answered, `"error"` means they were
  asked and failed, and `null` means they were not asked because the database
  was already unreachable.
  """

  use Anubis.Server.Component, type: :tool

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Anubis.Server.Response
  alias Tokengate.Repo

  @query_timeout 2_000

  schema do
  end

  @impl true
  def execute(_params, frame) do
    database = database_status()

    {:reply, Response.json(Response.tool(), payload(database)), frame}
  end

  defp payload(database) do
    # Si el pool no responde, no se pregunta por Oban: un segundo timeout de
    # 2s deja al llamador esperando cuatro segundos por un reporte que ya se
    # sabe degradado.
    oban = if database == "ok", do: oban_counts(), else: :not_asked

    %{
      status: if(database == "ok" and match?({:ok, _counts}, oban), do: "ok", else: "degraded"),
      database: database,
      oban: oban_payload(oban),
      version: version(),
      uptime_seconds: uptime_seconds()
    }
  end

  defp oban_payload({:ok, counts}), do: counts
  defp oban_payload(:error), do: "error"
  defp oban_payload(:not_asked), do: nil

  # `Repo.query/3` answers a tuple for a reachable pool and raises when the
  # pool itself is gone, so both shapes have to be handled: a health check that
  # crashes is not a health check. Every failure is logged — an unlogged
  # `"error"` reads like a routine answer instead of a down database.
  defp database_status do
    case Repo.query("SELECT 1", [], timeout: @query_timeout) do
      {:ok, _result} ->
        "ok"

      {:error, reason} ->
        Logger.warning("mcp tokengate_health__status: database unreachable: #{inspect(reason)}")
        "error"
    end
  rescue
    exception ->
      Logger.warning(
        "mcp tokengate_health__status: database check raised: #{Exception.message(exception)}"
      )

      "error"
  catch
    :exit, reason ->
      Logger.warning("mcp tokengate_health__status: database check exited: #{inspect(reason)}")
      "error"
  end

  # `Oban.Job.state` is a `:string` field, so the grouped rows already carry
  # string keys and need no re-keying.
  defp oban_counts do
    counts =
      from(job in Oban.Job, group_by: job.state, select: {job.state, count(job.id)})
      |> Repo.all(timeout: @query_timeout)
      |> Map.new()

    {:ok, counts}
  rescue
    exception ->
      Logger.warning(
        "mcp tokengate_health__status: oban query raised: #{Exception.message(exception)}"
      )

      :error
  catch
    :exit, reason ->
      Logger.warning("mcp tokengate_health__status: oban query exited: #{inspect(reason)}")
      :error
  end

  defp version do
    case Application.spec(:tokengate, :vsn) do
      nil -> "unknown"
      vsn -> to_string(vsn)
    end
  end

  defp uptime_seconds do
    {total_ms, _since_last_call} = :erlang.statistics(:wall_clock)
    div(total_ms, 1000)
  end
end
