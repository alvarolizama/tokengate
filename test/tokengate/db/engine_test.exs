defmodule Tokengate.DB.EngineTest do
  @moduledoc """
  Engine detection: the pure classifier that decides, from `pg_settings` rows,
  whether the columnar engine can serve reads. Detection itself is a catalog
  read and is exercised against the test database (a plain PostgreSQL), which is
  exactly the negative case the app has to handle.
  """

  # DataCase: the last describe reads `pg_settings` through the sandbox
  # connection, and the pure classifier stays here so the whole module tells
  # one story (no AlloyDB, no columnar engine).
  use Tokengate.DataCase, async: false

  alias Tokengate.DB.Engine

  defp row(suffix, setting),
    do: %{name: "google_columnar_engine." <> suffix, setting: setting}

  describe "classify/1" do
    test "engine on and scan on is the usable state" do
      state = Engine.classify([row("enabled", "on"), row("enable_columnar_scan", "on")])

      assert state.engine == :alloydb
      assert state.available
      assert state.enabled
      assert state.scan
      assert Engine.summary(state) =~ "ACTIVO"
    end

    test "enabled but scan off means the cache exists and is not used" do
      state = Engine.classify([row("enabled", "on"), row("enable_columnar_scan", "off")])

      assert state.enabled
      refute state.scan
      assert Engine.summary(state) =~ "SIN usarse"
    end

    test "no settings at all is reported as unavailable, not as usable" do
      state = Engine.classify([])

      refute state.available
      refute state.enabled
      assert Engine.summary(state) =~ "sin los parámetros"
    end

    test "memory is parsed as an integer and a missing value stays nil" do
      assert Engine.classify([row("memory_size_in_mb", "4096")]).memory_mb == 4096
      assert Engine.classify([row("memory_size_in_mb", "")]).memory_mb == nil
      assert Engine.classify([]).memory_mb == nil
    end

    test "vectorized join is off by default" do
      refute Engine.classify([row("enabled", "on")]).vectorized_join
      assert Engine.classify([row("enable_vectorized_join", "on")]).vectorized_join
    end
  end

  describe "engine/0 on the test database" do
    test "a plain PostgreSQL reports :postgres and no columnar engine" do
      assert Engine.engine() == :postgres

      state = Engine.columnar()
      assert state.engine == :postgres
      refute state.available
      refute state.enabled
      assert Engine.summary(state) =~ "sin columnar engine"
    end
  end
end
