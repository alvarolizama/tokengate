defmodule TokengateWeb.SessionController do
  @moduledoc """
  Email/password session controller for the dashboard.

  Plain Phoenix controller (no LiveView) — the login form is a regular
  HTML form, login/logout use session cookies, and all UI strings are
  in Spanish (the app's UI language).

  Routes (wired in `TokengateWeb.Router`):

      GET    /login                  -> :new              (renders the login form)
      POST   /login                  -> :create           (authenticate, put_session, redirect)
      DELETE /logout                 -> :delete           (clear session, redirect to /login)
      POST   /impersonate/:user_id   -> :impersonate      (admin starts impersonation)
      DELETE /impersonate            -> :stop_impersonating (end impersonation, restore admin)
  """

  require Logger

  use TokengateWeb, :controller
  alias Tokengate.Accounts

  @doc """
  GET /login — renders the login form.

  Already-authenticated visitors are redirected to `/dashboard`. On a fresh
  instance (zero users) there is no password that could log anybody in yet, so
  the visitor is sent to the first-run onboarding instead of a dead form.
  """
  def new(conn, _params) do
    cond do
      conn.assigns[:current_user] ->
        redirect(conn, to: "/dashboard")

      not Accounts.any_user?() ->
        redirect(conn, to: "/onboarding")

      true ->
        # Render the login template. `render/2` infers the `:new` template
        # from this controller's `SessionHTML` module.
        conn
        |> assign(:page_title, gettext("Sign in") <> " · Tokengate")
        |> assign(:google_oauth_configured, TokengateWeb.OAuth.Google.configured?())
        |> render(:new)
    end
  end

  @doc """
  POST /login — authenticate the submitted credentials.

  On success: puts `:user_id` into the session and redirects to `/dashboard`
  with an info flash. On failure: re-renders the form with an error flash
  and preserves the submitted email.
  """
  def create(conn, %{"email" => email, "password" => password}) do
    case Accounts.authenticate_user(email, password) do
      {:ok, user} ->
        # Reset the brute-force counter for this IP on success.
        TokengateWeb.Plugs.LoginRateLimit.clear(conn)

        audit_conn(conn, user, "auth.login", "user", user.id, %{"email" => user.email})

        conn
        |> configure_session(renew: true)
        # A fresh login must never inherit impersonation claims from an earlier session.
        |> delete_session(:impersonator_id)
        |> delete_session(:impersonator_session_version)
        |> delete_session(:impersonator_session_started_at)
        |> put_session(:user_id, user.id)
        # `session_version` es el contador que permite revocar esta cookie
        # después (suspensión, cambio de contraseña); `session_started_at` es el
        # reloj del tope absoluto de vida, que NO se reinicia al renovar.
        |> put_session(:session_version, user.session_version || 0)
        |> put_session(:session_started_at, System.system_time(:second))
        |> put_flash(:info, gettext("Signed in."))
        |> redirect(to: "/dashboard")

      {:error, reason} ->
        # Uniform message: distinguishing :suspended from :unauthorized would
        # let an unauthenticated visitor enumerate which emails are registered
        # and suspended. The real reason is logged server-side.
        Logger.warning("login_failed status=#{reason}")

        audit_conn(conn, nil, "auth.login_failed", "session", email, %{
          "email" => email,
          "reason" => to_string(reason)
        })

        conn
        |> put_flash(:error, gettext("Invalid credentials."))
        |> assign(:email, email)
        |> assign(:google_oauth_configured, TokengateWeb.OAuth.Google.configured?())
        |> assign(:page_title, gettext("Sign in") <> " · Tokengate")
        |> render(:new)
    end
  end

  @doc """
  DELETE /logout — clears the session and redirects to `/login`.
  """
  def delete(conn, _params) do
    if user = conn.assigns[:current_user] do
      audit_conn(conn, user, "auth.logout", "user", user.id, %{"email" => user.email})
    end

    conn
    |> clear_session()
    |> put_flash(:info, gettext("Signed out."))
    |> redirect(to: "/login")
  end

  ## Impersonation ------------------------------------------------------------

  @doc """
  POST /impersonate/:user_id — starts an impersonation session.

  Only a real admin (no active impersonation) can start one. The session
  keeps `:user_id` pointing at the *effective* user (so every downstream
  plug, LiveView hook and Presence tracker works unchanged) and stores the
  original admin id under `:impersonator_id`.

  Guards: authenticated, admin, not already impersonating, not self, target
  exists, and the root admin can never be impersonated. Every start is
  written to the audit log.
  """
  def impersonate(conn, %{"user_id" => user_id}) do
    admin = conn.assigns[:current_user]

    cond do
      is_nil(admin) ->
        conn
        |> put_flash(:error, gettext("You must sign in to continue."))
        |> redirect(to: "/login")

      get_session(conn, :impersonator_id) ->
        conn
        |> put_flash(
          :error,
          gettext("You are already viewing as another user. Go back to your account first.")
        )
        |> redirect(to: "/dashboard")

      admin.global_role != "admin" ->
        conn
        |> put_flash(:error, gettext("You do not have permission to impersonate users."))
        |> redirect(to: "/dashboard")

      true ->
        do_impersonate(conn, admin, Accounts.get_user(user_id))
    end
  end

  defp do_impersonate(conn, _admin, nil) do
    conn
    |> put_flash(:error, gettext("User not found."))
    |> redirect(to: "/access/users")
  end

  defp do_impersonate(conn, %{id: admin_id} = _admin, %{id: target_id})
       when admin_id == target_id do
    conn
    |> put_flash(:error, "No puedes impersonarte a ti mismo.")
    |> redirect(to: "/access/users")
  end

  defp do_impersonate(conn, admin, target) do
    if Accounts.root_admin?(target) do
      conn
      |> put_flash(:error, gettext("The root administrator cannot be impersonated."))
      |> redirect(to: "/access/users")
    else
      {:ok, _} =
        audit_conn(conn, admin, "impersonate.start", "user", target.id, %{
          "email" => target.email
        })

      conn
      |> configure_session(renew: true)
      |> put_session(:impersonator_id, admin.id)
      # The impersonator's own claims have to keep matching for the
      # impersonation to stay valid (Accounts.impersonator_session_valid?/2).
      |> put_session(:impersonator_session_version, admin.session_version || 0)
      |> put_session(:impersonator_session_started_at, session_started_at(conn))
      |> put_session(:user_id, target.id)
      # La versión es la del IMPERSONADO (quien manda ahora es su sesión). El
      # reloj del tope absoluto se conserva: cuenta desde que el admin se
      # autenticó, no desde que empezó a ver como otro.
      |> put_session(:session_version, target.session_version || 0)
      |> put_session(:session_started_at, session_started_at(conn))
      |> put_flash(:info, gettext("You are now viewing as %{email}.", email: target.email))
      |> redirect(to: "/dashboard")
    end
  end

  @doc """
  DELETE /impersonate — ends the impersonation and restores the original
  admin session. No-op (with an error flash) when not impersonating.
  """
  def stop_impersonating(conn, _params) do
    case get_session(conn, :impersonator_id) do
      nil ->
        conn
        |> put_flash(:error, gettext("You are not impersonating any user."))
        |> redirect(to: "/dashboard")

      impersonator_id ->
        target = conn.assigns[:current_user]

        {:ok, _} =
          audit_conn(
            conn,
            impersonator_id,
            "impersonate.stop",
            "user",
            (target && target.id) || impersonator_id,
            %{"email" => target && target.email}
          )

        # Se restaura la versión del admin: si le cambiaron la contraseña o lo
        # suspendieron mientras veía como otro, esta cookie ya no sirve.
        admin = Accounts.get_user(impersonator_id)

        conn
        |> configure_session(renew: true)
        |> delete_session(:impersonator_id)
        |> delete_session(:impersonator_session_version)
        |> delete_session(:impersonator_session_started_at)
        |> put_session(:user_id, impersonator_id)
        |> put_session(:session_version, (admin && admin.session_version) || 0)
        |> put_flash(:info, "Volviste a tu cuenta.")
        |> redirect(to: "/dashboard")
    end
  end

  # El reloj del tope absoluto de sesión NO se reinicia con una impersonación:
  # sigue contando desde el login real del humano.
  defp session_started_at(conn) do
    get_session(conn, :session_started_at) || System.system_time(:second)
  end
end
