defmodule TokengateWeb.SecurityWaveHardeningTest do
  @moduledoc """
  Follow-up hardening from the adversarial review of S5–S11:

    * S5 session guard also covers `:handle_params` and `:handle_async` and runs
      before the timezone/locale hooks that halt events;
    * S6 a fresh login never inherits impersonation claims from a previous session;
    * S7 only the FK `ON DELETE SET NULL` action (nested trigger, depth > 1) can
      NULL `audit_logs.user_id` — a direct SQL `UPDATE` is still rejected;
    * S8 `Accounts.delete_user/1` enforces root-admin and last-active-admin guards;
    * S9 `Provider.valid_base_url?/1` rejects `userinfo` and backslashes;
    * S10 real `api_key` is redacted even when short, before truncation;
    * S11 every `resources/*` and `prompts/*` method requires read permission, and
      `tokengate_requests__list` `cursor_id` is validated as a UUID.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Anubis.MCP.Error
  alias Anubis.Server.Frame
  alias Phoenix.LiveView.Lifecycle
  alias Tokengate.Accounts
  alias Tokengate.Accounts.User
  alias Tokengate.Auditing
  alias Tokengate.Auditing.AuditLog
  alias Tokengate.MCP
  alias Tokengate.MCP.ApiKey
  alias Tokengate.MCP.Tools.Requests.ListTool
  alias Tokengate.Providers.Provider
  alias Tokengate.Proxy.OpenAIAdapter
  alias Tokengate.Repo

  @accept "application/json, text/event-stream"
  @protocol "2025-06-18"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Tokengate.Repo, {:shared, self()})
    :ok
  end

  defp uniq, do: System.unique_integer([:positive])

  defp register(role \\ "user") do
    u = uniq()
    password = "hardening-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "hard-#{u}@example.com",
        "name" => "Harden #{u}",
        "password" => password,
        "global_role" => role
      })

    %{user: user, password: password}
  end

  defp login_conn(user, password) do
    build_conn()
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp zero_revalidate_window do
    Application.put_env(:tokengate, :session_guard_revalidate_ms, 0)
    on_exit(fn -> Application.delete_env(:tokengate, :session_guard_revalidate_ms) end)
  end

  defp view_socket(view) do
    state = :sys.get_state(view.pid)
    if match?(%Phoenix.LiveView.Socket{}, state), do: state, else: state.socket
  end

  defp revoke_in_db(user) do
    Repo.update_all(
      from(u in User, where: u.id == ^user.id),
      inc: [session_version: 1]
    )
  end

  describe "S5 session guard coverage" do
    test "live_patch / handle_params revalidates and redirects a revoked socket" do
      zero_revalidate_window()
      %{user: admin, password: password} = register("admin")
      conn = login_conn(admin, password)
      {:ok, view, _} = live(conn, ~p"/access/users")

      revoke_in_db(admin)
      socket = view_socket(view)

      assert {:halt, halted} =
               Lifecycle.handle_params(%{"page" => "2"}, "/access/users?page=2", socket)

      assert halted.redirected
    end

    test "handle_async revalidates and halts a revoked socket" do
      zero_revalidate_window()
      %{user: admin, password: password} = register("admin")
      conn = login_conn(admin, password)
      {:ok, view, _} = live(conn, ~p"/access/users")

      revoke_in_db(admin)
      socket = view_socket(view)
      assert {:halt, halted} = Lifecycle.handle_async(:any_task_key, {:ok, %{series: []}}, socket)
      assert halted.redirected
    end

    test "set-timezone and set-locale cannot write after revocation (guard runs first)" do
      zero_revalidate_window()
      %{user: admin, password: password} = register("admin")
      admin = Repo.get!(User, admin.id)
      original_tz = admin.timezone
      original_locale = admin.locale

      conn = login_conn(admin, password)
      {:ok, view, _} = live(conn, ~p"/access/users")

      revoke_in_db(admin)
      socket = view_socket(view)

      assert {:halt, tz_socket} =
               Lifecycle.handle_event(
                 "set-timezone",
                 %{"timezone" => "Pacific/Kiritimati"},
                 socket
               )

      assert tz_socket.redirected
      assert Repo.get!(User, admin.id).timezone == original_tz

      assert {:halt, locale_socket} =
               Lifecycle.handle_event("set-locale", %{"locale" => "fr"}, socket)

      assert locale_socket.redirected
      assert Repo.get!(User, admin.id).locale == original_locale
    end
  end

  describe "S6 fresh login cleans impersonation claims" do
    test "POST /login drops impersonator_id and impersonator claims from prior session" do
      %{user: admin} = register("admin")
      %{user: fresh_user, password: password} = register("user")
      now = System.system_time(:second)

      conn =
        build_conn()
        |> init_test_session(%{
          user_id: admin.id,
          session_version: admin.session_version || 0,
          session_started_at: now,
          impersonator_id: admin.id,
          impersonator_session_version: admin.session_version || 0,
          impersonator_session_started_at: now
        })
        |> post(~p"/login", %{email: fresh_user.email, password: password})

      assert redirected_to(conn) == "/dashboard"
      assert get_session(conn, :user_id) == fresh_user.id
      assert is_nil(get_session(conn, :impersonator_id))
      assert is_nil(get_session(conn, :impersonator_session_version))
      assert is_nil(get_session(conn, :impersonator_session_started_at))
    end
  end

  describe "S7 trigger only allows the FK SET NULL, never direct SQL" do
    test "direct SQL UPDATE setting user_id = NULL raises append-only" do
      %{user: user} = register()
      {:ok, log} = Auditing.audit(user, "test.direct_set_null", "user", user.id, %{})

      assert_raise Postgrex.Error, ~r/audit_logs is append-only \(op: UPDATE\)/, fn ->
        Repo.transaction(fn ->
          Repo.query!("UPDATE audit_logs SET user_id = NULL WHERE id = $1", [
            Ecto.UUID.dump!(log.id)
          ])
        end)
      end

      kept = Repo.one!(from a in AuditLog, where: a.id == ^log.id, limit: 1)
      assert kept.user_id == user.id
    end

    test "Accounts.delete_user still succeeds through the FK and preserves rows" do
      %{user: user} = register()
      {:ok, log} = Auditing.audit(user, "test.fk_set_null", "user", user.id, %{})

      assert {:ok, _deleted} = Accounts.delete_user(user)
      assert Repo.get(User, user.id) == nil

      kept = Repo.one!(from a in AuditLog, where: a.id == ^log.id, limit: 1)
      assert kept.user_id == nil
    end
  end

  describe "S8 delete_user guards in context" do
    test "refuses to delete the root admin even when called directly on the context" do
      %{user: root} = register("admin")
      previous_env = System.get_env("TOKENGATE_ADMIN_EMAIL")
      System.put_env("TOKENGATE_ADMIN_EMAIL", root.email)

      on_exit(fn ->
        if previous_env,
          do: System.put_env("TOKENGATE_ADMIN_EMAIL", previous_env),
          else: System.delete_env("TOKENGATE_ADMIN_EMAIL")
      end)

      assert {:error, changeset} = Accounts.delete_user(root)
      assert %{action: :delete} = changeset
      assert Repo.get(User, root.id) != nil
    end

    test "refuses to delete the last active admin and allows it once another exists" do
      %{user: other_admin} = register("admin")
      %{user: sole_target} = register("admin")

      # Isolate inside the test transaction so only `sole_target` is an active admin.
      Repo.update_all(
        from(u in User, where: u.global_role == "admin" and u.id != ^sole_target.id),
        set: [status: "suspended"]
      )

      assert {:error, cs} = Accounts.delete_user(sole_target)
      assert %{action: :delete} = cs
      assert Repo.get(User, sole_target.id) != nil

      # Activate another admin inside the sandbox -> now deletion of target is allowed.
      Repo.update_all(
        from(u in User, where: u.id == ^other_admin.id),
        set: [status: "active"]
      )

      assert {:ok, _} = Accounts.delete_user(Repo.get!(User, sole_target.id))
      assert Repo.get(User, sole_target.id) == nil
    end
  end

  describe "S9 / S10 URL and redaction tightening" do
    test "Provider.valid_base_url? rejects userinfo and backslashes, keeps loopback" do
      refute Provider.valid_base_url?("https://user:pass@example.com/v1")
      refute Provider.valid_base_url?("https://***@evil.com/v1")
      refute Provider.valid_base_url?("https://good.com\\@evil.com")
      assert Provider.valid_base_url?("http://127.0.0.1:11434/v1")
      assert Provider.valid_base_url?("https://api.openai.com/v1")
    end

    test "OpenAIAdapter.scrub_error_message redacts short real keys before truncating" do
      key = "tok42secr"
      clean = OpenAIAdapter.scrub_error_message("upstream echoed #{key} in body", key)
      assert clean =~ "[REDACTED]"
      refute clean =~ key

      # Key straddling the 500-char cut: redaction runs before truncation, so no
      # prefix of the secret leaks into the truncated output.
      edge = String.duplicate("x", 496) <> key <> String.duplicate("y", 100)
      out = OpenAIAdapter.scrub_error_message(edge, key)
      refute out =~ "tok42"
    end
  end

  # ---------------------------------------------------------------------------
  # S11 MCP resources/prompts prefix gating and cursor_id UUID validation
  # ---------------------------------------------------------------------------

  defp create_key(user, scopes, allowlist \\ nil) do
    attrs =
      %{"name" => "hard-mcp-#{uniq()}", "scopes" => scopes}
      |> then(fn m -> if allowlist, do: Map.put(m, "tool_allowlist", allowlist), else: m end)

    {:ok, _key, token} = MCP.create_api_key(attrs, user)
    token
  end

  defp no_read_token do
    token = "tgmc_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    Repo.insert!(%ApiKey{
      name: "hard-no-read-#{uniq()}",
      key_hash: Accounts.hash_api_key(token),
      key_prefix: ApiKey.prefix_from(token),
      scopes: ["legacy"]
    })

    token
  end

  defp rpc(conn, payload, token, session) do
    conn =
      conn
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)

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

  defp decode_rpc(conn) do
    if conn
       |> get_resp_header("content-type")
       |> List.first("")
       |> String.contains?("text/event-stream") do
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

  defp open_session(conn, token) do
    init =
      rpc(
        conn,
        %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "initialize",
          "params" => %{
            "protocolVersion" => @protocol,
            "capabilities" => %{},
            "clientInfo" => %{"name" => "hard-test", "version" => "0.0.0"}
          }
        },
        token,
        nil
      )

    assert init.status == 200
    conn |> rpc(%{"jsonrpc" => "2.0", "method" => "notifications/initialized"}, token, nil)
    get_resp_header(init, "mcp-session-id") |> List.first()
  end

  defp mcp_call(conn, token, session, id, method, params) do
    payload =
      %{"jsonrpc" => "2.0", "id" => id, "method" => method}
      |> then(fn m -> if is_nil(params), do: m, else: Map.put(m, "params", params) end)

    conn |> rpc(payload, token, session) |> decode_rpc()
  end

  describe "S11 MCP surface completeness" do
    test "resources/templates/list and resources/subscribe require read_surface_allowed?" do
      for token <- [
            no_read_token(),
            create_key(register().user, ["read"], ["tokengate_stats__period_summary"])
          ] do
        session = open_session(build_conn(), token)

        for {method, params} <- [
              {"resources/templates/list", %{}},
              {"resources/subscribe", %{"uri" => "tg://config/limits"}},
              {"resources/unsubscribe", %{"uri" => "tg://config/limits"}}
            ] do
          resp = mcp_call(build_conn(), token, session, 50, method, params)
          assert %{"error" => %{"data" => %{"code" => "MCP_TOOL_DENIED"}}} = resp
        end
      end
    end

    test "requests__list rejects non-UUID cursor_id cleanly and keeps MCP session alive" do
      user = register().user
      token = create_key(user, ["read"])
      session = open_session(build_conn(), token)

      assert {:error, %Error{} = err, _frame} =
               ListTool.execute(
                 %{"cursor_inserted_at" => "2026-12-31T00:00:00Z", "cursor_id" => "not-a-uuid"},
                 Frame.new()
               )

      assert inspect(err) =~ "cursor_id"

      bad_call =
        mcp_call(
          build_conn(),
          token,
          session,
          60,
          "tools/call",
          %{
            "name" => "tokengate_requests__list",
            "arguments" => %{
              "cursor_inserted_at" => "2026-12-31T00:00:00Z",
              "cursor_id" => "not-a-uuid"
            }
          }
        )

      refute is_nil(bad_call)

      # Session is still usable afterwards: a normal tools/list answers with tools.
      tools = mcp_call(build_conn(), token, session, 61, "tools/list", %{})
      assert is_list(get_in(tools, ["result", "tools"]))
    end
  end
end
