defmodule Tokengate.Repo.Migrations.AddDailyLimitToProviderModels do
  @moduledoc """
  Tope diario de consumo por oferta upstream.

    * `provider_models.daily_limit_unit` — `NULL` (sin tope), `tokens` o `usd`.
    * `provider_models.daily_limit_amount` — el monto en esa unidad: entero de
      tokens, o dólares con hasta cuatro decimales.

  El tope es de la OFERTA, no de la ruta: `model_routes` monta la misma fila
  desde N rutas y todas suman al mismo contador, porque el gasto lo produce la
  oferta y no la puerta por la que entró.

  El índice sobre `request_logs` sostiene la siembra del contador del día
  (`SUM` por oferta y día). `request_logs` es una tabla particionada nativa por
  rango: el índice se crea sobre la tabla padre con SQL crudo — Postgres lo
  propaga a cada partición existente y futura — y ahí `CONCURRENTLY` no está
  soportado, así que se crea en bloque como los demás índices de esa tabla.

  Cada paso es idempotente: la migración corre con `@disable_ddl_transaction`,
  así que un fallo a media faena deja las sentencias anteriores aplicadas y el
  reintento debe poder repetirlas.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    execute "ALTER TABLE provider_models ADD COLUMN IF NOT EXISTS daily_limit_unit varchar(255)"
    execute "ALTER TABLE provider_models ADD COLUMN IF NOT EXISTS daily_limit_amount numeric"

    # La unidad manda: sin unidad no hay monto, y con unidad el monto es
    # positivo. Es el mismo contrato que valida el changeset, pero la base no
    # deja pasar una fila inconsistente escrita por fuera del contexto.
    execute """
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'provider_models_daily_limit_shape'
      ) THEN
        ALTER TABLE provider_models
          ADD CONSTRAINT provider_models_daily_limit_shape
          CHECK (
            (daily_limit_unit IS NULL AND daily_limit_amount IS NULL)
            OR (daily_limit_unit IN ('tokens', 'usd') AND daily_limit_amount > 0)
          );
      END IF;
    END
    $$;
    """

    execute """
    CREATE INDEX IF NOT EXISTS request_logs_provider_model_inserted_at_idx
    ON request_logs (provider_model_id, inserted_at)
    """

    execute """
    COMMENT ON COLUMN request_logs.provider_model_id IS
    'Oferta upstream que sirvio la request. Sostiene el tope diario por oferta: SUM por provider_model_id en el dia UTC.'
    """
  end

  def down do
    execute "COMMENT ON COLUMN request_logs.provider_model_id IS NULL"

    execute "DROP INDEX IF EXISTS request_logs_provider_model_inserted_at_idx"

    execute "ALTER TABLE provider_models DROP CONSTRAINT IF EXISTS provider_models_daily_limit_shape"

    execute "ALTER TABLE provider_models DROP COLUMN IF EXISTS daily_limit_amount"
    execute "ALTER TABLE provider_models DROP COLUMN IF EXISTS daily_limit_unit"
  end
end
