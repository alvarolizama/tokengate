defmodule Tokengate.MCP.Tools.RequestsTest do
  @moduledoc """
  Contract tests for the `requests` family: the evidence tools answer with the
  rows the `/logs` screen would show, the 200-row cap is enforced, and the
  live/compare pair reports the figures their readers produce.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Periods

  alias Tokengate.MCP.Tools.Requests.CompareYesterday
  alias Tokengate.MCP.Tools.Requests.GetTool
  alias Tokengate.MCP.Tools.Requests.ListTool
  alias Tokengate.MCP.Tools.Requests.LiveTool
  alias Tokengate.MCP.Tools.Requests.TopTool

  # ---------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------

  defp call(module, params) do
    module.execute(params, Frame.new())
    |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  defp error_detail(%Anubis.MCP.Error{data: data}),
    do: Map.get(data, :message) || Map.get(data, "message")

  defp uniq, do: System.unique_integer([:positive])
  defp iso(dt), do: DateTime.to_iso8601(dt)

  defp member_fixture do
    {:ok, group} = Accounts.create_group(%{name: "mcp-req-group-#{uniq()}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-req-#{uniq()}@example.com",
        name: "MCP Requests User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, user}
  end

  defp service_fixture do
    {:ok, service} = Accounts.create_service(%{name: "mcp-req-svc-#{uniq()}"})
    service
  end

  defp log(member, at, overrides \\ %{}) do
    attrs =
      %{
        model_requested: "gpt-4",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("1.500000"),
        latency_ms: 500,
        agent_type: "api",
        client_agent: "cli/1.0"
      }
      |> Map.merge(Map.new(overrides))
      |> Map.put(:group_member_id, member.id)
      |> Map.put(:user_id, member.user_id)
      |> Map.put(:inserted_at, at)

    {:ok, log} = Logs.log_request(attrs)
    log
  end

  # Ventana custom cerrada: nada depende de dónde cae la medianoche.
  defp window_params(overrides) do
    to = DateTime.utc_now() |> DateTime.truncate(:second)
    from = DateTime.add(to, -2 * 3600, :second)

    %{"period" => "custom", "from" => iso(from), "to" => iso(to)}
    |> Map.merge(overrides)
  end

  defp inside_window, do: DateTime.add(DateTime.utc_now(), -1800, :second)

  # ---------------------------------------------------------------------
  # tokengate_requests__list
  # ---------------------------------------------------------------------

  describe "tokengate_requests__list" do
    test "returns the window's rows and the filters the reader applies" do
      {member, _user} = member_fixture()
      service = service_fixture()

      log(member, inside_window(), model_requested: "gpt-4")
      log(member, inside_window(), model_requested: "claude-3", status_code: 500)

      assert {:ok, payload} = call(ListTool, window_params(%{"limit" => 10}))
      assert payload["returned"] == 2
      assert payload["period_resolved"]["period"] == "custom"
      assert length(payload["rows"]) == 2

      # status_class es el filtro del lector, no una agregación del tool.
      assert {:ok, failed} = call(ListTool, window_params(%{"status_class" => "errors"}))
      assert failed["returned"] == 1
      assert hd(failed["rows"])["status_code"] == 500

      # search cae en `model_search` (ILIKE sobre el modelo pedido).
      assert {:ok, searched} = call(ListTool, window_params(%{"search" => "claude"}))
      assert searched["returned"] == 1
      assert hd(searched["rows"])["model_requested"] == "claude-3"

      # Un servicio sin tráfico no aparece por el filtro de service_id.
      assert {:ok, empty} = call(ListTool, window_params(%{"service_id" => service.id}))
      assert empty["returned"] == 0
    end

    test "refuses more than the 200-row cap instead of truncating silently" do
      assert {:error, error} = call(ListTool, window_params(%{"limit" => 500}))
      assert error_detail(error) =~ "200-row cap"
    end

    test "pages with the loader's keyset cursor" do
      {member, _user} = member_fixture()

      base =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> DateTime.add(-600, :second)

      older = log(member, base)
      newer = log(member, DateTime.add(base, 60, :second))

      assert {:ok, page} = call(ListTool, window_params(%{"limit" => 1}))
      assert page["may_have_more?"] == true
      assert [%{"id" => newest_id}] = page["rows"]
      assert newest_id == newer.id
      assert page["next_cursor"]["id"] == newer.id

      # El cursor se compone de las dos columnas del orden total.
      assert {:ok, second_page} =
               call(
                 ListTool,
                 window_params(%{
                   "limit" => 1,
                   "cursor_inserted_at" => page["next_cursor"]["inserted_at"],
                   "cursor_id" => page["next_cursor"]["id"]
                 })
               )

      assert [%{"id" => oldest_id}] = second_page["rows"]
      assert oldest_id == older.id
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_requests__get
  # ---------------------------------------------------------------------

  describe "tokengate_requests__get" do
    test "returns one row by id and refuses an unknown one" do
      {member, _user} = member_fixture()
      log_row = log(member, inside_window(), model_requested: "gpt-4o")

      assert {:ok, payload} = call(GetTool, %{"id" => log_row.id})
      assert payload["request"]["id"] == log_row.id
      assert payload["request"]["model_requested"] == "gpt-4o"

      assert {:error, error} = call(GetTool, %{"id" => Ecto.UUID.generate()})
      assert error_detail(error) =~ "unknown request id"
    end

    test "refuses an unreadable inserted_at instead of silently widening the scan" do
      {member, _user} = member_fixture()
      log_row = log(member, inside_window())

      assert {:error, error} =
               call(GetTool, %{"id" => log_row.id, "inserted_at" => "not-a-date"})

      assert error_detail(error) =~ "ISO-8601 expected"
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_requests__top
  # ---------------------------------------------------------------------

  describe "tokengate_requests__top" do
    test "ranks the scanned rows by cost and says what it scanned" do
      {member, _user} = member_fixture()

      log(member, inside_window(), provider_cost_usd: Decimal.new("0.100000"))
      log(member, inside_window(), provider_cost_usd: Decimal.new("9.000000"))

      assert {:ok, payload} = call(TopTool, window_params(%{"limit" => 1}))
      assert payload["mode"] == "cost"
      assert payload["scanned"] == 200
      assert payload["ranked_within"] =~ "newest 200 rows"
      assert [top] = payload["rows"]
      assert top["provider_cost_usd"] == "9.000000"
      assert payload["failure_mix"] == nil
    end

    test "mode failed keeps only failed rows and reports the failure mix" do
      {member, _user} = member_fixture()

      log(member, inside_window(), status_code: 500)
      log(member, inside_window(), status_code: 200)

      assert {:ok, payload} = call(TopTool, window_params(%{"mode" => "failed"}))
      assert Enum.all?(payload["rows"], &(&1["status_code"] >= 400))
      assert payload["failure_mix"] != nil
    end
  end

  # ---------------------------------------------------------------------
  # tokengate_requests__live + compare_yesterday
  # ---------------------------------------------------------------------

  describe "tokengate_requests__live" do
    test "answers the last N minutes plus the in-flight count" do
      {member, _user} = member_fixture()
      log(member, DateTime.utc_now() |> DateTime.add(-60, :second) |> DateTime.truncate(:second))

      assert {:ok, payload} = call(LiveTool, %{"minutes" => 15})
      assert payload["window_minutes"] == 15
      assert payload["summary"]["request_count"] >= 1
      # `live_cost_drivers/2` devuelve UN mapa (top_models/top_consumers/
      # top_agents), no una lista de filas.
      assert is_map(payload["cost_drivers"])
      assert Map.has_key?(payload["cost_drivers"], "top_models")
      assert is_integer(payload["inflight_requests"])
    end

    test "clamps a wild look-back instead of scanning a day by accident" do
      assert {:ok, payload} = call(LiveTool, %{"minutes" => 5000})
      assert payload["window_minutes"] == 60
    end
  end

  describe "tokengate_requests__compare_yesterday" do
    test "compares today against the same elapsed stretch of yesterday" do
      {member, _user} = member_fixture()
      today = Periods.start_of_day_utc("Etc/UTC")

      log(member, DateTime.add(today, 60, :second), provider_cost_usd: Decimal.new("2.000000"))

      assert {:ok, payload} = call(CompareYesterday, %{"timezone" => "Etc/UTC"})
      assert payload["today"]["requests_total"] >= 1
      assert Map.has_key?(payload["yesterday_same_elapsed"], "elapsed_seconds")
      # El delta se calcula sobre los dos lectores aunque publiquen la cuenta
      # con nombres distintos (`requests_total` vs `request_count`).
      assert Map.has_key?(payload["deltas"], "requests")
      assert payload["cost_coverage"] != nil
    end
  end
end
