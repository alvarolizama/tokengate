defmodule TokengateWeb.RerankPickerLiveTest do
  @moduledoc """
  End-to-end LiveView coverage of the offer modal's Type selector and Provider
  models picker (`#pm-model-picker`) for `rerank` across all five supported
  providers (`alibaba`, `openrouter`, `nan`, `helmcode`, `fireworks-ai`) and
  `decision` on `helmcode`.
  """
  use TokengateWeb.ConnCase, async: false

  import Plug.Conn
  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Providers.Provider

  test "offer modal offers curated rerank models on all five providers and decision on helmcode",
       %{conn: conn} do
    port = start_live_models_server()

    # Pre-clean providers keys we may modify so unique index is respected, run serially (async: false).
    conn = admin_session(conn)

    expectations = [
      {"alibaba", "rerank", ["qwen3-rerank", "qwen3.7-text-rerank"]},
      {"openrouter", "rerank", ["cohere/rerank-v3.5", "qwen/qwen3-reranker-8b"]},
      {"nan", "rerank", ["rerank"]},
      {"helmcode", "rerank", ["rerank"]},
      {"helmcode", "decision", ["qwen4-35b-a3b-decide"]},
      {"fireworks-ai", "rerank", ["accounts/fireworks/models/qwen3-reranker-8b"]}
    ]

    # Group by provider so we open one modal per provider and switch its type select.
    for {key, types} <- Enum.group_by(expectations, &elem(&1, 0), &{elem(&1, 1), elem(&1, 2)}) do
      provider = ensure_provider(key, port)
      ensure_key(provider)
      {:ok, view, _} = live(conn, ~p"/catalog/providers/#{provider.id}/models")

      view |> element("#detail-new-model") |> render_click()
      assert has_element?(view, "#provider-model-form")
      _ = wait_discovery(view)

      for {type, expected_models} <- types do
        assert has_element?(view, "#pm-model-type option[value='#{type}']"),
               "provider #{key} must offer model_type #{type}"

        view
        |> form("#provider-model-form", provider_model: %{model_type: type})
        |> render_change()

        _ = wait_discovery(view)

        for model_id <- expected_models do
          assert has_element?(view, "#pm-model-picker option[value='#{model_id}']"),
                 "provider #{key} type #{type} must suggest #{model_id}"
        end
      end
    end
  end

  defp start_live_models_server do
    port = Tokengate.TestPort.free_port()

    # Serve the OpenRouter discovery endpoint for rerank with two real ids from the live
    # catalog we verified, and generic catalog for everything else (empty -> seed covers).
    plug = fn conn, _opts ->
      conn = Plug.Conn.fetch_query_params(conn)

      ids =
        case conn.query_params["output_modalities"] do
          "rerank" -> ["cohere/rerank-v3.5", "qwen/qwen3-reranker-8b"]
          _ -> []
        end

      data = Enum.map(ids, &%{"id" => &1})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"data" => data}))
    end

    start_supervised!({Bandit, plug: plug, scheme: :http, ip: :loopback, port: port})
    port
  end

  defp ensure_provider(key, port) do
    base_url =
      case key do
        "openrouter" -> "http://127.0.0.1:#{port}/api/v1"
        "fireworks-ai" -> "http://127.0.0.1:#{port}/inference/v1"
        "alibaba" -> "http://127.0.0.1:#{port}/compatible-mode/v1"
        _ -> "http://127.0.0.1:#{port}/v1"
      end

    attrs = %{name: "Rerank picker #{key}", base_url: base_url, status: "active"}

    case Repo.get_by(Provider, key: key) do
      %Provider{} = existing ->
        existing
        |> Ecto.Changeset.change(
          base_url: base_url,
          status: "active",
          capabilities: Tokengate.Providers.Catalog.capabilities(key)
        )
        |> Repo.update!()

      nil ->
        {:ok, provider} =
          Providers.create_provider(
            Map.merge(attrs, %{
              key: key,
              capabilities: Tokengate.Providers.Catalog.capabilities(key)
            })
          )

        provider
    end
  end

  defp ensure_key(provider) do
    case Providers.create_api_key(%{
           provider_id: provider.id,
           name: "Mock key #{System.unique_integer([:positive])}",
           api_key_encrypted: "sk-mock-#{provider.key}",
           status: "active"
         }) do
      {:ok, key} -> key
      {:error, _changeset} -> nil
    end
  end

  defp admin_session(conn) do
    u = System.unique_integer([:positive])
    password = "password-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        email: "admin-rerank-#{u}@example.com",
        name: "Admin Rerank #{u}",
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
      _ = :sys.get_state(view.pid)
      render_async(view, 2_000)
      wait_discovery(view, attempts - 1)
    else
      render(view)
    end
  end
end
