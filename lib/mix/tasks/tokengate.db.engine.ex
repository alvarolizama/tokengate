defmodule Mix.Tasks.Tokengate.Db.Engine do
  @shortdoc "Reporta el motor (PostgreSQL o AlloyDB) y el estado del columnar engine"

  @moduledoc """
  Prints which PostgreSQL the app is talking to and, on AlloyDB, whether the
  columnar engine is actually serving reads.

      mix tokengate.db.engine

  Read-only: it reads `pg_settings` and nothing else. Nothing here is needed for
  the app to work — the queries and the indexes are engine-agnostic — it is the
  one place an operator can see whether the analytical reads can lean on the
  column store.

  ## Why this is not a migration

  `google_columnar_engine.enabled` is an AlloyDB instance flag: it is set through
  `gcloud`, the console or Terraform, and turning it on restarts the instance.
  It cannot be set from SQL, so a migration that "detects AlloyDB and turns the
  feature on" is not possible — and one that tried would either do nothing or
  restart production mid-deploy. When the flag is off, this task prints the
  command to run instead.

  ## Options

      --strict   exits non-zero when the engine is off, for a preflight check
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.config", [])

    {opts, _rest, _invalid} = OptionParser.parse(args, strict: [strict: :boolean])

    # Only the Repo is needed: booting the whole app would start the Endpoint
    # and the workers just to read one catalog view.
    {:ok, _started} = Application.ensure_all_started(:ecto_sql)

    start_repo =
      if Process.whereis(Tokengate.Repo), do: :already, else: Tokengate.Repo.start_link()

    {:ok, _pid} = start_repo

    state =
      try do
        Tokengate.DB.Engine.columnar()
      after
        Tokengate.Repo.stop()
      end

    Mix.shell().info("motor:   #{state.engine}")
    Mix.shell().info("columnar: #{Tokengate.DB.Engine.summary(state)}")

    cond do
      state.engine == :postgres ->
        Mix.shell().info("""

        Nada que encender: en este motor los agregados analíticos dependen del
        plan y de los índices. Los cambios portables (lecturas sin joins en el
        agregado, presupuesto de work_mem por transacción, índices de los
        desgloses por key/usuario) son los que aplican aquí.
        """)

      state.enabled and state.scan ->
        Mix.shell().info("""

        Siguiente paso sugerido (solo lectura, para ver qué tiene la caché):

            SELECT google_columnar_engine_recommend();
            SELECT * FROM g_columnar_recommended_columns;
            SELECT * FROM g_columnar_relations WHERE relation_name LIKE 'request%';
        """)

      true ->
        Mix.shell().info("""

        Para encenderlo hay que hacerlo en la instancia, no desde el código:

            gcloud alloydb instances update INSTANCE_ID \\
              --cluster=CLUSTER_ID --region=REGION \\
              --database-flags=google_columnar_engine.enabled=on

        Con la política de bajo downtime (la de por defecto) el primario queda
        con menos de un segundo de corte y el flag aplica en unos 15 minutos.
        Después de prenderlo, la caché se puebla sola (auto-columnarización,
        cada hora) y se puede forzar con:

            SELECT google_columnar_engine_recommend();
        """)

        if opts[:strict] do
          exit({:shutdown, 1})
        end
    end
  end
end
