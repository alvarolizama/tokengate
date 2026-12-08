defmodule Tokengate.Repo.Migrations.CreateMcpSettings do
  @moduledoc """
  Singleton `id = 1` de ajustes del servidor MCP (mismo patrón que
  `notification_settings`): kill switch global, modo de lectura/escritura,
  rate limit por llave, IP allowlist y default de tools nuevos.

  El INSERT fuerza la fila 1 y el default del PK (`default: 1`) hace que una
  segunda inserta colisione: el singleton es una garantía de la tabla, no una
  convención del código.
  """

  use Ecto.Migration

  def change do
    create table(:mcp_settings, primary_key: false) do
      add :id, :integer, primary_key: true, default: 1

      # default TRUE a propósito: el techo duro del MCP es `enabled_at_boot`
      # (env, default false), y ese techo no se puede abrir desde la base.
      # Una instalación que decidió exponer el MCP con la env var no debe
      # necesitar además un INSERT manual para que el servidor pueda hablar.
      add :enabled, :boolean, null: false, default: true
      # `read_only` degrada todo tool :write/:destructive a error aunque la
      # llave tenga scope; `read_write` es el único valor que las deja pasar.
      add :mode, :string, null: false, default: "read_only"
      add :rate_limit_per_min, :integer, null: false, default: 120
      add :allowed_cidrs, {:array, :string}, null: false, default: []
      add :session_idle_minutes, :integer, default: 10
      add :public_base_url, :string
      add :tool_default_enabled, :boolean, null: false, default: true
      add :updated_by_user_id, :binary_id
      add :disabled_at, :utc_datetime
      add :enabled_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    execute(
      "INSERT INTO mcp_settings (id, enabled, mode, inserted_at, updated_at) " <>
        "VALUES (1, TRUE, 'read_only', NOW(), NOW())",
      "DELETE FROM mcp_settings"
    )
  end
end
