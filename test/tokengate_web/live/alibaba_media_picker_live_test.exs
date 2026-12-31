defmodule TokengateWeb.AlibabaMediaPickerLiveTest do
  @moduledoc """
  End-to-end LiveView coverage for new Alibaba image/TTS/STT models in the
  offer modal (`#pm-model-picker`), against a local mock DashScope `/models`
  endpoint that only announces chat + one ASR id (as real DashScope does for
  native-only media families).
  """
  use TokengateWeb.ConnCase, async: false

  import Plug.Conn
  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Providers.Provider

  test "offer modal suggests new Alibaba image, TTS and STT models from curated seed", %{
    conn: conn
  } do
    port = start_models_server()

    provider = ensure_alibaba_provider(port)
    create_key(provider)

    conn = admin_session(conn)
    {:ok, view, _html} = live(conn, ~p"/catalog/providers/#{provider.id}/models")

    view |> element("#detail-new-model") |> render_click()
    assert has_element?(view, "#provider-model-form")
    _ = wait_discovery(view)

    # Image models: new qwen-image-3.5 / 2.1 family must appear even though /models didn't list them.
    view
    |> form("#provider-model-form", provider_model: %{model_type: "image"})
    |> render_change()

    _ = wait_discovery(view)
    assert has_element?(view, "#pm-model-picker option[value='qwen-image-3.5']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-image-3.0-pro']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-image-2.1-pro']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-image-2.1-turbo']")

    # TTS models: new qwen-audio-4-tts and 3.1 family.
    view
    |> form("#provider-model-form", provider_model: %{model_type: "tts"})
    |> render_change()

    _ = wait_discovery(view)
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-4-tts']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-3.1-tts-plus']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-3.1-tts-flash']")
    assert has_element?(view, "#pm-model-picker option[value='cosyvoice-v3-flash']")

    # STT models: live qwen3-asr-flash plus curated qwen-audio-4-asr and 3.1.
    view
    |> form("#provider-model-form", provider_model: %{model_type: "stt"})
    |> render_change()

    _ = wait_discovery(view)
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-4-asr']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-3.1-asr-flash']")
    assert has_element?(view, "#pm-model-picker option[value='qwen-audio-3.1-asr-flash-message']")
    assert has_element?(view, "#pm-model-picker option[value='qwen3-asr-flash']")

    # Embedding models: curated text embeddings even though /models omitted them.
    view
    |> form("#provider-model-form", provider_model: %{model_type: "embedding"})
    |> render_change()

    _ = wait_discovery(view)
    assert has_element?(view, "#pm-model-picker option[value='qwen3.7-text-embedding']")
    assert has_element?(view, "#pm-model-picker option[value='text-embedding-v4']")
    assert has_element?(view, "#pm-model-picker option[value='text-embedding-v3']")

    # Decision model: decision-model System One option must be offered.
    view
    |> form("#provider-model-form", provider_model: %{model_type: "decision"})
    |> render_change()

    _ = wait_discovery(view)
    assert has_element?(view, "#pm-model-picker option[value='decision-model']")
  end

  defp start_models_server do
    port = Tokengate.TestPort.free_port()

    plug = fn conn, _opts ->
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        200,
        Jason.encode!(%{"data" => [%{"id" => "qwen4-max"}, %{"id" => "qwen3-asr-flash"}]})
      )
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})
    port
  end

  defp ensure_alibaba_provider(port) do
    attrs = %{
      name: "Alibaba Media E2E",
      key: "alibaba",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      dialect: "dashscope",
      capabilities: ~w(llm embedding image stt tts decision),
      status: "active"
    }

    case Repo.get_by(Provider, key: "alibaba") do
      %Provider{} = existing ->
        existing |> Provider.changeset(attrs) |> Repo.update!()

      nil ->
        {:ok, provider} = Providers.create_provider(attrs)
        provider
    end
  end

  defp create_key(provider) do
    {:ok, credential} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "DashScope E2E",
        api_key_encrypted: "sk-test-alibaba-e2e",
        status: "active"
      })

    credential
  end

  defp admin_session(conn) do
    u = System.unique_integer([:positive])
    password = "password-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-ali-media-#{u}@example.com",
        name: "Admin Ali #{u}",
        password: password,
        global_role: "admin"
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")

    conn
    |> init_test_session(%{})
    |> post(~p"/login", %{"email" => user.email, "password" => password})
  end

  defp wait_discovery(view, attempts \\ 200)

  defp wait_discovery(view, 0), do: raise("discovery async never settled")

  defp wait_discovery(view, attempts) do
    assigns = :sys.get_state(view.pid).socket.assigns

    if assigns[:pm_discovery_status] == :loading do
      Process.sleep(10)
      wait_discovery(view, attempts - 1)
    else
      render(view)
    end
  end
end
