defmodule TokengateWeb.UsersLiveTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs}
  alias Tokengate.Accounts.User
  alias Tokengate.Repo
  alias TokengateWeb.StatsHelpers

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "users-#{u}@example.com",
        name: "Users #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    # Este archivo afirma los mensajes en español del LiveView; el idioma por
    # defecto de la UI es inglés, así que el usuario arranca en español.
    {:ok, user} = Accounts.update_user_locale(user, "es")

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  # Volumen para los tests de paginado. Inserta directo (sin Bcrypt): solo
  # hacen falta filas, no credenciales válidas. Nombres "Paginado NN" para que
  # el orden por nombre (el default de la tabla) sea determinista.
  defp bulk_users(count) do
    for i <- 1..count do
      %User{}
      |> Ecto.Changeset.change(%{
        email: "pag-#{unique()}-#{i}@example.com",
        name: "Paginado #{String.pad_leading(Integer.to_string(i), 2, "0")}",
        password_hash: "not-a-real-hash",
        global_role: "user"
      })
      |> Repo.insert!()
    end
  end

  # Usuario insertado con fecha de creación y estado explícitos: para revisar
  # que cada columna ordena por SU valor («Creado» incluido).
  defp user_created_at(name, %DateTime{} = at, status \\ "active") do
    %User{}
    |> Ecto.Changeset.change(%{
      email: "created-#{unique()}@example.com",
      name: name,
      password_hash: "not-a-real-hash",
      global_role: "user",
      status: status,
      inserted_at: at
    })
    |> Repo.insert!()
  end

  # Gasto atribuido a una membresía (para las columnas de consumo).
  defp spend_via(member, usd) do
    {:ok, _} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "gpt-4",
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        provider_cost_usd: Decimal.new(usd)
      })
  end

  # Counts the Ecto queries that touch `request_logs` while `fun` runs.
  # Telemetry handlers are node-global, so queries issued by the LiveView
  # process (not just this one) are counted.
  defp count_request_log_queries(fun) do
    counter = :counters.new(1, [:atomics])
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:tokengate, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata[:source] == "request_logs", do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler_id)
    end

    :counters.get(counter, 1)
  end

  ## Auth -------------------------------------------------------------------

  test "unauthenticated visitors are redirected to /login", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/access/users")
  end

  test "regular user is redirected to /dashboard (admin-only)", %{conn: conn} do
    %{user: user, password: password} = register("user")
    conn = login(conn, user, password)
    assert {:error, {:redirect, %{to: "/dashboard"}}} = live(conn, ~p"/access/users")
  end

  ## Admin views ------------------------------------------------------------

  test "admin sees users list with create button", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, html} = live(conn, ~p"/access/users")

    assert html =~ "Usuarios"
    assert has_element?(view, "#new-user-btn")
  end

  test "admin sees existing users in the table", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    _other = register("user")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    assert has_element?(view, "#users")
    assert has_element?(view, "#new-user-btn")
  end

  test "admin sees spend column with user budget rollup", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{user: member_user} = register("user")

    {:ok, group} =
      Accounts.create_group(%{
        "name" => "Spend Group #{unique()}",
        "monthly_budget_per_user_usd" => "100.00"
      })

    {:ok, member} =
      Accounts.create_group_member(%{"user_id" => member_user.id, "group_id" => group.id})

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        model_requested: "gpt-4",
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        provider_cost_usd: Decimal.new("7.25")
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    assert has_element?(view, "#spend-#{member_user.id}", "$7.25")
    # Sin requests el gasto es $0.00 (ausencia en el agregado = no gastó), no «—»:
    # «—» se leía como «no se calculó».
    assert has_element?(view, "#spend-#{admin.id}", "$0.00")
    assert has_element?(view, "#total-spend-#{admin.id}", "$0.00")
  end

  test "un usuario sin requests muestra $0.00 en las dos columnas de gasto", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{user: member_without_logs} = register("user")
    %{user: without_membership} = register("user")

    {:ok, group} = Accounts.create_group(%{"name" => "Sin logs #{unique()}"})

    {:ok, _} =
      Accounts.create_group_member(%{
        "user_id" => member_without_logs.id,
        "group_id" => group.id
      })

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    # Con membresía y sin logs: el agregado del mes trae la fila (0), el total
    # histórico no — los dos tienen que leerse igual.
    assert has_element?(view, "#spend-#{member_without_logs.id}", "$0.00")
    assert has_element?(view, "#total-spend-#{member_without_logs.id}", "$0.00")

    # Sin membresía no aparece en ningún agregado: tampoco es «—».
    assert has_element?(view, "#spend-#{without_membership.id}", "$0.00")
    assert has_element?(view, "#total-spend-#{without_membership.id}", "$0.00")
  end

  describe "credit column" do
    test "shows consumed/total limit for a user in a group with a monthly limit", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: member_user} = register("user")

      {:ok, group} =
        Accounts.create_group(%{
          name: "Credit Group #{unique()}",
          monthly_spend_limit_usd: "100.00"
        })

      {:ok, member} =
        Accounts.create_group_member(%{"user_id" => member_user.id, "group_id" => group.id})

      # $30 consumidos del techo: la celda lee consumido / techo (misma
      # lectura que /stats y el dashboard), no el remanente.
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          model_requested: "gpt-4",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          provider_cost_usd: Decimal.new("30.00")
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#credit-#{member_user.id}", "30.0000 / 100.0000")
    end

    test "shows Ilimitado badge for users marked unlimited", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: plain} = register("user")

      {:ok, group} =
        Accounts.create_group(%{name: "Unlimited #{unique()}", unlimited_spend: true})

      {:ok, _} =
        Accounts.create_group_member(%{"user_id" => plain.id, "group_id" => group.id})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#credit-#{plain.id}", "Ilimitado")
    end

    test "un techo propio sin membresía muestra su gasto real, no ceros", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      # Sin membresía no hay clave API, así que este estado solo llega por
      # datos heredados (backfill). El `request_logs` necesita un
      # `group_member_id` (lo exige el changeset para `subject_type: "user"`) y
      # aquí se usa el de otra membresía: el gasto del sujeto se agrega por la
      # columna `user_id`, que es la que mira la columna de crédito.
      %{user: orphan} = register("user")

      {:ok, orphan} =
        Accounts.update_user(orphan, %{"monthly_spend_limit_usd" => "100.00"})

      {:ok, group} = Accounts.create_group(%{name: "Orphanholder #{unique()}"})

      {:ok, elsewhere} =
        Accounts.create_group_member(%{"user_id" => admin.id, "group_id" => group.id})

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: elsewhere.id,
          user_id: orphan.id,
          model_requested: "gpt-4",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          provider_cost_usd: Decimal.new("30.00")
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert Accounts.list_group_members_for_user(orphan.id) == []
      assert has_element?(view, "#credit-#{orphan.id}", "30.0000 / 100.0000")
    end

    # La columna «Monthly spend» y el gasto del motor de crédito son el MISMO
    # agregado (mes UTC, `SUM(provider_cost_usd)` por `user_id`). Este test fija
    # la paridad: la celda se lee del mapa de crédito cacheado, así que un
    # usuario con membresía, uno sin membresía y un gasto financiado por top-up
    # tienen que renderizar exactamente lo que dice el agregado.
    test "monthly spend column is the same aggregate the credit engine uses", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      {:ok, group} = Accounts.create_group(%{name: "Parity #{unique()}"})

      %{user: with_member} = register("user")

      {:ok, member} =
        Accounts.create_group_member(%{"user_id" => with_member.id, "group_id" => group.id})

      %{user: no_member} = register("user")

      {:ok, topup_owner} =
        %Tokengate.Credits.Topup{}
        |> Tokengate.Credits.Topup.changeset(%{
          user_id: no_member.id,
          amount_usd: Decimal.new("10.000000")
        })
        |> Repo.insert()

      spent_at = DateTime.utc_now() |> DateTime.truncate(:second)

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          model_requested: "gpt-4",
          inserted_at: spent_at,
          provider_cost_usd: Decimal.new("30.00")
        })

      # Usuario sin membresía: el sujeto es el propio `user_id`.
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: no_member.id,
          model_requested: "gpt-4",
          inserted_at: spent_at,
          provider_cost_usd: Decimal.new("12.50")
        })

      # Gasto debitado a un top-up: `spend` lo cuenta (todo coste), `limit_spend`
      # no. La columna mensual es `spend`, así que aquí se ve.
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          user_id: no_member.id,
          credit_topup_id: topup_owner.id,
          model_requested: "gpt-4",
          inserted_at: spent_at,
          provider_cost_usd: Decimal.new("7.25")
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      aggregates = Tokengate.Credits.user_credit_aggregates()

      for {user, expected} <- [
            {with_member, Decimal.new("30.00")},
            {no_member, Decimal.new("19.75")}
          ] do
        assert Decimal.equal?(Map.get(aggregates.spend, user.id), expected)

        assert has_element?(
                 view,
                 "#spend-#{user.id}",
                 "$" <> StatsHelpers.format_usd(expected)
               )
      end
    end

    test "credit column is sortable (desc default: most consumed first)", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      %{user: rich} = register("user")
      %{user: poor} = register("user")

      {:ok, group_rich} =
        Accounts.create_group(%{
          name: "Rich #{unique()}",
          monthly_spend_limit_usd: "200.00"
        })

      {:ok, group_poor} =
        Accounts.create_group(%{name: "Poor #{unique()}", monthly_spend_limit_usd: "50.00"})

      {:ok, member_rich} =
        Accounts.create_group_member(%{"user_id" => rich.id, "group_id" => group_rich.id})

      {:ok, poor_member} =
        Accounts.create_group_member(%{"user_id" => poor.id, "group_id" => group_poor.id})

      # El rico consume poco de un techo grande (10/200); el pobre consume casi
      # todo el suyo (40/50). El orden es por CONSUMO, así que el pobre va
      # primero — el remanente (190 vs 10) ordenaría al revés.
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member_rich.id,
          model_requested: "gpt-4",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          provider_cost_usd: Decimal.new("10.00")
        })

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: poor_member.id,
          model_requested: "gpt-4",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          provider_cost_usd: Decimal.new("40.00")
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # El default de la tabla es por nombre (rich se registró primero), así
      # que hay que pedir el orden por crédito: desc = más consumo primero.
      html = view |> element("th button[phx-value-field='credit']") |> render_click()

      rich_first? = fn html ->
        Regex.scan(~r/id="user-([0-9a-f-]+)"/, html)
        |> Enum.map(&Enum.at(&1, 1))
        |> Enum.filter(&(&1 in [to_string(rich.id), to_string(poor.id)]))
      end

      assert rich_first?.(html) == [to_string(poor.id), to_string(rich.id)]
    end

    test "an interactive event reuses the cached credit aggregates (no request_logs scan)",
         %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: member_user} = register("user")

      {:ok, group} =
        Accounts.create_group(%{
          name: "Cached Credit #{unique()}",
          monthly_spend_limit_usd: "100.00"
        })

      {:ok, member} =
        Accounts.create_group_member(%{"user_id" => member_user.id, "group_id" => group.id})

      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          model_requested: "gpt-4",
          inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
          provider_cost_usd: Decimal.new("30.00")
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # Mount warms the whole-table credit aggregates. A search keystroke
      # reloads the table through the same path as sort and page changes, and
      # it must answer from those maps: no aggregate over request_logs.
      assert count_request_log_queries(fn ->
               view |> element("#search-form") |> render_change(%{"q" => ""})
             end) == 0

      # The cached reload renders the same money as the warm mount.
      assert has_element?(view, "#credit-#{member_user.id}", "30.0000 / 100.0000")
    end
  end

  ## Flat listing + sorting ----------------------------------------------------

  test "users are listed flat (no group group headers), alphabetical by name", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{group: group, owner: _owner} = group_with_log()

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    # No group header rows — the table is a flat alphabetical list.
    refute has_element?(view, "tr#group-#{group.id}")
    refute has_element?(view, "tr#group-none", "Sin grupo")
    # The admin (no group) still appears as a regular row.
    assert has_element?(view, "tr#user-#{admin.id}")
  end

  test "a user with a sub appears once, with their sub badge", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    %{user: member_user} = register("user")

    {:ok, sub} = Accounts.create_group(%{name: "Multi A #{unique()}"})
    {:ok, _} = Accounts.create_group_member(%{user_id: member_user.id, group_id: sub.id})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    # Una sola fila por usuario, con su sub mensual. (Un usuario no puede
    # tener dos: la DB lo impide con un índice único sobre user_id.)
    assert has_element?(view, "tr#user-#{member_user.id}", sub.name)
  end

  test "clicking the Usuario sort header re-orders rows alphabetically", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    {:ok, group} = Accounts.create_group(%{name: "Sort Group #{unique()}"})

    {:ok, zeta} =
      Accounts.register_user(%{
        email: "zeta-#{unique()}@example.com",
        name: "Zeta",
        password: "password-secret-z1",
        global_role: "user"
      })

    {:ok, alpha} =
      Accounts.register_user(%{
        email: "alpha-#{unique()}@example.com",
        name: "Alpha",
        password: "password-secret-a1",
        global_role: "user"
      })

    {:ok, _} = Accounts.create_group_member(%{user_id: zeta.id, group_id: group.id})
    {:ok, _} = Accounts.create_group_member(%{user_id: alpha.id, group_id: group.id})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    row_order = fn view ->
      Regex.scan(~r/<tr[^>]+id="(user-[^"]+)"/, render(view))
      |> Enum.map(fn [_full, id] -> id end)
      |> Enum.filter(&(&1 in ["user-#{alpha.id}", "user-#{zeta.id}"]))
    end

    # Default sort is name asc → Alpha before Zeta.
    assert row_order.(view) == ["user-#{alpha.id}", "user-#{zeta.id}"]

    # Toggle to desc → Zeta first.
    view |> element("th button[phx-value-field='name']") |> render_click()
    assert row_order.(view) == ["user-#{zeta.id}", "user-#{alpha.id}"]

    # Toggle back to asc.
    view |> element("th button[phx-value-field='name']") |> render_click()
    assert row_order.(view) == ["user-#{alpha.id}", "user-#{zeta.id}"]
  end

  test "every column sorts by its own value (and no longer pins admins on top)",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    # Ana: creada hace 5 días, grupo Zeta (techo 200), 10 de consumo.
    # Beto: creado hace 10 días, grupo Alfa (techo 50), 40 de consumo.
    # Carla: creada hace 20 días, suspendida, sin grupo y sin gasto.
    carla = user_created_at("Carla", DateTime.add(now, -20, :day), "suspended")
    beto = user_created_at("Beto", DateTime.add(now, -10, :day))
    ana = user_created_at("Ana", DateTime.add(now, -5, :day))

    {:ok, alfa} = Accounts.create_group(%{name: "Alfa", monthly_spend_limit_usd: "50.00"})
    {:ok, zeta} = Accounts.create_group(%{name: "Zeta", monthly_spend_limit_usd: "200.00"})

    {:ok, member_beto} =
      Accounts.create_group_member(%{"user_id" => beto.id, "group_id" => alfa.id})

    {:ok, member_ana} =
      Accounts.create_group_member(%{"user_id" => ana.id, "group_id" => zeta.id})

    spend_via(member_beto, "40.00")
    spend_via(member_ana, "10.00")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    first_row = fn html ->
      Regex.scan(~r/<tr[^>]+id="user-([^"]+)"/, html)
      |> List.first()
      |> Enum.at(1)
    end

    # Rol: asc = "admin" primero (legítimo); desc = "user", desempatado por
    # nombre → Ana. Antes el admin quedaba anclado arriba en ambas.
    html = view |> element("th button[phx-value-field='role']") |> render_click()
    assert first_row.(html) == to_string(admin.id)

    html = view |> element("th button[phx-value-field='role']") |> render_click()
    assert first_row.(html) == to_string(ana.id)

    # Estado: asc = activos primero (desempate por nombre → Ana); desc =
    # suspendidas primero (Carla).
    html = view |> element("th button[phx-value-field='status']") |> render_click()
    assert first_row.(html) == to_string(ana.id)

    html = view |> element("th button[phx-value-field='status']") |> render_click()
    assert first_row.(html) == to_string(carla.id)

    # Perfiles de límites: desc por nombre de grupo → Zeta (Ana) arriba.
    html = view |> element("th button[phx-value-field='groups']") |> render_click()
    html = view |> element("th button[phx-value-field='groups']") |> render_click()
    assert first_row.(html) == to_string(ana.id)

    # Techo mensual: el orden es por CONSUMO → Beto (40 de 50) antes que Ana
    # (10 de 200).
    html = view |> element("th button[phx-value-field='credit']") |> render_click()
    assert first_row.(html) == to_string(beto.id)

    # Gasto del mes: desc → Beto (40) antes que Ana (10).
    html = view |> element("th button[phx-value-field='monthly_spend']") |> render_click()
    assert first_row.(html) == to_string(beto.id)

    # Gasto total: desc → Beto.
    html = view |> element("th button[phx-value-field='total_spend']") |> render_click()
    assert first_row.(html) == to_string(beto.id)

    # Creado: desc → el admin, que se registró ahora mismo.
    html = view |> element("th button[phx-value-field='inserted_at']") |> render_click()
    assert first_row.(html) == to_string(admin.id)

    # Creado: asc → Carla (la más antigua), con el admin al final y no anclado.
    html = view |> element("th button[phx-value-field='inserted_at']") |> render_click()
    assert first_row.(html) == to_string(carla.id)
  end

  ## Create user ------------------------------------------------------------

  test "admin can create a new user without a sub", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#new-user-btn") |> render_click()
    assert has_element?(view, "#user-form")

    html =
      view
      |> form("#user-form", %{
        user: %{
          email: "newuser@example.com",
          name: "New User",
          password: "valid-password-123",
          global_role: "user"
        }
      })
      |> render_submit()

    assert html =~ "Usuario creado"
  end

  test "admin can create a new user with a sub", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    {:ok, sub} = Accounts.create_group(%{name: "Group A #{unique()}"})

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#new-user-btn") |> render_click()
    assert has_element?(view, "#user-form")

    # Select único: un usuario pertenece a UNA sola sub mensual.
    assert has_element?(view, "select[name='user[sub_id]']")
    refute has_element?(view, "select[name='user[group_ids][]']")

    html =
      view
      |> form("#user-form", %{
        user: %{
          email: "multigroup@example.com",
          name: "Multi Group",
          password: "valid-password-123",
          global_role: "user",
          sub_id: sub.id
        }
      })
      |> render_submit()

    assert html =~ "Usuario creado"

    # Verify user was created and has 1 membership with an API key
    user = Accounts.get_user_by_email("multigroup@example.com")
    assert user

    memberships = Accounts.list_group_members_for_user(user.id)
    assert length(memberships) == 1

    for member <- memberships do
      assert member.api_key
      assert member.status == "active"
    end
  end

  test "admin cannot create user with weak password", %{conn: conn} do
    %{user: admin, password: password} = register("admin")
    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#new-user-btn") |> render_click()

    html =
      view
      |> form("#user-form", %{
        user: %{
          email: "weak@example.com",
          name: "Weak",
          password: "short",
          global_role: "user"
        }
      })
      |> render_submit()

    refute html =~ "Usuario creado"
  end

  ## Edit user --------------------------------------------------------------

  test "admin can edit a user's role", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#edit-#{target.id}") |> render_click()
    assert has_element?(view, "#user-edit-form")

    html =
      view
      |> form("#user-edit-form", %{
        user: %{name: target.name, global_role: "admin", status: "active"}
      })
      |> render_submit()

    assert html =~ "Usuario actualizado"

    updated = Accounts.get_user!(target.id)
    assert updated.global_role == "admin"
  end

  test "admin can set a user's own concurrency/RPM limits from the edit form", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#edit-#{target.id}") |> render_click()

    # Los límites propios del usuario son el primer eslabón de la regla única
    # `propio || contenedor || default`: el form de edición los expone.
    assert has_element?(view, "#user-edit-form input[name='user[default_concurrency_limit]']")
    assert has_element?(view, "#user-edit-form input[name='user[default_rpm_limit]']")

    html =
      view
      |> form("#user-edit-form", %{
        user: %{
          name: target.name,
          global_role: "user",
          status: "active",
          default_concurrency_limit: "12",
          default_rpm_limit: "144"
        }
      })
      |> render_submit()

    assert html =~ "Usuario actualizado"

    updated = Accounts.get_user!(target.id)
    assert updated.default_concurrency_limit == 12
    assert updated.default_rpm_limit == 144

    # El form los vuelve a leer del usuario (no son un input de un solo uso).
    view |> element("#edit-#{target.id}") |> render_click()

    assert view
           |> element("#user-edit-form input[name='user[default_concurrency_limit]']")
           |> render() =~ ~s(value="12")
  end

  ## Suspend/activate -------------------------------------------------------

  test "admin can suspend a user", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    html = view |> element("#status-#{target.id}") |> render_click()
    assert html =~ "Usuario suspendido"

    updated = Accounts.get_user!(target.id)
    assert updated.status == "suspended"
  end

  test "suspended user cannot login with password", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target, password: target_password} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")
    view |> element("#status-#{target.id}") |> render_click()

    # Now try to login as the suspended user. The flash is deliberately
    # uniform ("Invalid credentials.") so the login endpoint can't be
    # used to enumerate suspended accounts — the user is still rejected.
    conn = build_conn()
    conn = post(conn, ~p"/login", %{email: target.email, password: target_password})
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Invalid credentials"
    refute get_session(conn, :user_id)
  end

  ## Reset password ---------------------------------------------------------

  test "admin can reset a user's password", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#pwd-#{target.id}") |> render_click()
    assert has_element?(view, "#user-reset-form")

    html =
      view
      |> form("#user-reset-form", %{user: %{password: "new-password-123"}})
      |> render_submit()

    assert html =~ "Contraseña actualizada"

    # Verify the new password works
    conn = build_conn()
    conn = post(conn, ~p"/login", %{email: target.email, password: "new-password-123"})
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Signed in"
  end

  ## Impersonate --------------------------------------------------------------

  test "admin sees impersonate link for other users but not for self", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    assert has_element?(view, "#impersonate-#{target.id}")
    refute has_element?(view, "#impersonate-#{admin.id}")
  end

  test "root admin cannot be impersonated", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")

    # Some tests assume a "root" admin exists; the seed script normally creates
    # `admin@tokengate.local`, but tests don't run seeds. Create it on demand.
    {:ok, root} =
      if existing = Accounts.get_user_by_email("admin@tokengate.local") do
        {:ok, existing}
      else
        Accounts.register_user(%{
          email: "admin@tokengate.local",
          name: "Root Admin",
          password: "RootPass123!"
        })
      end

    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    refute has_element?(view, "#impersonate-#{root.id}")
  end

  ## Delete user -------------------------------------------------------------
  alias Tokengate.Logs
  alias Tokengate.Providers

  defp group_with_log do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Del Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "del-owner-#{u}@example.com",
        name: "Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} =
      Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, _api_key, _token} = Accounts.replace_api_key(member)

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, ma} =
      Providers.create_model(%{
        name: "model-#{u}",
        context_window: 128_000
      })

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: ma.id,
        model_requested: "model-#{u}",
        model_responded: "model-#{u}",
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: "0.005",
        latency_ms: 42,
        streaming: false
      })

    %{group: group, owner: owner, member: member}
  end

  test "admin sees delete button for other users", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    assert has_element?(view, "#delete-#{target.id}")
    refute has_element?(view, "#delete-#{admin.id}")
  end

  test "root admin has no delete button", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")

    {:ok, root} =
      if existing = Accounts.get_user_by_email("admin@tokengate.local") do
        {:ok, existing}
      else
        Accounts.register_user(%{
          email: "admin@tokengate.local",
          name: "Root Admin",
          password: "RootPass123!"
        })
      end

    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    refute has_element?(view, "#delete-#{root.id}")
  end

  test "opening delete modal sets target email", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{user: target} = register("user")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    view |> element("#delete-#{target.id}") |> render_click()

    assert has_element?(view, "#delete-user-modal")
    assert has_element?(view, "#confirm-delete-user")
    assert has_element?(view, "#delete-user-email", target.email)
  end

  test "confirming delete removes user and all associated data", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    %{group: _group, owner: target, member: member} = group_with_log()

    # Verify data exists before delete
    assert Accounts.get_user!(target.id)
    assert Accounts.list_group_members_for_user(target.id) != []

    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    # Open modal then confirm
    view |> element("#delete-#{target.id}") |> render_click()
    html = view |> element("#confirm-delete-user") |> render_click()

    assert html =~ "Audit log entries are kept" or html =~ "auditoría se conservan"

    # User is gone
    assert Accounts.get_user(target.id) == nil

    # Group member is gone (cascade)
    refute Tokengate.Repo.get(Tokengate.Accounts.GroupMember, member.id)

    # API key is gone (cascade)
    refute Tokengate.Repo.get(Tokengate.Accounts.ApiKey, member.id)
  end

  test "admin cannot delete self", %{conn: conn} do
    %{user: admin, password: admin_password} = register("admin")
    conn = login(conn, admin, admin_password)
    {:ok, view, _html} = live(conn, ~p"/access/users")

    # No delete button for self
    refute has_element?(view, "#delete-#{admin.id}")
  end

  ## Paginado ---------------------------------------------------------------

  describe "paginated table" do
    test "page 1 shows 30 users and page 2 the rest", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      users = bulk_users(35)
      first = Enum.at(users, 0)
      last = Enum.at(users, 34)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # admin + 35 → 36 filas en total, 30 por página.
      assert has_element?(view, "#users-pagination")
      assert has_element?(view, "#users-pagination-range", "1–30 de 36")
      assert has_element?(view, "#user-#{first.id}")
      refute has_element?(view, "#user-#{last.id}")
      assert has_element?(view, "#users-pagination-prev[disabled]")

      html = view |> element("#users-pagination-next") |> render_click()

      assert html =~ "31–36 de 36"
      assert has_element?(view, "#users-pagination-page-2[aria-current=page]")
      assert has_element?(view, "#user-#{last.id}")
      refute has_element?(view, "#user-#{first.id}")
      assert has_element?(view, "#users-pagination-next[disabled]")

      view |> element("#users-pagination-prev") |> render_click()

      assert has_element?(view, "#users-pagination-range", "1–30 de 36")
      assert has_element?(view, "#user-#{first.id}")
    end

    test "there is no page-size selector: 30 rows per page, fixed", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      _users = bulk_users(35)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      # El rango ya prueba que la página son 30 filas; que no quede ningún
      # control de tamaño es justo lo que se pidió quitar.
      assert has_element?(view, "#users-pagination-range", "1–30 de 36")
      refute has_element?(view, "#users-pagination-per-page")
      refute has_element?(view, "#users-pagination select")
    end

    test "searching brings the table back to page 1", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      users = bulk_users(35)
      last = Enum.at(users, 34)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#users-pagination-next") |> render_click()
      assert has_element?(view, "#user-#{last.id}")

      view |> element("#search-form") |> render_change(%{"q" => "Paginado 35"})

      assert has_element?(view, "#users-pagination-range", "1–1 de 1")
      assert has_element?(view, "#user-#{last.id}")
      refute has_element?(view, "#users-pagination-page-2")
    end

    test "a search with no matches shows the table's empty state", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#users")

      view |> element("#search-form") |> render_change(%{"q" => "sin-coincidencias-12345"})

      # El componente `.table` oculta la tabla y rinde su empty-state con el id
      # del tbody (`#users-empty`), así que no queda un tbody vacío colgado.
      assert has_element?(view, "#users-empty", "No hay usuarios todavía.")
      refute has_element?(view, "#users")
    end

    test "sorting brings the table back to page 1", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      _users = bulk_users(35)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#users-pagination-next") |> render_click()
      assert has_element?(view, "#users-pagination-range", "31–36 de 36")

      view |> element("th button[phx-value-field='name']") |> render_click()

      assert has_element?(view, "#users-pagination-range", "1–30 de 36")
    end
  end

  ## API keys (N keys con label) --------------------------------------------

  describe "user API keys" do
    defp create_key(user, label) do
      {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      {:ok, key} =
        Accounts.create_api_key(%{
          "subject_type" => "member",
          "user_id" => user.id,
          "key_hash" => key_hash,
          "key_prefix" => key_prefix,
          "label" => label
        })

      key
    end

    test "shows all keys of a user with their labels", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k1 = create_key(target, "laptop")
      k2 = create_key(target, "server")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()

      assert has_element?(view, "#user-keys-modal")
      assert has_element?(view, "#key-#{k1.id}", "laptop")
      assert has_element?(view, "#key-#{k2.id}", "server")
      assert has_element?(view, "#revoke-key-#{k1.id}")
      assert has_element?(view, "#revoke-key-#{k2.id}")
    end

    test "la columna Claves cuenta las keys activas del usuario", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      _k1 = create_key(target, "laptop")
      _k2 = create_key(target, "server")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#keys-#{target.id}", "2 claves")
    end

    test "revoking one key does not affect the other", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k1 = create_key(target, "revocar")
      k2 = create_key(target, "seguir")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()
      assert has_element?(view, "#key-#{k1.id}")
      assert has_element?(view, "#key-#{k2.id}")

      html = view |> element("#revoke-key-#{k1.id}") |> render_click()

      # Contrato W2: revocar = emitir una nueva y anular la anterior. El token
      # nuevo se muestra UNA vez en el panel.
      assert html =~ "Clave revocada"
      assert has_element?(view, "#new-key-token")

      # La vieja queda oculta (soft-delete): no se lista ni como activa ni como
      # revocada. La otra sigue viva, intacta.
      refute has_element?(view, "#key-#{k1.id}")
      refute has_element?(view, "#revoked-key-#{k1.id}")
      assert has_element?(view, "#key-#{k2.id}", "seguir")

      assert Accounts.get_api_key(k1.id).status == "revoked"
      assert Accounts.get_api_key(k2.id).status == "active"

      # La activa nueva conserva el label y es una fila distinta (la vieja no
      # se pisa: su histórico sigue atribuido).
      active = Accounts.list_api_keys_for_user(target.id)
      assert Enum.any?(active, &(&1.id == k2.id))
      replacement = Enum.find(active, &(&1.id != k2.id))
      assert replacement
      assert replacement.id != k1.id
      assert replacement.label == "revocar"
      assert replacement.status == "active"
    end

    test "a revoked key is hidden from the panel (soft-delete, no reactivation)", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k1 = create_key(target, "volver")
      k2 = create_key(target, "seguir")

      {:ok, _} = Accounts.revoke_api_key(k1)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()

      # Soft-delete: la revocada queda oculta del panel (ni activa ni revocada).
      # Reactivar no forma parte del lifecycle; la otra activa sigue visible.
      refute has_element?(view, "#key-#{k1.id}")
      refute has_element?(view, "#revoked-key-#{k1.id}")
      assert has_element?(view, "#revoke-key-#{k2.id}")
      refute has_element?(view, "#reactivate-key-#{k1.id}")

      # Un evento viejo (o forjado) de reactivación ya no tiene handler: lo
      # absorbe el catch-all y el token sigue muerto.
      render_hook(view, "reactivate_user_key", %{"key-id" => k1.id})

      assert Accounts.get_api_key(k1.id).status == "revoked"
      assert Accounts.get_api_key(k2.id).status == "active"
    end

    test "revoking a key of another user is refused while the panel shows a different user",
         %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      %{user: other} = register("other")
      foreign = create_key(other, "ajena")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()

      # Forged event with a foreign key-id while the panel is open.
      html = render_hook(view, "revoke_user_key", %{"key-id" => foreign.id})

      assert html =~ "Clave no encontrada"

      # Ni se revoca ni se emite un reemplazo para el otro usuario.
      assert Accounts.get_api_key(foreign.id).status == "active"
      assert length(Accounts.list_api_keys_for_user(other.id)) == 1
    end

    # El chequeo viejo era `api_key.user_id == socket.assigns.keys_user_id`:
    # panel cerrado (nil) + una key legacy sin user_id daba `nil == nil` = true.
    test "a key with no user_id is not revoked while the panel is closed", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{member: member} = group_with_log()

      {_token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      {:ok, legacy} =
        Accounts.create_api_key(%{
          "subject_type" => "member",
          "group_member_id" => member.id,
          "key_hash" => key_hash,
          "key_prefix" => key_prefix,
          "label" => "legacy"
        })

      assert legacy.user_id == nil

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      html = render_hook(view, "revoke_user_key", %{"key-id" => legacy.id})

      assert html =~ "Clave no encontrada"
      assert Accounts.get_api_key(legacy.id).status == "active"
    end

    test "renaming a key from the panel updates the label and audits it", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k = create_key(target, "viejo")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()

      # El lápiz existe porque users cablea `rename_event` (antes ni se pasaba).
      assert has_element?(view, "#rename-key-#{k.id}")

      view |> element("#rename-key-#{k.id}") |> render_click()
      assert has_element?(view, "#rename-key-form-#{k.id}")

      html =
        view
        |> element("#rename-key-inline-#{k.id}")
        |> render_submit(%{"key-id" => k.id, "key" => %{"label" => "nuevo"}})

      assert html =~ "Clave renombrada"
      assert Accounts.get_api_key(k.id).label == "nuevo"
      assert has_element?(view, "#key-#{k.id}", "nuevo")

      # La auditoría vive en el contexto (mismo camino que servicios).
      entry =
        Repo.get_by(Tokengate.Auditing.AuditLog, action: "api_key.rename", entity_id: k.id)

      assert entry
      assert entry.changes["old_label"] == "viejo"
      assert entry.changes["new_label"] == "nuevo"
    end

    test "a rename on a key of another user is refused", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      %{user: other} = register("other")
      foreign = create_key(other, "ajena")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()

      html =
        render_hook(view, "rename_user_key", %{
          "key-id" => foreign.id,
          "key" => %{"label" => "robada"}
        })

      assert html =~ "No se pudo renombrar la clave"
      assert Accounts.get_api_key(foreign.id).label == "ajena"
    end

    test "deleting a key soft-hides it instead of removing the row", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k = create_key(target, "borrar")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()
      assert has_element?(view, "#hide-key-#{k.id}")

      html = view |> element("#hide-key-#{k.id}") |> render_click()

      assert html =~ "Clave borrada"
      refute has_element?(view, "#key-#{k.id}")
      refute has_element?(view, "#revoked-key-#{k.id}")

      # La fila sigue ahí (atribución histórica) pero oculta y muerta.
      hidden = Accounts.get_api_key(k.id)
      assert hidden
      assert hidden.hidden_at
      assert hidden.status == "revoked"
      assert Accounts.list_api_keys_for_user(target.id) == []
    end

    test "creating a user with a budget shows the initial token once", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      {:ok, sub} = Accounts.create_group(%{name: "Alta #{unique()}"})

      email = "alta-#{unique()}@example.com"

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#new-user-btn") |> render_click()

      html =
        view
        |> form("#user-form", %{
          user: %{
            email: email,
            name: "Alta",
            password: "valid-password-123",
            global_role: "user",
            sub_id: sub.id
          }
        })
        |> render_submit()

      assert html =~ "Usuario creado"

      user = Accounts.get_user_by_email(email)
      assert [key] = Accounts.list_api_keys_for_user(user.id)

      # El panel se abre con el token del alta, que antes se descartaba.
      assert has_element?(view, "#user-keys-modal")
      assert has_element?(view, "#new-key-token")

      shown =
        view
        |> element("#new-key-token code")
        |> render()
        |> String.replace(~r/<[^>]*>/, "")
        |> String.trim()

      # El token mostrado es exactamente el de la key creada (usable, no una
      # máscara): su hash coincide con el guardado.
      assert Accounts.hash_api_key(shown) == key.key_hash
    end

    test "client ids that are not UUIDs never kill the LiveView", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      for {event, params} <- [
            {"view_groups", %{"id" => "no-es-un-uuid"}},
            {"manage_keys", %{"id" => "no-es-un-uuid"}},
            {"edit_user", %{"id" => "no-es-un-uuid"}},
            {"reset_password", %{"id" => "no-es-un-uuid"}},
            {"toggle_status", %{"id" => "no-es-un-uuid"}},
            {"confirm_delete_user", %{"id" => "no-es-un-uuid"}},
            {"view_groups", %{"id" => Ecto.UUID.generate()}},
            {"edit_user", %{"id" => Ecto.UUID.generate()}}
          ] do
        html = render_hook(view, event, params)
        assert html =~ "Usuario no encontrado"
      end

      # La vista sigue viva y sirviendo el listado.
      assert has_element?(view, "#user-#{target.id}")
      assert has_element?(view, "#user-#{admin.id}")
    end

    test "the delete modal tells the truth about the consumption history", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#delete-#{target.id}") |> render_click()

      assert has_element?(view, "#delete-user-modal")
      html = render(view)

      # request_logs no tiene FK a users y group_member_id es SET NULL: el
      # historial NO se borra, sólo pierde la atribución.
      assert html =~ "NO se borra"
      refute html =~ "All consumption history (request_logs)"
    end

    test "creating a key with a label adds it alongside the existing ones", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      k1 = create_key(target, "ci")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()
      assert has_element?(view, "#key-#{k1.id}", "ci")

      html =
        view
        |> form("#new-key-form", %{key: %{label: "nueva"}})
        |> render_submit()

      assert html =~ "Clave creada"
      labels = Accounts.list_api_keys_for_user(target.id) |> Enum.map(& &1.label) |> Enum.sort()
      assert labels == ["ci", "nueva"]
      assert has_element?(view, "#new-key-token")
    end

    # La stickiness es DEL USUARIO (todas sus keys), no de una key ni de una
    # membresía: la acción vive en este modal y limpia las N keys de golpe.
    test "clearing sticky routes drops the stickies of ALL the user's keys", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      _k1 = create_key(target, "laptop")
      _k2 = create_key(target, "server")

      hashes = Accounts.list_api_keys_for_user(target.id) |> Enum.map(& &1.key_hash)
      other_hash = "hash-de-otro-usuario"

      for hash <- hashes ++ [other_hash] do
        Tokengate.Routing.StickyTracker.put(hash, "model-1", "ap-1")
      end

      _ = :sys.get_state(Tokengate.Routing.StickyTracker)

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#keys-#{target.id}") |> render_click()
      assert has_element?(view, "#clear-user-sticky-btn")

      html = view |> element("#clear-user-sticky-btn") |> render_click()

      assert html =~ "Sticky routes limpiadas"

      for hash <- hashes do
        assert Tokengate.Routing.StickyTracker.get(hash, "model-1") == nil
      end

      # La de otro usuario sobrevive.
      assert Tokengate.Routing.StickyTracker.get(other_hash, "model-1") == "ap-1"
    end

    test "saving edit or password after target user deletion flashes error instead of crashing",
         %{
           conn: conn
         } do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#edit-#{target.id}") |> render_click()
      {:ok, _} = Accounts.delete_user(target)

      render_submit(view, "save_user", %{"user" => %{"name" => "Gone", "email" => target.email}})
      assert has_element?(view, "#flash-error")
    end
  end

  describe "mejoras UI/UX, filtros, validación y URL params" do
    test "búsqueda con 1-2 caracteres filtra usuarios en la tabla", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      {:ok, target} =
        Accounts.register_user(%{
          email: "qx-#{unique()}@example.com",
          name: "Qx Match",
          password: "valid-password-123",
          global_role: "user"
        })

      {:ok, other} =
        Accounts.register_user(%{
          email: "other-#{unique()}@example.com",
          name: "Other Person",
          password: "valid-password-123",
          global_role: "user"
        })

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#search-form") |> render_change(%{"q" => "qx"})

      assert has_element?(view, "#user-#{target.id}")
      refute has_element?(view, "#user-#{other.id}")
    end

    test "pills de filtro filtran por rol, estado y sin presupuesto", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: plain} = register("user")
      {:ok, suspended} = Accounts.admin_update_user(plain, %{"status" => "suspended"})
      %{user: budgeted_user} = register("user")

      {:ok, grp} =
        Accounts.create_group(%{name: "FilterGrp #{unique()}", monthly_spend_limit_usd: "20"})

      {:ok, _} = Accounts.create_group_member(%{user_id: budgeted_user.id, group_id: grp.id})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#filter-user-admin") |> render_click()
      assert has_element?(view, "#user-#{admin.id}")
      refute has_element?(view, "#user-#{suspended.id}")

      view |> element("#filter-user-suspended") |> render_click()
      assert has_element?(view, "#user-#{suspended.id}")
      refute has_element?(view, "#user-#{admin.id}")
      refute has_element?(view, "#user-#{budgeted_user.id}")

      view |> element("#filter-user-no_budget") |> render_click()
      assert has_element?(view, "#user-#{admin.id}")
      assert has_element?(view, "#user-#{suspended.id}")
      refute has_element?(view, "#user-#{budgeted_user.id}")
    end

    test "badge de Google vive en la celda User y rol se muestra traducido", %{conn: conn} do
      %{user: admin, password: password} = register("admin")

      {:ok, google_user} =
        Accounts.create_from_google(%{
          google_id: "g-sub-#{unique()}",
          email: "guser-#{unique()}@example.com",
          name: "Ana Lopez",
          avatar_url: nil
        })

      conn = login(conn, admin, password)
      {:ok, view, html} = live(conn, ~p"/access/users")

      assert has_element?(view, "#google-badge-#{google_user.id}", "Google")
      assert has_element?(view, "tr#user-#{google_user.id}", "AL")
      assert has_element?(view, "tr#user-#{admin.id}", "Administrador")
      refute html =~ ">Google</th>"
    end

    test "edit_user conserva sub_id elegido si falla validación de otro campo", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      {:ok, grp} = Accounts.create_group(%{name: "KeepGrp #{unique()}"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#edit-#{target.id}") |> render_click()

      html =
        view
        |> form("#user-edit-form", %{
          user: %{
            name: target.name,
            global_role: "user",
            status: "active",
            default_concurrency_limit: "-5",
            sub_id: grp.id
          }
        })
        |> render_submit()

      assert html =~ "debe ser mayor que 0"
      assert has_element?(view, "select[name='user[sub_id]'] option[value='#{grp.id}'][selected]")
    end

    test "new_user permite fijar límites propios de concurrencia y RPM", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      email = "limits-#{unique()}@example.com"

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users")

      view |> element("#new-user-btn") |> render_click()

      view
      |> form("#user-form", %{
        user: %{
          email: email,
          name: "Limited User",
          password: "valid-password-123",
          global_role: "user",
          default_concurrency_limit: "7",
          default_rpm_limit: "90"
        }
      })
      |> render_submit()

      created = Accounts.get_user_by_email(email)
      assert created.default_concurrency_limit == 7
      assert created.default_rpm_limit == 90
    end

    test "handle_params aplica filtro y búsqueda desde URL", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      %{user: target} = register("user")
      {:ok, target} = Accounts.admin_update_user(target, %{"status" => "suspended"})

      conn = login(conn, admin, password)
      {:ok, view, _html} = live(conn, ~p"/access/users?filter=suspended")

      assert has_element?(view, "#user-#{target.id}")
      refute has_element?(view, "#user-#{admin.id}")
      assert has_element?(view, "#filter-user-suspended.btn-primary")
    end
  end
end
