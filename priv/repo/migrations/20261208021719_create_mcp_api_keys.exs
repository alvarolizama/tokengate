defmodule Tokengate.Repo.Migrations.CreateMcpApiKeys do
  @moduledoc """
  Llaves del servidor MCP con prefijo `tgmc_`. En base vive SOLO el hash
  sha256 (mismo primitivo que `api_keys.key_hash` del proxy) y un prefijo
  para identificarlas; el texto plano se emite una sola vez al crear.

  Su propia tabla en vez de reusar `api_keys`: una key del proxy y una key
  MCP no comparten radio de explosión (una `tg-` nunca abre `/mcp` y una
  `tgmc_` nunca llega al `/v1`; `ProxyPreAuth` ya rechaza el formato).
  """

  use Ecto.Migration

  def change do
    create table(:mcp_api_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true, autogenerate: true

      add :name, :string, null: false, size: 100
      add :key_hash, :string, null: false, size: 64
      # Prefijo corto (`tgmc_ab12…`) para reproducir la llave en tablas y
      # audit log sin por eso guardar el token.
      add :key_prefix, :string, null: false, size: 16

      # Scope propio del MCP, NO el del proxy: lista de `read`/`write`/`admin`
      # ortogonal. Cada scope concede tags sobre el catálogo (ver Registry).
      add :scopes, {:array, :string}, null: false, default: []
      # `nil` = todas las tools que su scope concede; lista = sólo esas.
      add :tool_allowlist, {:array, :string}

      # `revoked_at`, `last_used_at` y `created_by_user_id` se fijan por
      # programa desde el contexto `Tokengate.MCP` (nunca por `cast`): la
      # revocación es una decisión del operador/agente, no un form.
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime
      # nilify_all: borrar al admin de la UI no debe arrastrar la fila (la
      # llave puede seguir viva sin dueño humano).
      add :created_by_user_id, :binary_id

      add :expires_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create unique_index(:mcp_api_keys, [:key_hash])
    create index(:mcp_api_keys, [:created_by_user_id])
    create index(:mcp_api_keys, [:last_used_at])
  end
end
