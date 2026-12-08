defmodule TokengateWeb.ReadOnlyOperatorTest do
  @moduledoc """
  Permiso `users.read_only_operator`: abre /stats (todas sus pantallas) y
  /operations/monitoring con alcance de toda la organización, y no abre nada
  más. Estas pruebas fijan las tres mitades del permiso:

    * entra a las dos superficies de lectura, con datos de otros usuarios;
    * NO entra a ninguna sección de escritura (ni a las otras de Operaciones);
    * sin el permiso, las dos superficies siguen cerradas como antes.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Tokengate.{Accounts, Logs, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role, attrs \\ %{}) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(
        Map.merge(
          %{
            email: "ops-#{u}@example.com",
            name: "Ops #{u}",
            password: "password-secret-#{u}1",
            global_role: role
          },
          attrs
        )
      )

    # Los textos que se afirman aquí son los de la UI en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  # Operador de solo lectura: rol normal ("user") + el permiso concedido por un
  # admin, que es el único camino (`register_user` no puede otorgárselo).
  defp register_operator do
    %{user: user, password: password} = register("user")

    {:ok, user} =
      Accounts.admin_update_user(user, %{"read_only_operator" => "true"})

    %{user: user, password: password}
  end

  defp login(conn, %{user: user, password: password}) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  # Una fila de log que NO pertenece al operador: si el feed la muestra, es
  # porque el alcance es de toda la organización.
  defp foreign_log do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Grupo Ajeno #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "dueno-#{u}@example.com",
        name: "Dueño #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_requested: "model-#{u}",
        model_responded: "model-#{u}",
        agent_type: "api",
        client_agent: "unknown",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: "0.001",
        latency_ms: 12,
        streaming: false
      })

    %{owner: owner, group: group}
  end

  describe "las superficies de lectura" do
    test "el operador abre /stats con alcance de toda la organización", %{conn: conn} do
      operator = register_operator()
      conn = login(conn, operator)

      {:ok, view, html} = live(conn, ~p"/stats")

      # La banda de la página dice el alcance: no es «Tu consumo».
      assert html =~ "Organización completa"
      assert has_element?(view, "#stats-nav")

      # El Resumen también es de alcance de organización: la card de
      # concurrencia pico solo existe con ese alcance.
      {:ok, overview, _html} = live(conn, ~p"/stats/overview")
      assert has_element?(overview, "#peak-concurrency")
    end

    test "el operador abre el feed de /operations/monitoring y ve logs ajenos", %{conn: conn} do
      %{owner: owner} = foreign_log()
      operator = register_operator()
      conn = login(conn, operator)

      {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

      assert has_element?(view, "#logs", owner.email)
    end

    test "el operador conserva los eventos de lectura (filtros, feed en vivo)", %{conn: conn} do
      operator = register_operator()
      conn = login(conn, operator)

      {:ok, view, _html} = live(conn, ~p"/operations/monitoring")

      # Un evento de la pantalla: el hook de defensa en profundidad rechaza
      # los eventos de quien no lee la organización, así que el pause del feed
      # es la prueba de que el operador sí los conserva.
      assert has_element?(view, "#monitoring-pause-btn")
      render_click(element(view, "#monitoring-pause-btn"))
      assert has_element?(view, "#monitoring-pause-btn.btn-warning")
    end

    test "retirar el permiso cierra el acceso en el siguiente mount", %{conn: conn} do
      operator = register_operator()
      conn = login(conn, operator)

      {:ok, _view, _html} = live(conn, ~p"/stats")

      {:ok, _user} =
        Accounts.admin_update_user(operator.user, %{"read_only_operator" => "false"})

      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats")
    end
  end

  describe "lo que el permiso NO abre" do
    test "las secciones de escritura siguen cerradas para el operador", %{conn: conn} do
      operator = register_operator()
      conn = login(conn, operator)

      for path <- [
            ~p"/access/users",
            ~p"/access/services",
            ~p"/budget/profiles",
            ~p"/budget/topups",
            ~p"/catalog/providers",
            ~p"/catalog/models",
            ~p"/catalog/router",
            ~p"/operations/audit",
            ~p"/operations/observability",
            ~p"/operations/notifications",
            ~p"/operations/maintenance",
            ~p"/operations/mcp",
            ~p"/calculator"
          ] do
        assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, path),
               "el operador de solo lectura no debería abrir #{path}"

        # Sin reiniciar sesión: la cookie es la misma, el permiso no cambia.
      end
    end
  end

  describe "sin el permiso nada cambia" do
    test "un usuario normal sigue sin entrar a /stats ni a monitoring", %{conn: conn} do
      user = register("user")
      conn = login(conn, user)

      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats")
      assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/stats/overview")

      assert {:error, {:redirect, %{to: "/dashboard"}}} =
               live(conn, ~p"/operations/monitoring")
    end

    test "el admin entra a las dos y no lleva la marca de solo lectura", %{conn: conn} do
      admin = register("admin")
      conn = login(conn, admin)

      {:ok, view, _html} = live(conn, ~p"/operations/monitoring")
      refute has_element?(view, "#read-only-badge")
    end
  end

  describe "sidebar" do
    test "el operador ve Stats y Monitoring, y ninguna sección de escritura", %{conn: conn} do
      operator = register_operator()
      conn = login(conn, operator)

      {:ok, view, _html} = live(conn, ~p"/stats")

      assert has_element?(view, "#sidebar-link-stats")
      assert has_element?(view, "#sidebar-link-operations-monitoring")
      assert has_element?(view, "#read-only-badge")

      refute has_element?(view, "#sidebar-section-catalogo")
      refute has_element?(view, "#sidebar-section-acceso")
      refute has_element?(view, "#sidebar-section-budget")
      refute has_element?(view, "#sidebar-section-operaciones")
      refute has_element?(view, "#sidebar-link-calculator")
    end
  end

  describe "concesión desde /access/users" do
    test "el admin enciende y apaga el permiso desde la edición del usuario", %{conn: conn} do
      admin = register("admin")
      target = register("user")
      conn = login(conn, admin)

      {:ok, view, _html} = live(conn, ~p"/access/users")

      render_click(view, "edit_user", %{"id" => target.user.id})
      assert has_element?(view, "#user-edit-modal #user-read-only-operator")

      render_submit(view, "save_user", %{
        "user" => %{"read_only_operator" => "true"}
      })

      assert Accounts.get_user(target.user.id).read_only_operator

      # Y de vuelta: el checkbox desmarcado manda "false" (input escondido).
      render_click(view, "edit_user", %{"id" => target.user.id})
      render_submit(view, "save_user", %{"user" => %{"read_only_operator" => "false"}})

      refute Accounts.get_user(target.user.id).read_only_operator
    end

    test "la tabla marca al operador sin abrir el modal", %{conn: conn} do
      admin = register("admin")
      %{user: operator} = register_operator()
      conn = login(conn, admin)

      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#read-only-#{operator.id}")
    end
  end
end
