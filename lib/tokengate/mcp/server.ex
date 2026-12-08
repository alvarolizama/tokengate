defmodule Tokengate.MCP.Server do
  @moduledoc """
  The MCP server TokenGate exposes to agents.

  It is mounted at `/mcp` over Streamable HTTP and speaks the Model Context
  Protocol: an agent lists the tools it is allowed to see and calls them. The
  server process itself owns no authorization — the bearer gate in front of it
  decides who is asking, and this module decides what exists.

  Every tool registered here is a thin adapter over a reader the dashboard
  already uses; none of them re-implements an aggregation. See `docs/mcp.md`
  for the catalog and its rationale.
  """

  # Una sola versión: la del proyecto. Si el handshake `initialize` anunciara
  # otra distinta a la de `mix.exs`, un cliente no tendría forma de saber cuál
  # de las dos es la real.
  @version Mix.Project.config()[:version]

  use Anubis.Server,
    name: "tokengate",
    version: @version,
    capabilities: [:tools]

  # The tool name is the catalog name, not the module's derived name: the
  # `familia__accion` convention is what groups entries in the client's list.
  component(Tokengate.MCP.Tools.HealthStatus, name: "health__status")
end
