defmodule Tokengate.MCP.Tools.MaintenanceTest do
  @moduledoc """
  Contract tests for the `maintenance` family: the status reads, the four
  destructive gates (P9 — the plug refuses them without the operator's phrase,
  before the tool runs) and the writes that do not destroy anything.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.Registry

  alias Tokengate.MCP.Tools.Maintenance.{
    FlushCache,
    PurgeLogs,
    RebuildRollup,
    RefreshCatalog,
    ResetSticky,
    Status
  }

  # El scope admin concede destructive; sin la frase, la puerta debe decir no.
  @admin_subject %{tags: MapSet.new([:read, :write, :destructive, :pii]), allowlist: nil}

  defp call(module, params) do
    module.execute(params, Frame.new()) |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  defp error_detail(%Anubis.MCP.Error{data: data}),
    do: Map.get(data, :message) || Map.get(data, "message")

  defp iso(hours_ago) do
    DateTime.utc_now()
    |> DateTime.add(-hours_ago * 3600, :second)
    |> DateTime.to_iso8601()
  end

  describe "tokengate_maintenance__status" do
    test "answers coverage and the retention cutoff" do
      assert {:ok, payload} = call(Status, %{"from" => iso(6), "to" => iso(0)})

      assert payload["cost_coverage"] != nil
      assert payload["period_resolved"]["period"] == "custom"
      assert Map.has_key?(payload, "retention_cutoff")
    end
  end

  describe "the destructive gate (P9)" do
    test "every destructive tool in the registry refuses a call without the phrase" do
      actor = user_fixture()

      # El servidor nace en `read_only` (settings.ex): un destructivo no se
      # anuncia ni con el tag concedido. El operador lo abre a `read_write`
      # antes de poder usar la frase — se replica ese paso.
      {:ok, _} = MCP.set_server_mode("read_write", actor)

      destructive = Enum.filter(Registry.all(), &Registry.destructive?/1)

      # El registro es la fuente: si mañana entra un destructivo nuevo, este
      # test lo exige sin que nadie actualice la lista acá.
      assert length(destructive) > 0

      for tool <- destructive do
        # `maintenance` nace APAGADA (`tool_default_enabled: false`): sin el
        # interruptor la puerta ni siquiera la anuncia, y eso taparía la prueba
        # del confirm — se prende primero, como haría el operador.
        {:ok, _} = MCP.set_tool_enabled(tool.name, true, actor)

        assert {:error, :bad_confirm} = MCP.tool_visible?(@admin_subject, tool.name, %{})

        assert {:error, :bad_confirm} =
                 MCP.tool_visible?(@admin_subject, tool.name, %{"confirm" => "nope"})

        assert :ok = MCP.tool_visible?(@admin_subject, tool.name, %{"confirm" => tool.confirm})
      end
    end

    test "a key without the destructive tag cannot reach them at all" do
      read_only = %{tags: MapSet.new([:read]), allowlist: nil}

      assert {:error, :unknown_tool} =
               MCP.tool_visible?(read_only, "tokengate_maintenance__purge_logs", %{
                 "confirm" => "PURGE"
               })
    end
  end

  defp user_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-maint-#{System.unique_integer([:positive])}@example.com",
        name: "MCP Maintenance Actor",
        password: "ValidPassword123"
      })

    user
  end

  describe "tokengate_maintenance__rebuild_rollup" do
    test "re-aggregates the requested window from the raw logs" do
      assert {:ok, payload} =
               call(RebuildRollup, %{
                 "from" => iso(3),
                 "to" => iso(1),
                 "confirm" => "REBUILD"
               })

      assert payload["ok"] == true
      assert payload["result"] != nil
    end

    test "refuses a window without `from`" do
      assert {:error, error} = call(RebuildRollup, %{"confirm" => "REBUILD"})
      assert error_detail(error) =~ "`from` is required"
    end
  end

  describe "tokengate_maintenance__purge_logs" do
    test "answers the cutoff it applied" do
      assert {:ok, payload} = call(PurgeLogs, %{"confirm" => "PURGE"})
      assert payload["ok"] == true
      assert Map.has_key?(payload, "retention_cutoff")
    end
  end

  describe "tokengate_maintenance__reset_sticky" do
    test "requires the key hash, because the tracker has no global clear" do
      assert {:error, error} = call(ResetSticky, %{"confirm" => "RESET"})
      assert error_detail(error) =~ "no global clear"
    end

    test "clears the sessions of one key" do
      {:ok, _} = Accounts.create_group(%{name: "mcp-maint-#{System.unique_integer([:positive])}"})

      assert {:ok, payload} =
               call(ResetSticky, %{"api_key_hash" => "hash-abc", "confirm" => "RESET"})

      assert payload["ok"] == true
    end
  end

  describe "tokengate_maintenance__flush_cache" do
    test "dispatches the invalidation of one api key hash" do
      assert {:ok, payload} =
               call(FlushCache, %{
                 "target" => "api_key_cache",
                 "key" => "hash-xyz",
                 "key_kind" => "hash"
               })

      assert payload["ok"] == true
      assert payload["op"] == ["hash", "hash-xyz"]
    end
  end

  describe "tokengate_maintenance__refresh_catalog" do
    test "enqueues the refresh and says it only enqueued" do
      assert {:ok, payload} = call(RefreshCatalog, %{})
      assert payload["enqueued"] == true
      assert payload["note"] =~ "not downloaded"
    end
  end
end
