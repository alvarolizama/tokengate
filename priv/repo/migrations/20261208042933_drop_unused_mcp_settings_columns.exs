defmodule Tokengate.Repo.Migrations.DropUnusedMcpSettingsColumns do
  @moduledoc """
  Baja las dos columnas de `mcp_settings` que NO PODÍAN tomar efecto:

    * `session_idle_minutes` — el idle timeout real de la sesión SSE lo fija
      la configuración de la aplicación en arranque
      (`lib/tokengate/application.ex`, `session_idle_timeout`) y no se banca
      cambios en caliente: mover la columna no movía el timeout.
    * `public_base_url` — la URL pública ya vive en `config/runtime.exs`
      (`TOKENGATE_PUBLIC_URL`) y `config/runtime.exs` no lee esta columna.

  Una columna que no puede tomar efecto es PEOR que ninguna: promete al
  operador un control que no existe (se configura y simplemente no pasa
  nada). Si la pantalla de settings (S4) llega a necesitar `public_base_url`,
  se re-agrega en esa migración, no antes.

  `remove` con tipo dentro de `change` es reversible: Ecto sabe re-agregar
  ambas columnas con sus tipos al girar atrás.
  """

  use Ecto.Migration

  def change do
    alter table(:mcp_settings) do
      remove :session_idle_minutes, :integer
      remove :public_base_url, :string
    end
  end
end
