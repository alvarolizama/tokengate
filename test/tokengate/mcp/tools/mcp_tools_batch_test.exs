defmodule Tokengate.MCP.Tools.BatchTest do
  @moduledoc """
  A9 — the two MCP tools that read a collection one row at a time.

    * `tokengate_topups__list` used to pay 3 queries per top-up
      (`consumed_usd/1` + `remaining_usd/1` + `grants_credit?/1` re-read the same
      counter) — the whole list now flows through the aggregate reader.
    * `tokengate_health__providers` used to pay one query per provider plus one
      `GenServer.call` per credential — the catalog is swept once and only the
      credentials that can reach the answer pay `details/1`.

  The payloads are asserted against the per-row readers, so a batched read that
  changes a number or drops a field fails here.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.Credits.Topups
  alias Tokengate.MCP.Tools.Health.ProvidersTool
  alias Tokengate.MCP.Tools.Subjects.TopupsList
  alias Tokengate.Metrics.TopupConsumptionCounter
  alias Tokengate.Providers
  alias Tokengate.Routing.CredentialHealth

  defp uniq, do: System.unique_integer([:positive])

  defp call(module, params) do
    module.execute(params, Frame.new()) |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  # ---------------------------------------------------------------------
  # tokengate_topups__list
  # ---------------------------------------------------------------------

  describe "tokengate_topups__list" do
    test "reads consumption for the WHOLE list in one batch and matches the per-row readers" do
      {:ok, service} = Accounts.create_service(%{name: "mcp-batch-svc-#{uniq()}"})

      topups =
        for amount <- ~w(10.00 20.00 30.00) do
          {:ok, topup} =
            Topups.create(%{service_id: service.id, amount_usd: Decimal.new(amount)})

          topup
        end

      [consumed_topup | _] = topups

      Repo.insert!(%TopupConsumptionCounter{
        topup_id: consumed_topup.id,
        consumed_micro: 2_500_000
      })

      {result, queries} =
        with_queries(fn ->
          call(TopupsList, %{"kind" => "service", "id" => service.id})
        end)

      assert {:ok, payload} = result
      assert length(payload["topups"]) == 3

      # One counter sweep for the list + the one `summary/1` already did: a
      # constant, never 3 per row. Anything per-row shows up here.
      counter_reads =
        Enum.count(queries, fn {source, _query} ->
          source == "topup_consumption_counters"
        end)

      assert counter_reads == 2

      # Parity with the readers the tool used to call per row.
      for topup <- topups do
        row = Enum.find(payload["topups"], &(&1["topup"]["id"] == topup.id))

        assert Decimal.equal?(Decimal.new(row["consumed_usd"]), Topups.consumed_usd(topup))
        assert Decimal.equal?(Decimal.new(row["remaining_usd"]), Topups.remaining_usd(topup))
        assert row["grants_credit?"] == Topups.grants_credit?(topup)
      end
    end

    test "an expired or revoked top-up still answers, and does not grant credit" do
      {:ok, service} = Accounts.create_service(%{name: "mcp-batch-svc-#{uniq()}"})

      {:ok, revoked} =
        Topups.create(%{service_id: service.id, amount_usd: Decimal.new("10.00")})

      {:ok, _} = Topups.revoke(revoked)

      assert {:ok, payload} = call(TopupsList, %{"kind" => "service", "id" => service.id})

      assert [row] = payload["topups"]
      assert row["grants_credit?"] == false
      assert row["topup"]["status"] == "revoked"
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_health__providers
  # ---------------------------------------------------------------------

  describe "tokengate_health__providers" do
    test "sweeps the whole catalog once instead of one query per provider" do
      for _ <- 1..3 do
        {:ok, provider} = provider_fixture()
        api_key_fixture(provider)
      end

      {result, queries} = with_queries(fn -> call(ProvidersTool, %{}) end)

      assert {:ok, payload} = result
      assert is_list(payload["degraded_credentials"])
      assert is_integer(payload["degraded_count"])
      assert is_integer(payload["error_keys"])

      # One sweep of `provider_api_keys` + the `count_error_api_keys` aggregate:
      # a constant, never one per provider.
      key_reads = Enum.count(queries, fn {source, _query} -> source == "provider_api_keys" end)

      assert key_reads == 2
    end

    test "a degraded credential still carries the full breaker payload" do
      {:ok, provider} = provider_fixture()
      key = api_key_fixture(provider)

      CredentialHealth.mark_slow(key.id)
      # The mark is a cast: sync with the tracker before reading it back.
      _ = :sys.get_state(CredentialHealth)

      assert {:ok, payload} = call(ProvidersTool, %{})

      assert [row] = payload["degraded_credentials"]
      assert row["id"] == key.id
      assert row["provider_id"] == provider.id
      assert row["degraded"] == true
      assert row["breaker_open"] == false
      # `details/1` is still what the answer carries: a closed breaker that is
      # only degraded must not lose its payload.
      assert is_map(row["breaker"])
      assert row["breaker"]["state"] == "closed"
      assert payload["degraded_count"] == 1
    end
  end

  ## Helpers ---------------------------------------------------------------

  defp provider_fixture do
    Providers.create_provider(%{
      name: "mcp-batch-provider-#{uniq()}",
      base_url: "https://mcp-batch-#{uniq()}.example.com",
      status: "active"
    })
  end

  defp api_key_fixture(provider) do
    {:ok, key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        name: "mcp-batch-key-#{uniq()}",
        api_key_encrypted: "sk-batch-#{uniq()}",
        status: "active"
      })

    key
  end

  # Runs `fun` capturing every Repo statement as `{source, query}`. Telemetry
  # handlers run in the process executing the query, so the messages are already
  # in this mailbox when `fun` returns.
  defp with_queries(fun) do
    parent = self()
    ref = make_ref()
    handler_id = {__MODULE__, ref}

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, meta, _config ->
        send(parent, {:repo_query, ref, meta[:source], meta[:query]})
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler_id)
      end

    {result, drain_queries(ref, [])}
  end

  defp drain_queries(ref, acc) do
    receive do
      {:repo_query, ^ref, source, query} -> drain_queries(ref, [{source, query} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
