defmodule TokengateWeb.UserAuth do
  @moduledoc """
  LiveView `on_mount` hooks for browser session authentication.

  These are the LiveView analogues of `TokengateWeb.Plugs.DashboardAuth`.
  They read the `:user_id` from the LiveView session (set by the endpoint
  socket connect_info) and assign `:current_user` on the socket.

  Hooks:

    * `:default`              — assigns `current_user` when present, `nil` otherwise.
    * `:require_authenticated` — redirects to `/login` when no current_user.
    * `:require_admin`         — redirects non-admins (or unauthenticated visitors)
      to `/login` or `/dashboard` respectively.
    * `:require_stats_viewer`  — the read-only analytics area (`/stats*` and
      `/operations/monitoring`): opened by an admin or by a user with
      `users.read_only_operator`. Unauthenticated → `/login`; anyone else →
      `/dashboard`.
    * `:require_service_supervisor` — the supervised-services area: requires a live
      `service_supervisors` row (not a role). Non-supervisors go to `/dashboard`.

  All modes also assign `:current_path` (the request path, refreshed on every
  navigation) so the sidebar can highlight the active link.

  ## Session revocation on connected sockets

  `on_mount` alone only runs at mount/reconnect, so a suspended or demoted
  user kept an already-connected LiveView forever. The authenticated modes
  now attach a session guard:

    * on mount they subscribe the LiveView process to
      `"user_session:<user_id>"` (and to the impersonator's topic when
      impersonating); `Accounts` broadcasts on that topic whenever a write
      changes `status`, `global_role`, or `session_version` (and on deletion);
    * the `:handle_info` hook revalidates immediately on that message;
    * the `:handle_event` hook revalidates in the database with a 2-second
      throttle so a burst of events does not pay one query per keystroke;
    * revalidation loads the fresh user, checks `Accounts.session_valid?/2`
      against the session claims captured at mount, validates the impersonator
      when present (`Accounts.impersonator_session_valid?/2`), and re-checks
      the role/supervision requirement of the `live_session`. On failure the
      hook redirects to `/login` (invalid session) or `/dashboard` (lost role)
      and halts the event/message.

  Usage in the router:

      live_session :dashboard, on_mount: [{TokengateWeb.UserAuth, :require_authenticated}] do
        live "/dashboard", DashboardLive
      end

      live_session :admin, on_mount: [{TokengateWeb.UserAuth, :require_admin}] do
        # admin-only LiveViews
      end
  """

  import Phoenix.Component, only: [assign_new: 3]
  alias Tokengate.Accounts
  alias TokengateWeb.Gettext

  @session_key :user_id

  # Revalidate the session in the database at most once per this window on
  # `handle_event`. The PubSub notice covers the immediate revocation path.
  @default_revalidate_ms 2_000

  @doc """
  Assigns `current_user` from the session and gates by mode:

    * `:default` — assigns when present, never redirects.
    * `:require_authenticated` — redirects to `/login` when absent.
    * `:require_admin` — unauthenticated → `/login`, non-admins → `/dashboard`.
  """
  def on_mount(:default, _params, session, socket) do
    %{user: user, impersonator: impersonator} = resolve_session(session)

    socket =
      socket
      |> assign_new(:current_user, fn -> user end)
      |> assign_new(:impersonator, fn -> impersonator end)
      |> attach_path_handler()

    {:cont, socket}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    ctx = resolve_session(session)
    user = ctx.user

    socket =
      socket
      |> authenticated_socket(ctx)
      |> attach_session_guard(:require_authenticated, session)

    if user do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end

  def on_mount(:require_admin, _params, session, socket) do
    ctx = resolve_session(session)
    user = ctx.user

    socket =
      socket
      |> authenticated_socket(ctx)
      |> attach_session_guard(:require_admin, session)

    case user do
      %{global_role: "admin"} ->
        {:cont, socket}

      nil ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}

      _non_admin ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/dashboard")}
    end
  end

  # Gates the read-only analytics area: /stats (todas sus pantallas) y
  # /operations/monitoring. Lo abre un admin o un `read_only_operator`; ninguna
  # de esas pantallas escribe, así que el permiso no concede escritura en
  # ninguna sección (las de escritura viven en la live_session :admin).
  #
  # Se evalúa en cada mount — sockets y reconexiones incluidos, donde los plugs
  # no vuelven a correr — así que retirar el permiso cierra el acceso al
  # siguiente mount (y el session guard cierra los sockets ya conectados).
  def on_mount(:require_stats_viewer, _params, session, socket) do
    ctx = resolve_session(session)
    user = ctx.user

    socket =
      socket
      |> authenticated_socket(ctx)
      |> attach_session_guard(:require_stats_viewer, session)

    cond do
      is_nil(user) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}

      Accounts.org_reader?(user) ->
        {:cont, socket}

      true ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(
           :error,
           "Solo los administradores y los operadores de solo lectura pueden acceder a esta sección."
         )
         |> Phoenix.LiveView.redirect(to: "/dashboard")}
    end
  end

  # Gates the supervised-services area: access is granted **only** by a live
  # `service_supervisors` row, never by the user's global role.
  #
  # Unauthenticated visitors go to `/login`; a signed-in user who does not
  # supervise any service goes to `/dashboard` with an error flash. Because the
  # check hits the database on every mount (including socket reconnects, where
  # plugs don't run again), removing a user as supervisor revokes the access.
  def on_mount(:require_service_supervisor, _params, session, socket) do
    ctx = resolve_session(session)
    user = ctx.user

    socket =
      socket
      |> authenticated_socket(ctx)
      |> attach_session_guard(:require_service_supervisor, session)

    case user do
      nil ->
        {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}

      %{id: user_id} ->
        if Accounts.count_services_for_supervisor(user_id) > 0 do
          {:cont, socket}
        else
          {:halt,
           socket
           |> Phoenix.LiveView.put_flash(
             :error,
             "Solo los supervisores de servicios pueden acceder a esta sección."
           )
           |> Phoenix.LiveView.redirect(to: "/dashboard")}
        end
    end
  end

  # Common socket preparation for the authenticated modes.
  defp authenticated_socket(socket, %{user: user, impersonator: impersonator}) do
    socket
    |> assign_new(:current_user, fn -> user end)
    |> assign_new(:impersonator, fn -> impersonator end)
    |> assign_timezone(user)
    |> assign_locale(user)
    |> attach_path_handler()
  end

  ## Session guard ----------------------------------------------------------

  # Captures the minimal claims `Accounts.session_valid?/2` and
  # `Accounts.impersonator_session_valid?/2` need from the socket session.
  defp session_claims(session) do
    %{
      "session_version" => session["session_version"] || session[:session_version],
      "session_started_at" => session["session_started_at"] || session[:session_started_at],
      "impersonator_id" => session["impersonator_id"] || session[:impersonator_id],
      "impersonator_session_version" =>
        session["impersonator_session_version"] || session[:impersonator_session_version],
      "impersonator_session_started_at" =>
        session["impersonator_session_started_at"] ||
          session[:impersonator_session_started_at]
    }
  end

  defp attach_session_guard(socket, mode, session) do
    claims = session_claims(session)

    socket =
      socket
      |> Phoenix.Component.assign(:__session_guard_mode, mode)
      |> Phoenix.Component.assign(:__session_guard_claims, claims)
      |> Phoenix.Component.assign(:__session_guard_last_ms, now_ms())
      |> subscribe_session_notices(claims)

    socket
    |> Phoenix.LiveView.attach_hook(:session_guard_event, :handle_event, &guard_event/3)
    |> Phoenix.LiveView.attach_hook(:session_guard_info, :handle_info, &guard_info/2)
    |> Phoenix.LiveView.attach_hook(:session_guard_params, :handle_params, &guard_params/3)
    |> Phoenix.LiveView.attach_hook(:session_guard_async, :handle_async, &guard_async/3)
    |> attach_timezone_handler()
    |> attach_locale_handler()
  end

  defp subscribe_session_notices(socket, claims) do
    if Phoenix.LiveView.connected?(socket) and !socket.private[:session_guard_subscribed] do
      user = socket.assigns[:current_user]
      user_id = user && user.id
      impersonator_id = claims["impersonator_id"]

      if is_binary(user_id) do
        Phoenix.PubSub.subscribe(Tokengate.PubSub, Accounts.user_session_topic(user_id))
      end

      if is_binary(impersonator_id) and impersonator_id != user_id do
        Phoenix.PubSub.subscribe(
          Tokengate.PubSub,
          Accounts.user_session_topic(impersonator_id)
        )
      end

      put_in(socket.private[:session_guard_subscribed], true)
    else
      socket
    end
  end

  defp guard_event(_event, _params, socket), do: revalidate_session(socket, false)

  defp guard_params(_params, _uri, socket), do: revalidate_session(socket, false)

  defp guard_async(_key, _result, socket), do: revalidate_session(socket, false)

  defp guard_info({:user_session_changed, changed_id}, socket) do
    if watched_session_id?(socket, changed_id) do
      revalidate_session(socket, true)
    else
      {:cont, socket}
    end
  end

  defp guard_info(_message, socket), do: {:cont, socket}

  defp watched_session_id?(socket, changed_id) when is_binary(changed_id) do
    user = socket.assigns[:current_user]
    claims = socket.assigns[:__session_guard_claims] || %{}

    (is_map(user) and Map.get(user, :id) == changed_id) or
      claims["impersonator_id"] == changed_id
  end

  defp watched_session_id?(_socket, _changed_id), do: false

  defp revalidate_session(socket, force?) do
    now = now_ms()
    last = socket.assigns[:__session_guard_last_ms] || 0

    if force? or now - last >= revalidate_interval_ms() do
      case check_session(socket) do
        :ok ->
          {:cont, Phoenix.Component.assign(socket, :__session_guard_last_ms, now)}

        {:redirect, to} ->
          {:halt, Phoenix.LiveView.redirect(socket, to: to)}
      end
    else
      {:cont, socket}
    end
  end

  defp check_session(socket) do
    user = socket.assigns[:current_user]
    claims = socket.assigns[:__session_guard_claims] || %{}
    mode = socket.assigns[:__session_guard_mode]

    with true <- is_map(user),
         %{} = fresh <- Accounts.get_user(user.id),
         true <- Accounts.session_valid?(fresh, claims),
         true <- impersonator_session_valid?(claims) do
      role_gate(fresh, mode)
    else
      _invalid -> {:redirect, "/login"}
    end
  end

  defp impersonator_session_valid?(claims) do
    case claims["impersonator_id"] do
      nil ->
        true

      id when is_binary(id) ->
        Accounts.impersonator_session_valid?(Accounts.get_user(id), claims)

      _other ->
        false
    end
  end

  defp role_gate(_user, :require_authenticated), do: :ok

  defp role_gate(%{global_role: "admin"}, :require_admin), do: :ok
  defp role_gate(_user, :require_admin), do: {:redirect, "/dashboard"}

  defp role_gate(user, :require_stats_viewer) do
    if Accounts.org_reader?(user), do: :ok, else: {:redirect, "/dashboard"}
  end

  defp role_gate(user, :require_service_supervisor) do
    if Accounts.count_services_for_supervisor(user.id) > 0,
      do: :ok,
      else: {:redirect, "/dashboard"}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp revalidate_interval_ms do
    Application.get_env(:tokengate, :session_guard_revalidate_ms, @default_revalidate_ms)
  end

  # Assigns the user's timezone on the socket for use in date formatting.
  defp assign_timezone(socket, %{timezone: tz}) when is_binary(tz),
    do: Phoenix.Component.assign(socket, :timezone, tz)

  defp assign_timezone(socket, _), do: Phoenix.Component.assign(socket, :timezone, "Etc/UTC")

  # Attaches a live_hook that handles the "set-timezone" event from the
  # sidebar selector. Persists the timezone to the user's record and
  # updates the socket assign so all date formatters pick it up.
  defp attach_timezone_handler(socket) do
    Phoenix.LiveView.attach_hook(
      socket,
      :timezone_handler,
      :handle_event,
      &handle_timezone_event/3
    )
  end

  defp handle_timezone_event("set-timezone", %{"timezone" => tz}, socket) do
    user = socket.assigns[:current_user]

    if user && tz != user.timezone do
      case Accounts.update_user_timezone(user, tz) do
        {:ok, updated_user} ->
          {:halt,
           socket
           |> Phoenix.Component.assign(:timezone, tz)
           |> Phoenix.Component.assign(:current_user, updated_user)}

        {:error, _changeset} ->
          {:halt, socket}
      end
    else
      {:halt, Phoenix.Component.assign(socket, :timezone, tz)}
    end
  end

  defp handle_timezone_event(_event, _params, socket), do: {:cont, socket}

  # Idioma de la UI: mismo patrón que el timezone (assign + hook del evento),
  # porque el proceso del LiveView no comparte el locale que fijó el plug.
  # `Gettext.put_locale/2` se aplica aquí para que el propio render de este
  # evento (sidebar incluido) ya salga en el idioma nuevo.
  defp assign_locale(socket, user) do
    locale = Gettext.put_locale(Gettext.locale_of(user))
    Phoenix.Component.assign(socket, :locale, locale)
  end

  defp attach_locale_handler(socket) do
    Phoenix.LiveView.attach_hook(
      socket,
      :locale_handler,
      :handle_event,
      &handle_locale_event/3
    )
  end

  defp handle_locale_event("set-locale", %{"locale" => locale}, socket) do
    locale = Gettext.put_locale(locale)
    user = socket.assigns[:current_user]

    if user && locale != user.locale do
      case Accounts.update_user_locale(user, locale) do
        {:ok, updated_user} ->
          {:halt,
           socket
           |> Phoenix.Component.assign(:locale, locale)
           |> Phoenix.Component.assign(:current_user, updated_user)
           |> reload_locale()}

        {:error, _changeset} ->
          {:halt, Phoenix.Component.assign(socket, :locale, locale)}
      end
    else
      {:halt, socket |> Phoenix.Component.assign(:locale, locale) |> reload_locale()}
    end
  end

  defp handle_locale_event(_event, _params, socket), do: {:cont, socket}

  # El idioma decide **todo** el texto de la página, y el diff de LiveView no
  # vuelve a enviar el texto ya renderizado de los componentes: se remonta el
  # LiveView en su misma ruta para que todo se pinte en el idioma nuevo (es un
  # navigate, no una recarga HTTP).
  defp reload_locale(socket) do
    # The URL keeps its query string: `?period=today`, `?new=1`, a filter… a
    # locale switch is not a navigation and must not drop the page state.
    case socket.assigns[:current_url] || socket.assigns[:current_path] do
      path when is_binary(path) -> Phoenix.LiveView.push_navigate(socket, to: path)
      _ -> socket
    end
  end

  # Tracks the URL the user is currently on in the `:current_path` assign.
  # `handle_params` is the only LiveView callback that receives the URI, and it
  # runs both on the static render and on every live_patch / navigate, so the
  # sidebar highlight stays in sync without any per-LiveView plumbing.
  # `:current_url` carries the query string too (path-only highlighting keeps
  # using `:current_path`).
  defp attach_path_handler(socket) do
    Phoenix.LiveView.attach_hook(
      socket,
      :current_path_handler,
      :handle_params,
      fn _params, uri, socket ->
        %{path: path, query: query} = URI.parse(uri)

        socket =
          socket
          |> Phoenix.Component.assign(:current_path, path)
          |> Phoenix.Component.assign(
            :current_url,
            if(query, do: path <> "?" <> query, else: path)
          )

        {:cont, socket}
      end
    )
  end

  ## Session resolution -----------------------------------------------------

  # Resolves the effective user and impersonator from the socket session.
  #
  # The effective user must pass `Accounts.session_valid?/2` (active status,
  # current `session_version`, absolute lifetime). When the session carries an
  # `impersonator_id`, the original admin must still pass
  # `Accounts.impersonator_session_valid?/2` (active admin + matching
  # `impersonator_session_version` + lifetime); otherwise neither user nor
  # impersonator is returned, so every authenticated mode redirects to /login.
  defp resolve_session(session) do
    impersonator_id = session["impersonator_id"] || session[:impersonator_id]
    impersonator = if is_binary(impersonator_id), do: Accounts.get_user(impersonator_id)

    if is_nil(impersonator_id) or
         Accounts.impersonator_session_valid?(impersonator, session) do
      %{user: session_user(session), impersonator: impersonator}
    else
      %{user: nil, impersonator: nil}
    end
  end

  defp session_user(session) do
    # LiveView sessions use string keys; plug sessions may use atoms.
    case session["user_id"] || session[@session_key] do
      nil -> nil
      id -> session_user(Accounts.get_user(id), session)
    end
  end

  # Mismo chequeo que `DashboardAuth`: el mount del socket no vuelve a pasar por
  # plugs, así que sin esto una suspensión (o un cambio de contraseña) no cortaba
  # las reconexiones ni los mounts nuevos.
  defp session_user(nil, _session), do: nil

  defp session_user(user, session) do
    if Accounts.session_valid?(user, session), do: user, else: nil
  end
end
