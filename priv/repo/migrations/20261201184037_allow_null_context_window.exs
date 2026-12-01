defmodule Tokengate.Repo.Migrations.AllowNullContextWindow do
  use Ecto.Migration

  # El context window sólo lo lee el camino de chat: `SmartRouter.Engine`
  # filtra candidatos comparando la ventana con los tokens del prompt, y un
  # valor nulo significa "no filtres". Para `stt`, `tts` e `image` la ventana
  # no existe, así que exigirla en la base obligaba a inventar un número que
  # después se pintaba como "8K ctx" en la lista de modelos.
  #
  # Metadata-only: `DROP NOT NULL` no reescribe la tabla.
  def change do
    alter table(:models) do
      modify :context_window, :integer, null: true
    end
  end
end
