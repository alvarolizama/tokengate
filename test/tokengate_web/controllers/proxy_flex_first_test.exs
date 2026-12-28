defmodule TokengateWeb.ProxyFlexFirstTest.FlexTierUpstream do
  @moduledoc false
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    {:ok, body, conn} = read_body(conn)
    payload = decode(body)
    model = payload["model"]

    if pid = :persistent_term.get({__MODULE__, :test_pid}, nil) do
      send(pid, {:tier_hit, model})
    end

    mode = :persistent_term.get({__MODULE__, :mode}, :ok)

    cond do
      status = failure_status(mode, model) ->
        json(conn, status, %{"error" => %{"message" => "invalid api key"}})

      payload["stream"] == true ->
        stream_ok(conn)

      true ->
        json(conn, 200, %{
          "id" => "chatcmpl-tier-ok",
          "object" => "chat.completion",
          "model" => model,
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "ok"},
              "finish_reason" => "stop"
            }
          ],
          "usage" => %{
            "prompt_tokens" => 10,
            "completion_tokens" => 2,
            "total_tokens" => 12,
            "cost" => 0.00001
          }
        })
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp failure_status(:flex_429, model) when is_binary(model) do
    if String.contains?(model, "flex"), do: 429
  end

  defp failure_status(:flex_500, model) when is_binary(model) do
    if String.contains?(model, "flex"), do: 500
  end

  defp failure_status(:flex_401, model) when is_binary(model) do
    if String.contains?(model, "flex"), do: 401
  end

  defp failure_status(:all_429, _model), do: 429
  defp failure_status(_mode, _model), do: nil

  defp stream_ok(conn) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    frames = [
      ~s(data: {"choices":[{"delta":{"content":"ok"}}]}\n\n),
      ~s(data: {"choices":[],"usage":{"prompt_tokens":10,"completion_tokens":2,"total_tokens":12,"cost":0.00001}}\n\n),
      "data: [DONE]\n\n"
    ]

    Enum.reduce_while(frames, conn, fn frame, conn ->
      case chunk(conn, frame) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
  end
end

defmodule TokengateWeb.ProxyFlexFirstTest do
  @moduledoc """
  End-to-end tests of the per-offer tier controls:

    * the stream's first-token timeout resolved on the offer
      (offer → provider → global), and
    * a `best_effort_tier` offer whose 429/5xx excludes only the OFFER
      (cooldown + sticky release) without touching the shared key's breaker.
  """

  use TokengateWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Logs.RequestLog
  alias Tokengate.ProxyUpstreamMock
  alias Tokengate.Routing.{CircuitBreakerManager, StickyTracker, TierCooldown}
  alias TokengateWeb.ProxyFlexFirstTest.FlexTierUpstream

  setup do
    :persistent_term.put({ProxyUpstreamMock, :test_pid}, self())
    :persistent_term.put({ProxyUpstreamMock, :reject_body_fields}, [])
    port = Tokengate.TestPort.free_port()
    :persistent_term.put({__MODULE__, :port}, port)

    start_supervised!({Bandit, plug: ProxyUpstreamMock, scheme: :http, ip: :loopback, port: port})

    tier_port = Tokengate.TestPort.free_port()
    :persistent_term.put({__MODULE__, :tier_port}, tier_port)
    :persistent_term.put({FlexTierUpstream, :test_pid}, self())
    :persistent_term.put({FlexTierUpstream, :mode}, :ok)

    start_supervised!(
      {Bandit, plug: FlexTierUpstream, scheme: :http, ip: :loopback, port: tier_port}
    )

    TierCooldown.clear_all()
    StickyTracker.clear_all()
    :ok
  end

  defp upstream_url(path) do
    "http://localhost:#{:persistent_term.get({__MODULE__, :port})}#{path}"
  end

  defp tier_url(path) do
    "http://localhost:#{:persistent_term.get({__MODULE__, :tier_port})}#{path}"
  end

  defp set_tier_mode(mode) do
    :persistent_term.put({FlexTierUpstream, :mode}, mode)
  end

  defp unique, do: System.unique_integer([:positive])

  defp authed_conn(conn, token) do
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp chat_body(model, content \\ "hola, ¿cómo vas?") do
    %{"model" => model, "messages" => [%{"role" => "user", "content" => content}]}
  end

  defp put_global_first_token_timeout(ms) do
    previous = Application.get_env(:tokengate, :first_token_timeout_ms)
    Application.put_env(:tokengate, :first_token_timeout_ms, ms)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tokengate, :first_token_timeout_ms, previous),
        else: Application.delete_env(:tokengate, :first_token_timeout_ms)
    end)
  end

  defp with_tier_cooldown_ms(ms, fun) do
    proxy = Application.get_env(:tokengate, :proxy, [])
    Application.put_env(:tokengate, :proxy, Keyword.put(proxy, :tier_cooldown_ms, ms))

    try do
      fun.()
    after
      Application.put_env(:tokengate, :proxy, proxy)
    end
  end

  defp tenant_fixture do
    u = unique()

    {:ok, group} =
      Accounts.create_group(%{
        name: "Flex Group #{u}",
        default_rpm_limit: 600,
        default_concurrency_limit: 10,
        unlimited_spend: true
      })

    {:ok, user} =
      Accounts.register_user(%{
        email: "flex-#{u}@example.com",
        name: "Flex User #{u}",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _api_key, token} = Accounts.replace_api_key(member)

    %{group: group, member: member, token: token}
  end

  defp provider_fixture(path), do: provider_fixture(path, %{})

  defp provider_fixture(path, attrs) do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(
        Enum.into(attrs, %{name: "Flex Provider #{u}", base_url: upstream_url(path)})
      )

    {:ok, key} =
      Providers.create_api_key(%{provider_id: provider.id, api_key_encrypted: "sk-flex-#{u}"})

    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    {Providers.get_provider!(provider.id), key}
  end

  defp tier_provider_fixture do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Tier Provider #{u}", base_url: tier_url("")})

    {:ok, key} =
      Providers.create_api_key(%{provider_id: provider.id, api_key_encrypted: "sk-tier-#{u}"})

    {:ok, _provider} = Providers.set_default_api_key(provider, key)
    {Providers.get_provider!(provider.id), key}
  end

  defp model_fixture(group) do
    {:ok, model} =
      Providers.create_model(%{
        name: "flex-model-#{unique()}",
        context_window: 128_000,
        model_type: "llm"
      })

    {:ok, _grant} = Providers.grant_model_to_group(group.id, model.id)
    model
  end

  defp mount_offer(model, provider, attrs) do
    priority = Map.get(attrs, :priority, 1)

    offer_attrs =
      attrs
      |> Map.drop([:priority])
      |> Enum.into(%{
        provider_id: provider.id,
        upstream_model: "upstream-#{unique()}",
        model_type: "llm",
        use_default_api_key: true
      })

    {:ok, offer} = Providers.create_provider_model(offer_attrs)

    {:ok, route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: offer.id,
        priority: priority,
        enabled: true
      })

    {offer, route}
  end

  describe "per-offer first token timeout" do
    test "an offer with a longer first_token_timeout_ms survives what the global cuts", %{
      conn: conn
    } do
      put_global_first_token_timeout(50)
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, _key} = provider_fixture("/slowstream")
      mount_offer(model, provider, %{first_token_timeout_ms: 2_000})

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", Map.put(chat_body(model.name), "stream", true))

      assert conn.state == :chunked
      body = response(conn, 200)
      assert body =~ "qué"
      assert body =~ " onda"
    end

    test "an offer with a shorter first_token_timeout_ms is cut at its own value", %{
      conn: conn
    } do
      put_global_first_token_timeout(5_000)
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, _key} = provider_fixture("/slowstream")
      mount_offer(model, provider, %{first_token_timeout_ms: 50})

      started = System.monotonic_time(:millisecond)

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", Map.put(chat_body(model.name), "stream", true))

      elapsed = System.monotonic_time(:millisecond) - started

      # The offer's 50ms cut beats the 5s global: the slow stream (300ms) never
      # completes and the failure returns long before the global budget expires.
      assert %{"error" => %{"type" => "service_unavailable"}} = json_response(conn, 503)
      assert elapsed < 1_500
    end
  end

  describe "best-effort tier failure" do
    test "a 429 from a best-effort offer excludes only that offer and the standard serves with the same key",
         %{conn: conn} do
      %{group: group, member: member, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, key} = tier_provider_fixture()

      mount_offer(model, provider, %{
        priority: 0,
        best_effort_tier: true,
        upstream_model: "flex-upstream"
      })

      mount_offer(model, provider, %{priority: 1, upstream_model: "standard-upstream"})

      # A streak one failure away from the threshold: if the flex 429 counted,
      # the shared key's breaker would open and the standard offer would die too.
      CircuitBreakerManager.record_failure(key.id, :server_error)
      CircuitBreakerManager.record_failure(key.id, :server_error)
      assert %{failures: 2, state: :closed} = CircuitBreakerManager.details(key.id)

      set_tier_mode(:flex_429)

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model.name))

      assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn, 200)

      assert_received {:tier_hit, "flex-upstream"}
      assert_received {:tier_hit, "standard-upstream"}

      assert Providers.get_api_key!(key.id).status == "active"
      # The standard route served with the same key and the breaker stayed closed
      # (a counted 429 would have opened it at the seeded 2 failures).
      assert %{state: :closed} = CircuitBreakerManager.details(key.id)

      Tokengate.Logs.WriteBuffer.flush_now()
      logs = Repo.all(from l in RequestLog, where: l.group_member_id == ^member.id)
      assert Enum.any?(logs, &(&1.error_reason == "tier_unavailable"))
    end

    test "a 500 from a best-effort offer is also absorbed by the offer, not the key", %{
      conn: conn
    } do
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, key} = tier_provider_fixture()

      mount_offer(model, provider, %{
        priority: 0,
        best_effort_tier: true,
        upstream_model: "flex-upstream"
      })

      mount_offer(model, provider, %{priority: 1, upstream_model: "standard-upstream"})

      set_tier_mode(:flex_500)

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model.name))

      assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn, 200)

      assert_received {:tier_hit, "flex-upstream"}
      assert_received {:tier_hit, "standard-upstream"}

      assert Providers.get_api_key!(key.id).status == "active"
      assert %{failures: 0, state: :closed} = CircuitBreakerManager.details(key.id)
    end

    test "the failed best-effort offer stays in cooldown and is skipped until it expires", %{
      conn: conn
    } do
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, _key} = tier_provider_fixture()
      affinity = Accounts.hash_api_key(token)

      {flex_offer, _flex_route} =
        mount_offer(model, provider, %{
          priority: 0,
          best_effort_tier: true,
          upstream_model: "flex-upstream"
        })

      {_std_offer, std_route} =
        mount_offer(model, provider, %{priority: 1, upstream_model: "standard-upstream"})

      set_tier_mode(:flex_429)

      with_tier_cooldown_ms(60_000, fn ->
        # 1) flex fails → standard serves and the sticky pin moves to standard.
        conn1 =
          conn
          |> authed_conn(token)
          |> post(~p"/v1/chat/completions", chat_body(model.name, "turno 1 #{unique()}"))

        assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn1, 200)

        assert_received {:tier_hit, "flex-upstream"}
        assert_received {:tier_hit, "standard-upstream"}

        assert TierCooldown.active?(flex_offer.id)
        assert StickyTracker.get(affinity, model.id) == std_route.id

        # 2) flex is healthy again but still cooling down: not even tried.
        set_tier_mode(:ok)
        StickyTracker.clear(affinity, model.id)

        conn2 =
          conn
          |> authed_conn(token)
          |> post(~p"/v1/chat/completions", chat_body(model.name, "turno 2 #{unique()}"))

        assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn2, 200)

        refute_received {:tier_hit, "flex-upstream"}
        assert_received {:tier_hit, "standard-upstream"}

        # 3) cooldown over, fresh affinity: flex is a candidate again.
        TierCooldown.clear(flex_offer.id)
        StickyTracker.clear(affinity, model.id)

        conn3 =
          conn
          |> authed_conn(token)
          |> post(~p"/v1/chat/completions", chat_body(model.name, "turno 3 #{unique()}"))

        assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn3, 200)

        assert_received {:tier_hit, "flex-upstream"}
        assert TierCooldown.active?(flex_offer.id) == false
      end)
    end

    test "the cooldown window expires on its own", %{} do
      TierCooldown.arm("offer-cooldown-expiry", 20)
      assert TierCooldown.active?("offer-cooldown-expiry")
      Process.sleep(40)
      refute TierCooldown.active?("offer-cooldown-expiry")
    end

    test "a 401 from a best-effort offer cools the offer down and leaves the key alone", %{
      conn: conn
    } do
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, key} = tier_provider_fixture()
      key_id = key.id

      {flex_offer, _route} =
        mount_offer(model, provider, %{
          priority: 0,
          best_effort_tier: true,
          upstream_model: "flex-upstream"
        })

      mount_offer(model, provider, %{priority: 1, upstream_model: "standard-upstream"})

      Phoenix.PubSub.subscribe(Tokengate.PubSub, "alerts")
      set_tier_mode(:flex_401)

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model.name))

      # El 401 es del TIER: la oferta flex se enfria…
      assert TierCooldown.active?(flex_offer.id)

      # …y la key que ese tier comparte con el lane Standard no paga por él: ni
      # se desactiva ni la quema el breaker. ESTE request se queda sin
      # candidatos (la cascada excluye la key que falló)…
      assert conn.status == 503
      refute_receive {:credential_error, ^key_id, _reason}, 200
      assert Providers.get_api_key!(key_id).status == "active"

      # …y el siguiente, con la oferta flex en cooldown, lo sirve el lane
      # Standard con esa misma key: el proveedor nunca quedó bloqueado.
      conn2 =
        Phoenix.ConnTest.build_conn()
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model.name))

      assert %{"choices" => [%{"message" => %{"content" => "ok"}}]} = json_response(conn2, 200)
    end

    test "an offer without best_effort_tier keeps counting its 429s toward the breaker", %{
      conn: conn
    } do
      %{group: group, token: token} = tenant_fixture()
      model = model_fixture(group)
      {provider, key} = tier_provider_fixture()

      {offer, _route} =
        mount_offer(model, provider, %{priority: 1, upstream_model: "standard-upstream"})

      set_tier_mode(:all_429)

      conn =
        conn
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model.name))

      assert conn.status in [429, 503]
      assert %{state: :open} = CircuitBreakerManager.details(key.id)
      assert Providers.get_api_key!(key.id).status == "active"
      refute TierCooldown.active?(offer.id)
    end
  end
end
