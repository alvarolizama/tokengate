defmodule Tokengate.Repo.Migrations.PrefixMcpToolNames do
  use Ecto.Migration

  # El catálogo pasó de `familia__accion` a `tokengate_familia__accion` (corte
  # limpio, sin ventana de alias). El registro y el server ya exponen el nombre
  # nuevo, pero hay dos lugares donde el nombre viejo quedó *guardado*:
  #
  #   * `mcp_api_keys.tool_allowlist` — un arreglo de nombres por llave.
  #   * `mcp_tool_settings.tool_name` — el switch por tool, con índice único.
  #
  # Sin esta migración no se rompe nada visible: el allowlist no valida contra
  # el registro, así que la llave simplemente deja de coincidir con ningún tool
  # y **ve el catálogo vacío**; y un switch huérfano deja el tool nuevo en su
  # default. Los dos fallan en silencio, que es la peor forma de fallar.
  #
  # `left(x, 10) = 'tokengate_'` en vez de `LIKE 'tokengate_%'`: en LIKE el `_`
  # es comodín de un carácter y `tokengate_%` también casaría `tokengateX…`.
  # Es idempotente por construcción (lo ya prefijado se salta), así que correrla
  # dos veces no duplica el prefijo.

  @prefix "tokengate_"
  @prefix_len 10

  def up do
    # Cada elemento del arreglo, conservando el orden original.
    execute("""
    UPDATE mcp_api_keys AS k
       SET tool_allowlist = sub.renamed
      FROM (
            SELECT k2.id,
                   array_agg(
                     CASE
                       WHEN left(t.name, #{@prefix_len}) = '#{@prefix}' THEN t.name
                       ELSE '#{@prefix}' || t.name
                     END
                     ORDER BY t.ord
                   ) AS renamed
              FROM mcp_api_keys AS k2,
                   unnest(k2.tool_allowlist) WITH ORDINALITY AS t(name, ord)
             WHERE k2.tool_allowlist IS NOT NULL
               AND array_length(k2.tool_allowlist, 1) > 0
             GROUP BY k2.id
           ) AS sub
     WHERE k.id = sub.id
    """)

    execute("""
    UPDATE mcp_tool_settings
       SET tool_name = '#{@prefix}' || tool_name
     WHERE left(tool_name, #{@prefix_len}) <> '#{@prefix}'
    """)
  end

  def down do
    execute("""
    UPDATE mcp_api_keys AS k
       SET tool_allowlist = sub.renamed
      FROM (
            SELECT k2.id,
                   array_agg(
                     CASE
                       WHEN left(t.name, #{@prefix_len}) = '#{@prefix}' THEN substr(t.name, #{@prefix_len + 1})
                       ELSE t.name
                     END
                     ORDER BY t.ord
                   ) AS renamed
              FROM mcp_api_keys AS k2,
                   unnest(k2.tool_allowlist) WITH ORDINALITY AS t(name, ord)
             WHERE k2.tool_allowlist IS NOT NULL
               AND array_length(k2.tool_allowlist, 1) > 0
             GROUP BY k2.id
           ) AS sub
     WHERE k.id = sub.id
    """)

    execute("""
    UPDATE mcp_tool_settings
       SET tool_name = substr(tool_name, #{@prefix_len + 1})
     WHERE left(tool_name, #{@prefix_len}) = '#{@prefix}'
    """)
  end
end
