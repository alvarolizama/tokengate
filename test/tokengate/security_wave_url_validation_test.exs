defmodule Tokengate.SecurityWaveUrlValidationTest do
  @moduledoc """
  S9 regression coverage: outbound webhooks never follow redirects, and the
  provider `base_url` rule lives in the context so create and edit accept the
  same URLs.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Observability
  alias Tokengate.Observability.Destination
  alias Tokengate.Observability.WebhookWorker
  alias Tokengate.Providers
  alias Tokengate.Providers.Provider

  # ---------------------------------------------------------------------------
  # Two tiny Bandit servers: A answers 302 -> B, B counts requests.
  # ---------------------------------------------------------------------------

  defmodule RedirectPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = read_body(conn)

      if pid = :persistent_term.get({RedirectPlug, :pid}, nil) do
        send(pid, {:redirect_captured, body, get_req_header(conn, "x-tokengate-signature")})
      end

      conn
      |> put_resp_header("location", :persistent_term.get({RedirectPlug, :sink_url}))
      |> send_resp(302, "")
    end
  end

  defmodule SinkPlug do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, _body, conn} = read_body(conn)

      if pid = :persistent_term.get({SinkPlug, :pid}, nil) do
        send(pid, {:sink_hit, conn.request_path})
      end

      send_resp(conn, 200, ~s({"ok":true}))
    end
  end

  setup do
    sink_port = Tokengate.TestPort.free_port()
    redirect_port = Tokengate.TestPort.free_port()
    sink_url = "http://127.0.0.1:#{sink_port}/sink"

    :persistent_term.put({SinkPlug, :pid}, self())
    :persistent_term.put({RedirectPlug, :pid}, self())
    :persistent_term.put({RedirectPlug, :sink_url}, sink_url)

    on_exit(fn ->
      :persistent_term.erase({SinkPlug, :pid})
      :persistent_term.erase({RedirectPlug, :pid})
      :persistent_term.erase({RedirectPlug, :sink_url})
    end)

    start_supervised!({Bandit, plug: SinkPlug, scheme: :http, ip: :loopback, port: sink_port})

    start_supervised!(
      {Bandit, plug: RedirectPlug, scheme: :http, ip: :loopback, port: redirect_port}
    )

    {:ok, redirect_url: "http://127.0.0.1:#{redirect_port}/hook", sink_url: sink_url}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp log_fixture do
    {:ok, group} =
      Accounts.create_group(%{
        "name" => "WS2 Group #{uniq()}",
        "monthly_budget_per_user_usd" => "100.00",
        "default_concurrency_limit" => 10,
        "default_rpm_limit" => 120
      })

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "ws2-url-#{uniq()}@example.com",
        "name" => "WS2 User",
        "password" => "ValidPassword123"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})

    {:ok, log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "gpt-4o",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: Decimal.new("0.001000"),
        latency_ms: 100,
        streaming: false
      })

    log
  end

  defp destination_fixture(url) do
    {:ok, dest} =
      Observability.create_destination(%{
        "name" => "WS2 webhook #{uniq()}",
        "type" => "otlp_webhook",
        "url" => url
      })

    dest
  end

  # ---------------------------------------------------------------------------
  # S9.1 webhook redirects
  # ---------------------------------------------------------------------------

  describe "webhook delivery does not follow redirects" do
    test "perform/1 fails on 302 without POSTing to the Location host", %{
      redirect_url: redirect_url
    } do
      log = log_fixture()
      dest = destination_fixture(redirect_url)

      job = %Oban.Job{
        args: %{"destination_id" => dest.id, "request_log_ids" => [to_string(log.id)]}
      }

      assert {:error, msg} = WebhookWorker.perform(job)
      assert msg =~ "302"

      assert_receive {:redirect_captured, body, [signature]}
      assert String.starts_with?(signature, "sha256=")
      assert Jason.decode!(body) |> Map.has_key?("resourceSpans")

      refute_receive {:sink_hit, _}, 200
    end

    test "send_test/1 reports 302 as an error and never hits the redirect target", %{
      redirect_url: redirect_url
    } do
      dest = %Destination{name: "probe", type: "otlp_webhook", url: redirect_url, headers: %{}}

      assert {:error, "HTTP 302"} = WebhookWorker.send_test(dest)

      assert_receive {:redirect_captured, _body, [_signature]}
      refute_receive {:sink_hit, _}, 200
    end

    test "a direct 200 destination still delivers", %{sink_url: sink_url} do
      log = log_fixture()
      dest = destination_fixture(sink_url)

      job = %Oban.Job{
        args: %{"destination_id" => dest.id, "request_log_ids" => [to_string(log.id)]}
      }

      assert :ok = WebhookWorker.perform(job)
      assert_receive {:sink_hit, "/sink"}
    end
  end

  # ---------------------------------------------------------------------------
  # S9.2 provider base_url
  # ---------------------------------------------------------------------------

  describe "Provider base_url validation" do
    test "valid_base_url?/1 accepts http(s) including loopback and LAN hosts" do
      for url <- [
            "https://api.openai.com/v1",
            "http://127.0.0.1:9999/v1",
            "http://192.168.1.10:8000/v1",
            "http://ollama.vpn.cloud:11434/v1"
          ] do
        assert Provider.valid_base_url?(url), "expected #{url} to be valid"
      end
    end

    test "valid_base_url?/1 rejects bad schemes, missing hosts and whitespace" do
      for url <- [
            "ftp://example.com",
            "not a url",
            "http://",
            "https://exa mple.com/v1",
            "https://example.com/v1\n",
            ""
          ] do
        refute Provider.valid_base_url?(url), "expected #{url} to be invalid"
      end
    end

    test "changeset/2 rejects an invalid base_url on create" do
      changeset =
        Provider.changeset(%Provider{}, %{name: "bad-relay", base_url: "ftp://example.com"})

      refute changeset.valid?
      assert %{base_url: ["must be a valid http(s) URL"]} = errors_on(changeset)
    end

    test "changeset/2 keeps accepting loopback and https on create" do
      for url <- ["http://127.0.0.1:9999/v1", "https://api.openai.com/v1"] do
        changeset = Provider.changeset(%Provider{}, %{name: "ok-#{uniq()}", base_url: url})
        assert changeset.valid?
      end
    end

    test "Providers.update_provider/2 enforces the same rule on edit" do
      {:ok, provider} =
        Providers.create_provider(%{
          name: "ws2-provider-#{uniq()}",
          base_url: "https://relay.example.com/v1",
          source: "custom"
        })

      for bad <- ["ftp://example.com", "not a url", "http://", "https://bad host/v1"] do
        assert {:error, changeset} =
                 Providers.update_provider(provider, %{base_url: bad})

        assert %{base_url: ["must be a valid http(s) URL"]} = errors_on(changeset)
      end

      assert {:ok, updated} =
               Providers.update_provider(provider, %{base_url: "http://127.0.0.1:9999/v1"})

      assert updated.base_url == "http://127.0.0.1:9999/v1"

      assert {:ok, updated} =
               Providers.update_provider(updated, %{base_url: "https://api.openai.com/v1"})

      assert updated.base_url == "https://api.openai.com/v1"
    end

    test "path_overrides rejects a malformed absolute URL but keeps relative paths" do
      invalid =
        Provider.changeset(%Provider{}, %{
          name: "ws2-paths-#{uniq()}",
          base_url: "https://relay.example.com/v1",
          path_overrides: %{"chat" => "http://bad host/v1/chat", "tts" => "/custom/tts"}
        })

      refute invalid.valid?
      assert %{path_overrides: [_]} = errors_on(invalid)

      valid =
        Provider.changeset(%Provider{}, %{
          name: "ws2-paths-#{uniq()}",
          base_url: "https://relay.example.com/v1",
          path_overrides: %{
            "chat" => "/v1/chat/completions",
            "tts" => "https://tts.example.com/v1"
          }
        })

      assert valid.valid?
    end
  end

  # ---------------------------------------------------------------------------
  # S9.3 destination URL shape
  # ---------------------------------------------------------------------------

  describe "Destination URL validation" do
    test "accepts http(s) hosts including loopback/internal" do
      for url <- [
            "https://collector.example.com/otlp",
            "http://127.0.0.1:4318/v1/traces",
            "http://10.0.0.5:4318/v1/traces"
          ] do
        changeset = Destination.changeset(%Destination{}, url_change(url))
        assert changeset.valid?, "expected #{url} to be valid"
      end
    end

    test "rejects userinfo and whitespace/control characters" do
      for url <- [
            "https://user:pass@collector.example.com/otlp",
            "http://collector.example.com/a b",
            "ftp://collector.example.com/otlp",
            "http://"
          ] do
        changeset = Destination.changeset(%Destination{}, url_change(url))
        refute changeset.valid?, "expected #{url} to be invalid"
        assert %{url: ["must be a valid http(s) URL"]} = errors_on(changeset)
      end
    end
  end

  defp url_change(url) do
    %{
      "name" => "dest-#{uniq()}",
      "type" => "otlp_webhook",
      "url" => url
    }
  end
end
