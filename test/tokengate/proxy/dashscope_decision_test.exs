defmodule Tokengate.Proxy.DashScopeDecisionTest do
  @moduledoc """
  End-to-end HTTP tests of DashScope `decision-model` routing through `Decisions`:
  catalog System One shape, `/systemone` resolution on the provider base_url,
  absolute URL override in `path_overrides`, System One client passthrough and
  the actionable 404 message for non-workspace (legacy) DashScope domains.
  """
  use Tokengate.DataCase, async: true

  import Plug.Conn

  alias Tokengate.Proxy.Decisions

  test "OpenAI Decisions request to alibaba posts System One to /systemone and translates back" do
    port =
      start_mock(fn path, body ->
        assert path == "/compatible-mode/v1/systemone"
        assert body["model"] == "decision-model"
        assert body["state"] == "Ticket says the server is on fire"
        assert get_in(body, ["questions", "escalate", "type"]) == "noul"

        %{
          status: 200,
          json: %{
            "answers" => %{"escalate" => %{"type" => "noul", "noul" => 0.97}},
            "usage" => %{"input_tokens" => 21, "output_tokens" => 0}
          }
        }
      end)

    provider = %{
      key: "alibaba",
      dialect: "dashscope",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      path_overrides: %{}
    }

    credential = %{api_key_encrypted: "sk-dashscope-mock"}

    payload = %{
      "model" => "decision-model",
      "input" => "Ticket says the server is on fire",
      "questions" => [
        %{"type" => "predicate", "name" => "escalate", "instructions" => "Escalate now?"}
      ]
    }

    assert {:ok, out, _lat, _hdrs} = Decisions.post(provider, credential, payload, [])

    assert [%{"type" => "predicate", "name" => "escalate", "probability" => 0.97}] =
             out["answers"]

    assert out["usage"]["input_tokens"] == 21
  end

  test "absolute URL override in path_overrides['decisions'] routes to that exact workspace URL" do
    port =
      start_mock(fn path, body ->
        assert path == "/ws-systemone"
        assert body["model"] == "decision-model"

        %{
          status: 200,
          json: %{"answers" => %{"q0" => %{"noul" => 0.5}}, "usage" => %{"input_tokens" => 5}}
        }
      end)

    provider = %{
      key: "alibaba",
      dialect: "dashscope",
      base_url: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
      path_overrides: %{"decisions" => "http://127.0.0.1:#{port}/ws-systemone"}
    }

    payload = %{
      "model" => "decision-model",
      "input" => "ping",
      "questions" => [%{"type" => "predicate", "instructions" => "ok?"}]
    }

    assert {:ok, out, _lat, _hdrs} = Decisions.post(provider, credential(), payload, [])
    assert [%{"probability" => 0.5}] = out["answers"]
  end

  test "client speaking System One directly passes through to the provider /systemone" do
    port =
      start_mock(fn path, body ->
        assert path == "/compatible-mode/v1/systemone"
        assert get_in(body, ["questions", "signed", "type"]) == "noul"

        %{
          status: 200,
          json: %{
            "answers" => %{"signed" => %{"noul" => 0.88}},
            "usage" => %{"input_tokens" => 4}
          }
        }
      end)

    provider = %{
      key: "alibaba",
      dialect: "dashscope",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      path_overrides: %{}
    }

    payload = %{
      "model" => "decision-model",
      "state" => "User agreed to the terms",
      "questions" => %{"signed" => %{"type" => "noul", "instructions" => "Did they agree?"}}
    }

    assert {:ok, out, _lat, _hdrs} =
             Decisions.post(:systemone, provider, credential(), payload, [])

    assert get_in(out, ["answers", "signed", "noul"]) == 0.88
  end

  test "legacy DashScope base_url receiving HTTP 404 on /systemone gets actionable workspace hint" do
    port =
      start_mock(fn path, _body ->
        assert path == "/compatible-mode/v1/systemone"
        %{status: 404, json: %{}}
      end)

    provider = %{
      key: "alibaba",
      dialect: "dashscope",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      path_overrides: %{}
    }

    payload = %{
      "model" => "decision-model",
      "input" => "ping",
      "questions" => [%{"type" => "predicate", "name" => "ok", "instructions" => "ok?"}]
    }

    assert {:error, _reason, 404, msg} = Decisions.post(provider, credential(), payload, [])
    assert is_binary(msg)
    assert msg =~ "maas.aliyuncs.com"
    assert msg =~ "/systemone"
    assert msg =~ "Decisions"
  end

  defp credential, do: %{api_key_encrypted: "sk-dashscope-mock"}

  defp start_mock(handler) do
    port = Tokengate.TestPort.free_port()

    plug = fn conn, _opts ->
      {:ok, raw, conn} = read_body(conn)
      body = Jason.decode!(raw)
      resp = handler.(conn.request_path, body)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(resp.status, Jason.encode!(resp.json))
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})
    port
  end
end
