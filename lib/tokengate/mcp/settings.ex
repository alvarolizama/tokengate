defmodule Tokengate.MCP.Settings do
  @moduledoc """
  Singleton row of MCP server settings (fixed `id = 1`, same pattern as the
  other instance-wide settings tables).

    * `enabled` — the global kill switch. Evaluated **per request** (with a
      short-lived cache in `Tokengate.MCP.Cache`, never at session setup):
      turning the switch off makes the very next `tools/call` fail even
      inside an already-open SSE session.
    * `mode` — `"read_only"` degrades every `:write`/`:destructive` tool to
      an error even when the key's scope would grant it; `"read_write"` is
      the only value that lets them through.
    * `rate_limit_per_min` — calls allowed per key per window
      (`Tokengate.MCP.Auth`).
    * `allowed_cidrs` — optional source-IP restriction; empty means no
      restriction. It is ENFORCED per request by `TokengateWeb.Plugs.MCPAuth`
      (after the subject resolves, before tool gating): una columna que no
      lee el plug es deuda, no configuración.
    * `tool_default_enabled` — default for catalog tools with no explicit
      `Tokengate.MCP.ToolSetting` row.

  `enabled_at_boot` (config) is the ceiling: the operator's switch can only
  lower it, never raise it.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @singleton_id 1

  @modes ~w(read_only read_write)

  schema "mcp_settings" do
    field :enabled, :boolean, default: true
    field :mode, :string, default: "read_only"
    field :rate_limit_per_min, :integer, default: 120
    field :allowed_cidrs, {:array, :string}, default: []
    # `session_idle_minutes` y `public_base_url` se quitaron a propósito:
    # ninguno puede tomar efecto — el idle timeout real vive en la config de
    # la aplicación (`lib/tokengate/application.ex`, sesión SSE fijada en
    # arranque) y la URL pública en `config/runtime.exs`
    # (TOKENGATE_PUBLIC_URL) — y una columna que no tiene lector solo
    # promete control que no existe. Si la pantalla de settings (S4) llega a
    # usar `public_base_url`, se vuelve a agregar en ese momento, no antes.
    field :tool_default_enabled, :boolean, default: true
    field :updated_by_user_id, :binary_id
    # Marcas de auditoría (cuándo se movió el switch y en qué dirección);
    # se escriben por programa junto con la escritura auditada.
    field :disabled_at, :utc_datetime
    field :enabled_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  @permitted ~w(mode rate_limit_per_min allowed_cidrs tool_default_enabled)a

  @doc false
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, @permitted)
    |> validate_inclusion(:mode, @modes)
    |> validate_number(:rate_limit_per_min, greater_than: 0)
  end

  @doc "Changeset that moves the kill switch; timestamps set by the context."
  def switch_changeset(%__MODULE__{} = settings, enabled) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    settings
    |> change()
    |> put_change(:enabled, enabled)
    |> put_change(
      if(enabled, do: :enabled_at, else: :disabled_at),
      now
    )
    |> unique_switch_guard()
  end

  # Un operador que pulsa el switch dos veces seguidas no debería ver un
  # changeset vacío que se caiga silenciosamente: si el valor no cambia, no
  # hay escritura (ni entrada nueva de audit log).
  defp unique_switch_guard(changeset) do
    enabled = get_field(changeset, :enabled)
    current = changeset.data.enabled

    if enabled == current do
      add_error(changeset, :enabled, "already #{if(enabled, do: "enabled", else: "disabled")}")
    else
      changeset
    end
  end

  @doc "Fixed primary key of the singleton row."
  def singleton_id, do: @singleton_id
end
