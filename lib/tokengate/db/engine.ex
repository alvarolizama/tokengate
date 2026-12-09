defmodule Tokengate.DB.Engine do
  @moduledoc """
  Which PostgreSQL is under the app, and whether the AlloyDB columnar engine is
  usable.

  This exists because the same deployment scheme runs on both: a plain
  PostgreSQL instance and an AlloyDB cluster. The queries, the indexes and the
  retention policy are engine-agnostic on purpose — nothing in this module is
  required for correctness — but knowing the engine lets an operator see, in one
  command, whether the analytical reads can lean on the column store.

  ## How the engine is detected

  AlloyDB registers its own parameters (`google_*`, `alloydb.*`) in
  `pg_settings`; plain PostgreSQL does not. That catalog read works on any
  PostgreSQL-compatible server and needs no extension.

  ## Why the columnar engine is NOT turned on from here

  `google_columnar_engine.enabled` is an AlloyDB *instance flag*, set through
  `gcloud`/console/Terraform, and turning it on restarts the instance. It cannot
  be set from SQL, so it cannot live in an Ecto migration: a migration that
  silently does nothing on one engine and restarts the database on the other is
  not a migration, it is a trap. `Tokengate.DB.Engine.columnar/0` reports the
  state and `mix tokengate.db.engine` prints the exact command when it is off.
  """

  alias Tokengate.Repo

  @columnar_prefix "google_columnar_engine."

  @type engine :: :alloydb | :postgres

  @type columnar :: %{
          engine: engine(),
          available: boolean(),
          enabled: boolean(),
          scan: boolean(),
          memory_mb: non_neg_integer() | nil,
          vectorized_join: boolean()
        }

  @doc """
  The engine serving the current connection.
  """
  @spec engine() :: engine()
  def engine do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_settings " <>
          "WHERE name LIKE 'google\\_%' OR name LIKE 'alloydb.%'"
      )

    if count > 0, do: :alloydb, else: :postgres
  end

  @doc """
  The columnar engine's state on this instance.

  `:available` says the parameters exist at all (i.e. the server is AlloyDB);
  `:enabled` and `:scan` are the two flags that both have to be on for the
  engine to actually serve reads.
  """
  @spec columnar() :: columnar()
  def columnar do
    case engine() do
      :postgres ->
        %{
          engine: :postgres,
          available: false,
          enabled: false,
          scan: false,
          memory_mb: nil,
          vectorized_join: false
        }

      :alloydb ->
        classify(fetch_columnar_settings())
    end
  end

  @doc """
  Classifies a list of `%{name: ..., setting: ...}` rows — the pure half of
  `columnar/0`, so it can be exercised without an AlloyDB instance.
  """
  @spec classify([map()]) :: columnar()
  def classify(settings) when is_list(settings) do
    values =
      Map.new(settings, fn row ->
        {String.replace_prefix(row.name, @columnar_prefix, ""), row.setting}
      end)

    %{
      engine: :alloydb,
      available: map_size(values) > 0,
      enabled: values["enabled"] == "on",
      scan: values["enable_columnar_scan"] == "on",
      memory_mb: to_integer(values["memory_size_in_mb"]),
      vectorized_join: values["enable_vectorized_join"] == "on"
    }
  end

  @doc """
  One-line verdict, for logs and for the mix task.
  """
  @spec summary(columnar()) :: String.t()
  def summary(%{engine: :postgres}) do
    "PostgreSQL sin columnar engine: las lecturas analíticas dependen de índices y del plan del planner"
  end

  def summary(%{available: false} = state) do
    "AlloyDB sin los parámetros del columnar engine (¿versión sin soporte?): #{inspect(state)}"
  end

  def summary(%{enabled: true, scan: true} = state) do
    "AlloyDB con columnar engine ACTIVO (#{state.memory_mb || "auto"} MiB, vectorized_join: #{state.vectorized_join})"
  end

  def summary(%{enabled: true, scan: false}) do
    "AlloyDB con el columnar engine encendido pero SIN usarse: `google_columnar_engine.enable_columnar_scan` está en off"
  end

  def summary(%{enabled: false}) do
    "AlloyDB con el columnar engine APAGADO: `google_columnar_engine.enabled` está en off"
  end

  defp fetch_columnar_settings do
    %{rows: rows} =
      Repo.query!(
        "SELECT name, setting FROM pg_settings WHERE name LIKE $1 ORDER BY name",
        ["#{@columnar_prefix}%"]
      )

    Enum.map(rows, fn [name, setting] -> %{name: name, setting: setting} end)
  end

  defp to_integer(nil), do: nil

  defp to_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _other -> nil
    end
  end
end
