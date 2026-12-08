defmodule TokengateWeb.MCPLive do
  @moduledoc """
  `/operations/mcp` — the operator's console for the MCP server: the global
  switch, the mode, the keys and the tool catalog.

  Admin-only with the same TWO layers the other five Operations screens use: the
  router mounts it inside `live_session :admin`, and `mount/3` re-checks the role
  and attaches a `handle_event` hook, so an event fired straight at the socket by
  a non-admin halts instead of running.

  Nothing here invents a data path: every write goes through `Tokengate.MCP`,
  which is the only module allowed to touch `mcp_settings`, `mcp_api_keys` and
  `mcp_tool_settings`, and which audits each write with `origin: "web"` — the
  same table where the agent's writes land with `origin: "mcp"`.

  The created token is rendered ONCE, from the socket assign, behind a modal that
  will not close until the operator acknowledges having copied it: it never hits
  the database in clear and never survives the socket.
  """

  use TokengateWeb, :live_view

  alias Tokengate.MCP
  alias Tokengate.MCP.ApiKey
  alias Tokengate.MCP.Registry

  @tabs ~w(state keys tools)

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    if user && user.global_role == "admin" do
      socket =
        socket
        |> assign(:page_title, gettext("MCP") <> " · Tokengate")
        |> assign(:is_admin, true)
        |> require_admin_hook()
        |> assign(:tab, "state")
        |> assign(:settings, nil)
        |> assign(:keys, [])
        |> assign(:include_revoked, false)
        |> assign(:key_form, nil)
        |> assign(:editing_key_id, nil)
        |> assign(:created_token, nil)
        |> assign(:created_key, nil)
        |> assign(:tools, [])
        |> assign(:tool_filter, "all")
        |> assign(:endpoint, endpoint())

      socket = if connected?(socket), do: load_all(socket), else: socket

      {:ok, socket}
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("You do not have permission to access this section."))
       |> redirect(to: "/dashboard")}
    end
  end

  # Defense-in-depth: the router already gates this LiveView behind
  # live_session :admin, but a client can fire events directly over the socket.
  defp require_admin_hook(socket) do
    attach_hook(socket, :require_admin, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:is_admin] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("Not authorized."))}
      end
    end)
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = params["tab"] || "state"
    tab = if tab in @tabs, do: tab, else: "state"

    {:noreply, assign(socket, :tab, tab)}
  end

  ## Data ------------------------------------------------------------------

  defp load_all(socket) do
    socket
    |> assign(:settings, MCP.server_settings())
    |> load_keys()
    |> load_tools()
  end

  defp load_keys(socket) do
    assign(socket, :keys, MCP.list_api_keys(include_revoked: socket.assigns.include_revoked))
  end

  defp load_tools(socket) do
    tools =
      Registry.all()
      |> Enum.map(fn tool ->
        %{
          name: tool.name,
          family: tool.family,
          tags: tool.tags,
          title: tool.title,
          implemented?: Registry.implemented?(tool),
          # La pantalla pregunta por el estado REAL, no lo deduce: si dedujera
          # con el default global pintaría `on` en maintenance, que nace off.
          enabled?: MCP.tool_enabled?(tool.name)
        }
      end)
      |> Enum.sort_by(&{&1.family, &1.name})

    assign(socket, :tools, tools)
  end

  defp endpoint do
    base =
      Application.get_env(:tokengate, :public_url) ||
        "http://localhost:4000"

    String.trim_trailing(base, "/") <> "/mcp"
  end

  defp snippet(endpoint) do
    """
    {
      "mcpServers": {
        "tokengate": {
          "type": "http",
          "url": "#{endpoint}",
          "headers": { "Authorization": "Bearer <tu llave tgmc_>" }
        }
      }
    }
    """
  end

  ## State tab -------------------------------------------------------------

  @impl true
  def handle_event("toggle_server", _params, socket) do
    enabled = !socket.assigns.settings.enabled

    case MCP.set_server_enabled(enabled, socket.assigns.current_user) do
      {:ok, settings} ->
        {:noreply,
         socket
         |> assign(:settings, settings)
         |> put_flash(
           :info,
           if(enabled, do: gettext("MCP enabled."), else: gettext("MCP disabled."))
         )}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, changeset_message(changeset))}
    end
  end

  def handle_event("set_mode", %{"mode" => mode}, socket) do
    case MCP.set_server_mode(mode, socket.assigns.current_user) do
      {:ok, settings} ->
        {:noreply, assign(socket, :settings, settings)}

      {:error, changeset} ->
        {:noreply, put_flash(socket, :error, changeset_message(changeset))}
    end
  end

  ## Keys tab --------------------------------------------------------------

  def handle_event("toggle_revoked", _params, socket) do
    socket = assign(socket, :include_revoked, !socket.assigns.include_revoked)
    {:noreply, load_keys(socket)}
  end

  def handle_event("new_key", _params, socket) do
    changeset = ApiKey.creation_changeset(%ApiKey{}, %{scopes: ["read"]})

    {:noreply,
     socket
     |> assign(:key_form, to_form(changeset, as: :key))
     |> assign(:editing_key_id, :new)}
  end

  def handle_event("edit_key", %{"id" => id}, socket) do
    with %ApiKey{} = key <- Enum.find(socket.assigns.keys, &(&1.id == id)) do
      changeset = ApiKey.update_changeset(key, %{})

      {:noreply,
       socket
       |> assign(:key_form, to_form(changeset, as: :key))
       |> assign(:editing_key_id, id)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  def handle_event("cancel_key", _params, socket) do
    {:noreply, socket |> assign(:key_form, nil) |> assign(:editing_key_id, nil)}
  end

  def handle_event("create_key", %{"key" => params}, socket) do
    attrs = key_attrs(params, :create)

    case MCP.create_api_key(attrs, socket.assigns.current_user) do
      {:ok, key, token} ->
        {:noreply,
         socket
         |> assign(:key_form, nil)
         |> assign(:editing_key_id, nil)
         # El token vive SOLO aquí: el modal lo muestra una vez y se cierra con
         # acuse explícito.
         |> assign(:created_token, token)
         |> assign(:created_key, key)
         |> load_keys()}

      {:error, changeset} ->
        {:noreply, assign(socket, :key_form, to_form(changeset, as: :key))}
    end
  end

  def handle_event("update_key", %{"id" => id, "key" => params}, socket) do
    with %ApiKey{} = key <- Enum.find(socket.assigns.keys, &(&1.id == id)) do
      case MCP.update_api_key(key, key_attrs(params, :update), socket.assigns.current_user) do
        {:ok, _key} ->
          {:noreply,
           socket
           |> assign(:key_form, nil)
           |> assign(:editing_key_id, nil)
           |> load_keys()
           |> put_flash(:info, gettext("Key updated."))}

        {:error, changeset} ->
          {:noreply, assign(socket, :key_form, to_form(changeset, as: :key))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  def handle_event("revoke_key", %{"id" => id}, socket) do
    with %ApiKey{} = key <- Enum.find(socket.assigns.keys, &(&1.id == id)) do
      case MCP.revoke_api_key(key, socket.assigns.current_user) do
        {:ok, _key} ->
          {:noreply, socket |> load_keys() |> put_flash(:info, gettext("Key revoked."))}

        {:error, :already_revoked} ->
          {:noreply, put_flash(socket, :error, gettext("That key was already revoked."))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  # El modal del token NO se cierra con un click cualquiera: exige el acuse.
  def handle_event("ack_token", %{"ack" => "true"}, socket) do
    {:noreply, socket |> assign(:created_token, nil) |> assign(:created_key, nil)}
  end

  def handle_event("ack_token", _params, socket) do
    {:noreply,
     put_flash(socket, :error, gettext("Confirma que copiaste el token antes de cerrar."))}
  end

  ## Tools tab -------------------------------------------------------------

  def handle_event("filter_tools", %{"filter" => filter}, socket) do
    {:noreply, assign(socket, :tool_filter, filter)}
  end

  def handle_event("toggle_tool", %{"name" => name}, socket) do
    tool = Enum.find(socket.assigns.tools, &(&1.name == name))

    if tool do
      case MCP.set_tool_enabled(name, !tool.enabled?, socket.assigns.current_user) do
        {:ok, _} ->
          {:noreply, load_tools(socket)}

        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, changeset_message(changeset))}
      end
    else
      {:noreply, put_flash(socket, :error, gettext("Tool not found."))}
    end
  end

  def handle_event("toggle_family", %{"family" => family}, socket) do
    family_tools = Enum.filter(socket.assigns.tools, &(Atom.to_string(&1.family) == family))
    enable? = Enum.any?(family_tools, &(!&1.enabled?))

    Enum.each(family_tools, fn tool ->
      MCP.set_tool_enabled(tool.name, enable?, socket.assigns.current_user)
    end)

    {:noreply, load_tools(socket)}
  end

  ## Helpers ---------------------------------------------------------------

  # `scopes` NO se edita en update: ampliar el alcance de una llave viva es
  # emitir otra (ApiKey.update_changeset ni lo castea).
  #
  # En create, una allowlist vacía se OMITE en vez de mandarse como `[]`: `[]`
  # no es "sin restricción" (eso es nil) y el changeset lo rechaza.
  defp key_attrs(params, kind) do
    base = %{"name" => params["name"]}
    allowlist = split_allowlist(params["tool_allowlist"])

    base =
      case {kind, allowlist} do
        {:create, []} -> base
        {_kind, list} -> Map.put(base, "tool_allowlist", list)
      end

    case kind do
      :create -> Map.put(base, "scopes", List.wrap(params["scopes"]))
      :update -> base
    end
  end

  defp split_allowlist(nil), do: []

  defp split_allowlist(value) when is_binary(value) do
    value
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_allowlist(list) when is_list(list), do: list

  defp changeset_message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.map_join(", ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  defp visible_tools(tools, "all"), do: tools
  defp visible_tools(tools, "on"), do: Enum.filter(tools, & &1.enabled?)
  defp visible_tools(tools, "off"), do: Enum.reject(tools, & &1.enabled?)

  defp families(tools), do: tools |> Enum.map(& &1.family) |> Enum.uniq() |> Enum.sort()

  defp tools_by_family(tools), do: Enum.group_by(tools, & &1.family)
end
