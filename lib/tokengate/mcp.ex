defmodule Tokengate.MCP do
  @moduledoc """
  The MCP governance context: everything about the `/mcp` surface that lives
  in the database — server settings (kill switch, mode, rate limit), keys
  (`tgmc_…` with scopes and per-tool allowlists) and per-tool switches.

  ## The one rule about writes

  EVERY write lands in `audit_logs`, and every write takes an `actor`:

    * `%Tokengate.Accounts.User{}` (the operator in the UI) → `origin: "web"`,
      audited as that user;
    * `%Tokengate.MCP.ApiKey{}` (a future agent write tool acting with its
      key) → `origin: "mcp"`, audited as `"mcp:<key name>"` with no user —
      the audit log can tell "lo hizo el admin" from "lo hizo el agente con
      mi llave".

  No module outside this context writes `mcp_settings`, `mcp_api_keys` or
  `mcp_tool_settings`; reads of the catalog go through
  `Tokengate.MCP.Registry` only.

  ## Where gating happens

  Tool permission checking lives in exactly one place — the plug
  `TokengateWeb.Plugs.MCPAuth`, which intercepts `tools/list` and
  `tools/call` and consults this context plus `Tokengate.MCP.Registry` and
  the resolved key. A new tool module cannot forget to check permissions:
  it is never reachable unless this context (enabled/mode) and the key's
  subject (scopes/allowlist) let it through.
  """

  import Ecto.Query, only: [from: 2]

  alias Tokengate.Accounts
  alias Tokengate.Accounts.User
  alias Tokengate.Auditing
  alias Tokengate.MCP.Auth, as: MCPAuth
  alias Tokengate.MCP.{ApiKey, Cache, Registry, Settings, ToolSetting}
  alias Tokengate.Repo

  # ================================================================
  # Server settings (kill switch, mode)
  # ================================================================

  @doc "Singleton settings row, read through the short-TTL cache."
  @spec server_settings() :: Settings.t()
  def server_settings do
    Cache.fetch_settings(fn -> fetch_or_create_settings() end)
  end

  defp fetch_or_create_settings do
    case Repo.get(Settings, Settings.singleton_id()) do
      %Settings{} = settings ->
        settings

      nil ->
        # La migración inserta la fila; esto cubre una base sin la fila (los
        # sandboxes de test). Dos creadores colisionan en el PK default = 1:
        # el perdedor recarga y usa la fila del ganador.
        %Settings{id: Settings.singleton_id()}
        |> Repo.insert()
        |> case do
          {:ok, settings} -> settings
          {:error, _changeset} -> Repo.get!(Settings, Settings.singleton_id())
        end
    end
  end

  @doc "Whether the MCP answers at all: the operator's kill switch being up."
  def server_enabled?, do: server_settings().enabled

  @doc """
  Moves the global kill switch. Flipping to the current value answers an
  error instead of writing a directionless duplicate audit entry.
  """
  @spec set_server_enabled(boolean(), actor()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  def set_server_enabled(enabled, actor) when is_boolean(enabled) do
    settings = Repo.get!(Settings, Settings.singleton_id())

    result =
      settings
      |> Settings.switch_changeset(enabled)
      |> Repo.update()

    audit_update(
      result,
      action: "mcp_server.switch",
      entity_type: "mcp_settings",
      entity_id: to_string(Settings.singleton_id()),
      changes: %{enabled: enabled},
      target_label: "mcp server",
      actor: actor,
      invalidate: &Cache.invalidate_settings/0
    )
  end

  @doc """
  `read_write` lets `:write`/`:destructive` tools pass; `read_only` (the
  default) never does, whatever the key's scope says.
  """
  @spec set_server_mode(binary(), actor()) ::
          {:ok, Settings.t()} | {:error, Ecto.Changeset.t()}
  def set_server_mode(mode, actor) when is_binary(mode) do
    settings = Repo.get!(Settings, Settings.singleton_id())

    result =
      settings
      |> Settings.changeset(%{mode: mode})
      |> Repo.update()

    audit_update(
      result,
      action: "mcp_server.update",
      entity_type: "mcp_settings",
      entity_id: to_string(Settings.singleton_id()),
      changes: %{mode: mode},
      target_label: "mcp server",
      actor: actor,
      invalidate: &Cache.invalidate_settings/0
    )
  end

  # ================================================================
  # Per-tool switches
  # ================================================================

  @doc """
  Per-tool enabled state. Three layers, in this order:

  1. an explicit `mcp_tool_settings` row wins — the operator's decision;
  2. otherwise the family policy below (`maintenance` starts OFF);
  3. capped by the global `tool_default_enabled` — while it is `false`, a tool
     with no explicit row is off whatever its family says.

  Read through the cache so the toggle bites within the settings TTL, never
  per-request on the DB.
  """
  @spec tool_enabled?(binary()) :: boolean()
  def tool_enabled?(tool_name) when is_binary(tool_name) do
    case Map.fetch(enabled_tools_map(), tool_name) do
      {:ok, enabled} -> enabled
      :error -> server_settings().tool_default_enabled and family_default_enabled?(tool_name)
    end
  end

  # `maintenance` es la única familia que nace APAGADA. Purgar logs, re-agregar
  # el rollup y reiniciar contadores no deben estar a un tool-call de distancia
  # de un agente que solo estaba leyendo: el operador los prende a conciencia.
  # El resto nace prendido porque su peor caso es leer de más.
  @opt_in_families [:maintenance]

  defp family_default_enabled?(tool_name) do
    case Registry.get(tool_name) do
      %Registry{family: family} -> family not in @opt_in_families
      # Un nombre que no está en el catálogo no se enciende por descuido.
      nil -> false
    end
  end

  @doc "Map of the explicit per-tool decisions the operator wrote."
  @spec enabled_tools_map() :: %{binary() => boolean()}
  def enabled_tools_map do
    Cache.fetch_tools(&load_enabled_tools/0)
  end

  defp load_enabled_tools do
    Repo.all(ToolSetting)
    |> Map.new(&{&1.tool_name, &1.enabled})
  end

  @doc "Upsert of the per-tool switch. Audited and cache-invalidated."
  @spec set_tool_enabled(binary(), boolean(), actor()) ::
          {:ok, ToolSetting.t()} | {:error, Ecto.Changeset.t()}
  def set_tool_enabled(tool_name, enabled, actor) when is_boolean(enabled) do
    base =
      case Repo.get_by(ToolSetting, tool_name: tool_name) do
        nil ->
          %ToolSetting{}
          |> ToolSetting.changeset(%{tool_name: tool_name, enabled: enabled})

        %ToolSetting{} = setting ->
          setting
          |> ToolSetting.changeset(%{enabled: enabled})
      end

    result =
      base
      |> put_updated_by(actor)
      |> Repo.insert_or_update()

    audit_update(
      result,
      action: "mcp_tool.update",
      entity_type: "mcp_tool_setting",
      entity_id: tool_name,
      changes: %{enabled: enabled},
      target_label: tool_name,
      actor: actor,
      invalidate: &Cache.invalidate_tools/0
    )
  end

  # El updater va por programa (nunca cast): para el operador es el usuario
  # de la UI; para una escritura del agente es nil — la traza del agente
  # vive en el audit log (origin "mcp", actor "mcp:<name>"), no en un
  # user_id prestado.
  defp put_updated_by(changeset, %User{} = user),
    do: Ecto.Changeset.put_change(changeset, :updated_by_user_id, user.id)

  defp put_updated_by(changeset, _agent_key),
    do: Ecto.Changeset.put_change(changeset, :updated_by_user_id, nil)

  # ================================================================
  # Keys
  # ================================================================

  @doc """
  Creates a key and returns the plaintext token EXACTLY once (the last time
  it exists anywhere outside the caller's clipboard): only `key_hash` and
  `key_prefix` persist.
  """
  @spec create_api_key(map(), actor()) ::
          {:ok, ApiKey.t(), binary()} | {:error, Ecto.Changeset.t()}
  def create_api_key(attrs, actor) do
    token = generate_token()

    case %ApiKey{}
         |> ApiKey.creation_changeset(attrs)
         |> put_key_material(token, actor)
         |> Repo.insert() do
      {:ok, key} ->
        audit_update(
          {:ok, key},
          action: "mcp_api_key.create",
          entity_type: "mcp_api_key",
          entity_id: key.id,
          changes: %{
            name: key.name,
            key_prefix: key.key_prefix,
            scopes: key.scopes,
            allowlist: key.tool_allowlist
          },
          target_label: key.key_prefix,
          actor: actor,
          invalidate: fn -> :ok end
        )

        {:ok, key, token}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # Hash, prefijo y dueño van por programa (nunca cast): un form no puede
  # inventar material de llave ni resucitar un dueño.
  defp put_key_material(changeset, token, %User{} = user) do
    changeset
    |> Ecto.Changeset.put_change(:key_hash, Accounts.hash_api_key(token))
    |> Ecto.Changeset.put_change(:key_prefix, ApiKey.prefix_from(token))
    |> Ecto.Changeset.put_change(:created_by_user_id, user.id)
    |> Ecto.Changeset.foreign_key_constraint(:created_by_user_id)
  end

  defp put_key_material(changeset, token, _agent_key) do
    # Una key creada por el agente no tiene dueño humano: su trazabilidad es
    # el audit log (origin "mcp", actor "mcp:<name>").
    changeset
    |> Ecto.Changeset.put_change(:key_hash, Accounts.hash_api_key(token))
    |> Ecto.Changeset.put_change(:key_prefix, ApiKey.prefix_from(token))
  end

  @doc """
  Revokes a key: the row gains `revoked_at` and the cached entry for its
  hash dies NOW, so the bearer is dead from the following request on (no TTL
  wait). Unlike the proxy's api_keys there is no rotation here: an MCP
  client is configured once per key and reconfiguring is an explicit
  operator action.
  """
  @spec revoke_api_key(ApiKey.t(), actor()) ::
          {:ok, ApiKey.t()} | {:error, :already_revoked | Ecto.Changeset.t()}
  def revoke_api_key(%ApiKey{revoked_at: nil} = key, actor) do
    result =
      key
      |> Ecto.Changeset.change(revoked_at: MCPAuth.now_second())
      |> Repo.update()

    audit_update(
      result,
      action: "mcp_api_key.revoke",
      entity_type: "mcp_api_key",
      entity_id: key.id,
      changes: %{revoked_at: MCPAuth.now_second()},
      target_label: key.key_prefix,
      actor: actor,
      invalidate: fn -> Cache.invalidate_key(key.key_hash) end
    )
  end

  # La revocación doble es un error explícito, no una fila duplicada de
  # audit con dirección ambigua.
  def revoke_api_key(%ApiKey{revoked_at: %DateTime{}}, _actor), do: {:error, :already_revoked}

  @doc "Renames / re-allowlists / re-dates a key. A revoked key answers an error."
  @spec update_api_key(ApiKey.t(), map(), actor()) ::
          {:ok, ApiKey.t()} | {:error, :already_revoked | Ecto.Changeset.t()}
  def update_api_key(%ApiKey{revoked_at: nil} = key, attrs, actor) do
    changeset = ApiKey.update_changeset(key, attrs)
    result = Repo.update(changeset)

    audit_update(
      result,
      action: "mcp_api_key.update",
      entity_type: "mcp_api_key",
      entity_id: key.id,
      changes:
        changeset
        |> Ecto.Changeset.apply_changes()
        |> Map.take([:name, :tool_allowlist, :expires_at]),
      target_label: key.key_prefix,
      actor: actor,
      invalidate: fn -> Cache.invalidate_key(key.key_hash) end
    )
  end

  # Una llave muerta no se edita: no hay escenario donde retocar una revocada
  # tenga sentido que no sea crear una nueva.
  def update_api_key(%ApiKey{}, _attrs, _actor), do: {:error, :already_revoked}

  @doc "Lists keys, newest first. Revoked stay hidden unless `include_revoked: true`."
  @spec list_api_keys(keyword()) :: [ApiKey.t()]
  def list_api_keys(opts \\ []) do
    if Keyword.get(opts, :include_revoked, false) do
      Repo.all(from(k in ApiKey, order_by: [desc: k.inserted_at]))
    else
      Repo.all(from(k in ApiKey, where: is_nil(k.revoked_at), order_by: [desc: k.inserted_at]))
    end
  end

  @doc """
  Whether the bootstrap key (config) is still allowed to authenticate.

  A bootstrap key that outlives its purpose is a permanent backdoor: it carries
  every tag and no allowlist, so while it answers, the operator's kill switch
  and every scope in the database can be walked around. It is a *bootstrap*, so
  it exists only while no live key does — the moment the first real key is
  minted, the config key retires itself.
  """
  @spec bootstrap_open?() :: boolean()
  def bootstrap_open? do
    now = DateTime.utc_now()

    not Repo.exists?(
      from(k in ApiKey,
        where: is_nil(k.revoked_at) and (is_nil(k.expires_at) or k.expires_at > ^now)
      )
    )
  end

  defp generate_token do
    ApiKey.token_prefix() <>
      Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
  end

  # ================================================================
  # Gating surfaces (what MCPAuth consults)
  # ================================================================

  @doc """
  Catalog entries the subject may SEE (`tools/list`): implemented in code,
  enabled by the operator, granted by the subject's scope tags, permitted by
  its optional allowlist and consistent with the server `mode`.
  """
  @spec visible_tools(subject()) :: [Registry.t()]
  def visible_tools(subject) when is_map(subject) do
    granted = subject.tags
    allowlist = subject.allowlist
    mode = server_settings().mode

    Registry.all()
    |> Enum.filter(&Registry.implemented?/1)
    |> Enum.filter(fn tool ->
      Enum.all?(tool.tags, &MapSet.member?(granted, &1)) and
        mode_allows?(mode, tool.tags) and
        tool_enabled?(tool.name) and
        allowlisted?(allowlist, tool.name)
    end)
  end

  defp mode_allows?("read_only", tags), do: tags == [:read]
  defp mode_allows?(_, _), do: true

  defp allowlisted?(nil, _name), do: true
  defp allowlisted?(names, name), do: name in names

  @doc """
  Whether the subject may CALL `tool_name` with `arguments`: the same recipe
  as `visible_tools/1`, so a tool the key was never shown answers "unknown
  tool" and never leaks the catalog through a 403.

  `arguments` are only consulted for `:destructive` tools, which demand the
  operator's confirmation phrase in `arguments.confirm` — the same phrase
  the maintenance panel replicates, so an agent can never purge with a call
  that looked harmless.
  """
  @spec tool_visible?(subject(), binary(), term()) ::
          :ok | {:error, :unknown_tool | :bad_confirm}
  def tool_visible?(subject, tool_name, arguments \\ %{})

  def tool_visible?(subject, tool_name, arguments)
      when is_binary(tool_name) and is_map(arguments) do
    case Registry.get(tool_name) do
      %Registry{} = tool ->
        if tool in visible_tools(subject) do
          check_confirm(tool, arguments)
        else
          {:error, :unknown_tool}
        end

      nil ->
        {:error, :unknown_tool}
    end
  end

  def tool_visible?(_subject, _tool_name, _arguments), do: {:error, :unknown_tool}

  defp check_confirm(tool, arguments) do
    if Registry.destructive?(tool) and not (Map.get(arguments, "confirm") == tool.confirm) do
      {:error, :bad_confirm}
    else
      :ok
    end
  end

  @type subject :: %{
          required(:tags) => MapSet.t(atom()),
          required(:allowlist) => [binary()] | nil
        }

  @doc """
  Whether the subject carries the `:read` tag — the exact requirement
  `visible_tools/1` enforces for a tool whose only tag is `:read`. The
  resource and prompt surfaces of `/mcp` are read-only and gated with this
  predicate; `tool_allowlist` only filters tool names and does not apply to
  them.
  """
  @spec read_allowed?(subject()) :: boolean()
  def read_allowed?(%{tags: %MapSet{} = tags}), do: MapSet.member?(tags, :read)
  def read_allowed?(_subject), do: false

  @doc """
  Gate for `resources/*` and `prompts/*`. Requires the `:read` tag and denies
  keys with an explicit `tool_allowlist` (`allowlist != nil`): allowlist entries
  name tools, not resources or prompts, so a key pinned to a tool list cannot
  reach the broader read surfaces. Keys with `allowlist == nil` (no allowlist)
  are governed by `:read` alone, matching `tool_visible?/3`'s `allowlisted?`
  convention ("null grants all").
  """
  @spec read_surface_allowed?(subject()) :: boolean()
  def read_surface_allowed?(subject) do
    read_allowed?(subject) and is_nil(Map.get(subject, :allowlist))
  end

  @typep actor :: %User{} | ApiKey.t()

  # Cada write eficaz pasa por aquí una sola vez: `origin`/`actor` salen
  # de la forma de `actor`. Un funnel, un contrato — ningún escritor puede
  # olvidar el audit ni duplicarlo con variaciones.
  defp audit_update(result, opts) do
    case result do
      {:ok, entity} ->
        Keyword.get(opts, :invalidate) && Keyword.get(opts, :invalidate).()

        ctx = %{target_label: Keyword.get(opts, :target_label)}

        log_write(
          Keyword.fetch!(opts, :action),
          Keyword.fetch!(opts, :entity_type),
          Keyword.fetch!(opts, :entity_id),
          Keyword.fetch!(opts, :changes),
          ctx,
          Keyword.fetch!(opts, :actor)
        )

        {:ok, entity}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # Escritura desde la UI: el operador humano firma la fila explícitamente
  # con su usuario y `origin: "web"` (default del campo, pero explícito: es
  # una decisión, no un descuido).
  defp log_write(action, entity_type, entity_id, changes, ctx, %User{} = user) do
    Auditing.log(user, action, entity_type, entity_id, changes, Map.put(ctx, :origin, "web"))

    :ok
  end

  # Escritura del agente: la llave firma con `origin: "mcp"` y actor_email
  # denormalizado "mcp:<key name>"; no hay user_id — el responsable es la
  # llave, no una persona.
  defp log_write(action, entity_type, entity_id, changes, ctx, %ApiKey{} = key) do
    Auditing.log(nil, action, entity_type, entity_id, changes, %{
      target_label: ctx.target_label,
      origin: "mcp",
      actor_email: "mcp:" <> key.name
    })

    :ok
  end
end
