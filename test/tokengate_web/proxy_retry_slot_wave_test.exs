defmodule TokengateWeb.ProxyRetrySlotWaveTest do
  @moduledoc """
  P4 regression: retry pacing must not hold the client's group concurrency
  slot while sleeping, and releasing/re-acquiring it must keep the counter
  perfectly balanced (no leak that blocks the key, no double-release that
  frees somebody else's slot).
  """

  use TokengateWeb.ConnCase, async: false

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Limits.Manager, as: Limits
  alias Tokengate.ProxyUpstreamMock, as: ProviderPlug

  setup do
    :persistent_term.put({ProviderPlug, :test_pid}, self())
    :persistent_term.put({ProviderPlug, :reject_body_fields}, [])
    :persistent_term.put({ProviderPlug, :key_fail}, nil)
    port = Tokengate.TestPort.free_port()
    :persistent_term.put({__MODULE__, :port}, port)
    start_supervised!({Bandit, plug: ProviderPlug, scheme: :http, ip: :loopback, port: port})

    previous = Application.get_env(:tokengate, :proxy)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:tokengate, :proxy, previous),
        else: Application.delete_env(:tokengate, :proxy)
    end)

    :ok
  end

  defp unique, do: System.unique_integer([:positive])

  defp upstream_url, do: "http://localhost:#{:persistent_term.get({__MODULE__, :port})}"

  defp chat_body(model),
    do: %{"model" => model, "messages" => [%{"role" => "user", "content" => "hola"}]}

  defp build_fixture(opts) do
    u = unique()

    {:ok, group} =
      Accounts.create_group(%{
        name: "Group #{u}",
        default_rpm_limit: 600,
        default_concurrency_limit: Map.get(opts, :concurrency_limit, 10),
        unlimited_spend: true
      })

    {:ok, user} =
      Accounts.register_user(%{
        email: "user-#{u}@example.com",
        name: "User #{u}",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _api_key, token} = Accounts.replace_api_key(member)
    member = Repo.preload(member, :api_key)

    {:ok, provider} =
      Providers.create_provider(%{
        name: "Provider #{u}",
        base_url: upstream_url() <> "/" <> Map.get(opts, :provider_path, "keyfail-#{u}")
      })

    {:ok, credential} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-provider-#{u}"
      })

    {:ok, model} =
      Providers.create_model(%{
        name: "gpt-4o-#{u}",
        context_window: 128_000,
        model_type: "llm"
      })

    {:ok, _grant} = Providers.grant_model_to_group(group.id, model.id)

    {:ok, provider_model} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "gpt-4o-real-#{u}",
          model_type: "llm",
          use_default_api_key: false
        },
        [credential.id]
      )

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: provider_model.id,
        priority: 1,
        enabled: true
      })

    %{
      group: group,
      member: member,
      token: token,
      provider: provider,
      credential: credential,
      model: model
    }
  end

  # A second model on the SAME group member, pointing at the mock's `hang`
  # path (it sleeps 5 s before answering): with a short per-offer
  # `receive_timeout_ms` it holds the shared group concurrency slot for a
  # controlled stretch, like a slow real request would.
  defp add_hang_model(f) do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{
        name: "Hang Provider #{u}",
        base_url: upstream_url() <> "/hang"
      })

    {:ok, credential} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-hang-#{u}"
      })

    {:ok, model} =
      Providers.create_model(%{
        name: "hang-#{u}",
        context_window: 128_000,
        model_type: "llm"
      })

    {:ok, _grant} = Providers.grant_model_to_group(f.group.id, model.id)

    {:ok, provider_model} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "hang-upstream-#{u}",
          model_type: "llm",
          use_default_api_key: false,
          receive_timeout_ms: 1_200
        },
        [credential.id]
      )

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: provider_model.id,
        priority: 1,
        enabled: true
      })

    model
  end

  defp set_proxy_config(overrides) do
    previous = Application.get_env(:tokengate, :proxy, [])
    Application.put_env(:tokengate, :proxy, Keyword.merge(previous, overrides))
  end

  defp reject_api_key(status, api_key) do
    :persistent_term.put({ProviderPlug, :key_fail}, {status, api_key.api_key_encrypted})
  end

  defp post_chat(token, model) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{token}")
    |> post(~p"/v1/chat/completions", chat_body(model))
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(2)
        do_wait_until(fun, deadline)
      end
    end
  end

  test "concurrent requests with retry waits leave the group concurrency counter at zero" do
    f = build_fixture(%{concurrency_limit: 4})
    reject_api_key(500, f.credential)
    set_proxy_config(same_key_retry_waits_ms: [20, 20], key_switch_retry_wait_ms: 10)

    key_id = f.member.api_key.id

    tasks =
      for _ <- 1..3 do
        Task.async(fn -> post_chat(f.token, f.model.name) end)
      end

    responses = Enum.map(tasks, &Task.await(&1, 10_000))
    assert Enum.all?(responses, fn conn -> conn.status != 200 end)

    # Let any bookkeeping process settle before reading the gate.
    _ = :sys.get_state(Tokengate.Limits.Manager)

    # All requests finished: the counter must be exactly back at baseline 0.
    assert Limits.current_concurrency(key_id) == 0
  end

  test "a retry sleep yields the group slot; losing it to another request returns cleanly without double release" do
    f = build_fixture(%{concurrency_limit: 1})
    hang_model = add_hang_model(f)
    reject_api_key(500, f.credential)
    set_proxy_config(same_key_retry_waits_ms: [300, 300], key_switch_retry_wait_ms: 10)

    key_id = f.member.api_key.id
    task = Task.async(fn -> post_chat(f.token, f.model.name) end)

    # Wait until the request holds the single slot, then until the retry wait
    # yields it (counter back to 0 while the request is still alive).
    assert wait_until(fn -> Limits.current_concurrency(key_id) == 1 end)
    assert wait_until(fn -> Limits.current_concurrency(key_id) == 0 end)

    # Another request of the same client takes the slot while A sleeps and
    # holds it well past A's wait (its upstream hangs until receive_timeout).
    holder = Task.async(fn -> post_chat(f.token, hang_model.name) end)
    assert wait_until(fn -> Limits.current_concurrency(key_id) == 1 end)

    conn = Task.await(task, 10_000)

    # A woke up, could not re-acquire the group slot, and answered a clean 429
    # instead of calling the upstream without a slot.
    assert conn.status == 429
    assert %{"error" => %{"code" => "concurrency_exceeded"}} = json_response(conn, 429)

    # A's outer release must NOT have decremented the slot owned by the other
    # request: the counter is still exactly 1.
    assert Limits.current_concurrency(key_id) == 1

    holder_conn = Task.await(holder, 10_000)
    assert holder_conn.status in [504, 503]
    assert Limits.current_concurrency(key_id) == 0
  end
end
