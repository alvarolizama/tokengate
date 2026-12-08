defmodule Tokengate.Repo.Migrations.AddReadOnlyOperatorToUsers do
  use Ecto.Migration

  def change do
    alter table(:users) do
      # Operador de solo lectura: abre /stats y /operations/monitoring con
      # alcance de toda la organización, pero no puede escribir en ninguna
      # sección. Es un permiso aparte de `global_role` a propósito: el rol
      # "admin" implica escritura en todo, así que un admin de solo lectura no
      # existe. `false` (el default) mantiene el comportamiento actual.
      add :read_only_operator, :boolean, null: false, default: false
    end
  end
end
