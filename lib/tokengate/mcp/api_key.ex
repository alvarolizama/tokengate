defmodule Tokengate.MCP.ApiKey do
  @moduledoc """
  An MCP API key (`tgmc_…`). In the database lives ONLY `key_hash` (sha256
  hex, same primitive as the proxy's `api_keys`) plus `key_prefix` for
  display; the plaintext token is returned exactly once at creation and is
  never stored, logged or echoed again.

  `key_hash`, `key_prefix`, `revoked_at`, `last_used_at` are set
  programmatically by `Tokengate.MCP` — they are never castable from a form,
  so no UI path can mint, resurrect or revoke a key implicitly.

  Scopes: a list of `read` / `write` / `admin` / `pii` names; each grants
  catalogs tags (see `Tokengate.MCP.Registry`). `tool_allowlist` is `nil`
  (all granted tools) or an explicit list of tool names — a single-purpose
  key keeps its surface even when the operator enables new tools later.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @token_prefix "tgmc_"
  # "tgmc_" + base64url de 24 bytes ≈ 37 chars. El prefijo grabado (@prefix_
  # chars) es sólo display para identificar la llave en tablas y audit log.
  @prefix_chars 12

  @scoped ~w(read write admin pii)

  schema "mcp_api_keys" do
    field :name, :string
    field :key_hash, :string
    field :key_prefix, :string
    field :scopes, {:array, :string}, default: []

    field :tool_allowlist, {:array, :string}
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :created_by_user_id, :binary_id
    field :expires_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  @permitted ~w(name scopes tool_allowlist expires_at)a
  # El update NO mueve `scopes`: ampliar el alcance de una llave viva es emitir
  # otra, no editar la existente. Castearlos aquí permitía dejarla en `[]` o con
  # scopes inventados sin pasar por `validate_scopes/1`, y el audit del update
  # tampoco los registraba.
  @update_permitted ~w(name tool_allowlist expires_at)a
  @required ~w(name scopes)a

  @doc "Changeset for creating a key. Hash material is attached by the context."
  def creation_changeset(api_key, attrs) do
    api_key
    |> cast(attrs, @permitted)
    |> validate_required(@required)
    |> validate_length(:name, max: 100)
    |> validate_scopes()
    |> validate_allowlist()
    |> validate_future_expiry()
  end

  @doc "Changeset for editing display surface: name and allowlist (revocation is the revoke path)."
  def update_changeset(api_key, attrs) do
    api_key
    |> cast(attrs, @update_permitted)
    |> validate_length(:name, max: 100)
    |> validate_allowlist()
    |> validate_future_expiry()
  end

  @doc "Prefix shown to the operator (`tgmc_ab12…`)."
  def prefix_from(token) when is_binary(token) do
    token |> binary_part_prefix() |> String.slice(0, @prefix_chars)
  end

  def token_prefix, do: @token_prefix

  def scoped_values, do: @scoped

  # La llave nace con al menos un scope: una llave sin tags que concede no
  # verá nada y sólo confunde al operador ("la creé y no sale nada").
  defp validate_scopes(changeset) do
    scopes = get_field(changeset, :scopes) || []

    cond do
      scopes == [] ->
        add_error(changeset, :scopes, "must have at least one scope")

      not Enum.all?(scopes, &(&1 in @scoped)) ->
        add_error(changeset, :scopes, "unknown scope (expected one of #{inspect(@scoped)})")

      scopes != Enum.uniq(scopes) ->
        add_error(changeset, :scopes, "must not repeat a scope")

      true ->
        changeset
    end
  end

  # El allowlist restringe; no puede añadir nada, pero sí puede apuntar a
  # nombres que hoy no existen (la llave simplemente nunca los verá). Lo que
  # no se admite es una lista vacía: `nil` ya significa "todo", así que `[]`
  # sólo crearía una llave que ve y ejecuta nada — un bug del operador mejor
  # como error que como llave muda.
  defp validate_allowlist(changeset) do
    case get_field(changeset, :tool_allowlist) do
      nil ->
        changeset

      [] ->
        add_error(changeset, :tool_allowlist, "empty means nothing; use null to grant all")

      names ->
        %{changeset | changes: Map.put(changeset.changes, :tool_allowlist, Enum.uniq(names))}
    end
  end

  defp validate_future_expiry(changeset) do
    case get_field(changeset, :expires_at) do
      %DateTime{} = dt ->
        if DateTime.compare(dt, DateTime.utc_now()) == :lt do
          add_error(changeset, :expires_at, "must be in the future")
        else
          changeset
        end

      _ ->
        changeset
    end
  end

  # Slice directo por bytes: el token es ASCII de base64url, no hace falta
  # Unicode per-char.
  defp binary_part_prefix(token), do: binary_part(token, 0, min(byte_size(token), @prefix_chars))
end
