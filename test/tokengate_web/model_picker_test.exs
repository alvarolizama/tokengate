defmodule TokengateWeb.ModelPickerTest do
  @moduledoc """
  Tests `ModelPicker.list_provider_models/3` against a local mock `/models`
  upstream: Alibaba media types offer the curated seed alongside live ids even
  when DashScope's general `/models` omits native media families, while chat
  (`llm`) and custom providers keep their exact previous contract.
  """
  use Tokengate.DataCase, async: true

  import Plug.Conn

  alias TokengateWeb.ModelPicker

  test "alibaba media types surface curated new models even when /models only lists chat + one ASR" do
    {provider, key} =
      start_models_server(200, %{
        "object" => "list",
        "data" => [
          %{"id" => "qwen4-max"},
          %{"id" => "qwen3-asr-flash"},
          %{"id" => "text-embedding-v4"}
        ]
      })

    assert {:ok, image_ids} = ModelPicker.list_provider_models(provider, key, "image")
    assert "qwen-image-3.5" in image_ids
    assert "qwen-image-2.1-pro" in image_ids
    assert "qwen-image-2.1-turbo" in image_ids
    refute "qwen4-max" in image_ids

    assert {:ok, tts_ids} = ModelPicker.list_provider_models(provider, key, "tts")
    assert "qwen-audio-4-tts" in tts_ids
    assert "qwen-audio-3.1-tts-plus" in tts_ids
    assert "qwen-audio-3.1-tts-flash" in tts_ids
    assert "cosyvoice-v3-flash" in tts_ids
    refute "qwen4-max" in tts_ids

    assert {:ok, stt_ids} = ModelPicker.list_provider_models(provider, key, "stt")
    assert hd(stt_ids) == "qwen3-asr-flash"
    assert "qwen-audio-4-asr" in stt_ids
    assert "qwen-audio-3.1-asr-flash" in stt_ids

    # Chat contract unchanged; embedding and decision also offer curated seed ids.
    assert ModelPicker.list_provider_models(provider, key, "llm") == {:ok, ["qwen4-max"]}

    assert {:ok, emb_ids} = ModelPicker.list_provider_models(provider, key, "embedding")
    assert hd(emb_ids) == "text-embedding-v4"
    assert "qwen3.7-text-embedding" in emb_ids
    assert "text-embedding-v3" in emb_ids
    refute "qwen4-max" in emb_ids

    assert ModelPicker.list_provider_models(provider, key, "decision") ==
             {:ok, ["decision-model"]}
  end

  test "alibaba-cn shares the alibaba media seed through @shared_surfaces" do
    {provider, key} = start_models_server(200, %{"data" => []})
    provider = %{provider | key: "alibaba-cn", base_url: provider.base_url}

    assert {:ok, tts} = ModelPicker.list_provider_models(provider, key, "tts")
    assert "qwen-audio-4-tts" in tts
    assert {:ok, img} = ModelPicker.list_provider_models(provider, key, "image")
    assert "qwen-image-3.5" in img
    assert {:ok, stt} = ModelPicker.list_provider_models(provider, key, "stt")
    assert "qwen-audio-4-asr" in stt
  end

  test "when /models fails for alibaba, media falls back to seed but llm still errors" do
    {provider, key} = start_models_server(503, %{"error" => %{"message" => "upstream down"}})

    assert {:ok, img} = ModelPicker.list_provider_models(provider, key, "image")
    assert "qwen-image-3.5" in img
    assert {:ok, tts} = ModelPicker.list_provider_models(provider, key, "tts")
    assert "qwen-audio-4-tts" in tts
    assert {:ok, stt} = ModelPicker.list_provider_models(provider, key, "stt")
    assert "qwen-audio-4-asr" in stt

    assert ModelPicker.list_provider_models(provider, key, "decision") ==
             {:ok, ["decision-model"]}

    assert {:ok, emb} = ModelPicker.list_provider_models(provider, key, "embedding")
    assert "qwen3.7-text-embedding" in emb

    assert {:error, _reason} = ModelPicker.list_provider_models(provider, key, "llm")
  end

  test "custom provider without curated seed keeps exact upstream-only behavior" do
    {provider, key} =
      start_models_server(200, %{"data" => [%{"id" => "alpha-tts"}, %{"id" => "alpha-chat"}]})

    custom = %{provider | key: "custom-sin-semilla-#{System.unique_integer([:positive])}"}

    assert ModelPicker.list_provider_models(custom, key, "tts") == {:ok, []}

    assert ModelPicker.list_provider_models(custom, key, "llm") ==
             {:ok, ["alpha-chat", "alpha-tts"]}
  end

  defp start_models_server(status, json_body) do
    port = Tokengate.TestPort.free_port()

    plug = fn conn, _opts ->
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(json_body))
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})

    provider = %{
      key: "alibaba",
      base_url: "http://127.0.0.1:#{port}/compatible-mode/v1",
      dialect: "dashscope",
      path_overrides: %{}
    }

    key = %{api_key_encrypted: "sk-test-dashscope"}
    {provider, key}
  end
end
