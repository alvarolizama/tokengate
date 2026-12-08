defmodule Tokengate.MCP.ToolDefaultsTest do
  @moduledoc """
  The family policy behind the per-tool switches: `maintenance` starts OFF and
  everything else starts ON, the operator's explicit row always wins, and the
  global `tool_default_enabled` stays the ceiling.

  This is the contract `docs/mcp.md` §4.6 states in prose — here it is as code,
  because a docstring promising a default that the code does not apply is just a
  wish. The four destructive tools living in `maintenance` are the reason: an
  agent that reaches the catalog on day one should not find `purge_logs` in its
  tool list unless a human decided it should.
  """

  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.MCP
  alias Tokengate.MCP.{Settings, ToolSetting}
  alias Tokengate.Repo

  defp user_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        "email" => "mcp-defaults#{System.unique_integer([:positive])}@example.com",
        "name" => "Defaults User",
        "password" => "ValidPassword123",
        "global_role" => "admin"
      })

    user
  end

  # Una llave admin sin allowlist: el sujeto con más alcance posible.
  defp admin_subject, do: %{tags: Tokengate.MCP.Registry.grants(["admin"]), allowlist: nil}

  describe "family policy" do
    test "maintenance nace apagada; el resto nace prendido" do
      # Ninguna fila explícita: puro default.
      assert MCP.enabled_tools_map() == %{}

      for tool <- [
            "tokengate_maintenance__status",
            "tokengate_maintenance__purge_logs",
            "tokengate_maintenance__rebuild_rollup",
            "tokengate_maintenance__reset_counters",
            "tokengate_maintenance__reset_sticky",
            "tokengate_maintenance__flush_cache",
            "tokengate_maintenance__refresh_catalog"
          ] do
        refute MCP.tool_enabled?(tool), "#{tool} debería nacer apagada"
      end

      for tool <- [
            "tokengate_analytics__period_summary",
            "tokengate_requests__list",
            "tokengate_health__status",
            "tokengate_subjects__list"
          ] do
        assert MCP.tool_enabled?(tool), "#{tool} debería nacer prendida"
      end
    end

    test "la política se aplica sobre la familia del registro, no sobre el tag" do
      # `tokengate_maintenance__status` es de solo lectura y aun así nace apagada: la
      # familia manda, y el operador la prende cuando va a mantener.
      assert %{tags: [:read], family: :maintenance} =
               Tokengate.MCP.Registry.get("tokengate_maintenance__status")

      refute MCP.tool_enabled?("tokengate_maintenance__status")

      # Y `tokengate_catalog__state`, también de lectura pero de otra familia, nace prendida.
      assert %{tags: [:read], family: :catalog} =
               Tokengate.MCP.Registry.get("tokengate_catalog__state")

      assert MCP.tool_enabled?("tokengate_catalog__state")
    end
  end

  describe "layers" do
    test "la fila explícita del operador gana sobre la política de familia" do
      user = user_fixture()

      refute MCP.tool_enabled?("tokengate_maintenance__purge_logs")

      {:ok, _} = MCP.set_tool_enabled("tokengate_maintenance__purge_logs", true, user)

      assert MCP.tool_enabled?("tokengate_maintenance__purge_logs")
      # Y solo esa: prender una no prende la familia.
      refute MCP.tool_enabled?("tokengate_maintenance__rebuild_rollup")

      # La decisión queda guardada y auditada como del operador.
      assert Repo.get_by(ToolSetting, tool_name: "tokengate_maintenance__purge_logs").enabled
    end

    test "el default global es el techo: apagado, nada sin fila explícita se prende" do
      user = user_fixture()

      # `tool_default_enabled` no tiene setter público (nadie lo mueve desde la
      # UI todavía): se escribe por el changeset del contexto, como lo haría un
      # futuro panel de settings.
      Repo.get!(Settings, Settings.singleton_id())
      |> Settings.changeset(%{tool_default_enabled: false})
      |> Repo.update!()

      refute MCP.tool_enabled?("tokengate_analytics__period_summary")
      refute MCP.tool_enabled?("tokengate_requests__list")

      # Una fila explícita sigue ganando sobre el techo global: es la decisión
      # del humano, no un descuido.
      {:ok, _} = MCP.set_tool_enabled("tokengate_requests__list", true, user)
      assert MCP.tool_enabled?("tokengate_requests__list")
      refute MCP.tool_enabled?("tokengate_analytics__period_summary")
    end

    test "un nombre fuera del catálogo nunca se enciende por descuido" do
      refute MCP.tool_enabled?("tokengate_no_existe__inventado")
      refute MCP.tool_enabled?("tokengate_maintenance__no_existe")
    end
  end

  describe "what the agent actually sees" do
    test "con read_write y sin tocar nada, maintenance queda fuera del catálogo" do
      user = user_fixture()
      {:ok, _} = MCP.set_server_mode("read_write", user)

      visible = MCP.visible_tools(admin_subject()) |> Enum.map(& &1.name)

      # Las de lectura del resto del catálogo sí están...
      assert "tokengate_analytics__period_summary" in visible
      assert "tokengate_requests__list" in visible
      assert "tokengate_health__status" in visible

      # ...y ninguna de maintenance, ni la de solo lectura.
      refute "tokengate_maintenance__status" in visible
      refute "tokengate_maintenance__purge_logs" in visible

      # Y las cuatro destructivas, ninguna es alcanzable de entrada.
      destructivas =
        Tokengate.MCP.Registry.all() |> Enum.filter(&Tokengate.MCP.Registry.destructive?/1)

      assert length(destructivas) == 4
      for tool <- destructivas, do: refute(tool.name in visible)
    end

    test "prenderla a conciencia la devuelve, con su frase de confirmación intacta" do
      user = user_fixture()
      {:ok, _} = MCP.set_server_mode("read_write", user)
      {:ok, _} = MCP.set_tool_enabled("tokengate_maintenance__purge_logs", true, user)

      visible = MCP.visible_tools(admin_subject()) |> Enum.map(& &1.name)
      assert "tokengate_maintenance__purge_logs" in visible

      # Visible no es ejecutable: sin la frase responde bad_confirm, no :ok.
      assert {:error, :bad_confirm} =
               MCP.tool_visible?(admin_subject(), "tokengate_maintenance__purge_logs", %{})

      assert :ok =
               MCP.tool_visible?(admin_subject(), "tokengate_maintenance__purge_logs", %{
                 "confirm" => "PURGE"
               })
    end
  end
end
