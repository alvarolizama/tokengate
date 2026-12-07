defmodule Tokengate.Repo.Migrations.AddCostSourceToRequestLogs do
  @moduledoc """
  `request_logs.cost_source` — la procedencia del costo en la propia fila.

  `provider_cost_usd` es la única dimensión de dinero y su `$0` significaba
  tres cosas a la vez: el upstream reportó cero, el upstream calló y no había
  tarifas (`unpriced`), o no hubo llamada facturable que cobrar (cache hit,
  error, rechazo de gate — `none`). Este hecho del momento se descartaba en el
  cálculo y no se podía reconstruir después con un join a la configuración de
  hoy sin reescribir la historia.

  ## Valores (cerrado por CHECK)

    * `upstream`   — el upstream reportó el monto (incluido un `0` explícito).
    * `manual`     — calculado con tarifa manual, aunque el monto salga `0`
      (tarifa en cero o cantidad cero).
    * `unpriced`   — falta la tarifa completa (o el costo reportado venía
      involable): monto `0` sin precio conocido.
    * `none`       — no hubo llamada facturable (cache hit, error, rechazo de
      gate, fallback caído): monto `0` porque nada se cobró.

  ## `NULL` es honesto

  Las filas anteriores a la columna quedan en `NULL` y NO se re-etiquetan (no
  se backfillean): la columna desaparece sola con la retención de 90 días.

  ## Restricción e índice

  El CHECK entra con `NOT VALID` y se valida después: sobre la tabla
  particionada, la validación no re-escanea las particiones viejas para
  bloquear la escritura. El índice parcial de las filas `unpriced`
  (`inserted_at`) es la única lectura nueva prevista: es el monitoreo de la
  fracción de tráfico que sigue sin precio. No hay FK ni columna de dinero
  nueva — la procedencia acompaña al monto, no lo duplica ni lo estima.

  Reversible: `down/0` suelta el índice, el CHECK y la columna.
  """

  use Ecto.Migration

  @cost_source_check :request_logs_cost_source_check
  @unpriced_index :request_logs_cost_source_unpriced_idx

  def up do
    alter table(:request_logs) do
      add :cost_source, :varchar, size: 20
    end

    # En la tabla particionada: Postgres lo propaga a cada partición, presente
    # y futura. `NOT VALID` evita el escaneo de validación sobre el histórico;
    # VALIDATE que sigue chequea sólo los datos nuevos sin bloquear.
    execute(
      "ALTER TABLE request_logs ADD CONSTRAINT #{atom_to_name(@cost_source_check)} " <>
        "CHECK (cost_source IN ('upstream', 'manual', 'unpriced', 'none')) NOT VALID"
    )

    execute("ALTER TABLE request_logs VALIDATE CONSTRAINT #{atom_to_name(@cost_source_check)}")

    # Índice parcial en el padre: lo hereda cada partición con cero
    # amplificación de escritura para el tráfico que declara su procedencia.
    # Es el monitoreo del tráfico sin precio, filtrado por ventana temporal.
    create index(:request_logs, [:inserted_at],
             where: "cost_source = 'unpriced'",
             name: @unpriced_index
           )
  end

  def down do
    drop index(:request_logs, [:inserted_at], name: @unpriced_index)

    execute(
      "ALTER TABLE request_logs DROP CONSTRAINT IF EXISTS #{atom_to_name(@cost_source_check)}"
    )

    alter table(:request_logs) do
      remove :cost_source
    end
  end

  defp atom_to_name(atom) when is_atom(atom), do: Atom.to_string(atom)
end
