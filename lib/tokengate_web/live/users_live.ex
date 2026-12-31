defmodule TokengateWeb.UsersLive do
  @moduledoc """
  Admin-only CRUD for users.

  Admins can:
    * List all users
    * Create users (email + name + password + global_role)
    * Edit users (name, global_role, status)
    * Reset passwords
    * Suspend/activate users

  The root admin (created via seeds/env vars) cannot be suspended or
  deleted by other admins — it's the bootstrap account.
  """

  use TokengateWeb, :live_view

  import TokengateWeb.AdminComponents
  import TokengateWeb.KeysPanel
  import TokengateWeb.StatsHelpers, only: [budget_cell: 1, format_usd: 1]

  alias Tokengate.Accounts
  alias Tokengate.Accounts.{ApiKey, User}
  alias Tokengate.Credits
  alias Tokengate.Logs
  alias Tokengate.Metrics.DashboardCache

  # Paginado de la tabla: el listado completo se ordena en memoria (el orden
  # depende de agregados de consumo), así que la página solo recorta el tramo
  # que va al stream. El tamaño de página es fijo: el selector de "N por
  # página" no aportaba nada y se leía como un control roto.
  @per_page 30

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    if is_nil(user) or user.global_role != "admin" do
      {:ok,
       socket
       |> put_flash(:error, gettext("You do not have permission to access this section."))
       |> redirect(to: "/dashboard")}
    else
      socket =
        socket
        |> assign(:page_title, gettext("Users") <> " · Tokengate")
        |> stream_configure(:users, dom_id: &"user-#{&1.id}")
        |> assign(:form, nil)
        |> assign(:editing_user_id, nil)
        |> assign(:reset_user_id, nil)
        |> assign(:form_mode, nil)
        |> assign(:delete_target_id, nil)
        |> assign(:delete_target_email, nil)
        |> assign(:all_groups, [])
        |> assign(:is_admin, true)
        |> assign(:search_query, "")
        |> assign(:filter_status, "all")
        |> assign(:sort_field, :name)
        |> assign(:sort_direction, :asc)
        |> assign(:filter_today_spend, false)
        |> assign(:editing_groups_user_id, nil)
        |> assign(:editing_groups_user_name, nil)
        |> assign(:editing_group_ids, [])
        |> assign(:editing_user_sub_id, nil)
        |> assign(:keys_user_id, nil)
        |> assign(:keys_user_name, nil)
        |> assign(:keys, [])
        |> assign(:keys_spend, %{})
        |> assign(:keys_counts, %{})
        |> assign(:editing_key_id, nil)
        |> assign(:new_key_token, nil)
        |> assign(:keys_spend_version, 0)
        |> assign(:page, 1)
        |> assign(:per_page, @per_page)
        |> assign(:total_count, 0)
        |> assign(:total_pages, 1)
        |> assign(:loaded?, false)
        |> require_admin_hook()

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    if socket.assigns[:is_admin] do
      q = Map.get(params, "q", "") |> to_string()
      filter = parse_filter(Map.get(params, "filter"))
      today? = Map.get(params, "today") == "1"
      {sort_field, sort_direction} = parse_sort_params(params)
      page = parse_page(Map.get(params, "page"))

      changed? =
        not socket.assigns.loaded? or
          socket.assigns.search_query != q or
          socket.assigns.filter_status != filter or
          socket.assigns.filter_today_spend != today? or
          socket.assigns.sort_field != sort_field or
          socket.assigns.sort_direction != sort_direction or
          socket.assigns.page != page

      if changed? do
        {:noreply,
         socket
         |> assign(:search_query, q)
         |> assign(:filter_status, filter)
         |> assign(:filter_today_spend, today?)
         |> assign(:sort_field, sort_field)
         |> assign(:sort_direction, sort_direction)
         |> assign(:page, page)
         |> assign(:loaded?, true)
         |> load_users()}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Defense-in-depth: the router already gates this LiveView behind
  # live_session :admin, but a malicious client could fire events directly
  # over the WebSocket. Halt every event for non-admins.
  defp require_admin_hook(socket) do
    attach_hook(socket, :require_admin, :handle_event, fn _event, _params, socket ->
      if socket.assigns[:is_admin] do
        {:cont, socket}
      else
        {:halt, put_flash(socket, :error, gettext("Not authorized."))}
      end
    end)
  end

  ## Data loading ---------------------------------------------------------

  # Sortable columns and their value extractors. Each function receives a
  # user plus the lookup assigns (spend maps, group map) and returns a
  # comparable value.
  @sort_columns ~w(name role status groups credit monthly_spend total_spend inserted_at)a

  defp load_users(socket) do
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction

    # Monthly per-user spend + limit_spend + live top-ups come from ONE cached
    # whole-table aggregate (5s, single-flight). The old path paid
    # `Budgets.spend_by_user/1` for the monthly column: every group member,
    # user and group row plus six hybrid scans per window, only to read
    # `real_monthly_usd` — a number this same map already carries (same UTC
    # month, same `SUM(provider_cost_usd)`, same `GROUP BY user_id`).
    #
    # The lifetime total keeps its own 60s TTL: it is the most expensive scan
    # of the page and lifetime spend barely moves in 5 seconds.
    aggregates = Credits.user_credit_aggregates()
    monthly_spend_by_user = aggregates.spend

    total_spend_by_user =
      DashboardCache.fetch_or_compute(
        {:users_total_spend_by_user},
        fn -> Tokengate.Logs.total_spend_by_user() end,
        ttl: 60_000
      )

    # Search, count, page and the "spent today" filter are resolved in the DB:
    # the previous path pulled the newest 500 full rows into the BEAM and
    # filtered/ordered/sliced them on every keystroke.
    page =
      Accounts.list_users_page(
        search: socket.assigns[:search_query] || "",
        filter: socket.assigns[:filter_status] || "all",
        page: socket.assigns.page,
        per_page: socket.assigns.per_page,
        sort_field: sort_field,
        sort_direction: sort_direction,
        spent_since: spent_since(socket)
      )

    users = page.entries
    user_ids = Enum.map(users, & &1.id)

    # One query for every page user's memberships, reused for both the group
    # badges and the credit column (it used to load the same rows twice).
    memberships = Accounts.list_users_with_memberships(user_ids)
    user_groups = groups_from_memberships(user_ids, memberships)

    # Conteo de claves activas por usuario — misma columna «Claves» que la
    # tabla de servicios, en una sola query (nada de N+1 por fila).
    keys_counts = Accounts.count_active_api_keys_by_user(user_ids)

    # Límite de gasto efectivo por usuario (propio o heredado del perfil de límites) más el
    # gasto del mes. En lote: una query por sujeto, nunca una por membresía.
    users_credit = users_credit(users, memberships, aggregates)

    # SQL sorts (name/role/status/inserted_at) are already global; the
    # aggregate-backed columns are ordered in memory over the page.
    #
    # LIMITATION: `credit`, `groups`, `monthly_spend` and `total_spend` are
    # computed outside Postgres (aggregates + credits engine), so paging in the
    # DB cannot order by them. Those four columns are sorted WITHIN the current
    # page only — the page slice itself comes from the DB in name order. Making
    # them global again would need the aggregate as a SQL join, which is a much
    # larger change than this table justifies.
    sorted_users =
      if sort_field in Accounts.user_page_sql_sorts() do
        users
      else
        sort_users(
          users,
          sort_field,
          sort_direction,
          %{
            monthly_spend_by_user: monthly_spend_by_user,
            total_spend_by_user: total_spend_by_user,
            user_groups: user_groups,
            users_credit: users_credit
          }
        )
      end

    socket
    |> assign(:monthly_spend_by_user, monthly_spend_by_user)
    |> assign(:total_spend_by_user, total_spend_by_user)
    |> assign(:user_groups, user_groups)
    |> assign(:keys_counts, keys_counts)
    |> assign(:users_credit, users_credit)
    |> assign(:users_empty?, page.total == 0)
    |> assign(:page, page.page)
    |> assign(:total_count, page.total)
    |> assign(:total_pages, page.total_pages)
    |> stream(:users, sorted_users, reset: true)
  end

  # "Spend today" toggle: the same local-day window the spend map reports, so
  # the filtered set and the rendered column agree.
  defp spent_since(socket) do
    if socket.assigns.filter_today_spend do
      timezone = socket.assigns[:timezone] || "Etc/UTC"
      Tokengate.Periods.start_of_day_utc(timezone)
    end
  end

  defp groups_from_memberships(user_ids, memberships) do
    Map.new(user_ids, fn id ->
      groups = memberships |> Map.get(id, []) |> Enum.map(& &1.group) |> Enum.reject(&is_nil/1)
      {id, groups}
    end)
  end

  ## Sorting ---------------------------------------------------------------

  # Applies the selected column sort. Every column sorts strictly by its own
  # value: pinning admins to the top (as it used to) made every other column
  # look unsorted — an admin with no spend beat the top spender. Ties fall back
  # to the name so the order stays stable.
  defp sort_users(users, field, direction, ctx) do
    Enum.sort_by(
      users,
      fn u -> {sort_value(u, field, ctx), String.downcase(u.name || u.email)} end,
      fn {val_a, name_a}, {val_b, name_b} ->
        case compare_sort_values(val_a, val_b, direction) do
          :eq -> compare_sort_values(name_a, name_b, :asc) != :gt
          order -> order == :lt
        end
      end
    )
  end

  defp sort_value(user, :name, _ctx), do: String.downcase(user.name || user.email)
  defp sort_value(user, :role, _ctx), do: user.global_role || ""
  defp sort_value(user, :status, _ctx), do: user.status || ""

  # Consumo del límite mensual efectivo (nil = sin límite definido): la misma
  # cifra que muestra la celda, para que el orden coincida con lo que se lee.
  defp sort_value(user, :credit, ctx) do
    case Map.get(ctx.users_credit, user.id) do
      %{limit_usd: limit, limit_spend_usd: %Decimal{} = spent} when not is_nil(limit) ->
        Decimal.to_float(spent)

      _ ->
        nil
    end
  end

  defp sort_value(user, :groups, ctx) do
    case Map.get(ctx.user_groups, user.id, []) do
      [] -> ""
      groups -> groups |> Enum.map(&String.downcase(&1.name)) |> Enum.join(", ")
    end
  end

  defp sort_value(user, :monthly_spend, ctx) do
    Map.get(ctx.monthly_spend_by_user, user.id)
  end

  defp sort_value(user, :total_spend, ctx) do
    Map.get(ctx.total_spend_by_user, user.id)
  end

  defp sort_value(user, :inserted_at, _ctx), do: user.inserted_at

  # Presupuesto + top-ups por usuario, en lote (una query por tipo de sujeto).
  # El usuario hereda el techo del presupuesto mensual al que pertenece si no
  # define el suyo; sin presupuesto mensual el sujeto es él mismo y su único
  # camino de gasto son sus top-ups.
  #
  # The spend, limit-spend and top-up maps are WHOLE-TABLE aggregates shared
  # through `Credits.user_credit_aggregates/0` (one compute per 5s window,
  # single-flight): the old path recomputed them for the page's subjects on
  # every interactive event, and a search/sort/page change keyed them by a
  # different id list, so it always missed. Selecting the page's rows from
  # those maps is pure in-memory work — no request_logs scan per event.
  defp users_credit(users, memberships, aggregates) do
    summaries =
      users
      |> Enum.flat_map(&Map.get(memberships, &1.id, []))
      |> Credits.summaries(cached: true)

    Map.new(users, fn user ->
      case Map.get(memberships, user.id, []) do
        [] ->
          # Sin membresía no hay resumen del motor: el sujeto es el propio
          # usuario y hay que leer su gasto y sus top-ups igual que en el resto
          # de superficies. Sin esto la columna diría «sin presupuesto» a quien
          # sí tiene crédito, y ceros a quien tiene techo propio con gasto.
          {user.id,
           own_credit(
             user,
             Map.get(aggregates.spend, user.id, Decimal.new(0)),
             Map.get(aggregates.limit_spend, user.id, Decimal.new(0)),
             Map.get(aggregates.topups, user.id)
           )}

        memberships ->
          {user.id, membership_credit(memberships, summaries)}
      end
    end)
  end

  # Usuario sin membresía: el sujeto es él mismo. Su techo es el propio
  # (habitualmente ninguno) y, si lo tiene, el gasto que lo consume y su
  # remanente salen de los logs — antes se fijaban a cero, así que un techo
  # propio sin membresía se leía como agotado. Los top-ups siguen siendo el
  # segundo camino cuando no hay techo.
  defp own_credit(user, spend, against_limit, topup) do
    limit = Credits.user_limit(user, nil)
    remaining_topup = (topup && topup.remaining_topup_usd) || Decimal.new(0)

    remaining_limit =
      case limit.limit_usd do
        nil -> nil
        limit_usd -> max_decimal(Decimal.sub(limit_usd, against_limit), Decimal.new(0))
      end

    %{
      limit_usd: limit.limit_usd,
      unlimited?: limit.unlimited?,
      spend_usd: spend,
      limit_spend_usd: against_limit,
      remaining_limit_usd: remaining_limit,
      topups: (topup && topup.topups) || [],
      remaining_topup_usd: remaining_topup,
      has_path?: Credits.has_path?(limit.unlimited?, remaining_limit, remaining_topup)
    }
  end

  # Usuario con presupuesto mensual: el resumen del motor (límite efectivo +
  # top-ups vigentes) de la membresía.
  defp membership_credit(memberships, summaries) do
    # El primer resumen con camino de gasto gana (normalmente hay uno: un
    # usuario pertenece a un solo presupuesto mensual).
    case Enum.find(Enum.map(memberships, & &1.id), &Map.has_key?(summaries, &1)) do
      nil ->
        %{
          limit_usd: nil,
          unlimited?: false,
          spend_usd: Decimal.new(0),
          limit_spend_usd: Decimal.new(0),
          remaining_limit_usd: nil,
          topups: [],
          remaining_topup_usd: Decimal.new(0)
        }

      id ->
        Map.fetch!(summaries, id)
    end
  end

  # nils always sort last, in both directions (users without spend/groups data).
  # Returns :lt/:gt/:eq so a tie can be broken by the secondary column.
  defp compare_sort_values(nil, nil, _direction), do: :eq
  defp compare_sort_values(nil, _b, _direction), do: :gt
  defp compare_sort_values(_a, nil, _direction), do: :lt

  defp compare_sort_values(a, b, direction) do
    case {compare_vals(a, b), direction} do
      {:eq, _} -> :eq
      {:lt, :asc} -> :lt
      {:lt, :desc} -> :gt
      {:gt, :asc} -> :gt
      {:gt, :desc} -> :lt
    end
  end

  defp compare_vals(%Decimal{} = a, %Decimal{} = b), do: Decimal.compare(a, b)

  # Calendar structs: term order compares the struct as a map — day before
  # month/year — so a column that hands one over would read as unsorted. Each
  # module's own compare/2 is the chronological one.
  defp compare_vals(%mod{} = a, %mod{} = b) when mod in [DateTime, NaiveDateTime, Date],
    do: mod.compare(a, b)

  defp compare_vals(a, b) when is_binary(a) and is_binary(b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  defp compare_vals(a, b) do
    cond do
      a < b -> :lt
      a > b -> :gt
      true -> :eq
    end
  end

  ## Events — search -------------------------------------------------------
  @impl true
  def handle_event("search_users", %{"q" => query}, socket) do
    socket =
      socket
      |> assign(:search_query, query)
      |> assign(:page, 1)
      |> load_users()

    {:noreply, push_patch(socket, to: users_path(socket), replace: true)}
  end

  ## Events — filter --------------------------------------------------------
  def handle_event("toggle_today_spend", _params, socket) do
    socket =
      socket
      |> update(:filter_today_spend, &(!&1))
      |> assign(:page, 1)
      |> load_users()

    {:noreply, push_patch(socket, to: users_path(socket), replace: true)}
  end

  def handle_event("filter_users", %{"filter" => filter}, socket) do
    socket =
      socket
      |> assign(:filter_status, parse_filter(filter))
      |> assign(:page, 1)
      |> load_users()

    {:noreply, push_patch(socket, to: users_path(socket), replace: true)}
  end

  ## Events — paginado ------------------------------------------------------

  def handle_event("go_to_page", %{"page" => page}, socket) do
    socket =
      socket
      |> assign(:page, parse_page(page))
      |> load_users()

    {:noreply, push_patch(socket, to: users_path(socket), replace: true)}
  end

  ## Events — sort ----------------------------------------------------------
  def handle_event("sort_users", %{"field" => field}, socket) do
    with {:ok, field} <- to_sort_field(field),
         true <- field in @sort_columns do
      {sort_field, sort_direction} =
        if socket.assigns.sort_field == field do
          {field, toggle_sort_direction(socket.assigns.sort_direction)}
        else
          {field, default_direction_for(field)}
        end

      socket =
        socket
        |> assign(:sort_field, sort_field)
        |> assign(:sort_direction, sort_direction)
        |> assign(:page, 1)
        |> load_users()

      {:noreply, push_patch(socket, to: users_path(socket), replace: true)}
    else
      _ -> {:noreply, socket}
    end
  end

  ## Events — groups (read-only view modal; memberships are managed per group)

  def handle_event("view_groups", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        memberships = Accounts.list_group_members_for_user(user.id)
        group_ids = Enum.map(memberships, & &1.group_id)

        {:noreply,
         socket
         |> ensure_groups_loaded()
         |> assign(:editing_groups_user_id, user.id)
         |> assign(:editing_groups_user_name, user.name || user.email)
         |> assign(:editing_group_ids, group_ids)}
    end
  end

  def handle_event("cancel_edit_groups", _params, socket) do
    {:noreply,
     socket
     |> assign(:editing_groups_user_id, nil)
     |> assign(:editing_groups_user_name, nil)
     |> assign(:editing_group_ids, [])}
  end

  ## Events — API keys (N keys con label por usuario) -----------------------

  # Las keys de un usuario se cargan solo al abrir su modal: el listado de
  # usuarios no paga N+1 por cada fila.
  def handle_event("manage_keys", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        {:noreply,
         socket
         |> assign(:keys_user_id, user.id)
         |> assign(:keys_user_name, user.name || user.email)
         |> assign(:editing_key_id, nil)
         |> assign(:new_key_token, nil)
         |> load_user_keys(user.id)}
    end
  end

  def handle_event("cancel_manage_keys", _params, socket) do
    {:noreply,
     socket
     |> assign(:keys_user_id, nil)
     |> assign(:keys_user_name, nil)
     |> assign(:keys, [])
     |> assign(:keys_spend, %{})
     |> assign(:editing_key_id, nil)
     |> assign(:new_key_token, nil)}
  end

  def handle_event("create_key", %{"key" => key_params}, socket) do
    user_id = socket.assigns.keys_user_id

    if user_id do
      {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

      attrs = %{
        "subject_type" => "member",
        "user_id" => user_id,
        "label" => String.trim(key_params["label"] || ""),
        "key_hash" => key_hash,
        "key_prefix" => key_prefix,
        "status" => "active"
      }

      attrs = if attrs["label"] == "", do: Map.delete(attrs, "label"), else: attrs

      case Accounts.create_api_key(attrs) do
        {:ok, api_key} ->
          audit(socket, "api_key.create", "api_key", api_key.id, %{
            "label" => api_key.label,
            "user_id" => user_id
          })

          {:noreply,
           socket
           |> assign(:new_key_token, token)
           |> assign(:keys_spend_version, socket.assigns[:keys_spend_version] + 1)
           |> put_flash(:info, gettext("Key created. Copy it now: it is not shown again."))
           |> load_user_keys(user_id)}

        {:error, _changeset} ->
          {:noreply, put_flash(socket, :error, gettext("Could not create the key."))}
      end
    else
      {:noreply, socket}
    end
  end

  # Revocar = emitir una key nueva y anular la anterior (`revoke_and_replace`,
  # el lifecycle único de W2): el token nuevo se muestra UNA vez en el panel.
  #
  # Alcance hermético: el id es del cliente (cast antes de tocar la DB) y la
  # fila tiene que pertenecer al usuario cuyo panel está abierto. Con
  # `api_key.user_id == socket.assigns.keys_user_id` a secas, panel cerrado
  # (nil) + key ajena sin `user_id` también era true (`nil == nil`).
  def handle_event("revoke_user_key", %{"key-id" => api_key_id}, socket) do
    with {:ok, api_key_id} <- Ecto.UUID.cast(api_key_id),
         %ApiKey{} = api_key <- Accounts.get_api_key(api_key_id),
         true <- panel_owns_key?(socket, api_key) do
      case Accounts.revoke_and_replace_api_key(api_key) do
        {:ok, replacement, token} ->
          audit(socket, "api_key.revoke", "api_key", api_key.id, %{
            "label" => api_key.label,
            "user_id" => api_key.user_id,
            "replacement_id" => replacement.id
          })

          {:noreply,
           socket
           |> assign(:new_key_token, token)
           |> assign(:keys_spend_version, socket.assigns[:keys_spend_version] + 1)
           |> put_flash(
             :info,
             gettext("Key revoked. Copy the new one now: it is not shown again.")
           )
           |> load_user_keys(api_key.user_id)}

        {:error, :not_active} ->
          {:noreply, put_flash(socket, :error, gettext("Could not revoke the key."))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Key not found."))}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  # Submit del form inline de rename. Va ANTES del clause del lápiz: su
  # pattern es un superconjunto (el payload del submit también trae "key-id").
  #
  # El contexto hace el chequeo de pertenencia y audita `api_key.rename` con
  # old/new label (mismo camino que servicios); aquí solo se le pasa el sujeto
  # del panel y el actor.
  def handle_event(
        "rename_user_key",
        %{"key-id" => key_id, "key" => %{"label" => label}},
        socket
      )
      when is_binary(label) do
    label = String.trim(label)

    with {:ok, key_id} <- Ecto.UUID.cast(key_id),
         %ApiKey{} = api_key <- Accounts.get_api_key(key_id),
         true <- panel_owns_key?(socket, api_key),
         {:ok, _key} <-
           Accounts.rename_api_key(api_key, label,
             user_id: socket.assigns.keys_user_id,
             actor: socket.assigns.current_user
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Key renamed."))
       |> assign(:editing_key_id, nil)
       |> load_user_keys(socket.assigns.keys_user_id)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Could not rename the key."))}
    end
  end

  # Lápiz de la fila: abre el form inline de rename.
  def handle_event("rename_user_key", %{"key-id" => key_id}, socket) when is_binary(key_id) do
    {:noreply, assign(socket, :editing_key_id, key_id)}
  end

  def handle_event("rename_user_key", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_rename_user_key", _params, socket) do
    {:noreply, assign(socket, :editing_key_id, nil)}
  end

  # Borrar = soft-hide (W2): la fila desaparece de todas las superficies y el
  # token deja de autenticar, pero `request_logs` conserva su atribución.
  def handle_event("hide_user_key", %{"key-id" => api_key_id}, socket) do
    with {:ok, api_key_id} <- Ecto.UUID.cast(api_key_id),
         %ApiKey{} = api_key <- Accounts.get_api_key(api_key_id),
         true <- panel_owns_key?(socket, api_key),
         {:ok, hidden} <- Accounts.hide_api_key(api_key) do
      audit(socket, "api_key.hide", "api_key", hidden.id, %{
        "label" => hidden.label,
        "user_id" => hidden.user_id
      })

      {:noreply,
       socket
       |> put_flash(:info, gettext("Key deleted."))
       |> assign(:keys_spend_version, socket.assigns[:keys_spend_version] + 1)
       |> load_user_keys(socket.assigns.keys_user_id)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  def handle_event("dismiss_new_key_token", _params, socket) do
    {:noreply, assign(socket, :new_key_token, nil)}
  end

  # Limpia las sticky routes del USUARIO (todas sus keys): su próxima petición
  # re-evalúa proveedores en vez de quedarse pegado a uno degradado.
  def handle_event("clear_user_sticky_routes", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        Accounts.clear_user_sticky_routes(user.id)

        audit(socket, "routing.clear_sticky", "user", user.id, %{"email" => user.email})

        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Sticky routes cleared for %{who}. Their next request will be re-routed.",
             who: user.name || user.email
           )
         )
         |> load_user_keys(user.id)}
    end
  end

  def handle_event("new_user", _params, socket) do
    changeset = User.admin_create_changeset(%User{}, %{})

    {:noreply,
     socket
     |> ensure_groups_loaded()
     |> assign(:form, to_form(changeset, as: :user))
     |> assign(:editing_user_id, :new)
     |> assign(:editing_user_sub_id, nil)
     |> assign(:form_mode, :create)}
  end

  def handle_event("edit_user", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        changeset = User.admin_update_changeset(user, %{})

        {:noreply,
         socket
         |> ensure_groups_loaded()
         |> assign(:form, to_form(Map.put(changeset, :params, %{}), as: :user))
         |> assign(:editing_user_id, user.id)
         |> assign(:editing_user_sub_id, current_sub_id(user.id))
         |> assign(:form_mode, :edit)}
    end
  end

  def handle_event("validate_user", %{"user" => user_params}, socket) do
    {sub_id, clean_params} = Map.pop(user_params, "sub_id")
    sub_id = if sub_id in ["", nil], do: nil, else: sub_id

    changeset =
      case socket.assigns.form_mode do
        :create ->
          User.admin_create_changeset(%User{}, clean_params)

        :edit ->
          case fetch_user(socket.assigns.editing_user_id) do
            %User{} = user -> User.admin_update_changeset(user, clean_params)
            nil -> nil
          end

        _ ->
          nil
      end

    if changeset do
      {:noreply,
       socket
       |> assign(:form, to_form(Map.put(changeset, :action, :validate), as: :user))
       |> assign(:editing_user_sub_id, sub_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:form, nil)
     |> assign(:editing_user_id, nil)
     |> assign(:editing_user_sub_id, nil)
     |> assign(:form_mode, nil)
     |> assign(:reset_user_id, nil)}
  end

  def handle_event("save_user", %{"user" => user_params}, socket) do
    case socket.assigns.form_mode do
      :create -> save_new_user(socket, user_params)
      :edit -> save_edit_user(socket, user_params)
      # A submit already in flight lands right after Cancel cleared the mode.
      nil -> {:noreply, socket}
    end
  end

  ## Events — reset password ---------------------------------------------

  def handle_event("reset_password", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        changeset = User.reset_password_changeset(user, %{})

        {:noreply,
         socket
         |> assign(:form, to_form(changeset, as: :user))
         |> assign(:reset_user_id, user.id)
         |> assign(:form_mode, :reset_password)}
    end
  end

  def handle_event("validate_password", %{"user" => user_params}, socket) do
    case fetch_user(socket.assigns.reset_user_id) do
      %User{} = user ->
        changeset =
          user
          |> User.reset_password_changeset(user_params)
          |> Map.put(:action, :validate)

        {:noreply, assign(socket, :form, to_form(changeset, as: :user))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("save_password", %{"user" => user_params}, socket) do
    case fetch_user(socket.assigns.reset_user_id) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("User not found."))
         |> assign(:form, nil)
         |> assign(:reset_user_id, nil)
         |> assign(:form_mode, nil)}

      user ->
        case Accounts.reset_user_password(user, user_params) do
          {:ok, _user} ->
            audit(socket, "user.reset_password", "user", user.id, %{"email" => user.email})

            {:noreply,
             socket
             |> put_flash(:info, gettext("Password updated."))
             |> assign(:form, nil)
             |> assign(:reset_user_id, nil)
             |> assign(:form_mode, nil)}

          {:error, changeset} ->
            {:noreply, assign(socket, :form, to_form(changeset, as: :user))}
        end
    end
  end

  ## Events — suspend/activate -------------------------------------------

  def handle_event("toggle_status", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("User not found."))}

      user ->
        toggle_user_status(socket, user)
    end
  end

  ## Events — delete user -------------------------------------------------

  # La confirmación la dibuja el assign (la primitiva <.modal> se gatea con
  # `:if`): no hay diálogo escondido en el DOM esperando un push del cliente.
  def handle_event("open_delete_modal", %{"id" => user_id, "email" => email}, socket) do
    {:noreply,
     socket
     |> assign(:delete_target_id, user_id)
     |> assign(:delete_target_email, email)}
  end

  # Cerrar la confirmación (✕, Escape o click-away) olvida el objetivo.
  def handle_event("cancel_delete", _params, socket) do
    {:noreply,
     socket
     |> assign(:delete_target_id, nil)
     |> assign(:delete_target_email, nil)}
  end

  def handle_event("confirm_delete_user", %{"id" => user_id}, socket) do
    case fetch_user(user_id) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("User not found."))
         |> assign(:delete_target_id, nil)
         |> assign(:delete_target_email, nil)}

      user ->
        confirm_delete_user(socket, user)
    end
  end

  # Catch-all: an event with an unexpected payload (or from a stale client)
  # leaves the socket untouched instead of raising FunctionClauseError and
  # killing the LiveView.
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp confirm_delete_user(socket, %User{} = user) do
    current_user = socket.assigns.current_user

    cond do
      root_admin?(user) ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("The root administrator cannot be deleted."))
         |> assign(:delete_target_id, nil)
         |> assign(:delete_target_email, nil)}

      user.id == current_user.id ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("You cannot delete your own account."))
         |> assign(:delete_target_id, nil)
         |> assign(:delete_target_email, nil)}

      true ->
        case Accounts.delete_user(user) do
          {:ok, _} ->
            audit(socket, "user.delete", "user", user.id, %{"email" => user.email})

            {:noreply,
             socket
             |> put_flash(
               :info,
               gettext(
                 "User permanently deleted. Audit log entries are kept without user attribution."
               )
             )
             |> assign(:delete_target_id, nil)
             |> assign(:delete_target_email, nil)
             |> load_users()}

          {:error, %Ecto.Changeset{}} ->
            {:noreply, put_flash(socket, :error, gettext("Could not delete the user."))}

          _other ->
            {:noreply, put_flash(socket, :error, gettext("Could not delete the user."))}
        end
    end
  end

  ## Template helpers ------------------------------------------------------

  # Body of `toggle_status`: a client id that resolves to a real user is the
  # only way in, so a missing row cannot reach the root-admin guard.
  defp toggle_user_status(socket, %User{} = user) do
    current_user = socket.assigns.current_user

    cond do
      root_admin?(user) ->
        {:noreply,
         put_flash(socket, :error, gettext("The root administrator cannot be suspended."))}

      user.id == current_user.id ->
        {:noreply,
         put_flash(socket, :error, gettext("You cannot suspend or activate your own account."))}

      true ->
        new_status = if user.status == "active", do: "suspended", else: "active"

        case Accounts.admin_update_user(user, %{"status" => new_status}, actor: current_user) do
          {:ok, _} ->
            audit(socket, "user.toggle_status", "user", user.id, %{
              "email" => user.email,
              "status" => new_status
            })

            msg =
              if new_status == "active",
                do: gettext("User activated."),
                else: gettext("User suspended.")

            {:noreply, socket |> put_flash(:info, msg) |> load_users()}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               gettext("Could not change the status: %{reason}", reason: format_errors(changeset))
             )}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, gettext("Could not change the status."))}
        end
    end
  end

  # A client-supplied id reaches `Repo.get` as a string: a non-UUID would raise
  # `Ecto.Query.CastError` and kill the LiveView, so it is cast first and a
  # missing row is just `nil` (the caller shows a flash).
  defp fetch_user(user_id) do
    with {:ok, user_id} <- Ecto.UUID.cast(user_id) do
      Accounts.get_user(user_id)
    else
      _ -> nil
    end
  end

  # Hermetic scope for the keys panel: the row must belong to the user the
  # panel was opened for. `nil == nil` must never authorize (closed panel +
  # a key with no `user_id`).
  defp panel_owns_key?(socket, %ApiKey{} = api_key) do
    is_binary(socket.assigns.keys_user_id) and api_key.user_id == socket.assigns.keys_user_id
  end

  # Keys activas del usuario + consumo por key (una sola query por lote).
  # Revoked keys are soft-deleted: only active keys render. The revoked rows
  # stay in the DB for attribution but are never listed in the panel. The
  # window is all the retained history: `request_logs` keeps nothing older.
  defp load_user_keys(socket, user_id) do
    keys = Accounts.list_api_keys_for_user(user_id)
    version = socket.assigns[:keys_spend_version] || 0
    spend = cached_spend_by_api_key(keys, version)

    socket
    |> assign(:keys, keys)
    |> assign(:keys_spend, spend)
  end

  # Panel spend is cached for 60s per (sorted key ids, window, version). The
  # sorted ids isolate each subject/test and change on create/revoke/hide; the
  # version counters bump after a mutation so the operator sees fresh numbers
  # immediately instead of a cached value from before the mutation.
  defp cached_spend_by_api_key([], _version), do: %{}

  defp cached_spend_by_api_key(keys, version) do
    ids = keys |> Enum.map(& &1.id) |> Enum.sort()
    # `Logs.retention_cutoff/0` is already midnight UTC (day edge), so it is
    # stable for the whole day and every open/event hits the same cache key.
    from = Logs.retention_cutoff()
    cache_key = {:spend_by_api_key, ids, DateTime.to_unix(from), version}

    DashboardCache.fetch_or_compute(
      cache_key,
      fn -> Accounts.spend_by_api_key(ids, from) end,
      ttl: 60_000
    )
  end

  # Params del paginador: un valor inválido no debe romper el evento; la
  # página se recorta después en `load_users/1`.
  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_page), do: 1

  defp to_sort_field(field) when is_binary(field) do
    {:ok, String.to_existing_atom(field)}
  rescue
    ArgumentError -> :error
  end

  defp toggle_sort_direction(:asc), do: :desc
  defp toggle_sort_direction(:desc), do: :asc

  # Text-ish columns start asc; numeric/date columns start desc (most useful
  # first: biggest spenders, newest users). Crédito: desc = más consumo primero.
  defp default_direction_for(field)
       when field in [:credit, :monthly_spend, :total_spend, :inserted_at],
       do: :desc

  defp default_direction_for(_), do: :asc

  # Gasto del mes de un usuario: ausente en el agregado = no gastó (los usuarios
  # sin membresía no aparecen), no un dato desconocido. Un sujeto sin requests
  # tiene que leerse «$0.00», no «—».
  defp user_monthly_spend(monthly_spend_by_user, user_id) do
    Map.get(monthly_spend_by_user, user_id, Decimal.new(0))
  end

  defp save_new_user(socket, user_params) do
    {sub_id, user_params} = Map.pop(user_params, "sub_id", nil)
    sub_id = if sub_id in ["", nil], do: nil, else: sub_id

    case Accounts.admin_create_user(user_params) do
      {:ok, user} ->
        audit(socket, "user.create", "user", user.id, %{
          "email" => user.email,
          "global_role" => user.global_role
        })

        # Un usuario pertenece a UN solo presupuesto mensual: es el sujeto que
        # le aporta su límite mensual heredado. Se crea la membresía + una key
        # inicial (la key cuelga del usuario: N keys con label).
        #
        # El token del alta se emite UNA sola vez: antes se descartaba
        # (`{_token, ...}`), así que la key nacía inservible porque nadie veía
        # el token. Ahora se deja en el panel de claves del usuario recién
        # creado, que se abre con el aviso de "cópialo ahora".
        created =
          if sub_id do
            with {:ok, member} <-
                   Accounts.create_group_member(%{
                     user_id: user.id,
                     group_id: sub_id,
                     status: "active"
                   }),
                 {:ok, token} <- create_initial_key(user, member) do
              {:ok, token}
            end
          else
            {:ok, nil}
          end

        case created do
          {:ok, token} ->
            {:noreply,
             socket
             |> put_flash(:info, gettext("User created."))
             |> assign(:form, nil)
             |> assign(:editing_user_id, nil)
             |> assign(:form_mode, nil)
             |> load_users()
             |> open_initial_key_panel(user, token)}

          {:error, changeset} ->
            {:noreply,
             socket
             |> put_flash(
               :warning,
               gettext("User created but the budget could not be assigned: %{errors}",
                 errors: format_errors(changeset)
               )
             )
             |> assign(:form, nil)
             |> assign(:editing_user_id, nil)
             |> assign(:form_mode, nil)
             |> load_users()}
        end

      {:error, changeset} ->
        {:noreply,
         socket
         |> assign(:form, to_form(changeset, as: :user))
         |> assign(:editing_user_sub_id, sub_id)}
    end
  end

  defp save_edit_user(socket, user_params) do
    case fetch_user(socket.assigns.editing_user_id) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("User not found."))
         |> assign(:form, nil)
         |> assign(:editing_user_id, nil)
         |> assign(:editing_user_sub_id, nil)
         |> assign(:form_mode, nil)}

      user ->
        do_save_edit_user(socket, user, user_params)
    end
  end

  defp do_save_edit_user(socket, user, user_params) do
    user_id = user.id
    {sub_id, user_params} = Map.pop(user_params, "sub_id", nil)
    sub_id = if sub_id in ["", nil], do: nil, else: sub_id

    # Prevent removing admin from the root seed user
    user_params = protect_root_user(user, user_params)
    actor = socket.assigns.current_user

    if self_demotion?(user, user_params, actor) do
      {:noreply,
       socket
       |> put_flash(:error, gettext("You cannot remove your own administrator role."))
       |> assign(:form, nil)
       |> assign(:editing_user_id, nil)
       |> assign(:editing_user_sub_id, nil)
       |> assign(:form_mode, nil)}
    else
      case Accounts.admin_update_user(user, user_params, actor: actor) do
        {:ok, updated} ->
          audit(socket, "user.update", "user", updated.id, %{
            "email" => updated.email,
            "changes" =>
              user_params
              |> Map.take([
                "name",
                "global_role",
                "status",
                "default_concurrency_limit",
                "default_rpm_limit",
                "read_only_operator"
              ])
              |> Map.put("group_id", sub_id)
          })

          # El presupuesto mensual (antes perfil de límites/sub) se mueve, no se acumula: un
          # usuario tiene uno solo. `sync_user_sub/2` es el único punto que toca membresías.
          case Accounts.sync_user_sub(user_id, sub_id) do
            :ok ->
              {:noreply,
               socket
               |> put_flash(:info, gettext("User updated."))
               |> assign(:form, nil)
               |> assign(:editing_user_id, nil)
               |> assign(:editing_user_sub_id, nil)
               |> assign(:form_mode, nil)
               |> load_users()}

            {:error, reason} ->
              {:noreply,
               socket
               |> put_flash(
                 :error,
                 gettext("User updated, but the budget could not be moved: %{reason}",
                   reason: reason
                 )
               )
               |> assign(:form, nil)
               |> assign(:editing_user_id, nil)
               |> assign(:editing_user_sub_id, nil)
               |> assign(:form_mode, nil)
               |> load_users()}
          end

        {:error, %Ecto.Changeset{} = changeset} ->
          {:noreply,
           socket
           |> assign(:form, to_form(changeset, as: :user))
           |> assign(:editing_user_sub_id, sub_id)}

        {:error, _reason} ->
          {:noreply,
           socket
           |> put_flash(:error, gettext("Could not update the user."))
           |> assign(:form, nil)
           |> assign(:editing_user_id, nil)
           |> assign(:editing_user_sub_id, nil)
           |> assign(:form_mode, nil)}
      end
    end
  end

  # The actor cannot remove its own admin role from the edit form (defense in
  # depth next to the context guard in `Accounts.admin_update_user/3`).
  defp self_demotion?(%User{id: user_id, global_role: "admin"}, params, %User{id: actor_id})
       when user_id == actor_id do
    Map.get(params, "global_role") not in [nil, "admin"]
  end

  defp self_demotion?(_user, _params, _actor), do: false

  # Presupuesto mensual vigente del usuario (uno solo por la invariante de la DB).
  defp current_sub_id(user_id) do
    case Accounts.list_group_members_for_user(user_id) do
      [member | _] -> member.group_id
      [] -> nil
    end
  end

  defp format_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.flat_map(fn {field, msgs} -> Enum.map(msgs, &"#{field} #{&1}") end)
    |> Enum.join(", ")
  end

  defp create_initial_key(user, member) do
    {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    case Accounts.create_api_key(%{
           "subject_type" => "member",
           "user_id" => user.id,
           "group_member_id" => member.id,
           "label" => gettext("initial"),
           "key_hash" => key_hash,
           "key_prefix" => key_prefix,
           "status" => "active"
         }) do
      {:ok, _api_key} -> {:ok, token}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp ensure_groups_loaded(%{assigns: %{all_groups: [_ | _]}} = socket), do: socket
  defp ensure_groups_loaded(socket), do: assign(socket, :all_groups, Accounts.list_groups())

  @valid_filters ~w(all admin user active suspended no_budget)

  defp parse_filter(filter) when filter in @valid_filters, do: filter
  defp parse_filter(_), do: "all"

  defp parse_sort_params(params) do
    field =
      case params["sort"] do
        nil ->
          :name

        raw ->
          case to_sort_field(raw) do
            {:ok, atom} when atom in @sort_columns -> atom
            _ -> :name
          end
      end

    direction =
      case params["dir"] do
        "asc" -> :asc
        "desc" -> :desc
        _ -> default_direction_for(field)
      end

    {field, direction}
  end

  defp users_path(socket) do
    params =
      []
      |> maybe_put_param("q", socket.assigns.search_query, "")
      |> maybe_put_param("filter", socket.assigns.filter_status, "all")
      |> maybe_put_today(socket.assigns.filter_today_spend)
      |> maybe_put_param("sort", Atom.to_string(socket.assigns.sort_field), "name")
      |> maybe_put_dir(socket.assigns.sort_field, socket.assigns.sort_direction)
      |> maybe_put_page(socket.assigns.page)

    case params do
      [] -> ~p"/access/users"
      _ -> ~p"/access/users?#{params}"
    end
  end

  defp maybe_put_param(acc, _key, val, default) when val in [nil, default], do: acc
  defp maybe_put_param(acc, key, val, _default), do: [{key, val} | acc]

  defp maybe_put_today(acc, true), do: [{"today", "1"} | acc]
  defp maybe_put_today(acc, _), do: acc

  defp maybe_put_dir(acc, :name, :asc), do: acc
  defp maybe_put_dir(acc, _field, dir), do: [{"dir", Atom.to_string(dir)} | acc]

  defp maybe_put_page(acc, page) when page <= 1, do: acc
  defp maybe_put_page(acc, page), do: [{"page", Integer.to_string(page)} | acc]

  # Opens the keys panel of a freshly created user with its initial token.
  # Without a membership there is no key, so there is nothing to show.
  defp open_initial_key_panel(socket, _user, nil), do: socket

  defp open_initial_key_panel(socket, user, token) do
    socket
    |> assign(:keys_user_id, user.id)
    |> assign(:keys_user_name, user.name || user.email)
    |> assign(:editing_key_id, nil)
    |> assign(:new_key_token, token)
    |> load_user_keys(user.id)
  end

  defp root_admin?(user), do: Accounts.root_admin?(user)

  defp protect_root_user(%User{} = user, params) do
    if root_admin?(user) do
      # Force admin role for root user
      Map.put(params, "global_role", "admin")
    else
      params
    end
  end

  def role_badge("admin"), do: "badge-primary"
  def role_badge(_), do: "badge-ghost"

  defp role_label("admin"), do: gettext("Administrator")
  defp role_label(_), do: gettext("User")

  def status_badge("active"), do: "badge-success"
  def status_badge("suspended"), do: "badge-error"
  def status_badge(_), do: "badge-ghost"

  def google_badge(%User{google_id: nil}), do: nil
  def google_badge(%User{google_id: _}), do: "Google"

  ## Render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.dashboard
      flash={@flash}
      current_scope={@current_user}
      impersonator={@impersonator}
      current_path={@current_path}
    >
      <div class="space-y-6">
        <.header>
          {gettext("Users")}
          <:subtitle>{gettext("System user management")}</:subtitle>
          <:actions>
            <div class="flex flex-wrap items-center gap-3">
              <.admin_search
                event="search_users"
                value={@search_query}
                placeholder={gettext("Search by name or email…")}
                input_id="user-search"
              />
              <button
                phx-click="toggle_today_spend"
                class={[
                  "btn btn-sm",
                  @filter_today_spend && "btn-primary",
                  !@filter_today_spend && "btn-ghost"
                ]}
                id="toggle-today-spend"
              >
                <.icon name="hero-currency-dollar" class="w-4 h-4" /> {gettext("Spend today")}
              </button>
              <.button phx-click="new_user" id="new-user-btn">
                <.icon name="hero-plus" class="w-4 h-4" /> {gettext("New user")}
              </.button>
            </div>
          </:actions>
        </.header>

        <div class="flex flex-wrap items-center gap-1.5" id="user-filter-pills">
          <button
            :for={
              {filter, label} <- [
                {"all", gettext("All")},
                {"admin", gettext("Admins")},
                {"user", gettext("Users")},
                {"active", gettext("Active")},
                {"suspended", gettext("Suspended")},
                {"no_budget", gettext("No budget")}
              ]
            }
            type="button"
            phx-click="filter_users"
            phx-value-filter={filter}
            id={"filter-user-#{filter}"}
            class={[
              "btn btn-xs",
              if(@filter_status == filter, do: "btn-primary", else: "btn-ghost")
            ]}
          >
            {label}
          </button>
        </div>

        <%!-- User form — create (modal) --%>
        <.modal
          :if={@form && @form_mode == :create}
          id="user-create-modal"
          title={gettext("New user")}
          on_close="cancel_form"
        >
          <.form for={@form} id="user-form" phx-change="validate_user" phx-submit="save_user">
            <.input
              field={@form[:email]}
              type="email"
              label={gettext("Email")}
              placeholder={gettext("user@company.com")}
            />
            <.input
              field={@form[:name]}
              type="text"
              label={gettext("Name")}
              placeholder={gettext("Full name")}
            />
            <.input
              field={@form[:password]}
              type="password"
              label={gettext("Password")}
              hint={gettext("At least 12 characters, with letters and digits.")}
            />
            <.input
              field={@form[:global_role]}
              type="select"
              label={gettext("Role")}
              options={[{gettext("User"), "user"}, {gettext("Administrator"), "admin"}]}
              prompt={gettext("Pick a role")}
            />
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <.input
                field={@form[:default_concurrency_limit]}
                type="number"
                label={gettext("Concurrency")}
                hint={gettext("Absolute cap; empty = inherits from the limit profile.")}
              />
              <.input
                field={@form[:default_rpm_limit]}
                type="number"
                label="RPM"
                hint={gettext("Absolute cap; empty = inherits from the limit profile.")}
              />
            </div>
            <.input
              field={@form[:sub_id]}
              type="select"
              label={gettext("Monthly budget")}
              options={Enum.map(@all_groups, fn t -> {t.name, t.id} end)}
              prompt={gettext("No monthly budget")}
              value={@editing_user_sub_id}
              hint={
                gettext(
                  "A user belongs to ONE monthly budget: the inherited spending cap comes from here."
                )
              }
            />
            <%!-- Permiso de solo lectura: abre /stats y /operations/monitoring
                 completos (consumo de toda la organización) y no da escritura
                 en ninguna sección. Independiente del rol. --%>
            <.input
              field={@form[:read_only_operator]}
              type="checkbox"
              id="user-read-only-operator"
              label={gettext("Read-only operator")}
              hint={
                gettext(
                  "Can open the whole Stats area and Operations › Monitoring, read-only. Opens no other section and can edit nothing."
                )
              }
            />
          </.form>
          <:footer>
            <button type="button" phx-click="cancel_form" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button
              type="submit"
              form="user-form"
              class="btn btn-primary btn-sm"
              id="save-user-btn"
            >
              {gettext("Create")}
            </button>
          </:footer>
        </.modal>

        <%!-- User form — edit (modal) --%>
        <.modal
          :if={@form && @form_mode == :edit}
          id="user-edit-modal"
          title={gettext("Edit user")}
          on_close="cancel_form"
        >
          <.form
            for={@form}
            id="user-edit-form"
            phx-change="validate_user"
            phx-submit="save_user"
          >
            <.input field={@form[:name]} type="text" label={gettext("Name")} />
            <.input
              field={@form[:global_role]}
              type="select"
              label={gettext("Role")}
              options={[{gettext("User"), "user"}, {gettext("Administrator"), "admin"}]}
            />
            <.input
              field={@form[:status]}
              type="select"
              label={gettext("Status")}
              options={[{gettext("Active"), "active"}, {gettext("Suspended"), "suspended"}]}
            />
            <%!-- Límites propios del usuario: primer eslabón de la regla
                 `propio || contenedor || default`. Vacío = hereda del perfil de límites. --%>
            <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <.input
                field={@form[:default_concurrency_limit]}
                type="number"
                label={gettext("Concurrency")}
                hint={gettext("Absolute cap; empty = inherits from the limit profile.")}
              />
              <.input
                field={@form[:default_rpm_limit]}
                type="number"
                label="RPM"
                hint={gettext("Absolute cap; empty = inherits from the limit profile.")}
              />
            </div>
            <%!-- Select único: mover de presupuesto mensual reemplaza el anterior
                 (el viejo pierde key y logs del usuario en cascada). El valor
                 vigente sale de `editing_user_sub_id`: el changeset no trae
                 params de membresía. --%>
            <.input
              field={@form[:sub_id]}
              type="select"
              label={gettext("Monthly budget")}
              options={Enum.map(@all_groups, fn t -> {t.name, t.id} end)}
              prompt={gettext("No monthly budget")}
              value={@editing_user_sub_id}
              hint={
                gettext(
                  "A user belongs to ONE monthly budget. Changing it replaces the previous one."
                )
              }
            />
            <%!-- Permiso de solo lectura: abre /stats y /operations/monitoring
                 completos (consumo de toda la organización) y no da escritura
                 en ninguna sección. Independiente del rol: un operador no es
                 admin. --%>
            <.input
              field={@form[:read_only_operator]}
              type="checkbox"
              id="user-read-only-operator"
              label={gettext("Read-only operator")}
              hint={
                gettext(
                  "Can open the whole Stats area and Operations › Monitoring, read-only. Opens no other section and can edit nothing."
                )
              }
            />
          </.form>
          <:footer>
            <button type="button" phx-click="cancel_form" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button
              type="submit"
              form="user-edit-form"
              class="btn btn-primary btn-sm"
              id="update-user-btn"
            >
              {gettext("Save")}
            </button>
          </:footer>
        </.modal>

        <%!-- User form — reset password (modal) --%>
        <.modal
          :if={@form && @form_mode == :reset_password}
          id="user-reset-modal"
          title={gettext("Reset password")}
          on_close="cancel_form"
        >
          <.form
            for={@form}
            id="user-reset-form"
            phx-change="validate_password"
            phx-submit="save_password"
          >
            <.input
              field={@form[:password]}
              type="password"
              label={gettext("New password")}
              hint={gettext("At least 12 characters, with letters and digits.")}
            />
          </.form>
          <:footer>
            <button type="button" phx-click="cancel_form" class="btn btn-ghost btn-sm">
              {gettext("Cancel")}
            </button>
            <button
              type="submit"
              form="user-reset-form"
              class="btn btn-primary btn-sm"
              id="reset-pwd-btn"
            >
              {gettext("Reset")}
            </button>
          </:footer>
        </.modal>

        <div class="overflow-x-auto card bg-base-100 border border-base-300 shadow-sm">
          <%!-- Orden: identidad → campos QUE COMPARTE con Servicios (mismo
               orden en ambas tablas) → resto de campos propios → Creado →
               acciones. --%>
          <.table
            id="users"
            rows={@streams.users}
            row_item={fn {_id, user} -> user end}
            row_class="align-top"
            sort_field={@sort_field}
            sort_direction={@sort_direction}
            sort_event="sort_users"
            empty?={@users_empty?}
          >
            <:col :let={user} label={gettext("User")} field={:name}>
              <div class="flex items-center gap-2 min-w-0">
                <.admin_identity
                  initials={initials(user)}
                  title={user.name || user.email}
                  subtitle={user.email}
                  truncate
                />
                <span
                  :if={google_badge(user)}
                  class="badge badge-xs badge-ghost shrink-0"
                  title={gettext("Google OAuth")}
                  id={"google-badge-#{user.id}"}
                >
                  Google
                </span>
              </div>
            </:col>
            <:col :let={user} label={gettext("Keys")}>
              <.keys_badge
                subject_id={user.id}
                count={Map.get(@keys_counts, user.id, 0)}
                open_event="manage_keys"
              />
            </:col>
            <:col :let={user} label={gettext("Monthly cap (UTC month)")} field={:credit}>
              <div id={"credit-#{user.id}"} class="min-w-[150px]">
                <.budget_cell credit={Map.get(@users_credit, user.id)} />
              </div>
            </:col>
            <:col :let={user} label={gettext("Monthly spend")} field={:monthly_spend} align="right">
              <div id={"spend-#{user.id}"} class="text-xs font-mono">
                ${format_usd(user_monthly_spend(@monthly_spend_by_user, user.id))}
              </div>
            </:col>
            <:col :let={user} label={gettext("Total spend")} field={:total_spend} align="right">
              <div id={"total-spend-#{user.id}"} class="text-xs font-mono">
                ${format_usd(Map.get(@total_spend_by_user, user.id, Decimal.new(0)))}
              </div>
            </:col>
            <:col :let={user} label={gettext("Role")} field={:role}>
              <div class="flex flex-wrap items-center gap-1">
                <span class={["badge", "badge-sm", role_badge(user.global_role)]}>
                  {role_label(user.global_role)}
                </span>
                <%!-- El permiso de solo lectura no es un rol: se muestra al lado
                     para que el admin lo vea sin abrir el modal. --%>
                <span
                  :if={user.read_only_operator}
                  id={"read-only-#{user.id}"}
                  class="badge badge-sm badge-outline gap-1"
                  title={gettext("Read-only access to Stats and Monitoring.")}
                >
                  <.icon name="hero-eye" class="size-3" /> {gettext("Read-only")}
                </span>
              </div>
            </:col>
            <:col :let={user} label={gettext("Status")} field={:status}>
              <span class={["badge", "badge-sm", status_badge(user.status)]}>
                {if user.status == "active", do: gettext("Active"), else: gettext("Suspended")}
              </span>
            </:col>
            <:col :let={user} label={gettext("Limit profiles")} field={:groups}>
              <div class="flex flex-wrap items-center gap-1">
                <%= for group <- Map.get(@user_groups, user.id, []) do %>
                  <span class="badge badge-xs badge-outline">{group.name}</span>
                <% end %>
                <button
                  phx-click="view_groups"
                  phx-value-id={user.id}
                  class="btn btn-xs btn-ghost"
                  id={"groups-#{user.id}"}
                  title={gettext("View the user's limit profiles")}
                >
                  <.icon name="hero-eye" class="w-3 h-3" />
                </button>
              </div>
            </:col>
            <:col :let={user} label={gettext("Created")} field={:inserted_at}>
              <span class="text-xs text-base-content/50">
                {format_date(user.inserted_at, @timezone)}
              </span>
            </:col>
            <:action :let={user}>
              <.link
                navigate={~p"/budget/topups?owner_kind=user&owner_id=#{user.id}"}
                class="btn btn-xs btn-ghost"
                id={"topup-#{user.id}"}
                title={gettext("Grant top-up")}
                aria-label={gettext("Grant top-up")}
              >
                <.icon name="hero-arrow-up-circle" class="w-3 h-3" />
              </.link>
              <.link
                navigate={~p"/stats/users/#{user.id}"}
                class="btn btn-xs btn-ghost"
                id={"stats-#{user.id}"}
                title={gettext("View this user's consolidated stats")}
                aria-label={gettext("View the user's stats")}
              >
                <.icon name="hero-chart-bar" class="w-3 h-3" />
              </.link>
              <button
                phx-click="edit_user"
                phx-value-id={user.id}
                class="btn btn-xs btn-ghost"
                id={"edit-#{user.id}"}
                title={gettext("Edit user")}
                aria-label={gettext("Edit user")}
              >
                <.icon name="hero-pencil-square" class="w-3 h-3" />
              </button>
              <button
                phx-click="reset_password"
                phx-value-id={user.id}
                class="btn btn-xs btn-ghost"
                id={"pwd-#{user.id}"}
                title={gettext("Reset password")}
                aria-label={gettext("Reset password")}
              >
                <.icon name="hero-arrow-path" class="w-3 h-3" />
              </button>
              <.link
                :if={user.id != @current_user.id && !root_admin?(user)}
                href={~p"/impersonate/#{user.id}"}
                method="post"
                class="btn btn-xs btn-ghost"
                id={"impersonate-#{user.id}"}
                data-confirm={gettext("View the dashboard as %{email}?", email: user.email)}
                title={gettext("View as this user")}
                aria-label={gettext("View as this user")}
              >
                <.icon name="hero-identification" class="w-3 h-3" />
              </.link>
              <button
                phx-click="toggle_status"
                phx-value-id={user.id}
                class="btn btn-xs btn-ghost"
                id={"status-#{user.id}"}
                title={
                  if user.status == "active",
                    do: gettext("Suspend user"),
                    else: gettext("Activate user")
                }
                aria-label={
                  if user.status == "active",
                    do: gettext("Suspend user"),
                    else: gettext("Activate user")
                }
                data-confirm={
                  if user.status == "active",
                    do: gettext("Suspend user?"),
                    else: gettext("Activate user?")
                }
              >
                <.icon
                  name={if user.status == "active", do: "hero-lock-closed", else: "hero-lock-open"}
                  class="w-3 h-3"
                />
              </button>
              <%!-- Delete button: opens modal, not data-confirm (too destructive) --%>
              <button
                :if={user.id != @current_user.id && !root_admin?(user)}
                phx-click="open_delete_modal"
                phx-value-id={user.id}
                phx-value-email={user.email}
                class="btn btn-xs btn-ghost text-error"
                id={"delete-#{user.id}"}
                title={gettext("Delete user")}
                aria-label={gettext("Delete user")}
              >
                <.icon name="hero-trash" class="w-3 h-3" />
              </button>
            </:action>
            <:empty>
              <.icon name="hero-users" class="size-10 mb-2 opacity-40 text-base-content/40" />
              <p class="text-sm font-medium text-base-content/60">{gettext("No users yet.")}</p>
            </:empty>
          </.table>
          <.admin_pagination
            id="users-pagination"
            page={@page}
            per_page={@per_page}
            total={@total_count}
            total_pages={@total_pages}
          />
        </div>

        <%!-- Keys modal — N claves con etiqueta (mismo panel que Servicios) --%>
        <.modal
          :if={@keys_user_id}
          id="user-keys-modal"
          title={gettext("API keys of %{name}", name: @keys_user_name)}
          on_close="cancel_manage_keys"
          max_w="max-w-2xl"
        >
          <p class="text-xs text-base-content/50 mb-4">
            {gettext("A user can have several active keys, each with its own label.")}
          </p>

          <.keys_panel
            subject_kind="user"
            subject_id={@keys_user_id}
            keys={@keys}
            spend={@keys_spend}
            new_token={@new_key_token}
            create_event="create_key"
            revoke_event="revoke_user_key"
            dismiss_event="dismiss_new_key_token"
            sticky_event="clear_user_sticky_routes"
            rename_event="rename_user_key"
            cancel_rename_event="cancel_rename_user_key"
            editing_key_id={@editing_key_id}
            hide_event="hide_user_key"
            empty_text={gettext("This user has no active keys.")}
          />

          <:footer>
            <button type="button" phx-click="cancel_manage_keys" class="btn btn-ghost btn-sm">
              {gettext("Close")}
            </button>
          </:footer>
        </.modal>

        <%!-- Groups view modal — read-only; memberships are managed in Perfiles de límites → Miembros --%>
        <.modal
          :if={@editing_groups_user_id}
          id="user-groups-modal"
          title={gettext("Limit profiles of %{name}", name: @editing_groups_user_name)}
          on_close="cancel_edit_groups"
          max_w="max-w-md"
        >
          <div class="space-y-2">
            <%= for group <- @all_groups do %>
              <div class="flex items-center justify-between p-2 rounded-lg bg-base-200/50">
                <div class="flex items-center gap-2">
                  <.icon
                    name={
                      if group.id in @editing_group_ids,
                        do: "hero-check-circle",
                        else: "hero-minus-circle"
                    }
                    class={
                      if group.id in @editing_group_ids,
                        do: "w-4 h-4 text-success",
                        else: "w-4 h-4 text-base-content/30"
                    }
                  />
                  <span class={[
                    "text-sm",
                    if(group.id in @editing_group_ids, do: "", else: "text-base-content/40")
                  ]}>
                    {group.name}
                  </span>
                </div>
                <%= if group.id in @editing_group_ids do %>
                  <.link
                    navigate={~p"/budget/profiles/#{group}/members"}
                    class="btn btn-xs btn-ghost"
                    title={gettext("Manage the limit profile memberships")}
                  >
                    {gettext("Members")}
                  </.link>
                <% end %>
              </div>
            <% end %>
            <%= if @all_groups == [] do %>
              <p class="text-sm text-base-content/50 py-2">
                {gettext("No limit profiles created yet.")}
              </p>
            <% end %>
          </div>
          <p class="text-xs text-base-content/40 mt-3">
            {gettext("Memberships are managed from")}
            <strong>{gettext("Limit profiles")} → {gettext("Members")}</strong>
            {gettext("of each profile.")}
          </p>
          <:footer>
            <button type="button" phx-click="cancel_edit_groups" class="btn btn-primary btn-sm">
              {gettext("Close")}
            </button>
          </:footer>
        </.modal>

        <%!-- Delete confirmation modal — warns about irreversible data loss --%>
        <.admin_delete_modal
          :if={@delete_target_id}
          id="delete-user-modal"
          on_close="cancel_delete"
          title={gettext("Delete user")}
          target_label={@delete_target_email}
          target_span_id="delete-user-email"
          confirm_event="confirm_delete_user"
          confirm_value={@delete_target_id}
          confirm_button_id="confirm-delete-user"
          cancel_button_id="cancel-delete-user"
          warning_intro={
            gettext(
              "The account and its API keys will be deleted. Audit log entries are kept for security with no user link."
            )
          }
          warning_items={[
            gettext("Limit profile memberships"),
            gettext("API keys"),
            gettext(
              "Consumption history (request_logs) is NOT deleted: it is kept without attribution to the user"
            ),
            gettext("Audit logs will lose the user attribution")
          ]}
        />
      </div>
    </Layouts.dashboard>
    """
  end

  defp initials(%User{name: name}) when is_binary(name) and byte_size(name) > 0 do
    trimmed = String.trim(name)

    if trimmed == "" do
      "—"
    else
      trimmed
      |> String.split(~r/\s+/)
      |> Enum.take(2)
      |> Enum.map(&String.slice(&1, 0, 1))
      |> Enum.join()
      |> String.upcase()
    end
  end

  defp initials(%User{email: email}) when is_binary(email) do
    case String.split(email, "@") do
      [name | _] -> name |> String.slice(0, 2) |> String.upcase()
      _ -> "—"
    end
  end

  defp initials(_), do: "—"

  ## Credit helpers ------------------------------------------------------------

  # Remanente del techo: nunca negativo (un gasto por encima del techo —top-ups
  # o un techo bajado a mitad de ciclo— deja 0, no un saldo en contra).
  defp max_decimal(a, b), do: if(Decimal.compare(a, b) == :lt, do: b, else: a)
end
