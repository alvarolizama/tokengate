defmodule TokengateWeb.ProxyRerankTest do
  @moduledoc """
  End-to-end HTTP tests of the gateway's public `POST /v1/rerank` endpoint:
  proxy API key authentication, group grants, model_type routing enforcement
  (`rerank` only), upstream request wire, canonical `results[]` response (no
  internal cost leakage), billing on input-only token lanes (`per_1m_tokens`),
  reported upstream cost, `per_request` lanes, `:lane_not_servable` fallback
  and pre-routing input validation.
  """
  use TokengateWeb.ConnCase, async: false

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Providers.{Provider, ProviderModel}

  setup do
    port = start_capture_upstream()
    %{port: port}
  end

  test "POST /v1/rerank serves canonical results[] and bills input-only per_1m_tokens lanes (> $0)",
       %{conn: conn, port: port} do
    fx = fixture(%{model_type: "rerank", port: port, upstream_model: "qwen3-rerank"})

    # Fixture only sets input_cost_per_million — changeset must default output to 0
    # so token_pricing bills input tokens (previously nil -> $0 :unpriced).
    reloaded_pm = Repo.get!(ProviderModel, fx.pm.id)
    assert Decimal.eq?(reloaded_pm.output_cost_per_million, Decimal.new(0))
    assert ProviderModel.pricing_state(reloaded_pm) == :paid

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{
        "model" => fx.model.name,
        "query" => "capital of France",
        "documents" => ["Berlin is in Germany.", "Paris is the capital of France."],
        "top_n" => 2
      })

    body = json_response(conn, 200)
    assert %{"results" => results, "usage" => %{"prompt_tokens" => 42}} = body

    assert [
             %{"index" => 1, "relevance_score" => 0.92},
             %{"index" => 0, "relevance_score" => 0.31}
           ] = results

    # Canonical contract: vendor extras and internal cost never reach the caller.
    refute Map.has_key?(body, "cost")
    refute Map.has_key?(body["usage"], "cost")
    refute Enum.any?(results, &Map.has_key?(&1, "document"))

    assert_receive {:rerank_upstream_call, upstream_path, upstream_body}, 2_000
    assert upstream_path == "/v1/rerank"
    assert upstream_body["model"] == "qwen3-rerank"
    assert upstream_body["query"] == "capital of France"

    assert upstream_body["documents"] == [
             "Berlin is in Germany.",
             "Paris is the capital of France."
           ]

    assert [cost_header | _] = get_resp_header(conn, "x-tokengate-cost")
    assert {cost_val, _} = Float.parse(cost_header)
    # 42 tokens * $0.07 / 1M = $0.00000294 (strictly > 0, not free).
    assert cost_val > 0.0
  end

  test "upstream-reported usage.cost wins over manual price and is not leaked in client JSON",
       %{conn: conn, port: port} do
    fx = fixture(%{model_type: "rerank", port: port})

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{
        "model" => fx.model.name,
        "query" => "with-cost-report",
        "documents" => ["d1", "d2"]
      })

    body = json_response(conn, 200)
    assert %{"results" => _} = body
    refute Map.has_key?(body, "cost")
    refute Map.has_key?(body["usage"], "cost")

    assert [cost_header | _] = get_resp_header(conn, "x-tokengate-cost")
    assert {cost_val, _} = Float.parse(cost_header)
    # Upstream reported cost 0.00045 beats the manual input price (way smaller).
    assert_in_delta cost_val, 0.00045, 1.0e-12
  end

  test "a cache hit of an identical rerank request serves the scrubbed body (no cost leak on hit)",
       %{port: port} do
    fx = fixture(%{model_type: "rerank", port: port})

    body = %{
      "model" => fx.model.name,
      "query" => "with-cost-report cached probe",
      "documents" => ["doc a", "doc b"]
    }

    first =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", body)

    first_json = json_response(first, 200)
    refute Map.has_key?(first_json, "cost")
    refute Map.has_key?(first_json["usage"], "cost")
    # ResponseCache.store/2 is an async GenServer.cast: sync with it so the
    # second request deterministically observes the stored entry.
    _ = :sys.get_state(Tokengate.Proxy.ResponseCache)

    second =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", body)

    second_json = json_response(second, 200)
    assert get_resp_header(second, "x-tokengate-cache") == ["hit"]
    refute Map.has_key?(second_json, "cost")
    refute Map.has_key?(second_json["usage"], "cost")
    assert second_json["results"] == first_json["results"]
  end

  test "per_request rerank lane bills unit_cost per request", %{conn: conn, port: port} do
    fx =
      fixture(%{
        model_type: "rerank",
        port: port,
        pricing: %{
          pricing_unit: "per_request",
          unit_cost: Decimal.new("0.002"),
          input_cost_per_million: nil
        }
      })

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{
        "model" => fx.model.name,
        "query" => "q",
        "documents" => ["a", "b"]
      })

    assert %{"results" => _} = json_response(conn, 200)
    assert [cost_header | _] = get_resp_header(conn, "x-tokengate-cost")
    assert Decimal.eq?(Decimal.new(cost_header), Decimal.new("0.002"))
  end

  test "lane with blank upstream_model fails :lane_not_servable (503) without retrying the same lane",
       %{conn: conn, port: port} do
    fx = fixture(%{model_type: "rerank", port: port})

    fx.pm
    |> Ecto.Changeset.change(upstream_model: "")
    |> Repo.update!()

    # Touch DB to bump cache invalidation before first route resolution.
    _ = Providers.get_provider!(fx.provider.id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{
        "model" => fx.model.name,
        "query" => "q",
        "documents" => ["a", "b"]
      })

    status = conn.status
    err = if status == 200, do: %{}, else: json_response(conn, status)["error"] || %{}
    assert status == 503
    assert err["code"] == "service_unavailable"
  end

  test "POST /v1/rerank rejects non-rerank models with model_type_mismatch", %{
    conn: conn,
    port: port
  } do
    fx = fixture(%{model_type: "llm", port: port})

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{
        "model" => fx.model.name,
        "query" => "q",
        "documents" => ["d1"]
      })

    assert %{"error" => error} = json_response(conn, 400)
    assert error["code"] == "model_type_mismatch"
  end

  test "POST /v1/rerank validates query/documents before touching upstream", %{
    conn: conn,
    port: port
  } do
    fx = fixture(%{model_type: "rerank", port: port})

    conn_empty_docs =
      conn
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{"model" => fx.model.name, "query" => "q", "documents" => []})

    assert %{"error" => _} = json_response(conn_empty_docs, 400)

    conn_no_query =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> fx.token)
      |> post(~p"/v1/rerank", %{"model" => fx.model.name, "documents" => ["doc"]})

    assert %{"error" => _} = json_response(conn_no_query, 400)
    refute_receive {:rerank_upstream_call, _, _}, 100
  end

  test "POST /v1/rerank reaches the /compatible-api/v1/reranks DashScope wire for a builtin alibaba provider",
       %{conn: conn, port: port} do
    existing = Repo.get_by(Provider, key: "alibaba")
    provider = ensure_local_alibaba(existing, port)

    credential =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-ds-test-#{System.unique_integer([:positive])}",
        name: "DS key",
        status: "active"
      })
      |> elem(1)

    u = System.unique_integer([:positive])

    group_attrs = %{
      name: "DS Rerank Group #{u}",
      default_rpm_limit: 600,
      default_concurrency_limit: 10,
      unlimited_spend: true
    }

    {:ok, group} = Accounts.create_group(group_attrs)

    {:ok, user} =
      Accounts.register_user(%{
        email: "ds-rerank-#{u}@example.com",
        name: "DS",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _api_key, token} = Accounts.replace_api_key(member)

    {:ok, model} = Providers.create_model(%{name: "ds-rerank-model-#{u}", model_type: "rerank"})
    {:ok, _grant} = Providers.grant_model_to_group(group.id, model.id)

    {:ok, pm} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "qwen3-rerank",
          model_type: "rerank",
          use_default_api_key: false,
          enabled: true,
          input_cost_per_million: 0.05
        },
        [credential.id]
      )

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: pm.id,
        priority: 1,
        enabled: true
      })

    conn =
      conn
      |> put_req_header("authorization", "Bearer " <> token)
      |> post(~p"/v1/rerank", %{
        "model" => model.name,
        "query" => "rerank query",
        "documents" => ["doc a", "doc b"]
      })

    assert %{"results" => _} = json_response(conn, 200)
    assert_receive {:rerank_raw_path, "/compatible-api/v1/reranks"}, 2_000
    assert [cost_header | _] = get_resp_header(conn, "x-tokengate-cost")
    assert {cost_val, _} = Float.parse(cost_header)
    assert cost_val > 0.0
  end

  defp ensure_local_alibaba(nil, port) do
    {:ok, p} =
      Providers.create_provider(%{
        name: "Alibaba DS local #{port}",
        key: "alibaba",
        dialect: "dashscope",
        base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
        capabilities: ~w(llm rerank)
      })

    p
  end

  defp ensure_local_alibaba(%Provider{} = existing, port) do
    existing
    |> Ecto.Changeset.change(
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      dialect: "dashscope"
    )
    |> Repo.update!()
  end

  defp start_capture_upstream do
    test_pid = self()
    port = Tokengate.TestPort.free_port()

    plug = fn conn, _opts ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      send(test_pid, {:rerank_raw_path, conn.request_path})

      if conn.request_path == "/v1/rerank" do
        send(test_pid, {:rerank_upstream_call, conn.request_path, body})
      end

      usage =
        if is_binary(body["query"]) and String.contains?(body["query"], "with-cost-report") do
          %{"prompt_tokens" => 10, "total_tokens" => 10, "cost" => 0.00045}
        else
          %{"total_tokens" => 42}
        end

      resp = %{
        "object" => "list",
        "results" => [
          %{"index" => 1, "relevance_score" => 0.92, "document" => "extra"},
          %{"index" => 0, "relevance_score" => 0.31, "document" => "extra0"}
        ],
        "usage" => usage
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp))
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})
    port
  end

  defp fixture(opts) do
    u = System.unique_integer([:positive])

    {:ok, group} =
      Accounts.create_group(%{
        name: "Group #{u}",
        default_rpm_limit: 600,
        default_concurrency_limit: 10,
        unlimited_spend: true
      })

    {:ok, user} =
      Accounts.register_user(%{
        email: "rerank-user-#{u}@example.com",
        name: "User #{u}",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _api_key, token} = Accounts.replace_api_key(member)

    {:ok, provider} =
      Providers.create_provider(%{
        name: "Rerank Provider #{u}",
        base_url: "http://127.0.0.1:#{opts.port}/v1"
      })

    {:ok, credential} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-provider-#{u}"
      })

    model_attrs = %{name: "rerank-model-#{u}", model_type: opts[:model_type] || "rerank"}

    model_attrs =
      if model_attrs.model_type in Tokengate.Providers.Model.context_window_types() do
        Map.put(model_attrs, :context_window, 32_768)
      else
        model_attrs
      end

    {:ok, model} = Providers.create_model(model_attrs)

    {:ok, _grant} = Providers.grant_model_to_group(group.id, model.id)

    pricing = Map.get(opts, :pricing, %{input_cost_per_million: 0.07})

    pm_attrs =
      Map.merge(
        %{
          provider_id: provider.id,
          upstream_model: opts[:upstream_model] || "qwen3-reranker-8b",
          model_type: model.model_type,
          use_default_api_key: false,
          enabled: true
        },
        pricing
      )

    {:ok, provider_model} = Providers.create_provider_model(pm_attrs, [credential.id])

    {:ok, _route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: provider_model.id,
        priority: 1,
        enabled: true
      })

    %{token: token, model: model, provider: provider, pm: provider_model}
  end
end
