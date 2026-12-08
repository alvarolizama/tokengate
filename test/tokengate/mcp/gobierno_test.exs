defmodule Tokengate.MCP.GobiernoTest do
  @moduledoc """
  End-to-end gobierno: una llave `tgmc_` en base ve y ejecuta exactamente lo
  que su scope y su allowlist conceden, y pierde todo en el request
  siguiente a que el operador apague su switch (kill switch, revocación,
  tool apagado, llave vencida o rate limit). Exercitado por el router real
  (mismo camino que `TokengateWeb.MCPEndpointTest`).
  """

  use TokengateWeb.ConnCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Auditing.AuditLog
  alias Tokengate.MCP
  alias Tokengate.MCP.{ApiKey, Settings}
  alias Tokengate.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog, only: [capture_log: 1]

  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"
  # El código error JSON-RPC del rechazo del gate (plug, MCPAuth).
  @jsonrpc_code -32_000

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Tokengate.Repo, {:shared, self()})

    # Determinismo: el switch muerde en el request siguiente, no en el TTL.
    previous = Application.get_env(:tokengate, :mcp_settings_cache_ms)
    Application.put_env(:tokengate, :mcp_settings_cache_ms, 0)
    Tokengate.Cache.invalidate_all()

    on_exit(fn ->
      # `nil` no equivale a "sin override": restore exacto del estado
      # previo para no dejar el knob en nil (get_env/2 devolvería nil y
      # rompería el TTL aritmético del caché).
      if previous do
        Application.put_env(:tokengate, :mcp_settings_cache_ms, previous)
      else
        Application.delete_env(:tokengate, :mcp_settings_cache_ms)
      end

      Tokengate.Cache.invalidate_all()
    end)

    {:ok, user: new_user()}
  end

  describe "una llave tgmc_ de base" do
    test "autentica, ve y ejecuta lo que su scope concede", %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})

      init = rpc(conn, initialize_payload(), token: token)
      assert json_status(init) == 200
      session = session_id(init)

      list = rpc(conn, tools_list_payload(), token: token, session: session)
      # El catálogo crece con cada familia: la prueba afirma que la tool se ve,
      # no que el catálogo entero mida uno (eso se rompe con cada alta).
      assert "tokengate_health__status" in tools_names(list)

      call_conn =
        rpc(conn, call_payload("tokengate_health__status", %{}), token: token, session: session)

      assert %{"result" => %{"content" => [content], "isError" => false}} = decode_rpc(call_conn)

      payload = Jason.decode!(content["text"])
      assert payload["database"] == "ok"
    end

    test "deja de ver la tool cuando el operador la apaga, y el call responde como desconocida",
         %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})

      list = rpc(conn, tools_list_payload(), token: token)
      assert "tokengate_health__status" in tools_names(list)

      {:ok, _} = MCP.set_tool_enabled("tokengate_health__status", false, user)

      # Apagada, desaparece del listado aunque las demás sigan visibles.
      list2 = rpc(conn, tools_list_payload(), token: token)
      refute "tokengate_health__status" in tools_names(list2)

      call_conn = rpc(conn, call_payload("tokengate_health__status", %{}), token: token)
      resp = decode_rpc(call_conn)
      assert resp["error"]["code"] == -32602
      assert resp["error"]["message"] =~ "Unknown tool"
      assert json_status(call_conn) == 200
    end

    test "con allowlist estrecha ve MENOS aunque su scope conceda más", %{conn: conn, user: user} do
      {:ok, _key, token} =
        create_key(user, %{
          "scopes" => ["read", "write"],
          "tool_allowlist" => ["tokengate_requests__list"]
        })

      list = rpc(conn, tools_list_payload(), token: token)

      # El scope read+write concede el catálogo entero (26 tools implementadas
      # hoy); la allowlist lo recorta a UNA. Antes esta aserción era `== []`
      # porque `tokengate_requests__list` todavía no tenía módulo y no se anunciaba: la
      # prueba era válida pero dependía de que el tool faltara, no de la
      # allowlist. Ahora el tool existe y el recorte se ve en positivo.
      assert tools_names(list) == ["tokengate_requests__list"]

      # La invocación a una tool que la allowlist esconde responde igual:
      # desconocida, nunca 403.
      call_conn = rpc(conn, call_payload("tokengate_health__status", %{}), token: token)
      resp = decode_rpc(call_conn)
      assert resp["error"]["code"] == -32602
      assert resp["error"]["message"] =~ "Unknown tool"
    end
  end

  describe "el operador apaga interruptores" do
    test "el kill switch de base responde 503 en el request siguiente, con sesión viva", %{
      conn: conn,
      user: user
    } do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})

      init = rpc(conn, initialize_payload(), token: token)
      assert json_status(init) == 200
      session = session_id(init)

      {:ok, _} = MCP.set_server_enabled(false, user)

      call_on = rpc(conn, tools_list_payload(), token: token, session: session)

      assert json_status(call_on) == 503

      assert %{"error" => %{"data" => %{"code" => "MCP_DISABLED_BY_OPERATOR"}}} =
               decode_rpc(call_on)
    end

    test "revocar la llave la mata en el request siguiente (401), sin esperar TTL", %{
      conn: conn,
      user: user
    } do
      {:ok, key, token} = create_key(user, %{"scopes" => ["read"]})

      first = rpc(conn, tools_list_payload(), token: token)
      assert "tokengate_health__status" in tools_names(first)

      {:ok, _} = MCP.revoke_api_key(key, user)

      second = rpc(conn, tools_list_payload(), token: token)
      assert json_status(second) == 401
      assert decode_rpc(second)["error"]["message"] =~ "Invalid MCP API key"
      assert get_resp_header(second, "location") == []
    end

    test "una llave vencida por expires_at responde inválida", %{conn: conn, user: user} do
      {:ok, key, token} = create_key(user, %{"scopes" => ["read"]})

      past = DateTime.add(DateTime.utc_now(), -1, :second) |> DateTime.truncate(:second)
      key |> Ecto.Changeset.change(expires_at: past) |> Repo.update!()

      conn = rpc(conn, tools_list_payload(), token: token)
      assert json_status(conn) == 401
    end
  end

  describe "la llave de arranque de config" do
    test "se retira sola en cuanto existe una llave viva en base", %{conn: conn, user: user} do
      bootstrap = "tgmc_test_bootstrap_key"

      # Sin llaves en base el bootstrap es la única boca, así que abre: es su
      # razón de ser, no un segundo camino de autorización.
      assert json_status(rpc(conn, tools_list_payload(), token: bootstrap)) == 200

      {:ok, _key, _token} = create_key(user, %{"scopes" => ["read"]})

      # Con la primera llave viva deja de existir. Si sobreviviera, el kill
      # switch del operador no serviría de nada contra quien tuviera la de
      # config — lleva todos los tags y ningún allowlist.
      retired = rpc(conn, tools_list_payload(), token: bootstrap)
      assert json_status(retired) == 401
      assert decode_rpc(retired)["error"]["message"] =~ "Bootstrap key retired"
    end
  end

  describe "auditoría del agente" do
    test "una escritura con llave MCP deja origin \"mcp\" y el actor de la llave", %{user: user} do
      {:ok, key, _token} = create_key(user, %{"scopes" => ["admin"]})

      # El actor es la LLAVE, no el usuario: el log tiene que poder distinguir
      # lo que hizo el agente de lo que hizo el admin en la UI. Sin este test la
      # promesa del contrato (P7) era solo una intención en un moduledoc.
      {:ok, _} = MCP.set_tool_enabled("tokengate_health__status", false, key)

      assert [log] = tool_audits()
      assert log.origin == "mcp"
      assert log.actor_email == "mcp:" <> key.name
      assert is_nil(log.user_id)
    end

    test "la misma escritura desde la UI queda con origin \"web\" y el usuario", %{user: user} do
      {:ok, _} = MCP.set_tool_enabled("tokengate_health__status", false, user)

      assert [log] = tool_audits()
      assert log.origin == "web"
      assert log.user_id == user.id
    end
  end

  # `inserted_at` es `:utc_datetime` (precisión de segundo), así que ordenar por
  # fecha empata entre filas del mismo test: se afirma sobre el conjunto.
  defp tool_audits do
    Repo.all(
      from(l in AuditLog,
        where: l.action == "mcp_tool.update" and l.entity_id == "tokengate_health__status"
      )
    )
  end

  describe "las llaves del proxy nunca abren /mcp" do
    test "un token tg- bien formado responde inválida", %{conn: conn} do
      token = "tg-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

      assert Repo.aggregate(ApiKey, :count, :id) == 0

      conn = rpc(conn, initialize_payload(), token: token)
      assert json_status(conn) == 401
      assert decode_rpc(conn)["error"]["message"] =~ "Invalid MCP API key"
    end
  end

  describe "rate limit por llave" do
    test "la petición que rebasa el tope responde 429 JSON-RPC con retry-after", %{
      conn: conn,
      user: user
    } do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})

      row = Repo.get!(Settings, Settings.singleton_id())
      row |> Settings.changeset(%{rate_limit_per_min: 2}) |> Repo.update!()

      # 1) initialize, 2) tools/list — dentro del tope…
      init = rpc(conn, initialize_payload(), token: token)
      assert json_status(init) == 200

      list = rpc(conn, tools_list_payload(), token: token, session: session_id(init))
      assert json_status(list) == 200

      # …el tercero rebasa: el request ni llega al protocolo.
      denied = rpc(conn, call_payload("tokengate_health__status", %{}), token: token)
      assert json_status(denied) == 429

      assert [retry_after] = get_resp_header(denied, "retry-after")
      assert String.to_integer(retry_after) >= 1

      assert %{"error" => %{"data" => %{"code" => "MCP_RATE_LIMITED"}}} = decode_rpc(denied)
    end
  end

  describe "allowed_cidrs restringe la IP de origen" do
    setup do
      {:ok, user: new_user()}
    end

    test "la lista vacía (default) no restringe nada", %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})

      resp = rpc(conn, tools_list_payload(), token: token)
      assert json_status(resp) == 200
    end

    test "la IP dentro del CIDR pasa y la de fuera responde 403 JSON-RPC, nunca HTML", %{
      conn: conn,
      user: user
    } do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})
      set_cidrs(["10.0.0.0/8"])

      allowed = rpc(conn, tools_list_payload(), token: token, remote_ip: {10, 42, 7, 9})
      assert json_status(allowed) == 200

      denied = rpc(conn, tools_list_payload(), token: token, remote_ip: {192, 168, 1, 5})
      assert json_status(denied) == 403
      assert get_resp_header(denied, "location") == []

      assert %{
               "error" => %{
                 "code" => @jsonrpc_code,
                 "data" => %{"code" => "MCP_FORBIDDEN_SOURCE"}
               }
             } = decode_rpc(denied)
    end

    test "una entrada por host /32 sin prefijo corta su propia IP", %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})
      set_cidrs(["10.1.2.3"])

      # El rpc default usa 10.x arbitrarios: fuera del host exacto → bloqueado.
      other = rpc(conn, tools_list_payload(), token: token)
      assert json_status(other) == 403

      exact = rpc(conn, tools_list_payload(), token: token, remote_ip: {10, 1, 2, 3})
      assert json_status(exact) == 200
    end

    test "IPv6 se cubre con su propio CIDR y no casa contra IPv4", %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})
      set_cidrs(["2001:db8::/32"])

      # '::1'-style %{8193, 3512} = 0x2001 0x0db8 → dentro de 2001:db8::/32.
      inside =
        rpc(conn, tools_list_payload(), token: token, remote_ip: {8193, 3512, 0, 0, 0, 0, 0, 1})

      assert json_status(inside) == 200

      # Una IPv6 contra una entrada IPv4 es deny (no error).
      v4_side = rpc(conn, tools_list_payload(), token: token, remote_ip: {10, 0, 0, 1})
      assert json_status(v4_side) == 403
    end

    test "una entrada inválida niega el request de forma segura y avisa", %{
      conn: conn,
      user: user
    } do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})
      set_cidrs(["no-es-una-ip/8"])

      log =
        capture_log(fn ->
          conn = rpc(conn, tools_list_payload(), token: token)
          assert json_status(conn) == 403
        end)

      assert log =~ "mcp_auth_invalid_cidr"
    end

    test "una entrada válida deja pasar aunque otra sea inválida", %{conn: conn, user: user} do
      {:ok, _key, token} = create_key(user, %{"scopes" => ["read"]})
      set_cidrs(["10.0.0.0/8", "también-rota/999"])

      resp = rpc(conn, tools_list_payload(), token: token)
      assert json_status(resp) == 200
    end

    test "el chequeo corre DESPUÉS del bearer: token inválido sigue en 401, no en 403", %{
      conn: conn
    } do
      set_cidrs(["10.0.0.0/8"])

      bad_token = "tgmc_" <> String.duplicate("0", 32)

      resp =
        rpc(conn, tools_list_payload(),
          token: bad_token,
          remote_ip: {192, 168, 9, 9}
        )

      assert json_status(resp) == 401
    end
  end

  ## Helpers ---------------------------------------------------------------

  defp new_user do
    {:ok, user} =
      Accounts.register_user(%{
        "email" => "mcp-gobierno#{System.unique_integer([:positive])}@example.com",
        "name" => "Gobierno User",
        "password" => "ValidPassword123"
      })

    user
  end

  defp create_key(user, extra) do
    MCP.create_api_key(
      Map.merge(%{"name" => "claude-#{System.unique_integer([:positive])}"}, extra),
      user
    )
  end

  # `allowed_cidrs` vive en la fila singleton; aún no hay función de contexto
  # de escritura (la pantalla de settings es la fase siguiente), así que el
  # test escribe por changeset como lo hará la UI.
  defp set_cidrs(cidrs) do
    Repo.get!(Settings, Settings.singleton_id())
    |> Settings.changeset(%{"allowed_cidrs" => cidrs})
    |> Repo.update!()
  end

  defp rpc(conn, payload, token: token, session: session, remote_ip: ip) when not is_nil(ip) do
    rpc(conn, payload, token, session, ip)
  end

  defp rpc(conn, payload, token: token, session: session) do
    rpc(conn, payload, token, session, nil)
  end

  defp rpc(conn, payload, token: token, remote_ip: ip) when not is_nil(ip) do
    rpc(conn, payload, token, nil, ip)
  end

  defp rpc(conn, payload, token: token) do
    rpc(conn, payload, token, nil, nil)
  end

  # `ip` explícito o nil; nil delega a la IP única por request-node.
  defp rpc(conn, payload, token, session, nil) do
    # IP única por request-node: el cubo de intentos inválidos es por IP en
    # una tabla ETS global y no debe acumularse entre tests.
    n = System.unique_integer([:positive])
    rpc(conn, payload, token, session, {10, rem(n, 256), 0, 0})
  end

  defp rpc(conn, payload, token, session, ip) do
    conn = %{conn | remote_ip: ip}

    conn = put_req_header(conn, "accept", @accept)
    conn = put_req_header(conn, "content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn

    conn =
      if session do
        conn
        |> put_req_header("mcp-session-id", session)
        |> put_req_header("mcp-protocol-version", @protocol)
      else
        conn
      end

    post(conn, "/mcp", payload)
  end

  defp tools_names(conn) do
    decode_rpc(conn)["result"]["tools"] |> Enum.map(& &1["name"])
  end

  defp tools_list_payload do
    %{"jsonrpc" => "2.0", "id" => 42, "method" => "tools/list"}
  end

  defp call_payload(name, args) do
    %{
      "jsonrpc" => "2.0",
      "id" => 43,
      "method" => "tools/call",
      "params" => %{"name" => name, "arguments" => args}
    }
  end

  defp initialize_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => @protocol,
        "capabilities" => %{},
        "clientInfo" => %{"name" => "gobierno-test", "version" => "0.0.0"}
      }
    }
  end

  defp decode_rpc(conn) do
    if sse?(conn) do
      conn.resp_body
      |> String.split("\n")
      |> Enum.find_value(fn
        "data: " <> json -> Jason.decode!(json)
        _other -> nil
      end)
    else
      Jason.decode!(conn.resp_body)
    end
  end

  defp json_status(conn), do: conn.status

  defp sse?(conn) do
    conn
    |> get_resp_header("content-type")
    |> List.first("")
    |> String.contains?("text/event-stream")
  end

  defp session_id(conn) do
    conn |> get_resp_header("mcp-session-id") |> List.first()
  end
end
