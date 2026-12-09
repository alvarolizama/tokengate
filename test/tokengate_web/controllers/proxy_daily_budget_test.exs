defmodule TokengateWeb.ProxyDailyBudgetTest do
  @moduledoc """
  Tope diario por OFERTA en la cascada del proxy: la oferta que agotó su
  presupuesto se salta —en todas sus rutas a la vez—, el fallback sirve con
  otra, el consumo real se asienta contra `request_logs` y, si no queda
  candidato, el cliente recibe 429 con `Retry-After` (nunca el 402 del sujeto).

  El upstream es el mock real (`Tokengate.ProxyUpstreamMock`) sobre Bandit: la
  respuesta por omisión reporta 20 tokens de prompt y 10 de completion, así que
  una request normal consume 30 tokens de la oferta.
  """

  use TokengateWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Tokengate.{Accounts, Providers, Repo}
  alias Tokengate.Limits.TokenBudget
  alias Tokengate.Providers.ProviderLimits
  alias Tokengate.Logs.RequestLog
  alias Tokengate.Proxy.ResponseCache
  alias Tokengate.ProxyUpstreamMock, as: ProviderPlug

  @request_tokens 30

  setup do
    :persistent_term.put({ProviderPlug, :test_pid}, self())
    :persistent_term.put({ProviderPlug, :reject_body_fields}, [])
    port = Tokengate.TestPort.free_port()
    :persistent_term.put({__MODULE__, :port}, port)
    start_supervised!({Bandit, plug: ProviderPlug, scheme: :http, ip: :loopback, port: port})
    :ok
  end

  defp upstream_url do
    "http://localhost:#{:persistent_term.get({__MODULE__, :port})}"
  end

  defp unique, do: System.unique_integer([:positive])

  # One subject, one model, and N OFFERS mounted on it in priority order. The
  # first offer of the list gets priority 1, so the cascade tries it first.
  defp proxy_fixture(offer_attrs) do
    u = unique()

    {:ok, group} =
      Accounts.create_group(%{
        name: "Group #{u}",
        default_rpm_limit: 600,
        default_concurrency_limit: 10,
        unlimited_spend: true
      })

    {:ok, user} =
      Accounts.register_user(%{
        email: "budget-proxy-#{u}@example.com",
        name: "User #{u}",
        password: "password-#{u}-secret1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    {:ok, _api_key, token} = Accounts.replace_api_key(member)

    {:ok, provider} =
      Providers.create_provider(%{name: "Provider #{u}", base_url: upstream_url()})

    {:ok, credential} =
      Providers.create_api_key(%{provider_id: provider.id, api_key_encrypted: "sk-provider-#{u}"})

    {:ok, model} =
      Providers.create_model(%{
        name: "gpt-4o-#{u}",
        context_window: 128_000,
        model_type: "llm"
      })

    {:ok, _grant} = Providers.grant_model_to_group(group.id, model.id)

    offers =
      offer_attrs
      |> Enum.with_index()
      |> Enum.map(fn {attrs, index} ->
        {:ok, provider_model} =
          Providers.create_provider_model(
            Map.merge(
              %{
                provider_id: provider.id,
                upstream_model: "gpt-4o-real-#{u}-#{index}",
                model_type: "llm",
                enabled: true,
                input_cost_per_million: attrs[:input_cost_per_million],
                output_cost_per_million: attrs[:output_cost_per_million]
              },
              Map.drop(attrs, [:input_cost_per_million, :output_cost_per_million])
            ),
            [credential.id]
          )

        {:ok, route} =
          Providers.create_route(%{
            model_id: model.id,
            provider_model_id: provider_model.id,
            priority: index + 1,
            enabled: true
          })

        %{provider_model: provider_model, route: route}
      end)

    %{
      token: token,
      member: member,
      model: model,
      provider: provider,
      offers: offers
    }
  end

  defp authed_conn(conn, token) do
    put_req_header(conn, "authorization", "Bearer #{token}")
  end

  defp chat_body(model, n) do
    %{
      "model" => model.name,
      "messages" => [%{"role" => "user", "content" => "mensaje #{n}"}]
    }
  end

  defp log_for(provider_model_id) do
    Repo.one(
      from l in RequestLog,
        where: l.provider_model_id == ^provider_model_id,
        order_by: [desc: l.inserted_at],
        limit: 1
    )
  end

  defp logs_today_tokens(provider_model_id) do
    Repo.one(
      from l in RequestLog,
        where:
          l.provider_model_id == ^provider_model_id and
            l.inserted_at >= ^DateTime.new!(Date.utc_today(), ~T[00:00:00]),
        select: coalesce(sum(l.prompt_tokens + l.cache_creation_tokens + l.completion_tokens), 0)
    )
  end

  # Llena el contador de la oferta hasta su tope. El tope se lee DE LA FILA
  # (unidad + monto + `since`): un límite armado a mano con otro `since` hace que
  # el gate re-siembre el contador al verlo cambiado, y la oferta volvería a
  # servir.
  defp fill_offer!(provider_model_id) do
    limit = provider_model_id |> Providers.get_provider_model!() |> ProviderLimits.daily_limit()
    {:ok, hold} = TokenBudget.reserve(provider_model_id, limit, limit.amount)
    :ok = TokenBudget.settle(hold, limit.amount)
  end

  describe "offer exhausted mid-cascade (P8)" do
    test "the dried offer is skipped, another offer serves, and enabled stays true", %{conn: conn} do
      %{token: token, model: model, offers: [dried, spare]} =
        proxy_fixture([
          %{daily_limit_unit: "tokens", daily_limit_amount: "1"},
          %{}
        ])

      first = conn |> authed_conn(token) |> post(~p"/v1/chat/completions", chat_body(model, 1))
      assert json_response(first, 200)

      # La primera request sí pasó por la oferta con tope y lo dejó seco.
      assert TokenBudget.used_today(dried.provider_model.id, :tokens) == @request_tokens
      assert log_for(dried.provider_model.id).status_code == 200

      # La segunda ya no alcanza: la oferta se salta y sirve la otra.
      second =
        conn
        |> recycle()
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", chat_body(model, 2))

      assert json_response(second, 200)

      # El consumo de la oferta seca NO creció: el tráfico se fue por la otra…
      assert TokenBudget.used_today(dried.provider_model.id, :tokens) == @request_tokens
      # …y la otra sí lo registró.
      assert TokenBudget.used_today(spare.provider_model.id, :tokens) == @request_tokens
      assert log_for(spare.provider_model.id).status_code == 200

      # Nada se apagó en la base: el corte es el contador del día.
      assert Providers.get_provider_model!(dried.provider_model.id).enabled
      assert Providers.get_provider_model!(spare.provider_model.id).enabled
    end
  end

  describe "settle against the durable log (P9)" do
    test "the counter matches the SUM of request_logs for the offer today", %{conn: conn} do
      %{token: token, model: model, offers: [offer]} =
        proxy_fixture([%{daily_limit_unit: "tokens", daily_limit_amount: "1000000"}])

      offer_id = offer.provider_model.id

      for n <- 1..2 do
        conn = conn |> recycle() |> authed_conn(token)
        assert json_response(post(conn, ~p"/v1/chat/completions", chat_body(model, n)), 200)
      end

      assert TokenBudget.used_today(offer_id, :tokens) == 2 * @request_tokens
      assert logs_today_tokens(offer_id) == 2 * @request_tokens

      log = log_for(offer_id)
      assert log.prompt_tokens == 20
      assert log.completion_tokens == 10
      assert log.cache_creation_tokens == 0
    end
  end

  describe "no candidate left (P10)" do
    test "answers 429 with Retry-After until the UTC day resets, never a 402", %{conn: conn} do
      %{token: token, model: model, offers: [offer]} =
        proxy_fixture([%{daily_limit_unit: "tokens", daily_limit_amount: "1"}])

      fill_offer!(offer.provider_model.id)

      conn = conn |> authed_conn(token) |> post(~p"/v1/chat/completions", chat_body(model, 1))

      body = json_response(conn, 429)
      assert body["error"]["code"] == "daily_limit_exhausted"

      assert [retry_after] = get_resp_header(conn, "retry-after")
      seconds = String.to_integer(retry_after)
      assert seconds > 0
      assert seconds <= 86_400

      # Nada llegó al upstream: el corte es del gateway.
      refute_receive {:provider_request, _}, 300
    end
  end

  describe "gateway cache hits cost nothing (P11)" do
    test "a local cache hit does not consume the offer's budget", %{conn: conn} do
      %{token: token, model: model, offers: [offer]} =
        proxy_fixture([%{daily_limit_unit: "tokens", daily_limit_amount: "1000000"}])

      offer_id = offer.provider_model.id
      body = chat_body(model, 1)

      first = conn |> authed_conn(token) |> post(~p"/v1/chat/completions", body)
      assert json_response(first, 200)
      assert TokenBudget.used_today(offer_id, :tokens) == @request_tokens

      # El store del cache es un cast: se sincroniza para que el segundo
      # request no se le adelante.
      _ = :sys.get_state(ResponseCache)

      second =
        conn
        |> recycle()
        |> authed_conn(token)
        |> post(~p"/v1/chat/completions", body)

      assert get_resp_header(second, "x-tokengate-cache") == ["hit"]

      # El hit no tocó el upstream y no movió el contador de la oferta.
      assert TokenBudget.used_today(offer_id, :tokens) == @request_tokens
      assert logs_today_tokens(offer_id) == @request_tokens
    end
  end
end
