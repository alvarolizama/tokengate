defmodule Tokengate.MCP.RegistryTest do
  @moduledoc """
  The registry is the contract between the docs catalog (§4), the plug's
  gating and the screen: names, families, tags, confirmation phrases and the
  announcement rule (`implemented?/1`) get pinned here, so a new entry that
  misses a tag or a phrase does not slip into clients silently.
  """

  use ExUnit.Case, async: true

  alias Tokengate.MCP.Registry

  describe "catalog shape" do
    test "carries the 46 rows the doc's tables list (the doc text says 44: delta reported, not hidden)" do
      tools = Registry.all()
      assert length(tools) == 46
    end

    test "names are unique and follow the tokengate_familia__accion convention" do
      tools = Registry.all()
      names = Enum.map(tools, & &1.name)

      assert names == Enum.uniq(names)

      for name <- names do
        assert Regex.match?(~r/^tokengate_[a-z]+__[a-z0-9_]+$/, name),
               "bad catalog name: #{name}"
      end
    end

    test "every entry declares a known family and at least one tag, all catalog tags are granted by admin" do
      granted = Registry.scope_tags("admin")

      for tool <- Registry.all() do
        assert tool.family in Registry.families(),
               "unknown family #{inspect(tool.family)} on #{tool.name}"

        assert tool.tags != [] and Enum.all?(tool.tags, &(&1 in granted)),
               "#{tool.name} carries a tag outside the scope hierarchy: #{inspect(tool.tags)}"

        assert is_binary(tool.title) and tool.title != ""
      end
    end

    test "per-family row counts match the doc's sum (analytics 14, requests 5, subjects 6, config 8, maintenance 7, rest 6)" do
      counts =
        Registry.all()
        |> Enum.frequencies_by(& &1.family)
        |> Map.new()

      assert counts == %{
               analytics: 14,
               requests: 5,
               subjects: 6,
               providers: 3,
               models: 2,
               router: 2,
               catalog: 1,
               maintenance: 7,
               health: 4,
               alerts: 1,
               audit: 1
             }
    end
  end

  describe "announcement rule" do
    test "only tools whose module exists AND loads are implemented" do
      implemented = Registry.implemented()
      names = Enum.map(implemented, & &1.name)

      # La regla es de RELACIÓN, no una lista congelada: afirmar los nombres
      # exactos rompe la prueba cada vez que entra una familia nueva.
      assert names != []
      assert "tokengate_health__status" in names

      for tool <- implemented do
        assert is_atom(tool.module)
        assert Code.ensure_loaded?(tool.module)
      end

      # Lo que no tiene módulo es catálogo declarado: vive en la lista pero no
      # se anuncia, y `implemented?/1` lo rechaza.
      pending = Registry.all() -- implemented

      assert Enum.all?(pending, &is_nil(&1.module))
      assert Enum.all?(pending, &(not Registry.implemented?(&1)))
    end

    test "get/1 answers nil for unknown names instead of raising" do
      assert Registry.get("tokengate_maintenance__flush_cache")
      assert Registry.get("tokengate_not__even_close") == nil
      assert Registry.get(nil) == nil
    end
  end

  describe "scope grants" do
    test "read is closed inside write, write inside admin" do
      read = MapSet.new(Registry.scope_tags("read"))
      write = MapSet.new(Registry.scope_tags("write"))
      admin = MapSet.new(Registry.scope_tags("admin"))

      assert MapSet.subset?(read, write)
      assert MapSet.subset?(write, admin)
    end

    test "pii is orthogonal and concedes reading" do
      assert Registry.scope_tags("pii") == [:read, :pii]
    end

    test "grants/1 is the union" do
      assert MapSet.equal?(Registry.grants(["read", "pii"]), MapSet.new([:read, :pii]))

      assert MapSet.equal?(
               Registry.grants(["admin"]),
               MapSet.new([:read, :write, :destructive, :pii])
             )

      assert MapSet.equal?(Registry.grants([]), MapSet.new([]))
    end
  end

  describe "destructive confirmation phrases" do
    test "every destructive tool declares the exact phrase the panel demands" do
      destructive = Enum.filter(Registry.all(), &Registry.destructive?/1)

      assert Enum.map(destructive, & &1.name) == [
               "tokengate_maintenance__rebuild_rollup",
               "tokengate_maintenance__purge_logs",
               "tokengate_maintenance__reset_counters",
               "tokengate_maintenance__reset_sticky"
             ]

      for tool <- destructive do
        assert is_binary(tool.confirm) and tool.confirm != "",
               "#{tool.name} is destructive without a confirmation phrase"
      end
    end
  end
end
