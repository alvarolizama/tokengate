defmodule Tokengate.Repo.Migrations.CreateMcpToolSettings do
  @moduledoc """
  Switch por tool del catálogo MCP. Fila ausente = `mcp_settings.
  tool_default_enabled`: la tabla sólo guarda decisiones del operador, no el
  default (así un rollout del catálogo hereda el default sin backfill).

  Tabla separada en vez de un map en settings porque cada fila lleva su
  `updated_by_user_id` y su diff individual en el audit log.
  """

  use Ecto.Migration

  def change do
    create table(:mcp_tool_settings, primary_key: false) do
      add :id, :binary_id, primary_key: true, autogenerate: true

      # FK lógica al `Tokengate.MCP.Registry`: el nombre del catálogo
      # (`familia__accion`). Un nombre que ya no existe en el registro queda
      # huérfano, no es error.
      add :tool_name, :string, null: false, size: 64
      add :enabled, :boolean, null: false
      add :updated_by_user_id, :binary_id

      timestamps(type: :utc_datetime)
    end

    create unique_index(:mcp_tool_settings, [:tool_name])
  end
end
