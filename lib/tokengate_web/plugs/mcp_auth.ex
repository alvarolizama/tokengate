defmodule TokengateWeb.Plugs.MCPAuth do
  @moduledoc """
  The bearer gate for `/mcp` — and THE place where tool permissions live.

  ## Why the gate owns `tools/list` AND `tools/call`

  The protocol layer notebooks nothing about authorization. Every tool
  permission decision (scopes, allowlists, per-tool switches, kill switch)
  is enforced HERE, intercepted by `conn.body_params["method"]`, so a new
  tool module cannot forget to check permissions: it is never even
  reachable before this plug says the subject may call/see it. Two points:

    * `tools/list` — answered directly from `Tokengate.MCP.visible_tools/1`
      (implemented ∩ enabled ∩ mode-allowed ∩ scope-granted ∩ allowlisted):
      the agent never learns a tool it cannot call exists ("un tool que no
      le toque responde como desconocido", docs/mcp.md §2.4);
    * `tools/call` — re-checked against the same recipe with
      `Tokengate.MCP.tool_visible?/3`. A call to a hidden tool answers
      `-32602 unknown tool` (NOT a 403 — the error must not leak the
      catalog). `:destructive` tools additionally demand the operator's
      confirmation phrase in `arguments.confirm`.

  ## Request funnel

    1. boot ceiling (`enabled_at_boot`): env can turn the MCP off for the
       whole deployment — a DB row can never open it. 503, JSON-RPC.
    2. the DB kill switch, evaluated **per request** with a short-lived
       cache (apagarlo muerde en el request siguiente, sin esperar a que
       expire la sesión SSE). 503, JSON-RPC.
    3. the bearer: configuration bootstrap key first (dev/dev-loop escape
       hatch, validates constant-time), then the `tgmc_` keys in
       `mcp_api_keys` via `Tokengate.MCP.Auth` (sha256 + ETS cache + IP
       budget on invalid attempts + per-key rate limit). 401/429, JSON-RPC.
    4. the source-IP restriction, `allowed_cidrs` (`mcp_settings`): once the
       subject is resolved and the switch is up, the request IP must fall
       inside one of the configured CIDRs — an empty list keeps the old
       behavior of accepting every source. 403 with `MCP_FORBIDDEN_SOURCE`,
       JSON-RPC.
    5. method gating (`tools/list` / `tools/call`).

  Two rules that are not negotiable for this surface: the errors are
  JSON-RPC 2.0 shapes — never HTML, never a redirect to `/login` (an agent
  cannot follow a login form) — and no token in any response (the private
  plaintext never leaves the context; responses carry prefixes only).
  """

  import Bitwise, only: [bsl: 2, band: 2]

  import Plug.Conn

  require Logger

  @behaviour Plug

  alias Tokengate.MCP.Auth, as: MCPAuth

  # Presupuesto separado del del login: sonda contra /mcp no debe poder
  # cerrar /login ni /v1.
  @jsonrpc_code -32_000
  @unknown_tool_code -32_602

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if boot_enabled?() do
      conn
      |> bearer_token()
      |> authenticate(conn)
    else
      # Techo de arranque: un deployment donde el MCP no debe existir no se
      # abre por ninguna fila de base de datos.
      reject(conn, 503, "MCP_DISABLED", "MCP is disabled on this instance")
    end
  end

  # ------------------------------------------------------------------
  # 3. Bearer funnel
  # ------------------------------------------------------------------

  defp authenticate({:ok, token}, conn), do: resolve_and_gate(conn, token)

  defp authenticate(:missing, conn),
    do: reject(conn, 401, "MCP_UNAUTHORIZED", "Missing bearer token")

  defp resolve_and_gate(conn, token) do
    cond do
      # La llave de arranque (config) es la boca de emergencia del deployment,
      # NO un segundo camino de autorización: pasa por el mismo `finish_resolve`
      # que una llave de base (kill switch y presupuesto incluidos) y además se
      # retira sola en cuanto existe la primera llave viva. Mientras exista, el
      # operador no puede apagar el MCP contra quien la tenga.
      bootstrap?(token) ->
        if Tokengate.MCP.bootstrap_open?() do
          finish_resolve(conn, {:ok, bootstrap_subject()})
        else
          reject(conn, 401, "MCP_UNAUTHORIZED", "Bootstrap key retired: use an MCP API key")
        end

      true ->
        case MCPAuth.resolve(token) do
          {:ok, subject} ->
            finish_resolve(conn, {:ok, subject})

          :error ->
            # Un intento inválido gasta el presupuesto por IP: una key
            # falsa no martilla el pool gratis (mismo keeper que el login,
            # ventana propia).
            case MCPAuth.invalid_attempt(ip(conn)) do
              {:allow, _count} ->
                reject(conn, 401, "MCP_UNAUTHORIZED", "Invalid MCP API key")

              {:deny, retry_after_s} ->
                Logger.warning(
                  "mcp_auth_rate_limited ip=#{inspect(ip(conn))} retry_after=#{retry_after_s}s"
                )

                too_many_attempts(conn, retry_after_s)
            end
        end
    end
  end

  defp finish_resolve(conn, {:ok, subject}) do
    case per_key_budget(conn, subject) do
      {:allow, _count} ->
        # Kill switch de base: se evalúa en CADA request — la sesión SSE
        # que quedó viva no le da permiso de seguir llamando.
        if Tokengate.MCP.server_enabled?() do
          # Restricción de origen (`allowed_cidrs`): el sujeto ya está
          # resuelto y el chequeo corre ANTES de despachar a `gate_method/2`,
          # así que tampoco `tools/list` se escapa de ella. Una lista vacía
          # no restringe nada (comportamiento histórico); con entradas, la
          # IP del request tiene que caer dentro de alguna.
          if cidr_allowed?(conn) do
            gate_method(conn, subject)
          else
            reject(
              conn,
              403,
              "MCP_FORBIDDEN_SOURCE",
              "Source IP is not within the configured allowed CIDRs"
            )
          end
        else
          reject(conn, 503, "MCP_DISABLED_BY_OPERATOR", "MCP disabled by operator")
        end

      {:deny, retry_after_s} ->
        too_many_attempts(conn, retry_after_s)
    end
  end

  defp per_key_budget(_conn, %{type: :bootstrap}), do: {:allow, 0}

  defp per_key_budget(_conn, %{key_id: key_id}) do
    # El tope lo pone el operador (`rate_limit_per_min`); la llave cacheada
    # ya trajo su id, así que un agente en bucle cuesta UN contador ETS por
    # request, cero queries.
    per_min = server_settings().rate_limit_per_min
    MCPAuth.key_rate_limit(key_id, per_min)
  end

  defp per_key_budget(_conn, _subject), do: {:allow, 0}

  defp server_settings, do: Tokengate.MCP.server_settings()

  # Llave de arranque (SIN base: "tgmc_test_…" en test, env en dev). La
  # comparación en tiempo constante exige el mismo byte size: el predicado
  # delanthony avoidneas el raise de secure_compare.
  defp bootstrap?(token) when is_binary(token) do
    case configured_bootstrap_key() do
      key when is_binary(key) and byte_size(key) > 0 and byte_size(key) == byte_size(token) ->
        Plug.Crypto.secure_compare(token, key)

      _unset ->
        false
    end
  end

  defp bootstrap?(_), do: false

  defp configured_bootstrap_key do
    :tokengate
    |> Application.get_env(:mcp, [])
    |> Keyword.get(:bootstrap_key)
  end

  # Con todos los tags: la puerta de emergencia no recorta el catálogo.
  defp bootstrap_subject do
    %{
      type: :bootstrap,
      tags: MapSet.new([:read, :write, :destructive, :pii]),
      allowlist: nil,
      key_id: nil,
      key_name: "bootstrap"
    }
  end

  # ------------------------------------------------------------------
  # 4-5. Method gating (the single place for tool permissions)
  # ------------------------------------------------------------------

  defp gate_method(conn, subject) do
    # `params` viene de JSON arbitrario: si un cliente manda una cadena o una
    # lista, navegarlo con `get_in/2` levanta y el plug contesta 500 en vez de
    # un error JSON-RPC. Pattern matching, no navegación a ciegas.
    case {conn.body_params["method"], conn.body_params["params"]} do
      {"tools/list", _any} ->
        respond_tools_list(conn, subject)

      {"tools/call", %{"name" => tool_name}} when is_binary(tool_name) ->
        gate_call(conn, subject, tool_name)

      {"tools/call", _malformed} ->
        tool_error(conn, "tools/call requires params.name as a string")

      {"resources/list", _any} ->
        gate_read(conn, subject)

      {"resources/read", %{} = _params} ->
        gate_read(conn, subject)

      {"resources/read", _malformed} ->
        tool_error(conn, "resources/read requires params as an object")

      {"prompts/list", _any} ->
        gate_read(conn, subject)

      {"prompts/get", %{} = _params} ->
        gate_read(conn, subject)

      {"prompts/get", _malformed} ->
        tool_error(conn, "prompts/get requires params as an object")

      # Any other resources/* or prompts/* method (templates/list, subscribe,
      # unsubscribe, etc.) also belongs to the read surface and requires :read.
      {"resources/" <> _, _params} ->
        gate_read(conn, subject)

      {"prompts/" <> _, _params} ->
        gate_read(conn, subject)

      _other ->
        # initialize / notifications / DELETE / GET-SSE — the transport
        # handles them; authentication is already resolved and the subject is
        # available for the rest of the request.
        assign(conn, :mcp_subject, subject)
    end
  end

  # Resources and prompts are read-only surfaces, so they demand `:read` and
  # are closed to keys pinned to an explicit `tool_allowlist` (mirrors the
  # S11 contract: scopes + allowlist both constrain MCP surfaces).
  defp gate_read(conn, subject) do
    if Tokengate.MCP.read_surface_allowed?(subject) do
      assign(conn, :mcp_subject, subject)
    else
      tool_error(conn, "This key is not allowed to read MCP resources or prompts")
    end
  end

  # La lista la responde el plug: el sujeto ve EXACTAMENTE lo que el
  # contexto le concedió (el papel del transporte es el protocolo, no el
  # catálogo).
  defp respond_tools_list(conn, subject) do
    tools =
      conn
      |> request_id()
      |> then(
        &%{"jsonrpc" => "2.0", "id" => &1, "result" => %{"tools" => visible_payloads(subject)}}
      )

    answer(conn, 200, tools)
  end

  defp visible_payloads(subject) do
    Tokengate.MCP.visible_tools(subject)
    |> Enum.map(fn tool ->
      %{
        "name" => tool.name,
        "title" => tool.title,
        # La descripción que ve el agente es la MISMA que sirve el protocolo
        # (el moduledoc del módulo): cero divergencia en el catálogo.
        "description" => tool.module.__description__(),
        "inputSchema" => tool.module.input_schema()
      }
    end)
  end

  defp gate_call(conn, subject, tool_name) do
    case call_arguments(conn.body_params) do
      {:ok, args} -> check_tool(conn, subject, tool_name, args)
      :error -> tool_error(conn, "params.arguments must be an object")
    end
  end

  # `arguments` ausente o null es una llamada sin parámetros; cualquier otra
  # forma que no sea un objeto se rechaza con error, nunca con un crash.
  defp call_arguments(%{"params" => %{"arguments" => args}}) when is_map(args), do: {:ok, args}
  defp call_arguments(%{"params" => %{"arguments" => nil}}), do: {:ok, %{}}
  defp call_arguments(%{"params" => %{"arguments" => _other}}), do: :error
  defp call_arguments(%{"params" => %{} = _params}), do: {:ok, %{}}
  defp call_arguments(%{"params" => nil}), do: {:ok, %{}}
  defp call_arguments(%{"params" => _other}), do: :error
  defp call_arguments(_body_params), do: {:ok, %{}}

  defp check_tool(conn, subject, tool_name, args) do
    case Tokengate.MCP.tool_visible?(subject, tool_name, args) do
      :ok ->
        assign(conn, :mcp_subject, subject)

      {:error, :unknown_tool} ->
        # Desconocido, nunca 403: el error no debe afirmar que la tool
        # existe y no le toca — no filtra el catálogo.
        tool_error(conn, "Unknown tool")

      {:error, :bad_confirm} ->
        tool_error(
          conn,
          "This action requires the operator's confirmation phrase in the 'confirm' argument"
        )
    end
  end

  defp tool_error(conn, message) do
    conn
    |> request_id()
    |> then(
      &%{
        "jsonrpc" => "2.0",
        "id" => &1,
        "error" => %{
          "code" => @unknown_tool_code,
          "message" => message,
          "data" => %{"code" => "MCP_TOOL_DENIED"}
        }
      }
    )
    |> then(&answer(conn, 200, &1))
  end

  defp request_id(conn), do: conn.body_params["id"]

  defp answer(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  # ------------------------------------------------------------------
  # Errors: always JSON-RPC, never HTML, never a redirect to /login.
  # ------------------------------------------------------------------

  defp reject(conn, status, code, message) do
    body = %{
      jsonrpc: "2.0",
      id: nil,
      error: %{code: @jsonrpc_code, message: message, data: %{code: code}}
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp too_many_attempts(conn, retry_after_s) do
    body = %{
      jsonrpc: "2.0",
      id: nil,
      error: %{
        code: @jsonrpc_code,
        message: "Too many invalid MCP key attempts. Retry later.",
        data: %{code: "MCP_RATE_LIMITED"}
      }
    }

    conn
    |> put_resp_header("retry-after", to_string(retry_after_s))
    |> put_resp_content_type("application/json")
    |> send_resp(429, Jason.encode!(body))
    |> halt()
  end

  # ------------------------------------------------------------------
  # allowed_cidrs: restricción de IP de origen, sin dependencias nuevas
  # ------------------------------------------------------------------

  @v4_bits 32
  @v6_bits 128

  # Lista vacía = todas las IPs pasan (default histórico, nadie restringe).
  defp cidr_allowed?(_conn, []), do: true

  defp cidr_allowed?(conn, entries) do
    results = Enum.map(entries, &match_entry(conn.remote_ip, &1))

    cond do
      # Basta con que UNA entrada cubra la IP.
      :allow in results ->
        true

      true ->
        # Falla segura ante entradas inválidas: el request se niega (una
        # allowlist rota no puede dejar pasar de más) y se avisa para que el
        # operador la corrija; nunca se levanta dentro del plug.
        results
        |> Enum.find(&match?({:error, _}, &1))
        |> case do
          {:error, detail} ->
            Logger.warning(
              "mcp_auth_invalid_cidr ip=#{to_string(:inet.ntoa(conn.remote_ip))} " <>
                "detail=#{inspect(detail)}"
            )

          _valid_denials_only ->
            :ok
        end

        false
    end
  end

  defp cidr_allowed?(conn) do
    cidr_allowed?(conn, server_settings().allowed_cidrs)
  end

  # :allow | :deny | {:error, información de la entrada inválida}
  defp match_entry(ip, entry) when is_binary(entry) do
    trimmed = String.trim(entry)
    bits_s = String.split(trimmed, "/", parts: 2)

    with [base | rest] <- bits_s,
         {:ok, base_ip} <- parse_addr(base) do
      prefix =
        case rest do
          ["" <> prefix_s] -> parse_prefix(prefix_s, address_bits(base_ip))
          # Sin "/prefijo": el host entero (prefijo = todos los bits).
          [] -> {:ok, address_bits(base_ip)}
        end

      case prefix do
        {:ok, p} -> match_same_family(ip, base_ip, p)
        {:error, _} = err -> err
      end
    else
      _not_a_list_or_bad_address -> {:error, entry}
    end
  end

  defp match_entry(_ip, other), do: {:error, other}

  defp parse_addr(base) do
    case :inet.parse_address(String.to_charlist(base)) do
      {:ok, tuple} -> {:ok, tuple}
      # `:inet` maneja IPv4 e IPv6; lo demás es entrada inválida.
      {:error, _} -> {:error, :invalid_address}
    end
  end

  defp parse_prefix(s, bits) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 and n <= bits -> {:ok, n}
      _other -> {:error, :invalid_prefix}
    end
  end

  defp address_bits({_, _, _, _}), do: @v4_bits
  defp address_bits(_ipv6), do: @v6_bits

  # IPv4 e IPv6 nunca se comparan entre sí: la entrada cubre a su propia
  # familia, otra dirección es un deny (no un error).
  defp match_same_family(ip, base_ip, prefix) do
    if same_family?(ip, base_ip) do
      bits = address_bits(ip)
      mask = bsl(bsl(1, prefix) - 1, bits - prefix)
      (band(to_number(ip), mask) == band(to_number(base_ip), mask)) |> to_allow_deny()
    else
      :deny
    end
  end

  # La familia la da el tamaño de la tupla: 4 = IPv4, 8 = IPv6. Familias
  # distintas (y cualquier tupla rara) nunca empatan.
  defp same_family?(ip, base) when tuple_size(ip) == tuple_size(base), do: true
  defp same_family?(_, _), do: false

  defp to_number(addr) do
    Enum.reduce(Tuple.to_list(addr), 0, fn byte, acc -> acc * 256 + byte end)
  end

  defp to_allow_deny(true), do: :allow
  defp to_allow_deny(false), do: :deny

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp boot_enabled? do
    :tokengate
    |> Application.get_env(:mcp, [])
    |> Keyword.get(:enabled_at_boot, false)
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when byte_size(token) > 0 -> {:ok, String.trim(token)}
      _other -> :missing
    end
  end

  defp ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
