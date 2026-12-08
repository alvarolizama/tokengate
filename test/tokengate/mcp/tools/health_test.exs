defmodule Tokengate.MCP.Tools.HealthTest do
  @moduledoc """
  Contract tests for the `health`, `alerts` and `audit` families, plus the
  catalog-wide assertion of P10: every registered entry has a module and the
  announcement (which reads `Registry.implemented/0`, the same list
  `tools/list` answers from) carries the whole catalog.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.MCP.Registry

  alias Tokengate.MCP.Tools.Health.{AlertsList, AuditList, Queues, Traffic}
  alias Tokengate.MCP.Tools.Health.ProvidersTool

  defp call(module, params) do
    module.execute(params, Frame.new()) |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  # ---------------------------------------------------------------------
  # P10 — el catálogo completo se anuncia
  # ---------------------------------------------------------------------

  describe "the announced catalog (P10)" do
    test "every registry entry is implemented and tools/list would carry all of them" do
      all = Registry.all()
      implemented = Registry.implemented()

      # El registro declara 46 entradas (docs/mcp.md §4 calcula 44; las tablas
      # del doc suman 46) y TODAS tienen módulo cargado: no queda ninguna
      # anunciada-a-medias ni callable-sin-anuncio.
      assert length(all) == 46
      assert length(implemented) == 46
      assert Enum.map(all, & &1.name) == Enum.map(implemented, & &1.name)

      # Ninguna familia del contrato se quedó vacía.
      families = implemented |> Enum.map(& &1.family) |> Enum.uniq() |> Enum.sort()

      assert families ==
               [
                 :alerts,
                 :analytics,
                 :audit,
                 :catalog,
                 :health,
                 :maintenance,
                 :models,
                 :providers,
                 :requests,
                 :router,
                 :subjects
               ]
    end
  end

  describe "tokengate_health__providers" do
    test "answers the degraded credentials and the error key count" do
      assert {:ok, payload} = call(ProvidersTool, %{})
      assert is_list(payload["degraded_credentials"])
      assert is_integer(payload["degraded_count"])
      assert is_integer(payload["error_keys"])
    end
  end

  describe "tokengate_health__queues" do
    test "groups oban jobs by queue and state, with totals" do
      assert {:ok, payload} = call(Queues, %{})
      assert is_list(payload["rows"])
      assert is_map(payload["totals"])
    end
  end

  describe "tokengate_health__traffic" do
    test "answers both horizons and the per-minute series" do
      assert {:ok, payload} = call(Traffic, %{"minutes" => 60})

      assert payload["short_window"]["seconds"] == 300
      assert payload["short_window"]["summary"] != nil
      assert payload["long_window"]["minutes"] == 60
      assert is_list(payload["per_minute"])
    end

    test "clamps the long horizon" do
      assert {:ok, payload} = call(Traffic, %{"minutes" => 99_999})
      assert payload["long_window"]["minutes"] == 1440
    end
  end

  describe "tokengate_alerts__list" do
    test "answers recent notifications and their delivery stats" do
      assert {:ok, payload} = call(AlertsList, %{})
      assert is_list(payload["notifications"])
      assert is_map(payload["delivery"])
    end
  end

  describe "tokengate_audit__list" do
    test "answers the audit trail newest first" do
      assert {:ok, payload} = call(AuditList, %{"limit" => 5})
      assert is_list(payload["entries"])
      assert payload["limit"] == 5
    end

    test "refuses an unreadable date bound" do
      assert {:error, error} = call(AuditList, %{"from" => "ayer"})

      assert Map.get(error.data, :message) =~ "ISO-8601 expected"
    end
  end
end
