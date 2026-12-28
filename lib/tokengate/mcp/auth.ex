defmodule Tokengate.MCP.Auth do
  @moduledoc """
  Resolves a presented bearer token into the MCP subject the gate enforces
  against, with the same building blocks the proxy already uses: the sha256
  hashing of `Accounts.hash_api_key/1`, the delegated ETS cache
  (`Tokengate.MCP.Cache`) and the fixed-window counters of
  `TokengateWeb.Plugs.LoginRateLimit.TableKeeper`.

  ## Resolution

  `resolve/1` runs the funnel:

    1. a `tg-…` token is a **proxy** key — it must not even pay a hash
       lookup or a DB read: `/mcp` and `/v1` are different blast radii
       ("una llave `tg-` del proxy nunca autentica `/mcp`", docs/mcp.md
       §2.2);
    2. the hash is looked up in the cache first; the miss fetches the DB row;
    3. a row with `revoked_at` set or past `expires_at` answers invalid, and
       the invalid answer is never cached (the DB had to check once); a
       revocation ALSO evicts the cached entry because the context
       invalidates it explicitly;
    4. success assembles the subject map: the key, the union of tags its
       scopes grant (`Tokengate.MCP.Registry.scope_tags/1`) and its tool
       allowlist.

  `last_used_at` is throttled to one write per minute: the cached entry
  carries the stamp, so the throttle lives inside the cache TTL instead of
  paying a write per request. The write RE-STAMPS the cached entry, because a
  throttle that compares against the struct frozen at load time degrades into
  one `UPDATE mcp_api_keys` per request once that frozen stamp is older than
  the grace.
  """

  import Ecto.Query, only: [from: 2]

  alias Tokengate.Accounts
  alias Tokengate.MCP.ApiKey
  alias Tokengate.MCP.Cache
  alias Tokengate.Repo
  alias Tokengate.MCP.Registry
  alias TokengateWeb.Plugs.LoginRateLimit

  # Ventana fija de 60s, mismo contrato que ApiAuth. El máximo por IP es su
  # propio knob (no comparte el del login: un volumen de sonda contra /mcp no
  # debe poder cerrar /login).
  @invalid_window_ms 60_000
  @invalid_max_per_ip 30
  # Ventana del rate limit por llave; el tope lo fija `mcp_settings.
  # rate_limit_per_min`.
  @key_window_ms 60_000
  # Throttle del last_used_at: una fila por minuto basta para el "último uso"
  # de la tabla del operador.
  @last_used_grace 60

  @type subject :: %{
          type: :mcp_key,
          key: ApiKey.t(),
          tags: MapSet.t(atom()),
          allowlist: [binary()] | nil,
          key_id: binary(),
          key_name: binary()
        }

  @doc """
  Resolves the presented token (WITHOUT the `Bearer ` prefix) into a subject.
  Returns `{:ok, subject}` or `:error`. Failures are never cached, so the
  next request re-checks the row that failed.
  """
  @spec resolve(binary()) :: {:ok, subject()} | :error
  def resolve(token) when is_binary(token) and byte_size(token) > 0 do
    if String.starts_with?(token, "tg-") do
      # Proxy keys live in another blast radius: reject without paying a
      # hash lookup or a DB round-trip.
      :error
    else
      key_hash = Accounts.hash_api_key(token)

      case Cache.fetch_key(key_hash, fn -> load_key(key_hash) end) do
        {:ok, %ApiKey{} = key} ->
          if stale?(key) do
            :error
          else
            touch_last_used(key, key_hash)
            {:ok, subject(key)}
          end

        :error ->
          :error
      end
    end
  end

  def resolve(_), do: :error

  # DB miss builder: {:ok, key} is cached, `:error` is not (brute-force
  # probes pay a DB lookup each time, same rule as ApiKeyCache).
  defp load_key(key_hash) do
    case Repo.one(from(k in ApiKey, where: k.key_hash == ^key_hash, limit: 1)) do
      %ApiKey{} = key -> {:ok, key}
      nil -> :error
    end
  end

  # Cache-hit entry re-validation: the cache stores rows, not their
  # liveness. Expiration crossed since the row was loaded is caught here
  # without touching Postgres; a pure revocation never reaches this branch
  # because the context evicts the entry on revoke.
  defp stale?(%ApiKey{} = key) do
    not is_nil(key.revoked_at) or expired?(key)
  end

  defp expired?(%ApiKey{expires_at: nil}), do: false

  defp expired?(%ApiKey{expires_at: at}) do
    DateTime.compare(now_second(), at) != :lt
  end

  defp subject(%ApiKey{} = key) do
    %{
      type: :mcp_key,
      key: key,
      tags: Registry.grants(key.scopes),
      allowlist: key.tool_allowlist,
      key_id: key.id,
      key_name: key.name
    }
  end

  @doc "Current time, second-truncated: utc_datetime columns store seconds."
  @spec now_second() :: DateTime.t()
  def now_second, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp touch_last_used(%ApiKey{last_used_at: nil} = key, key_hash),
    do: write_last_used(key, key_hash, now_second())

  defp touch_last_used(%ApiKey{} = key, key_hash) do
    now = now_second()

    if DateTime.diff(now, key.last_used_at) >= @last_used_grace,
      do: write_last_used(key, key_hash, now)
  end

  # El timestamp es el único write del hot path de lectura; se hace con el id
  # del key cacheado y NUNCA toca las columnas de acceso (no casteadas).
  defp write_last_used(%ApiKey{} = key, key_hash, now) do
    query =
      from(k in ApiKey,
        where: k.id == ^key.id,
        update: [set: [last_used_at: ^now]]
      )

    Repo.update_all(query, [])

    # Publish the stamp we just made durable into the cached entry. Without it
    # the next hits keep reading the struct frozen at load time, whose
    # `last_used_at` is older than the grace, so EVERY request pays the UPDATE
    # this throttle exists to avoid. `update_key/2` only touches a live entry,
    # so an entry invalidated meanwhile (revocation) is never resurrected.
    Cache.update_key(key_hash, fn
      {:ok, %ApiKey{} = cached} -> {:ok, %{cached | last_used_at: now}}
      other -> other
    end)

    :ok
  end

  ## Rate limiting ------------------------------------------------------

  @doc """
  Counts one INVALID attempt for the source IP. Only failed resolutions
  reach this; a valid key never spends the budget (same rule as ApiAuth).
  """
  @spec invalid_attempt(binary()) :: {:allow, non_neg_integer()} | {:deny, pos_integer()}
  def invalid_attempt(ip) do
    LoginRateLimit.TableKeeper.hit({:mcp_ip, ip}, invalid_window_ms(), invalid_max())
  end

  @doc """
  Counts one request for an authenticated key against the operator's
  per-minute limit (`mcp_settings.rate_limit_per_min`). Checked AFTER
  resolution: the cached entry already carries `key.id`, so an agent in a
  loop costs one ETS counter per request, never a DB write.
  """
  @spec key_rate_limit(binary(), pos_integer()) ::
          {:allow, non_neg_integer()} | {:deny, pos_integer()}
  def key_rate_limit(key_id, per_min) when is_binary(key_id) and is_integer(per_min) do
    LoginRateLimit.TableKeeper.hit({:mcp_key, key_id}, @key_window_ms, per_min)
  end

  defp invalid_window_ms,
    do: Application.get_env(:tokengate, :login_rate_limit_window_ms, @invalid_window_ms)

  defp invalid_max,
    do: Application.get_env(:tokengate, :mcp_invalid_max_per_ip, @invalid_max_per_ip)
end
