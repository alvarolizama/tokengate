defmodule TokengateWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use TokengateWeb, :controller
      use TokengateWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and models.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.
  """

  # Root-level files that `plug Plug.Static` must also serve in their digested
  # form: in prod `~p` rewrites them through `cache_static_manifest` to
  # `name-<md5>.ext`, and `only/1` matches exact names only — so a digested
  # favicon was rejected with 403 and the tab showed no icon. `only_matching`
  # compares by prefix, which is the documented way to serve digested root files.
  def static_paths,
    do: ~w(assets fonts images favicon.ico favicon.svg robots.txt apis.md llms.txt)

  def static_prefixes, do: ~w(favicon robots apis llms)

  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      use Gettext, backend: TokengateWeb.Gettext

      import Plug.Conn

      # Audit logging with request context (see TokengateWeb.Audit).
      import TokengateWeb.Audit, only: [audit_conn: 5, audit_conn: 6]

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView

      # Audit logging with request context (see TokengateWeb.Audit).
      import TokengateWeb.Audit, only: [audit: 4, audit: 5]

      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      # Import controller helpers used in HEEx templates
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # Translation
      use Gettext, backend: TokengateWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components
      import TokengateWeb.CoreComponents

      # Timezone-aware date formatting helpers
      import TokengateWeb.TimezoneHelper

      # Common modules used in templates
      alias Phoenix.LiveView.JS
      alias TokengateWeb.Layouts

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: TokengateWeb.Endpoint,
        router: TokengateWeb.Router,
        statics: TokengateWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
