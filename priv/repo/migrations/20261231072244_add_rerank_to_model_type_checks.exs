defmodule Tokengate.Repo.Migrations.AddRerankToModelTypeChecks do
  use Ecto.Migration

  # Outside a single wrapping transaction so each DROP/ADD NOT VALID releases
  # its ACCESS EXCLUSIVE lock immediately and `VALIDATE CONSTRAINT` only holds
  # SHARE UPDATE EXCLUSIVE on each table during the scan.
  @disable_ddl_transaction true

  @targets [
    {"models", "models_model_type_check"},
    {"provider_models", "provider_models_model_type_check"}
  ]

  @with_rerank ~w(llm embedding decision stt tts image rerank)
  @previous ~w(llm embedding decision stt tts image)

  def up do
    for {table, constraint} <- @targets do
      set_model_type_check(table, constraint, @with_rerank)
    end
  end

  def down do
    # Demote `rerank` rows before narrowing the CHECK so `ecto.rollback` is
    # reversible after rerank models/offers exist (mirrors the repo's prior
    # `w14_rerank_model_type` migration policy).
    execute("UPDATE provider_models SET model_type = 'llm' WHERE model_type = 'rerank';")
    execute("UPDATE models SET model_type = 'llm' WHERE model_type = 'rerank';")

    for {table, constraint} <- @targets do
      set_model_type_check(table, constraint, @previous)
    end
  end

  # Additive on `up` (touches no rows). `NOT VALID` + `VALIDATE CONSTRAINT` with
  # `@disable_ddl_transaction true` avoids holding an ACCESS EXCLUSIVE lock
  # during the full table scan (still ends fully validated).
  defp set_model_type_check(table, constraint, types) do
    quoted = Enum.map_join(types, ", ", &"'#{&1}'::character varying")

    execute("ALTER TABLE #{table} DROP CONSTRAINT IF EXISTS #{constraint};")

    execute("""
    ALTER TABLE #{table}
    ADD CONSTRAINT #{constraint}
    CHECK (((model_type)::text = ANY ((ARRAY[#{quoted}])::text[])))
    NOT VALID;
    """)

    execute("ALTER TABLE #{table} VALIDATE CONSTRAINT #{constraint};")
  end
end
