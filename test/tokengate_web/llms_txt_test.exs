defmodule TokengateWeb.LlmsTxtTest do
  @moduledoc """
  Verifies that the public LLM/agent guide `/llms.txt` and `/apis.md` are served
  by the endpoint's Plug.Static configuration without auth and document the
  current surfaces (`/v1/rerank` and MCP `/mcp`), including digested filenames
  in production.
  """
  use TokengateWeb.ConnCase, async: false

  test "GET /llms.txt is public and documents /v1 APIs and MCP", %{conn: conn} do
    conn = get(conn, "/llms.txt")
    assert conn.status == 200
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/plain"

    body = conn.resp_body
    assert body =~ "# TokenGate"
    assert body =~ "POST /v1/rerank"
    assert body =~ "POST /v1/decisions"
    assert body =~ "model_type_mismatch"
    assert body =~ "https://<your-tokengate-host>/mcp"
    assert body =~ "tgmc_"
    assert body =~ "mcp-session-id"
    assert body =~ "tokengate_analytics__period_summary"
    assert body =~ "REBUILD"
    assert body =~ "daily_limit_exhausted"
  end

  test "GET /apis.md is public and includes the rerank surface", %{conn: conn} do
    conn = get(conn, "/apis.md")
    assert conn.status == 200
    assert conn.resp_body =~ "POST /v1/rerank"
  end

  test "Plug.Static serves both /llms.txt and a digested llms-<md5>.txt name" do
    dir = Path.join(System.tmp_dir!(), "tokengate-llms-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "llms-400a43e5ae83069ed393ea3aa0ec49b5.txt"), "llms content")
    on_exit(fn -> File.rm_rf!(dir) end)

    opts = [at: "/", from: dir, only: TokengateWeb.static_paths()]
    digested = "/llms-400a43e5ae83069ed393ea3aa0ec49b5.txt"

    # Without only_matching the exact-name allowlist rejects the digested name.
    denied =
      Phoenix.ConnTest.build_conn(:get, digested)
      |> Plug.Static.call(Plug.Static.init(opts))

    assert denied.state == :unset

    served =
      Phoenix.ConnTest.build_conn(:get, digested)
      |> Plug.Static.call(
        Plug.Static.init(opts ++ [only_matching: TokengateWeb.static_prefixes()])
      )

    assert served.status == 200
    assert served.resp_body == "llms content"
  end
end
