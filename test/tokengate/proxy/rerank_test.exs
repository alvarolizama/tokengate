defmodule Tokengate.Proxy.RerankTest do
  @moduledoc """
  Unit and HTTP-mock tests of `Tokengate.Proxy.Rerank`: canonical input gate,
  upstream wire selection per provider (`:results`, `:fireworks`, `:dashscope`),
  and normalization of `results[]` / `data[]` responses into the public
  canonical shape.
  """
  use ExUnit.Case, async: true

  import Plug.Conn

  alias Tokengate.Proxy.{RawResponse, Rerank}

  defp payload(overrides \\ %{}) do
    Map.merge(
      %{
        "model" => "qwen3-reranker-8b",
        "query" => "what is the capital of France?",
        "documents" => ["Paris is the capital of France.", "Berlin is in Germany."]
      },
      overrides
    )
  end

  describe "validate/1 — the canonical input" do
    test "accepts strings, objects with text, and an optional top_n" do
      assert Rerank.validate(payload()) == :ok

      assert Rerank.validate(
               payload(%{
                 "documents" => [
                   "a plain string",
                   %{"text" => "an object document", "metadata" => %{"id" => 7}}
                 ],
                 "top_n" => 2
               })
             ) == :ok

      assert Rerank.validate(payload(%{"top_n" => 3.0})) == :ok
    end

    test "query is required and must be non-blank text" do
      assert {:error, message} = Rerank.validate(payload(%{"query" => nil}))
      assert message =~ "query is required"

      assert {:error, _} = Rerank.validate(payload(%{"query" => "   "}))
      assert {:error, _} = Rerank.validate(payload(%{"query" => 42}))
    end

    test "documents must be a non-empty array of non-blank text" do
      assert {:error, message} = Rerank.validate(payload(%{"documents" => nil}))
      assert message =~ "documents is required"

      assert {:error, _} = Rerank.validate(payload(%{"documents" => []}))
      assert {:error, _} = Rerank.validate(payload(%{"documents" => "one string"}))

      assert {:error, message} = Rerank.validate(payload(%{"documents" => ["ok", 42]}))
      assert message =~ "documents[1]"

      assert {:error, message} = Rerank.validate(payload(%{"documents" => [%{"body" => "x"}]}))
      assert message =~ "documents[0]"

      assert {:error, _} = Rerank.validate(payload(%{"documents" => [""]}))
    end

    test "top_n must be a positive integer (whole float allowed) when present" do
      assert {:error, message} = Rerank.validate(payload(%{"top_n" => 0}))
      assert message =~ "top_n must be a positive integer"

      assert {:error, _} = Rerank.validate(payload(%{"top_n" => 2.5}))
      assert {:error, _} = Rerank.validate(payload(%{"top_n" => "5"}))
      assert {:error, _} = Rerank.validate(payload(%{"top_n" => -1}))
    end

    test "a non-object body is a caller error, not a crash" do
      assert {:error, message} = Rerank.validate(["not", "a", "map"])
      assert message =~ "JSON object"
    end
  end

  describe "document_texts/1" do
    test "extracts plain and object texts in order, ignoring invalid items" do
      assert Rerank.document_texts(["a", %{"text" => "b"}, %{"x" => 1}, nil]) == ["a", "b"]
      assert Rerank.document_texts(nil) == []
    end
  end

  describe "normalize/1 — upstream responses into canonical results[]" do
    test "absorbs Fireworks data[] + usage" do
      answer = %{
        "object" => "list",
        "data" => [
          %{"index" => 1, "relevance_score" => 0.98, "document" => "Berlin"},
          %{"index" => 0, "relevance_score" => 0.12, "document" => "Paris"}
        ],
        "usage" => %{"prompt_tokens" => 41, "total_tokens" => 41}
      }

      assert {:ok, out} = Rerank.normalize(answer)

      assert out["results"] == [
               %{"index" => 1, "relevance_score" => 0.98},
               %{"index" => 0, "relevance_score" => 0.12}
             ]

      assert out["usage"]["prompt_tokens"] == 41
      assert out["usage"]["completion_tokens"] == 0
    end

    test "absorbs results[] envelope and DashScope-style usage.total_tokens" do
      answer = %{
        "object" => "list",
        "results" => [%{"index" => 0, "relevance_score" => 0.84, "document" => %{"text" => "x"}}],
        "usage" => %{"total_tokens" => 66}
      }

      assert {:ok, out} = Rerank.normalize(answer)
      assert out["results"] == [%{"index" => 0, "relevance_score" => 0.84}]
      assert out["usage"]["prompt_tokens"] == 66
    end

    test "absorbs Helmcode meta.billed_units" do
      answer = %{
        "results" => [%{"index" => 0, "relevance_score" => 0.5}],
        "meta" => %{"billed_units" => %{"input_tokens" => 25}}
      }

      assert {:ok, out} = Rerank.normalize(answer)
      assert out["usage"]["prompt_tokens"] == 25
    end

    test "absorbs numeric meta.billed_units" do
      answer = %{
        "results" => [%{"index" => 0, "relevance_score" => 0.5}],
        "meta" => %{"billed_units" => 17}
      }

      assert {:ok, out} = Rerank.normalize(answer)
      assert out["usage"]["prompt_tokens"] == 17
    end

    test "keeps reported cost wherever upstream placed it and tolerates empty lists" do
      assert {:ok, out} = Rerank.normalize(%{"results" => [], "cost" => 0.001})
      assert out == %{"results" => [], "cost" => 0.001}

      assert {:error, _} = Rerank.normalize(%{"no_results" => []})
      assert {:error, _} = Rerank.normalize(%RawResponse{body: "html", content_type: "text/html"})
    end
  end

  describe "shape/1 — Catalog.rerank_shape/1" do
    test "maps all five builtin providers and defaults custom hosts to :results" do
      assert Rerank.shape(%{key: "fireworks-ai"}) == :fireworks
      assert Rerank.shape(%{"key" => "alibaba"}) == :dashscope
      assert Rerank.shape(%{key: "alibaba-cn"}) == :dashscope

      for key <- ["openrouter", "nan", "helmcode"] do
        assert Rerank.shape(%{key: key}) == :results
      end

      assert Rerank.shape(%{key: nil, base_url: "http://127.0.0.1:8000/v1"}) == :results
      assert Rerank.shape(nil) == :results
    end
  end

  describe "post/4 HTTP wires against local mock upstream" do
    test "OpenRouter / NaN / Helmcode post canonical body to {base_url}/rerank" do
      for key <- ["openrouter", "nan", "helmcode"] do
        test_pid = self()
        port = Tokengate.TestPort.free_port()

        plug = fn conn, _opts ->
          {:ok, raw, conn} = read_body(conn)
          body = Jason.decode!(raw)
          send(test_pid, {:rerank_call, key, conn.request_path, body})

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{"results" => [%{"index" => 0, "relevance_score" => 0.9}]})
          )
        end

        start_supervised!(
          {Bandit, plug: plug, scheme: :http, ip: :loopback, port: port},
          id: {:mock, key}
        )

        provider = %{
          key: key,
          base_url: "http://127.0.0.1:#{port}/v1",
          path_overrides: %{}
        }

        assert {:ok, out, _lat, _hdrs} =
                 Rerank.post(
                   provider,
                   %{api_key_encrypted: "sk-upstream"},
                   %{
                     "model" => "rerank",
                     "query" => "q",
                     "documents" => [
                       %{"text" => "doc a", "metadata" => %{"secret" => 1}},
                       "doc b"
                     ],
                     "top_n" => 1.0
                   },
                   []
                 )

        assert_receive {:rerank_call, ^key, path, sent_body}
        assert path == "/v1/rerank"
        assert sent_body["model"] == "rerank"
        assert sent_body["query"] == "q"
        assert sent_body["documents"] == ["doc a", "doc b"]
        assert sent_body["top_n"] == 1
        refute Map.has_key?(sent_body, "return_documents")
        assert out["results"] == [%{"index" => 0, "relevance_score" => 0.9}]
      end
    end

    test "Fireworks sends return_documents: false and normalizes data[] + usage" do
      test_pid = self()
      port = Tokengate.TestPort.free_port()

      plug = fn conn, _opts ->
        {:ok, raw, conn} = read_body(conn)
        body = Jason.decode!(raw)
        send(test_pid, {:fw_body, body, conn.request_path})

        resp = %{
          "object" => "list",
          "data" => [%{"index" => 1, "relevance_score" => 0.88, "document" => "b"}],
          "usage" => %{"prompt_tokens" => 12, "total_tokens" => 12}
        }

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(resp))
      end

      start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})

      provider = %{
        key: "fireworks-ai",
        base_url: "http://127.0.0.1:#{port}/inference/v1",
        path_overrides: %{}
      }

      assert {:ok, out, _lat, _hdrs} =
               Rerank.post(provider, %{api_key_encrypted: "sk-fw"}, payload(%{"top_n" => 1}), [])

      assert_receive {:fw_body, sent, "/inference/v1/rerank"}
      assert sent["return_documents"] == false
      assert sent["top_n"] == 1
      assert out["results"] == [%{"index" => 1, "relevance_score" => 0.88}]
      assert out["usage"]["prompt_tokens"] == 12
    end

    test "Alibaba DashScope posts flat body to origin + /compatible-api/v1/reranks (not /compatible-mode)" do
      for key <- ["alibaba", "alibaba-cn"] do
        test_pid = self()
        port = Tokengate.TestPort.free_port()

        plug = fn conn, _opts ->
          {:ok, raw, conn} = read_body(conn)
          body = Jason.decode!(raw)
          send(test_pid, {:ds_call, key, conn.request_path, body})

          resp = %{
            "object" => "list",
            "results" => [%{"index" => 0, "relevance_score" => 0.93}],
            "usage" => %{"total_tokens" => 66}
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(resp))
        end

        start_supervised!(
          {Bandit, plug: plug, scheme: :http, ip: :loopback, port: port},
          id: {:ds_mock, key}
        )

        provider = %{
          key: key,
          base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
          path_overrides: %{}
        }

        assert {:ok, out, _lat, _hdrs} =
                 Rerank.post(
                   provider,
                   %{api_key_encrypted: "sk-ds"},
                   payload(%{"top_n" => 1}),
                   []
                 )

        assert_receive {:ds_call, ^key, "/compatible-api/v1/reranks", sent}
        assert sent["query"] == "what is the capital of France?"
        assert sent["top_n"] == 1
        assert sent["return_documents"] == false
        assert out["results"] == [%{"index" => 0, "relevance_score" => 0.93}]
        assert out["usage"]["prompt_tokens"] == 66
      end
    end

    test "Alibaba DashScope honors operator path_overrides[rerank] (relative and absolute)" do
      test_pid = self()
      port = Tokengate.TestPort.free_port()

      plug = fn conn, _opts ->
        {:ok, _raw, conn} = read_body(conn)
        send(test_pid, {:ds_override_path, conn.request_path})

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{"results" => []}))
      end

      start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})

      rel_provider = %{
        key: "alibaba",
        base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
        path_overrides: %{"rerank" => "/custom-rerank"}
      }

      abs_provider = %{
        key: "alibaba",
        base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
        path_overrides: %{"rerank" => "http://127.0.0.1:#{port}/abs/reranks"}
      }

      assert {:ok, _out, _lat, _hdrs} =
               Rerank.post(rel_provider, %{api_key_encrypted: "sk"}, payload(), [])

      assert_receive {:ds_override_path, "/custom-rerank"}, 1_000

      assert {:ok, _out, _lat, _hdrs} =
               Rerank.post(abs_provider, %{api_key_encrypted: "sk"}, payload(), [])

      assert_receive {:ds_override_path, "/abs/reranks"}, 1_000
    end

    test "ProviderPaths reports Alibaba's catalog rerank path as effective path" do
      assert Tokengate.Providers.ProviderPaths.resolve(%{key: "alibaba"}, :rerank) ==
               "/compatible-api/v1/reranks"
    end
  end
end
