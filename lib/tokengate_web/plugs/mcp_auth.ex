defmodule TokengateWeb.Plugs.MCPAuth do
  @moduledoc """
  Bearer gate for `/mcp`.

  This plug is the seam where the MCP surface decides who is asking. Today it
  accepts a single bootstrap token from configuration; the database-backed keys
  with scopes and per-tool allowlists land in the governance track, which
  replaces `valid_key?/1` and nothing else. Keeping the seam explicit is the
  point: the protocol layer never learns how a caller was authenticated.

  Two rules that are not negotiable for this surface:

    * it answers JSON-RPC error shapes, never HTML, and never a redirect to
      `/login` — `/mcp` is not a browser route and an agent cannot follow a
      login form;
    * the boot ceiling is checked here, before the protocol sees the request.
      `TOKENGATE_MCP_ENABLED=false` answers 503 no matter what any later
      setting says, because a deployment where the MCP must not exist cannot be
      opened by a database row.
  """

  import Plug.Conn

  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if enabled?() do
      authenticate(conn)
    else
      reject(conn, 503, "MCP_DISABLED", "MCP is disabled on this instance")
    end
  end

  defp enabled? do
    :tokengate
    |> Application.get_env(:mcp, [])
    |> Keyword.get(:enabled_at_boot, false)
  end

  defp authenticate(conn) do
    with {:ok, token} <- bearer_token(conn),
         :ok <- valid_key?(token) do
      assign(conn, :mcp_subject, %{type: :bootstrap, label: "bootstrap"})
    else
      :missing -> reject(conn, 401, "MCP_UNAUTHORIZED", "Missing bearer token")
      :invalid -> reject(conn, 401, "MCP_UNAUTHORIZED", "Invalid MCP API key")
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> {:ok, String.trim(token)}
      _other -> :missing
    end
  end

  # Constant-time comparison on purpose: a key check that returns early on the
  # first differing byte leaks the key one byte at a time. `Plug.Crypto` is the
  # same primitive the proxy's key hashing relies on.
  defp valid_key?(token) do
    case configured_key() do
      key when is_binary(key) and byte_size(key) > 0 ->
        if Plug.Crypto.secure_compare(token, key), do: :ok, else: :invalid

      _unset ->
        :invalid
    end
  end

  defp configured_key do
    :tokengate
    |> Application.get_env(:mcp, [])
    |> Keyword.get(:bootstrap_key)
  end

  defp reject(conn, status, code, message) do
    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        id: nil,
        error: %{code: -32_000, message: message, data: %{code: code}}
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end
end
