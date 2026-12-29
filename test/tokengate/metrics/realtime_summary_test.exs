defmodule Tokengate.Metrics.RealtimeSummaryTest do
  @moduledoc """
  Tests for the shared realtime-summary cache (`RealtimeSummary`):

    * two equivalent filter maps (different key order, nil/"" values, the
      listing-only `limit`/`cursor` keys) land on ONE entry and ONE compute;
    * different scopes (service, api_key_id, user_ids) never share an entry;
    * the entry lives under `{:realtime_summary, 300, _}` with the cache's
      3-tuple shape `{key, data, expires_at}` (plus the SWR side record).

  `async: false` because the DashboardCache ETS table is a named singleton.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Metrics.RealtimeSummary

  @table :tokengate_dashboard_cache

  setup do
    pid = Process.whereis(DashboardCache) || start_supervised!(DashboardCache)
    _ = :sys.get_state(pid)
    DashboardCache.invalidate_all()
    :ok
  end

  defp unique, do: System.unique_integer([:positive])

  defp service_fixture do
    {:ok, service} = Accounts.create_service(%{name: "RT Svc #{unique()}"})
    service
  end

  defp log_for_service(service) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, log} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        model_requested: "rt-model",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: Decimal.new("0.001"),
        latency_ms: 120,
        inserted_at: now
      })

    log
  end

  # Every shared realtime entry currently in the cache (stale side records and
  # single-flight placeholders excluded by the 3-element key match).
  defp realtime_entries do
    :ets.tab2list(@table)
    |> Enum.filter(fn
      {{:realtime_summary, _window, _key}, _data, _expires_at} -> true
      _other -> false
    end)
  end

  describe "fetch/3" do
    test "two equivalent filter maps share one entry and one compute" do
      service = service_fixture()
      _log = log_for_service(service)

      first =
        RealtimeSummary.fetch(%{service_id: service.id, agent_type: nil, limit: 25})

      assert first.request_count == 1

      # A second request arrived after the first compute: a recompute would see
      # 2, so reading 1 proves the second map hit the FIRST entry.
      _log_two = log_for_service(service)

      second =
        RealtimeSummary.fetch(%{
          "cursor" => "ignored",
          "limit" => 100,
          status_class: "",
          service_id: service.id
        })

      assert second.request_count == 1
      assert length(realtime_entries()) == 1
    end

    test "different scopes never share an entry" do
      service_a = service_fixture()
      service_b = service_fixture()
      _log = log_for_service(service_a)

      by_service = RealtimeSummary.fetch(%{service_id: service_a.id})
      other_service = RealtimeSummary.fetch(%{service_id: service_b.id})
      by_key = RealtimeSummary.fetch(%{api_key_id: Ecto.UUID.generate()})
      by_user = RealtimeSummary.fetch(%{user_ids: [Ecto.UUID.generate()]})

      assert by_service.request_count == 1
      assert other_service.request_count == 0
      assert by_key.request_count == 0
      assert by_user.request_count == 0
      assert length(realtime_entries()) == 4
    end

    test "the entry lives under {:realtime_summary, 300, _} in the 3-tuple shape" do
      result = RealtimeSummary.fetch(%{})
      key = RealtimeSummary.cache_key(%{})

      assert {:realtime_summary, 300, []} = key

      assert [{^key, data, expires_at}] = :ets.lookup(@table, key)
      assert data == result
      assert is_integer(expires_at)

      # SWR side record written by `fetch_or_compute(..., stale_ttl: 5_000)`.
      assert [{stale_key, ^data, stale_expires_at}] =
               :ets.lookup(@table, {:__stale__, key})

      assert stale_key == {:__stale__, key}
      assert is_integer(stale_expires_at)
      assert stale_expires_at > expires_at
    end

    test "cache_key/2 normalizes lists and keeps atom vs string key types apart" do
      # List values are order-insensitive for the key (the query is `in ^ids`).
      assert RealtimeSummary.cache_key(%{user_ids: ["b", "a"]}) ==
               RealtimeSummary.cache_key(%{user_ids: ["a", "b"], limit: 10})

      # `:service_id` and `"service_id"` stay distinct keys.
      refute RealtimeSummary.cache_key(%{service_id: "x"}) ==
               RealtimeSummary.cache_key(%{"service_id" => "x"})

      # Different windows never share an entry.
      refute RealtimeSummary.cache_key(%{}, 300) == RealtimeSummary.cache_key(%{}, 900)
    end
  end
end
