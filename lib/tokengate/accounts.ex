defmodule Tokengate.Accounts do
  @moduledoc """
  The Accounts context: groups, users, group members, services, and API keys.
  """

  import Ecto.Query
  alias Tokengate.Repo
  alias Tokengate.Logs
  alias Tokengate.Logs.RequestLog

  alias Tokengate.Accounts.{
    ApiKey,
    ApiKeyCache,
    Service,
    ServiceSupervisor,
    Group,
    GroupMember,
    User
  }

  # Arbitrary constant for the first-run onboarding lock (see
  # `create_first_admin/1`). Only the meaning of "this number" matters: as long
  # as everyone uses the same one, submits serialize.
  @first_admin_lock_key 4_242_424_242

  # Serializes the last-active-admin check + write in `admin_update_user/3`
  # (distinct from the onboarding lock above).
  @admin_guard_lock_key 4_242_424_243

  # Per-user PubSub topic prefix for LiveView session revocation. Kept in sync
  # with `TokengateWeb.UserAuth` (which subscribes) via `user_session_topic/1`.
  @user_session_topic_prefix "user_session:"

  # ---------------------------------------------------------------------------
  # Groups
  # ---------------------------------------------------------------------------

  def list_groups, do: Repo.all(Group)

  @doc """
  Mapa `%{group_id => name}` de todos los perfiles de límites — resolución de nombres
  para agregados que agrupan por id (evita joins extra en el GROUP BY).
  """
  def group_names_by_id do
    Repo.all(from g in Group, select: {g.id, g.name}) |> Map.new()
  end

  def get_group!(id), do: Repo.get!(Group, id)

  def get_group(id), do: Repo.get(Group, id)

  def create_group(attrs) do
    %Group{}
    |> Group.changeset(attrs)
    |> Repo.insert()
  end

  def update_group(%Group{} = group, attrs) do
    group
    |> Group.changeset(attrs)
    |> Repo.update()
    |> invalidate_group_auth_cache(group.id)
  end

  def delete_group(%Group{} = group) do
    alias Tokengate.Providers.{GroupModel, GroupMemberExtraModel, GroupMemberDeniedModel}

    Repo.transaction(fn ->
      # The preload runs inside the transaction: it reads the memberships and
      # their keys through the same connection, so a concurrent membership
      # change cannot slip between the read and the deletes below.
      group = Repo.preload(group, group_members: :api_key)
      member_ids = Enum.map(group.group_members, & &1.id)

      # Delete group_models (FK group_id)
      from(t in GroupModel, where: t.group_id == ^group.id)
      |> Repo.delete_all()

      # Detach services. `services.group_id` is a legacy column (the Service
      # schema no longer has the field — services were decoupled from groups
      # in 20260914044359) but its FK is still ON DELETE RESTRICT, so it must
      # be cleared before the group can be deleted. Schemaless query because
      # the field is not part of the schema anymore.
      from(s in "services", where: s.group_id == type(^group.id, :binary_id))
      |> Repo.update_all(set: [group_id: nil])

      if member_ids != [] do
        api_key_ids =
          group.group_members
          |> Enum.map(& &1.api_key)
          |> Enum.reject(&is_nil/1)
          |> Enum.map(& &1.id)

        if api_key_ids != [] do
          from(k in ApiKey, where: k.id in ^api_key_ids)
          |> Repo.delete_all()
        end

        from(t in GroupMemberExtraModel, where: t.group_member_id in ^member_ids)
        |> Repo.delete_all()

        from(t in GroupMemberDeniedModel, where: t.group_member_id in ^member_ids)
        |> Repo.delete_all()

        batch_delete_group_members(group.group_members, member_ids)
      end

      # Finally delete the group itself. Declare the residual FK constraints
      # so any unforeseen reference becomes a changeset error (surfaced to the
      # admin as a flash) instead of an Ecto.ConstraintError crash.
      group
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.foreign_key_constraint(:id,
        name: "services_group_id_fkey",
        message: "the limit profile still has services associated"
      )
      |> Ecto.Changeset.foreign_key_constraint(:id,
        name: "observability_destinations_group_id_fkey",
        message: "the limit profile still has observability targets"
      )
      |> Repo.delete()
      |> case do
        {:ok, group} -> group
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> invalidate_group_auth_cache(group.id)
  end

  defp batch_delete_group_members(members, member_ids) do
    # Savepoint protects the outer transaction: if any member has request_logs
    # (FK RESTRICT), roll back only the batch delete and emit the changeset error.
    Repo.transaction(fn ->
      from(gm in GroupMember, where: gm.id in ^member_ids)
      |> Repo.delete_all()
    end)
  rescue
    Postgrex.Error ->
      for member <- members do
        member
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.foreign_key_constraint(:group_member_id,
          name: "request_logs_group_member_id_fkey",
          message: "el miembro tiene logs de uso y no se puede eliminar"
        )
        |> Repo.delete()
        |> case do
          {:ok, _} -> :ok
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end
  end

  def change_group(%Group{} = group, attrs \\ %{}) do
    Group.changeset(group, attrs)
  end

  @group_page_default_per_page 30
  @group_page_max_per_page 100
  @group_page_sql_sorts ~w(name inserted_at)a

  def group_page_sql_sorts, do: @group_page_sql_sorts

  @doc """
  Paginated limit-profile listing, resolved in the database.

  Returns `%{entries: [Group.t()], total: integer, page: integer,
  total_pages: integer, per_page: integer}`.

  ## Options

    * `:search` — free text matched case-insensitively as a substring of `name`
      (`%` and `_` are escaped so they match literally).
    * `:page` / `:per_page` — 1-based page and page size (default
      #{@group_page_default_per_page}, capped at #{@group_page_max_per_page}).
    * `:sort_field` — one of `#{inspect(@group_page_sql_sorts)}` is ordered in
      SQL. Any other value falls back to name order.
    * `:sort_direction` — `:asc` (default) or `:desc`.
  """
  def list_groups_page(opts \\ []) do
    opts = Map.new(opts)

    per_page =
      opts
      |> Map.get(:per_page, @group_page_default_per_page)
      |> clamp_per_page_limit(@group_page_default_per_page, @group_page_max_per_page)

    sort_field = Map.get(opts, :sort_field)
    sort_direction = Map.get(opts, :sort_direction, :asc)

    base =
      from(g in Group)
      |> maybe_group_search(Map.get(opts, :search))

    total = Repo.aggregate(base, :count, :id, timeout: :timer.seconds(15))
    total_pages = max(1, div(total + per_page - 1, per_page))
    page = opts |> Map.get(:page, 1) |> parse_page() |> min(total_pages)

    entries =
      base
      |> order_groups_page(sort_field, sort_direction)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all(timeout: :timer.seconds(15))

    %{entries: entries, total: total, page: page, total_pages: total_pages, per_page: per_page}
  end

  defp maybe_group_search(query, search) when is_binary(search) do
    search = search |> String.trim() |> String.downcase()

    if search == "" do
      query
    else
      pattern = "%" <> escape_like(search) <> "%"
      where(query, [g], ilike(g.name, ^pattern))
    end
  end

  defp maybe_group_search(query, _), do: query

  defp order_groups_page(query, :inserted_at, :desc),
    do: order_by(query, [g], desc: g.inserted_at, desc: g.id)

  defp order_groups_page(query, :inserted_at, _direction),
    do: order_by(query, [g], asc: g.inserted_at, asc: g.id)

  defp order_groups_page(query, :name, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([g], [{^dir, fragment("lower(coalesce(?, ''))", g.name)}])
    |> order_by([g], asc: g.id)
  end

  defp order_groups_page(query, _field, _direction) do
    order_by(query, [g], asc: fragment("lower(coalesce(?, ''))", g.name), asc: g.id)
  end

  # ---------------------------------------------------------------------------
  # Users
  # ---------------------------------------------------------------------------

  # Columns the admin users table reads. Never `password_hash`: the list view
  # has no use for it and a select* over 30 rows drags it into the socket.
  @user_page_fields ~w(id email name google_id global_role status timezone locale
    monthly_spend_limit_usd unlimited_spend default_concurrency_limit default_rpm_limit
    read_only_operator inserted_at updated_at)a

  # Minimum size before the free-text search hits the DB (1 = any non-empty
  # query, matching list_services_page/1 and list_groups_page/1).
  @user_search_min_chars 1
  @user_page_default_per_page 30
  @user_page_max_per_page 100

  # Sort keys that are real columns — they are ordered in SQL, so the order is
  # global across pages. Names are the UI's (`:role` is `global_role`). Every
  # other key (credit, groups, monthly_spend, total_spend) comes from
  # aggregates computed outside Postgres; the caller orders the returned page
  # in memory (see UsersLive documented limitation).
  @user_page_sql_sorts ~w(name role status inserted_at)a

  def user_page_sql_sorts, do: @user_page_sql_sorts

  @doc """
  Paginated user listing, resolved in the database.

  Returns `%{entries: [User.t()], total: integer, page: integer,
  total_pages: integer, per_page: integer}`.

  ## Options

    * `:search` — free text matched case-insensitively as a substring of
      `email` / `name`. Ignored below #{@user_search_min_chars} characters
      (same floor as `search_users/2`); `%` and `_` are escaped so they match
      literally.
    * `:page` / `:per_page` — 1-based page and page size (default
      #{@user_page_default_per_page}, capped at #{@user_page_max_per_page}).
    * `:sort_field` — one of `#{inspect(@user_page_sql_sorts)}` is ordered in
      SQL. Any other value falls back to the name order; the caller re-sorts
      the page in memory for those keys.
    * `:sort_direction` — `:asc` (default) or `:desc`.
    * `:spent_since` — `DateTime`; restricts to users with at least one request
      log at/after it (the "spend today" toggle). Answered with an `EXISTS`
      subquery against `request_logs` (index `request_logs_user_inserted_idx`),
      so the filter stays in the DB and the count matches the rows.

  `password_hash` is never selected.
  """
  def list_users_page(opts \\ []) do
    opts = Map.new(opts)

    per_page =
      opts
      |> Map.get(:per_page, @user_page_default_per_page)
      |> clamp_per_page()

    sort_field = Map.get(opts, :sort_field)
    sort_direction = Map.get(opts, :sort_direction, :asc)

    base =
      from u in User,
        as: :user,
        select: map(u, ^@user_page_fields)

    base =
      base
      |> maybe_user_search(Map.get(opts, :search))
      |> maybe_user_spent_since(Map.get(opts, :spent_since))
      |> maybe_user_filter(Map.get(opts, :filter))

    total = Repo.aggregate(base, :count, :id, timeout: :timer.seconds(15))
    total_pages = max(1, div(total + per_page - 1, per_page))
    page = opts |> Map.get(:page, 1) |> parse_page() |> min(total_pages)

    entries =
      base
      |> order_users_page(sort_field, sort_direction)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all(timeout: :timer.seconds(15))
      |> Enum.map(&struct(User, &1))

    %{entries: entries, total: total, page: page, total_pages: total_pages, per_page: per_page}
  end

  defp clamp_per_page(n) when is_integer(n) and n > 0, do: min(n, @user_page_max_per_page)
  defp clamp_per_page(_), do: @user_page_default_per_page

  defp clamp_per_page_limit(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp_per_page_limit(_, default, _max), do: default

  defp maybe_joined_user_search(query, search) when is_binary(search) do
    search = search |> String.trim() |> String.downcase()

    if search == "" do
      query
    else
      pattern = "%" <> escape_like(search) <> "%"

      where(
        query,
        [user: u],
        ilike(u.email, ^pattern) or ilike(fragment("coalesce(?, '')", u.name), ^pattern)
      )
    end
  end

  defp maybe_joined_user_search(query, _), do: query

  defp parse_page(n) when is_integer(n) and n > 0, do: n

  defp parse_page(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} when i > 0 -> i
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp maybe_user_search(query, search) when is_binary(search) do
    search = search |> String.trim() |> String.downcase()

    if String.length(search) < @user_search_min_chars do
      query
    else
      pattern = "%" <> escape_like(search) <> "%"

      where(
        query,
        [u],
        ilike(u.email, ^pattern) or ilike(fragment("coalesce(?, '')", u.name), ^pattern)
      )
    end
  end

  defp maybe_user_search(query, _), do: query

  defp maybe_user_spent_since(query, %DateTime{} = since) do
    where(
      query,
      [u],
      exists(
        from rl in RequestLog,
          where: rl.user_id == parent_as(:user).id and rl.inserted_at >= ^since,
          select: 1
      )
    )
  end

  defp maybe_user_spent_since(query, _), do: query

  defp maybe_user_filter(query, role) when role in ~w(admin user) do
    where(query, [u], u.global_role == ^role)
  end

  defp maybe_user_filter(query, status) when status in ~w(active suspended) do
    where(query, [u], u.status == ^status)
  end

  defp maybe_user_filter(query, "no_budget") do
    where(
      query,
      [u],
      u.unlimited_spend == false and is_nil(u.monthly_spend_limit_usd) and
        not exists(
          from gm in GroupMember,
            where: gm.user_id == parent_as(:user).id,
            select: 1
        )
    )
  end

  defp maybe_user_filter(query, _), do: query

  # Nils sort last in both directions (users without a role/status read as the
  # end of the list, matching the in-memory comparator this replaced). Ties
  # fall back to the lowercased name so the order is stable across pages.
  defp order_users_page(query, field, direction) when field in @user_page_sql_sorts do
    case field do
      :inserted_at ->
        case direction do
          :desc -> order_by(query, [u], desc: u.inserted_at, desc: u.id)
          _ -> order_by(query, [u], asc: u.inserted_at, asc: u.id)
        end

      _ ->
        dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

        query
        |> order_by([u], [{^dir, field(u, ^sort_column(field))}])
        |> order_by([u], asc: fragment("lower(coalesce(?, ''))", u.name))
        |> order_by([u], asc: u.id)
    end
  end

  # Aggregate-backed columns: the page is fetched in name order and the caller
  # re-sorts it. Adding a deterministic tail keeps paging stable.
  defp order_users_page(query, _field, _direction) do
    order_by(query, [u], asc: fragment("lower(coalesce(?, ''))", u.name), asc: u.email)
  end

  # UI sort key → physical column. `:name`/`:status`/`:inserted_at` are
  # already the column names.
  defp sort_column(:role), do: :global_role
  defp sort_column(field), do: field

  # Shared literal-escape for LIKE/ILIKE: `%` and `_` in user input must match
  # themselves, not act as wildcards.
  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  def get_user!(id), do: Repo.get!(User, id)

  def get_user(id), do: Repo.get(User, id)

  def get_user_by_email(email) when is_binary(email) do
    Repo.get_by(User, email: String.downcase(email))
  end

  @doc """
  Case-insensitive prefix email/name search for the member-add autocomplete.

  Security hardening (2026-08-08): requires at least 3 characters and matches
  only from the START of the email/name (no `%foo%` substring scan), so an
  admin cannot enumerate the whole users table with a one-character query.
  LIKE wildcards (`%` and `_`) in the input are escaped so a search for "%"
  returns no results.

  Returns up to `limit` (default 10) users whose email or name starts with
  the query (case-insensitive).
  """
  def search_users(query, limit \\ 10)
  def search_users(query, _limit) when byte_size(query) < 3, do: []

  def search_users(query, limit) when is_binary(query) do
    pattern = "#{String.downcase(escape_like(query))}%"

    Repo.all(
      from u in User,
        where: ilike(u.email, ^pattern) or ilike(u.name, ^pattern),
        order_by: [asc: u.email],
        limit: ^limit
    )
  end

  @doc "SQL search of users for admin owner pickers (tolerates empty query)."
  def search_users_for_picker(query, limit \\ 8) when is_binary(query) do
    trimmed = String.trim(query)

    base = from(u in User, order_by: [desc: u.inserted_at], limit: ^limit)

    if trimmed == "" do
      Repo.all(base)
    else
      pattern = "%#{String.downcase(escape_like(trimmed))}%"

      Repo.all(
        from(u in User,
          where: ilike(u.email, ^pattern) or ilike(u.name, ^pattern),
          order_by: [desc: u.inserted_at],
          limit: ^limit
        )
      )
    end
  end

  @doc "SQL search of services for admin owner pickers (tolerates empty query)."
  def search_services_for_picker(query, limit \\ 8) when is_binary(query) do
    trimmed = String.trim(query)

    base = from(s in Service, order_by: [desc: s.inserted_at], limit: ^limit)

    if trimmed == "" do
      Repo.all(base)
    else
      pattern = "%#{String.downcase(escape_like(trimmed))}%"

      Repo.all(
        from(s in Service,
          where: ilike(s.name, ^pattern),
          order_by: [desc: s.inserted_at],
          limit: ^limit
        )
      )
    end
  end

  def update_user(%User{} = user, attrs), do: admin_update_user(user, attrs)

  @doc """
  Permanently deletes a user and all associated data via DB-level
  CASCADE constraints:

  - group_members (CASCADE)
  - api_keys (CASCADE from group_members)
  - request_logs (CASCADE from group_members — ALL consumption history)
  - audit_logs (SET NULL — audit trail kept, attribution lost)

  Database constraint errors (a still-unknown FK restriction, for example) are
  converted into `{:error, changeset}` instead of escaping as a raw exception
  to the LiveView. On success it broadcasts the session revocation on the
  user's `user_session:<id>` topic.

  Returns `{:ok, user}` or `{:error, changeset}`.
  """
  def delete_user(%User{} = user) do
    result =
      try do
        Repo.transaction(fn ->
          # Shares the S8 advisory lock with `admin_update_user/3` so concurrent
          # admin updates/deletes cannot race past the last-admin / root guards.
          Repo.query!("SELECT pg_advisory_xact_lock($1)", [@admin_guard_lock_key])

          fresh = Repo.get(User, user.id) || user
          guard_cs = delete_guard_changeset(fresh)

          if guard_cs.valid? do
            case fresh |> Ecto.Changeset.change() |> Repo.delete() do
              {:ok, deleted} -> deleted
              {:error, changeset} -> Repo.rollback(%{changeset | action: :delete})
            end
          else
            Repo.rollback(%{guard_cs | action: :delete})
          end
        end)
      rescue
        e in [Postgrex.Error, Ecto.ConstraintError] ->
          changeset =
            user
            |> Ecto.Changeset.change()
            |> Ecto.Changeset.add_error(:id, "could not be deleted: %{reason}",
              reason: Exception.message(e)
            )

          {:error, changeset}
      end

    case result do
      {:ok, deleted} ->
        broadcast_user_session_change(user)
        invalidate_user_auth_cache({:ok, deleted}, user.id)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Registers a new user. Hashes the password with Bcrypt and returns
  `{:ok, user}` or `{:error, changeset}`.
  """
  def register_user(attrs) do
    %User{}
    |> User.registration_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Admin-creates a user: sets email, name, password, global_role.
  Validates password complexity. Returns `{:ok, user}` or `{:error, changeset}`.
  """
  def admin_create_user(attrs) do
    %User{}
    |> User.admin_create_changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  True when the instance has no user at all — the first-run onboarding state.

  Cheap enough to call on `/` and on every login page render: `EXISTS` on the
  users primary key index.
  """
  def any_user?, do: Repo.exists?(User)

  @doc """
  Creates the instance's FIRST user as a global admin. This is the first-run
  onboarding path (`/onboarding`), the only place a user is created without an
  authenticated admin behind it.

  Refuses with `{:error, :already_initialized}` as soon as ANY user exists, so
  the page can't be used to grant admin later. The check happens inside the
  transaction under a Postgres advisory lock: two submits racing the form (a
  double-click, or two replicas behind a load balancer) would otherwise both
  read an empty table and both become admin.

  Returns `{:ok, user}`, `{:error, :already_initialized}` or
  `{:error, changeset}`.
  """
  def create_first_admin(attrs) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock($1)", [@first_admin_lock_key])

      if any_user?() do
        Repo.rollback(:already_initialized)
      else
        %User{}
        |> User.admin_create_changeset(
          attrs
          |> stringify_keys()
          |> Map.put("global_role", "admin")
        )
        |> Repo.insert()
        |> case do
          {:ok, user} -> user
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end
    end)
  end

  # Ecto rejects a params map mixing atom and string keys, and this struct has to
  # inject "global_role" into whatever the caller sent (form params arrive with
  # string keys, callers of the context often use atoms).
  defp stringify_keys(attrs) when is_map(attrs) do
    Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
  end

  @doc """
  Admin-updates a user profile. Does NOT touch password — use
  `reset_user_password/2` for that.

  `User.admin_update_changeset/2` accepts `email`, `name`, `global_role`,
  `status`, the user's own limits (`monthly_spend_limit_usd`,
  `unlimited_spend`, `default_concurrency_limit`, `default_rpm_limit`) and the
  read-only operator permission (`read_only_operator`), que no cambia el rol.

  Access guards run atomically under a Postgres advisory lock:

    * the root admin (`Accounts.root_admin?/1`) cannot be suspended, demoted,
      or have its email changed;
    * when `opts` carries `:actor` (a `%User{}` or user id) or `:actor_id`, the
      actor cannot suspend itself or remove its own admin role;
    * the last active admin cannot be suspended or demoted (no instance is left
      without an active admin).

  On success, when `status`/`global_role`/`session_version` changed, it
  broadcasts on `user_session:<user_id>` so already-connected LiveViews
  revalidate immediately.
  """
  def admin_update_user(%User{} = user, attrs, opts \\ []) do
    actor_id = actor_id(opts)

    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@admin_guard_lock_key])

        case Repo.get(User, user.id) do
          nil ->
            Repo.rollback(:not_found)

          %User{} = fresh ->
            changeset =
              fresh
              |> User.admin_update_changeset(attrs)
              |> validate_admin_guards(fresh, actor_id)

            if changeset.valid? do
              case Repo.update(changeset) do
                {:ok, updated} ->
                  {updated, access_changed?(fresh, updated)}

                {:error, changeset} ->
                  Repo.rollback(%{changeset | action: :update})
              end
            else
              # `to_form/2` only renders field errors when the changeset carries an
              # action; the guard-rejected changeset never went through Repo.update.
              Repo.rollback(%{changeset | action: :update})
            end
        end
      end)

    case result do
      {:ok, {updated, changed?}} ->
        if changed?, do: broadcast_user_session_change(updated)
        invalidate_user_auth_cache({:ok, updated}, user.id)

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  True when the user is the bootstrap/root administrator: the email configured
  by `TOKENGATE_ADMIN_EMAIL` (default `admin@tokengate.local`). The root admin
  cannot be suspended, demoted, deleted, impersonated, or have its email
  changed.
  """
  def root_admin?(%{email: email}) when is_binary(email) do
    root_email = System.get_env("TOKENGATE_ADMIN_EMAIL") || "admin@tokengate.local"
    String.downcase(email) == String.downcase(root_email)
  end

  def root_admin?(_user), do: false

  # Parses the actor from `admin_update_user/3` opts: accepts `:actor` (a
  # `%User{}` or a binary id) or an explicit `:actor_id`.
  defp actor_id(opts) do
    case Keyword.get(opts, :actor_id) || Keyword.get(opts, :actor) do
      %{id: id} when is_binary(id) -> id
      id when is_binary(id) -> id
      _other -> nil
    end
  end

  # Root-admin, self-change and last-active-admin guards. Adds changeset errors
  # (English messages) instead of writing a forbidden transition.
  defp validate_admin_guards(changeset, %User{} = fresh, actor_id) do
    new_status = Ecto.Changeset.get_field(changeset, :status)
    new_role = Ecto.Changeset.get_field(changeset, :global_role)
    new_email = Ecto.Changeset.get_field(changeset, :email)

    changeset
    |> guard_root_admin(fresh, new_status, new_role, new_email)
    |> guard_self_change(fresh, actor_id, new_status, new_role)
    |> guard_last_active_admin(fresh, new_status, new_role)
  end

  defp guard_root_admin(changeset, fresh, new_status, new_role, new_email) do
    if root_admin?(fresh) do
      changeset
      |> maybe_add_error(
        :status,
        new_status == "suspended" and fresh.status != "suspended",
        "the root administrator cannot be suspended"
      )
      |> maybe_add_error(
        :email,
        new_email != fresh.email,
        "the root administrator's email cannot be changed"
      )
      |> maybe_add_error(
        :global_role,
        new_role != "admin",
        "the root administrator must remain an administrator"
      )
    else
      changeset
    end
  end

  defp guard_self_change(changeset, fresh, actor_id, new_status, new_role) do
    if is_binary(actor_id) and actor_id == fresh.id do
      changeset
      |> maybe_add_error(
        :status,
        new_status == "suspended" and fresh.status != "suspended",
        "you cannot suspend your own account"
      )
      |> maybe_add_error(
        :global_role,
        new_role != "admin" and fresh.global_role == "admin",
        "you cannot remove your own administrator role"
      )
    else
      changeset
    end
  end

  defp guard_last_active_admin(
         changeset,
         %User{global_role: "admin", status: "active"} = fresh,
         new_status,
         new_role
       ) do
    still_active_admin? = new_status == "active" and new_role == "admin"

    if not still_active_admin? and not other_active_admin_exists?(fresh.id) do
      if new_status != "active" do
        maybe_add_error(changeset, :status, true, "cannot suspend the last active admin")
      else
        maybe_add_error(changeset, :global_role, true, "cannot demote the last active admin")
      end
    else
      changeset
    end
  end

  defp guard_last_active_admin(changeset, _fresh, _new_status, _new_role), do: changeset

  defp maybe_add_error(changeset, field, true, message),
    do: Ecto.Changeset.add_error(changeset, field, message)

  defp maybe_add_error(changeset, _field, _condition, _message), do: changeset

  defp other_active_admin_exists?(user_id) do
    Repo.exists?(
      from u in User,
        where: u.id != ^user_id and u.global_role == "admin" and u.status == "active"
    )
  end

  # Root-admin and last-active-admin guards for `delete_user/1` (mirrors the
  # S8 guards on `admin_update_user/3` under the same advisory lock).
  defp delete_guard_changeset(%User{} = fresh) do
    last_active_admin? =
      match?(%User{global_role: "admin", status: "active"}, fresh) and
        not other_active_admin_exists?(fresh.id)

    fresh
    |> Ecto.Changeset.change()
    |> maybe_add_error(:id, root_admin?(fresh), "the root administrator cannot be deleted")
    |> maybe_add_error(:id, last_active_admin?, "cannot delete the last active admin")
  end

  defp access_changed?(%User{} = previous, %User{} = current) do
    previous.status != current.status or previous.global_role != current.global_role or
      (previous.session_version || 0) != (current.session_version || 0)
  end

  defp broadcast_user_session_change(%User{id: id}) when is_binary(id) do
    Phoenix.PubSub.broadcast(
      Tokengate.PubSub,
      user_session_topic(id),
      {:user_session_changed, id}
    )

    :ok
  end

  defp tap_broadcast_user_session_change({:ok, %User{} = user} = result) do
    broadcast_user_session_change(user)
    result
  end

  defp tap_broadcast_user_session_change(result), do: result

  @doc """
  Updates a user's timezone preference. Returns `{:ok, user}` or
  `{:error, changeset}`.
  """
  def update_user_timezone(%User{} = user, timezone) when is_binary(timezone) do
    user
    |> User.timezone_changeset(%{timezone: timezone})
    |> Repo.update()
  end

  @doc """
  Updates a user's UI language preference (`users.locale`), set from the sidebar
  selector. Returns `{:ok, user}` or `{:error, changeset}`.
  """
  def update_user_locale(%User{} = user, locale) when is_binary(locale) do
    user
    |> User.locale_changeset(%{locale: locale})
    |> Repo.update()
  end

  @doc """
  Resets a user's password (admin action). Validates password complexity.
  Bumps `session_version` and broadcasts the session revocation so open
  LiveViews of the target revalidate.
  """
  def reset_user_password(%User{} = user, attrs) do
    user
    |> User.reset_password_changeset(attrs)
    |> Repo.update()
    |> tap_broadcast_user_session_change()
  end

  @doc """
  Changeset (sin cambios) para el formulario de cambio de contraseña
  propio: valida en submit vía `change_password_changeset/2`, aquí solo
  prepara el `to_form`.
  """
  def change_user_password(%User{} = user, attrs \\ %{}) do
    User.change_password_changeset(user, attrs)
  end

  @doc """
  A user changes their OWN password: requires their current password
  (re-authentication) and validates the complexity of the new one. Bumps
  `session_version`, so HTTP invalidates the session right away on the next
  request and connected sockets revalidate on their next database check. It
  does NOT broadcast immediately: the ProfileModal that performs the change
  keeps its own socket alive to show the "sign in again" notice (dashboard UI
  contract).
  """
  def update_user_password(%User{} = user, attrs) do
    user
    |> User.change_password_changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Finds a user by their Google ID.
  """
  def get_user_by_google_id(google_id) when is_binary(google_id) do
    Repo.get_by(User, google_id: google_id)
  end

  @doc """
  Finds or creates a user from Google OAuth data.

  Flow:
    1. Look up by google_id — if found and active, return {:ok, user}.
    2. Look up by email — if found and active, link google_id and return {:ok, user}.
    3. If no user exists, return {:error, :not_found} (no auto-registration
       unless domain is in the allowlist, handled by the caller).

  Suspended users are rejected with {:error, :suspended}.
  """
  def find_or_create_from_google(%{
        google_id: google_id,
        email: email,
        name: name,
        avatar_url: avatar_url
      }) do
    normalized_email = String.downcase(String.trim(email))

    case get_user_by_google_id(google_id) do
      %User{status: "active"} = user ->
        {:ok, user}

      %User{status: "suspended"} ->
        {:error, :suspended}

      nil ->
        case get_user_by_email(normalized_email) do
          %User{status: "active"} = user ->
            user
            |> User.google_oauth_changeset(%{
              google_id: google_id,
              name: name || user.name,
              avatar_url: avatar_url
            })
            |> Repo.update()

          %User{status: "suspended"} ->
            {:error, :suspended}

          nil ->
            {:error, :not_found}
        end
    end
  end

  @doc """
  Creates a new user from Google OAuth data (auto-registration).
  Called by the OAuth controller when the domain is in the allowlist.
  """
  def create_from_google(%{
        google_id: google_id,
        email: email,
        name: name,
        avatar_url: avatar_url
      }) do
    %User{}
    |> User.google_oauth_changeset(%{
      email: email,
      name: name,
      google_id: google_id,
      avatar_url: avatar_url,
      global_role: "user",
      status: "active"
    })
    |> Repo.insert()
  end

  @doc """
  Authenticates a user by email and password.

  Returns `{:ok, user}` on success, `{:error, :unauthorized}` on bad credentials,
  or `{:error, :suspended}` when the account is suspended.

  Uses `no_user_verify/1` to remain timing-safe when the email is unknown.
  """
  def authenticate_user(email, password) when is_binary(email) and is_binary(password) do
    normalized = String.downcase(email)

    case Repo.get_by(User, email: normalized) do
      %User{status: "suspended"} ->
        {:error, :suspended}

      %User{password_hash: hash} = user when is_binary(hash) ->
        if Bcrypt.verify_pass(password, hash) do
          {:ok, user}
        else
          {:error, :unauthorized}
        end

      _user ->
        Bcrypt.no_user_verify()
        {:error, :unauthorized}
    end
  end

  def authenticate_user(_email, _password), do: {:error, :unauthorized}

  @doc """
  ¿La cookie presentada sigue siendo válida para este usuario?

  Dos condiciones, las dos necesarias:

    * el usuario tiene que estar **activo** — suspender corta el acceso en el
      acto, sin esperar a que expire la cookie;
    * la `session_version` guardada en la sesión tiene que ser la vigente —
      subirla es cómo se revocan TODAS las sesiones de un usuario;
    * la sesión no puede pasar del **tope absoluto** de vida
      (`:session_absolute_max_age_seconds`): la cookie se renueva en cada
      request, así que sin techo una sesión activa no expira nunca.

  Una sesión sin `session_version` es una cookie emitida antes de la migración:
  se trata como la versión 0, así que sobrevive hasta que el usuario haga algo
  que la revoque (no se expulsa a todo mundo al desplegar). Lo mismo con
  `session_started_at`: sin reloj no hay tope hasta el siguiente login.

  La usan `DashboardAuth` (cada request HTTP) y `UserAuth` (el mount de cada
  LiveView, que no vuelve a pasar por plugs).
  """
  @spec session_valid?(User.t() | nil, map() | nil) :: boolean()
  def session_valid?(%User{status: "active"} = user, session) when is_map(session) do
    version_current?(user, session) and within_absolute_lifetime?(session)
  end

  def session_valid?(_user, _session), do: false

  @doc """
  PubSub topic used to notify session changes (suspension, role change,
  password reset/change, deletion) of one user. `TokengateWeb.UserAuth`
  subscribes on mount so connected LiveViews revalidate immediately.
  """
  def user_session_topic(user_id) when is_binary(user_id) do
    @user_session_topic_prefix <> user_id
  end

  @doc """
  Validates the original admin behind an impersonation session.

  Returns `true` only when the impersonator is an active admin whose
  `session_version` matches the `impersonator_session_version` claim stored by
  `SessionController.impersonate/2` (and within the absolute lifetime when
  `impersonator_session_started_at` is present). Impersonation sessions issued
  before those claims existed are invalid and force a fresh login.
  """
  @spec impersonator_session_valid?(User.t() | nil, map() | nil) :: boolean()
  def impersonator_session_valid?(
        %User{status: "active", global_role: "admin"} = impersonator,
        session
      )
      when is_map(session) do
    version =
      Map.get(session, "impersonator_session_version") ||
        Map.get(session, :impersonator_session_version)

    if is_nil(version) do
      false
    else
      claims = %{
        "session_version" => version,
        "session_started_at" =>
          Map.get(session, "impersonator_session_started_at") ||
            Map.get(session, :impersonator_session_started_at)
      }

      session_valid?(impersonator, claims)
    end
  end

  def impersonator_session_valid?(_impersonator, _session), do: false

  defp version_current?(user, session) do
    presented = Map.get(session, "session_version") || Map.get(session, :session_version) || 0
    to_string(presented) == to_string(user.session_version || 0)
  end

  # Tope absoluto de vida. El reloj arranca en el login real y NO se reinicia al
  # renovar la cookie ni al impersonar. `max_age` del cookie (deslizante) y este
  # tope son cosas distintas: el primero mide inactividad, el segundo mide vida.
  defp within_absolute_lifetime?(session) do
    case Map.get(session, "session_started_at") || Map.get(session, :session_started_at) do
      nil ->
        true

      started_at when is_integer(started_at) ->
        System.system_time(:second) - started_at <= absolute_max_age_seconds()

      _not_an_integer ->
        false
    end
  end

  defp absolute_max_age_seconds do
    Application.get_env(:tokengate, :session_absolute_max_age_seconds, 2_592_000)
  end

  # ---------------------------------------------------------------------------
  # Group members
  # ---------------------------------------------------------------------------

  def get_group_member!(id), do: Repo.get!(GroupMember, id)

  def get_group_member(id), do: Repo.get(GroupMember, id)

  def get_group_member!(id, :with_assoc) do
    Repo.one!(
      from tm in GroupMember,
        where: tm.id == ^id,
        preload: [:user, :group, :api_key]
    )
  end

  def list_group_members_for_group(group_id) do
    Repo.all(from tm in GroupMember, where: tm.group_id == ^group_id, preload: [:user, :api_key])
  end

  @group_member_page_default_per_page 30
  @group_member_page_max_per_page 100
  @group_member_page_sql_sorts ~w(email name status inserted_at)a

  def group_member_page_sql_sorts, do: @group_member_page_sql_sorts

  @doc """
  Paginated group-member listing for a limit profile (`group_id`), resolved in
  the database with `:user` preloaded.

  Returns `%{entries: [GroupMember.t()], total: integer, page: integer,
  total_pages: integer, per_page: integer}`.

  ## Options

    * `:search` — free text matched case-insensitively as a substring of
      `user.email` or `user.name` (`%` and `_` are escaped).
    * `:page` / `:per_page` — 1-based page and page size (default
      #{@group_member_page_default_per_page}, capped at
      #{@group_member_page_max_per_page}).
    * `:sort_field` — one of `#{inspect(@group_member_page_sql_sorts)}` is
      ordered in SQL. Any other value falls back to email order.
    * `:sort_direction` — `:asc` (default) or `:desc`.
  """
  def list_group_members_page(group_id, opts \\ []) when is_binary(group_id) do
    opts = Map.new(opts)

    per_page =
      opts
      |> Map.get(:per_page, @group_member_page_default_per_page)
      |> clamp_per_page_limit(
        @group_member_page_default_per_page,
        @group_member_page_max_per_page
      )

    sort_field = Map.get(opts, :sort_field)
    sort_direction = Map.get(opts, :sort_direction, :asc)

    base =
      from(gm in GroupMember,
        as: :member,
        join: u in assoc(gm, :user),
        as: :user,
        where: gm.group_id == ^group_id
      )
      |> maybe_joined_user_search(Map.get(opts, :search))

    total = Repo.aggregate(base, :count, :id, timeout: :timer.seconds(15))
    total_pages = max(1, div(total + per_page - 1, per_page))
    page = opts |> Map.get(:page, 1) |> parse_page() |> min(total_pages)

    entries =
      base
      |> order_group_members_page(sort_field, sort_direction)
      |> preload([user: u], user: u)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all(timeout: :timer.seconds(15))

    %{entries: entries, total: total, page: page, total_pages: total_pages, per_page: per_page}
  end

  defp order_group_members_page(query, :inserted_at, :desc),
    do: order_by(query, [member: gm], desc: gm.inserted_at, desc: gm.id)

  defp order_group_members_page(query, :inserted_at, _direction),
    do: order_by(query, [member: gm], asc: gm.inserted_at, asc: gm.id)

  defp order_group_members_page(query, :status, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([member: gm], [{^dir, gm.status}])
    |> order_by([member: gm, user: u],
      asc: fragment("lower(coalesce(?, ''))", u.email),
      asc: gm.id
    )
  end

  defp order_group_members_page(query, :name, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([user: u], [{^dir, fragment("lower(coalesce(?, ''))", u.name)}])
    |> order_by([member: gm, user: u],
      asc: fragment("lower(coalesce(?, ''))", u.email),
      asc: gm.id
    )
  end

  defp order_group_members_page(query, :email, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([user: u], [{^dir, fragment("lower(coalesce(?, ''))", u.email)}])
    |> order_by([member: gm], asc: gm.id)
  end

  defp order_group_members_page(query, _field, _direction) do
    order_by(query, [member: gm, user: u],
      asc: fragment("lower(coalesce(?, ''))", u.email),
      asc: gm.id
    )
  end

  @doc "Returns just the IDs of group members for a group (lightweight, no preloads)."
  def list_member_ids_for_group(group_id) do
    Repo.all(from tm in GroupMember, where: tm.group_id == ^group_id, select: tm.id)
  end

  def list_group_members_for_user(user_id) do
    Repo.all(from tm in GroupMember, where: tm.user_id == ^user_id, preload: [:group, :api_key])
  end

  @doc """
  Membresías (con perfil de límites y usuario precargados) de varios usuarios en una query:
  `%{user_id => [GroupMember, ...]}`. Para los tableros que resuelven el límite
  efectivo de cada usuario sin disparar una consulta por fila.

  The `:user` preload is NOT redundant: `Credits.summaries/1` reads
  `member.user` (its own limits) and `member.group`; it preloads per struct, so
  dropping this batched preload would fan out into one query per membership.
  """
  def list_users_with_memberships(user_ids) when is_list(user_ids) do
    members =
      Repo.all(
        from tm in GroupMember,
          where: tm.user_id in ^user_ids,
          preload: [:group, :user]
      )
      |> Enum.group_by(& &1.user_id)

    Map.new(user_ids, fn id -> {id, Map.get(members, id, [])} end)
  end

  @doc """
  Resolves the group-member ids whose consumption a user is allowed to see.

    * admin — `nil` (org-wide, no filter)
    * user — ids of their own memberships only

  Used to scope analytics queries (dashboard, stats, CSV export) so
  non-admin users never see consumption outside their scope.
  """
  def scope_member_ids(%{global_role: "admin"}), do: nil

  def scope_member_ids(%{read_only_operator: true}), do: nil

  def scope_member_ids(%{global_role: "user"} = user) do
    # Sorted: the list feeds DashboardCache keys and `in ^ids` filters — it
    # must be deterministic regardless of row return order.
    memberships = list_group_members_for_user(user.id)
    memberships |> Enum.map(& &1.id) |> Enum.sort()
  end

  def scope_member_ids(_), do: []

  @doc """
  `true` when the user holds the read-only operator permission.

  El permiso es **independiente** del rol: no convierte a nadie en admin, no
  otorga escritura en ninguna sección y se concede/retira desde la edición del
  usuario (`/access/users`).
  """
  def read_only_operator?(%{read_only_operator: true}), do: true
  def read_only_operator?(_), do: false

  @doc """
  `true` when the user reads the whole organization's numbers.

  Son los admins (lo ven y lo administran todo) y los operadores de solo
  lectura (lo ven todo, no escriben nada). Es la pregunta que deciden las
  superficies de lectura — /stats, /operations/monitoring y sus CSV —, nunca
  las de escritura.
  """
  def org_reader?(%{global_role: "admin"}), do: true
  def org_reader?(user), do: read_only_operator?(user)

  @doc """
  Group ids a user is allowed to drill into: all for admins (`nil` =
  unrestricted), empty for non-admins.
  """
  def scope_group_ids(%{global_role: "admin"}), do: nil

  def scope_group_ids(%{read_only_operator: true}), do: nil

  def scope_group_ids(%{global_role: "user"}), do: []

  def scope_group_ids(_), do: []

  @doc """
  Creates a group member. No API key is generated automatically;
  use `replace_api_key/1` to provision one.
  """
  def create_group_member(attrs) do
    %GroupMember{}
    |> GroupMember.changeset(attrs)
    |> Repo.insert()
  end

  def update_group_member(%GroupMember{} = group_member, attrs) do
    group_member
    |> GroupMember.changeset(attrs)
    |> Repo.update()
    |> invalidate_member_auth_cache(group_member.id)
    |> invalidate_member_routing_cache(group_member.id)
  end

  def delete_group_member(%GroupMember{} = group_member) do
    group_member = Repo.preload(group_member, :api_key)

    Repo.transaction(fn -> do_delete_group_member(group_member) end)
    |> invalidate_member_auth_cache(group_member.id)
  end

  # Body of the membership delete, expected to run **inside** a transaction
  # (either its own, from `delete_group_member/1`, or the caller's, from
  # `sync_user_sub/2`). Returns the deleted struct or rolls the whole
  # transaction back with the offending changeset.
  defp do_delete_group_member(%GroupMember{} = group_member) do
    alias Tokengate.Providers.GroupMemberExtraModel

    if group_member.api_key, do: Repo.delete!(group_member.api_key)

    from(t in GroupMemberExtraModel, where: t.group_member_id == ^group_member.id)
    |> Repo.delete_all()

    group_member
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.foreign_key_constraint(:group_member_id,
      name: "request_logs_group_member_id_fkey",
      message: "el miembro tiene logs de uso y no se puede eliminar"
    )
    |> Repo.delete()
    |> case do
      {:ok, member} -> member
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  @doc """
  Mueve a un usuario a su sub mensual (`sub_id`), o lo deja sin sub cuando es
  `nil`. Invariante del modelo: **un usuario pertenece a una sola sub**.

  Mover no acumula: la membresía anterior se elimina primero (con su key, sus
  extras y su historial, por las FKs en cascada) y luego se crea la nueva. La
  sub anterior conserva sus logs ya exportados; el consumo del usuario pasa a
  contar contra la sub nueva.

  Devuelve `:ok` o `{:error, reason}`. Nada se toca si el usuario ya está en
  esa sub.
  """
  @spec sync_user_sub(term(), term() | nil) :: :ok | {:error, String.t()}
  def sync_user_sub(user_id, sub_id) do
    # One transaction for the whole move: the read of the current memberships,
    # the teardown of the previous one(s) and the insert of the new one either
    # all land or none do. Previously a failure mid-way left the user with no
    # membership (and no key) and the data unrecoverable from the caller.
    #
    # The body returns the ids of the memberships it removed so their auth and
    # routing entries can be dropped after the commit (a cached entry carries
    # the old member id, its group and its limits).
    result =
      Repo.transaction(fn ->
        # Preload inside the transaction: same connection, consistent snapshot.
        current = list_group_members_for_user(user_id)
        removed_ids = Enum.map(current, & &1.id)

        cond do
          sub_id == nil ->
            delete_memberships(current)
            removed_ids

          Enum.any?(current, &(&1.group_id == sub_id)) ->
            []

          true ->
            delete_memberships(current)

            case create_group_member(%{
                   user_id: user_id,
                   group_id: sub_id,
                   status: "active"
                 }) do
              {:ok, _member} -> removed_ids
              {:error, changeset} -> Repo.rollback(format_membership_errors(changeset))
            end
        end
      end)

    case result do
      {:ok, removed_ids} ->
        Enum.each(removed_ids, &invalidate_removed_membership/1)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A membership that no longer exists cannot be reached by `invalidate_member`
  # through a write on the row, so drop its entries explicitly: by member (the
  # cached member struct) and by member for the accessible-models routing cache.
  defp invalidate_removed_membership(member_id) do
    safe_invalidate(fn -> ApiKeyCache.invalidate_member(member_id) end)

    safe_invalidate(fn ->
      Tokengate.Routing.Cache.invalidate_accessible_models(nil, member_id)
    end)

    :ok
  end

  defp delete_memberships(memberships) do
    # `do_delete_group_member/1` rolls the surrounding transaction back on
    # failure, so a plain iteration is enough: no partial teardown survives.
    Enum.each(memberships, &do_delete_group_member/1)
    :ok
  end

  defp format_membership_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.flat_map(fn {field, msgs} -> Enum.map(msgs, &"#{field} #{&1}") end)
    |> Enum.join(", ")
  end

  # ---------------------------------------------------------------------------
  # API keys
  # ---------------------------------------------------------------------------

  def get_api_key!(id), do: Repo.get!(ApiKey, id)

  def get_api_key(id), do: Repo.get(ApiKey, id)

  @doc """
  Looks up a group member by a presented API key token.

  La key es **del usuario** (N activas con label): se busca la key por hash y se
  resuelve la **membresía** de su `user_id` — el proxy sigue recibiendo un
  `GroupMember` y no cambia de forma. Un usuario pertenece a un solo perfil de límites, así
  que la membresía es única en la práctica; si hubiera varias se toma la
  primera por fecha de alta (determinista).

  Devuelve `{:error, :not_found}` cuando el token no corresponde a una key
  activa o su usuario no tiene membresía.
  """
  def get_group_member_by_api_key(token) when is_binary(token) do
    key_hash = hash_api_key(token)

    with %ApiKey{subject_type: "member"} = api_key <-
           Repo.one(
             from ak in ApiKey,
               where: ak.key_hash == ^key_hash and ak.status == "active",
               where: ak.subject_type == "member",
               where: is_nil(ak.hidden_at)
           ),
         %GroupMember{} = member <- member_for_key(api_key),
         :ok <- owner_active(member) do
      # La key resuelta viaja en la membresía: el proxy la usa para el
      # `api_key_id` del log y para el prefijo, sin volver a consultar.
      {:ok, %{member | api_key: api_key}}
    else
      _ -> {:error, :not_found}
    end
  end

  # El dueño de la key también tiene que estar activo: `users.status` es el
  # switch de seguridad del panel y tiene que cortar el gateway, no solo el
  # login. Sin esto, suspender a alguien dejaba su API key facturando
  # indefinidamente (hallazgo Crítico 1 de la auditoría 2026-11-08). Se resuelve
  # por la fila de `users` que `member_for_key/1` ya precarga — cero queries
  # extra en el path caliente.
  defp owner_active(%GroupMember{user: %User{status: "active"}}), do: :ok
  defp owner_active(_member), do: :inactive_owner

  # La key es del usuario (`user_id`); las filas anteriores a la migración solo
  # tienen `group_member_id`, así que se acepta esa forma como respaldo.
  defp member_for_key(%ApiKey{user_id: user_id} = api_key) when is_binary(user_id) do
    Repo.one(
      from gm in GroupMember,
        where: gm.user_id == ^user_id,
        order_by: [asc: gm.inserted_at],
        limit: 1,
        preload: [:group, :user]
    )
    |> case do
      %GroupMember{} = member -> member
      nil -> nil
    end
    |> fallback_to_member_id(api_key)
  end

  defp member_for_key(%ApiKey{group_member_id: member_id}) when is_binary(member_id) do
    Repo.one(
      from gm in GroupMember,
        where: gm.id == ^member_id,
        preload: [:group, :user]
    )
  end

  defp member_for_key(_), do: nil

  defp fallback_to_member_id(nil, %ApiKey{group_member_id: member_id})
       when is_binary(member_id) do
    Repo.one(from gm in GroupMember, where: gm.id == ^member_id, preload: [:group, :user])
  end

  defp fallback_to_member_id(member, _api_key), do: member

  @doc """
  Revokes the existing API key for the group member and issues a new one,
  returning the new plaintext token.

  Replaces the key material in place: the old token is invalidated (its
  hash/prefix are overwritten) and a new token is generated.

  La key queda **del usuario** (`user_id`), igual que las keys creadas por el
  alta de claves con etiqueta; `group_member_id` se conserva para trazabilidad
  y para la resolución del plug. Sin `user_id`, una key creada aquí sería
  invisible a `list_api_keys_for_user/1` (el panel de claves del usuario).
  Returns `{:ok, api_key, new_token}` or `{:error, changeset}`.

  ## Deprecated

  Esta es la rotación **en la misma fila** (el hash viejo se pisa): destruye la
  atribución histórica de `request_logs` hacia esa key y ya no es el contrato
  del producto. Se conserva sólo para los llamadores viejos que todavía no
  migran; las superficies deben usar `revoke_and_replace_api_key/1` (fila nueva
  + fila vieja `revoked`, en transacción, token emitido una sola vez).
  """
  def replace_api_key(%GroupMember{id: group_member_id} = group_member) do
    {new_token, new_hash, new_prefix} = generate_api_key_material()

    group_member = Repo.preload(group_member, [:api_key])
    old_hash = group_member.api_key && group_member.api_key.key_hash

    result =
      if group_member.api_key do
        group_member.api_key
        |> ApiKey.changeset(%{
          "user_id" => group_member.user_id,
          "key_hash" => new_hash,
          "key_prefix" => new_prefix,
          "status" => "active"
        })
        |> Repo.update()
        |> case do
          {:ok, api_key} -> {:ok, api_key, new_token}
          {:error, changeset} -> {:error, changeset}
        end
      else
        %ApiKey{}
        |> ApiKey.changeset(%{
          "subject_type" => "member",
          "user_id" => group_member.user_id,
          "group_member_id" => group_member_id,
          "key_hash" => new_hash,
          "key_prefix" => new_prefix,
          "status" => "active"
        })
        |> Repo.insert()
        |> case do
          {:ok, api_key} -> {:ok, api_key, new_token}
          {:error, changeset} -> {:error, changeset}
        end
      end

    case result do
      {:ok, _api_key, _token} ->
        ApiKeyCache.invalidate_hash(old_hash)
        ApiKeyCache.invalidate_member(group_member_id)

      _ ->
        :ok
    end

    result
  end

  @doc """
  Revokes a key **without** issuing a replacement (low-level primitive).

  Flips `status` to `"revoked"`: the token stops authenticating but the row
  (and its hash/prefix) stays, so the `request_logs` attribution survives.

  This is the inner step of `revoke_and_replace_api_key/1`; the product
  lifecycle is *revoke = generate a new one*, so surfaces must call that
  function instead of this one (revoking without a replacement leaves the
  subject without a working key).
  """
  def revoke_api_key(%ApiKey{} = api_key) do
    api_key
    |> ApiKey.changeset(%{status: "revoked"})
    |> Repo.update()
    |> tap_invalidate_api_key(api_key)
  end

  @doc """
  Revokes a key by issuing a new one: the single lifecycle for user keys and
  service keys alike.

  Both writes run in one transaction:

    1. a new `api_keys` row is inserted for the same subject (same
       `subject_type`, `user_id`/`group_member_id` or `service_id`, same
       `label`) with a freshly generated hash;
    2. the previous row is flipped to `status: "revoked"`.

  The previous row keeps its hash, so `request_logs` rows that point at it
  stay attributed to it — this is the difference with `replace_api_key/1`
  (in-place rotation, deprecated). The plaintext token is generated here,
  returned once and never stored.

  The row is locked (`FOR UPDATE`) first, so two concurrent revokes of the
  same key cannot mint two replacements: the loser sees `:not_active`.

  Returns `{:ok, new_api_key, new_token}`,
  `{:error, :not_found}` (key gone or hidden) or `{:error, :not_active}`
  (already revoked).
  """
  @spec revoke_and_replace_api_key(ApiKey.t()) ::
          {:ok, ApiKey.t(), String.t()}
          | {:error, :not_found | :not_active | Ecto.Changeset.t()}
  def revoke_and_replace_api_key(%ApiKey{id: key_id}) do
    {new_token, new_hash, new_prefix} = generate_api_key_material()

    result =
      Repo.transaction(fn ->
        case lock_key(key_id) do
          nil ->
            Repo.rollback(:not_found)

          %ApiKey{hidden_at: hidden_at} when not is_nil(hidden_at) ->
            Repo.rollback(:not_found)

          %ApiKey{status: status} when status != "active" ->
            Repo.rollback(:not_active)

          %ApiKey{} = current ->
            case insert_replacement_key(current, new_hash, new_prefix) do
              {:ok, replacement} ->
                case mark_key_revoked(current) do
                  {:ok, revoked} -> {revoked, replacement}
                  {:error, changeset} -> Repo.rollback(changeset)
                end

              {:error, changeset} ->
                Repo.rollback(changeset)
            end
        end
      end)

    case result do
      {:ok, {revoked, replacement}} ->
        safe_invalidate(fn ->
          ApiKeyCache.invalidate_hash(revoked.key_hash)
          ApiKeyCache.invalidate_hash(replacement.key_hash)
          invalidate_key_subject(revoked)
        end)

        {:ok, replacement, new_token}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_key(key_id) do
    Repo.one(from ak in ApiKey, where: ak.id == ^key_id, lock: "FOR UPDATE")
  end

  defp insert_replacement_key(%ApiKey{} = current, key_hash, key_prefix) do
    %ApiKey{}
    |> ApiKey.changeset(%{
      "subject_type" => current.subject_type,
      "user_id" => current.user_id,
      "group_member_id" => current.group_member_id,
      "service_id" => current.service_id,
      "label" => current.label,
      "key_hash" => key_hash,
      "key_prefix" => key_prefix,
      "status" => "active"
    })
    |> Repo.insert()
  end

  defp mark_key_revoked(%ApiKey{} = key) do
    key
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.force_change(:status, "revoked")
    |> Repo.update()
  end

  @doc """
  Deletes a key the way the product defines it: **soft-hide**.

  Sets `hidden_at` (and revokes the key in the same write), so the row
  disappears from every listing (`list_api_keys_for_user/1`,
  `list_api_keys_for_service/1`, their `_all` mirrors,
  `list_api_keys_for_services/1`, `count_active_api_keys_by_user/1`) and from
  `spend_by_api_key/2`, while `request_logs.api_key_id` keeps its attribution
  (that table has no FK to `api_keys`).

  Returns `{:ok, api_key}` or `{:error, changeset}`.
  """
  @spec hide_api_key(ApiKey.t()) :: {:ok, ApiKey.t()} | {:error, Ecto.Changeset.t()}
  def hide_api_key(%ApiKey{} = api_key) do
    api_key
    |> ApiKey.hide_changeset()
    |> Repo.update()
    |> tap_invalidate_hidden_key(api_key)
  end

  @doc """
  Renames the label of a key, with the ownership check living in the context.

  Options:

    * `:user_id` / `:service_id` — the subject the caller is operating on.
      When present, a key owned by somebody else returns `{:error, :not_found}`
      (same shape as a missing key: the surface never learns whether the id
      exists). A surface must always pass the subject it opened the panel for.
    * `:actor` — `%User{}` or user id for the audit trail (`nil` = system).

  Audits `api_key.rename` with `old_label`/`new_label` for both subjects, so
  users and services produce the same entry without each surface repeating it.
  Hidden keys are not renamable (`{:error, :not_found}`).

  Returns `{:ok, api_key}`, `{:error, :not_found}` or `{:error, changeset}`
  (e.g. label over 64 chars).
  """
  @spec rename_api_key(ApiKey.t(), String.t() | nil, keyword()) ::
          {:ok, ApiKey.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def rename_api_key(%ApiKey{id: key_id}, label, opts \\ []) do
    label = if is_binary(label), do: String.trim(label)

    # Reload: the caller's struct may be stale (a key hidden or revoked after
    # it was listed must not be renamable, and a deleted row is not found).
    with %ApiKey{} = current <- Repo.get(ApiKey, key_id) || {:error, :not_found},
         :ok <- check_key_visible(current),
         :ok <- check_key_ownership(current, opts),
         {:ok, renamed} <- update_api_key(current, %{"label" => label}) do
      audit_key_rename(current, renamed, opts)
      {:ok, renamed}
    end
  end

  defp check_key_visible(%ApiKey{hidden_at: nil}), do: :ok
  defp check_key_visible(%ApiKey{}), do: {:error, :not_found}

  defp check_key_ownership(%ApiKey{} = api_key, opts) do
    cond do
      user_id = Keyword.get(opts, :user_id) ->
        if api_key.user_id == user_id, do: :ok, else: {:error, :not_found}

      service_id = Keyword.get(opts, :service_id) ->
        if api_key.service_id == service_id, do: :ok, else: {:error, :not_found}

      true ->
        :ok
    end
  end

  defp audit_key_rename(%ApiKey{} = before_key, %ApiKey{} = after_key, opts) do
    Tokengate.Auditing.audit(
      Keyword.get(opts, :actor),
      "api_key.rename",
      "api_key",
      after_key.id,
      %{
        "old_label" => before_key.label,
        "new_label" => after_key.label,
        "subject_type" => after_key.subject_type,
        "user_id" => after_key.user_id,
        "service_id" => after_key.service_id
      }
    )
  end

  @doc """
  Crea una API key. Acepta `label` y `user_id` (key de usuario, el caso nuevo)
  además de `service_id`. Devuelve `{:ok, api_key}` o `{:error, changeset}`.

  Cada key es independiente: un sujeto puede tener N activas con labels
  distintos. La invalidación cae por hash y por sujeto dueño.
  """
  def create_api_key(attrs) do
    %ApiKey{}
    |> ApiKey.changeset(attrs)
    |> Repo.insert()
    |> tap_invalidate_key_subject()
  end

  # Keys activas de un usuario (con label), más recientes primero.
  # Soft-hide: las filas con `hidden_at` no existen para ninguna superficie.
  @doc "Lista las keys activas de un usuario (N keys con label)."
  def list_api_keys_for_user(user_id) do
    Repo.all(
      from ak in ApiKey,
        where: ak.user_id == ^user_id and ak.status == "active" and is_nil(ak.hidden_at),
        order_by: [desc: ak.inserted_at]
    )
  end

  @doc """
  Lista **todas** las keys visibles de un usuario —activas y revocadas—, más
  recientes primero. Espejo de `list_api_keys_for_service_all/1`: las revocadas
  se conservan (revocar no borra la fila) para que el histórico y el consumo
  sigan siendo atribuibles. Las ocultas (soft-hide) no aparecen.
  """
  def list_api_keys_for_user_all(user_id) do
    Repo.all(
      from ak in ApiKey,
        where: ak.user_id == ^user_id and is_nil(ak.hidden_at),
        order_by: [desc: ak.inserted_at]
    )
  end

  # Campos que el panel de claves (`TokengateWeb.KeysPanel`) renderiza: id (los
  # handlers), label, key_prefix y status. `key_hash` viajaba en cada fila sin
  # que ninguna superficie de lectura lo usara — superficie de secreto y ancho
  # de fila de más. La limpieza de sticky, que sí necesita el hash, tiene su
  # propia lectura (`active_service_key_hashes/1`).
  @doc """
  Lista las keys activas de un servicio (N keys con label); las ocultas no cuentan.

  Selecciona sólo los campos que el panel renderiza (`id`, `label`, `key_prefix`,
  `status`); el resto de la struct queda `nil` a propósito.
  """
  def list_api_keys_for_service(service_id) do
    Repo.all(
      from ak in ApiKey,
        where: ak.service_id == ^service_id and ak.status == "active" and is_nil(ak.hidden_at),
        order_by: [desc: ak.inserted_at],
        select: struct(ak, [:id, :label, :key_prefix, :status])
    )
  end

  @doc """
  Lista **todas** las keys visibles de un servicio —activas y revocadas—, más
  recientes primero.

  A diferencia de `list_api_keys_for_service/1` no filtra por status: revocar
  no borra la fila (sólo cambia `status`), así que su histórico sigue siendo
  atribuible y la página de stats del servicio las muestra con su badge. Las
  ocultas (soft-hide) quedan fuera.
  """
  def list_api_keys_for_service_all(service_id) do
    Repo.all(
      from ak in ApiKey,
        where: ak.service_id == ^service_id and is_nil(ak.hidden_at),
        order_by: [desc: ak.inserted_at]
    )
  end

  @doc """
  Keys activas de N servicios, agrupadas por `service_id` (una sola query).

  Alimenta la columna «Claves» de la tabla de servicios sin pagar un N+1 por
  fila.
  """
  def list_api_keys_for_services(service_ids) when is_list(service_ids) do
    if service_ids == [] do
      %{}
    else
      Repo.all(
        from ak in ApiKey,
          where:
            ak.service_id in ^service_ids and ak.status == "active" and
              is_nil(ak.hidden_at),
          order_by: [desc: ak.inserted_at]
      )
      |> Enum.group_by(& &1.service_id)
    end
  end

  @doc """
  Cuenta de keys activas por usuario, en lote (una sola query).

  Alimenta la columna «Claves» de la tabla de usuarios — mismo dato y misma
  columna que en servicios. Las ocultas (soft-hide) no cuentan.
  """
  def count_active_api_keys_by_user(user_ids) when is_list(user_ids) do
    if user_ids == [] do
      %{}
    else
      from(ak in ApiKey,
        where: ak.user_id in ^user_ids and ak.status == "active" and is_nil(ak.hidden_at),
        group_by: ak.user_id,
        select: {ak.user_id, count(ak.id)}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  @doc """
  Cuenta de keys activas por servicio, en lote (una sola query).

  Alimenta la columna «Claves» de la tabla de servicios. El listado sólo
  renderiza el número, así que traer las filas completas (con `key_hash`)
  era coste y superficie de secreto de más. Las ocultas (soft-hide) no
  cuentan, igual que en usuarios.
  """
  def count_active_api_keys_by_service(service_ids) when is_list(service_ids) do
    if service_ids == [] do
      %{}
    else
      from(ak in ApiKey,
        where: ak.service_id in ^service_ids and ak.status == "active" and is_nil(ak.hidden_at),
        group_by: ak.service_id,
        select: {ak.service_id, count(ak.id)}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  @doc """
  Consumo por key desde los logs: `%{api_key_id => %{requests: n, cost_usd: Decimal}}`.

  Solo cuenta el histórico con `api_key_id` (las filas viejas se agrupan por
  `api_key_prefix`). `from` acota la ventana y pasa por `Logs.ensure_window!/2`:
  sin ventana (o anterior al corte de retención) levanta en dev/test y en
  producción se recorta al corte con un warning, porque "todo el histórico" aquí
  solo puede ser lo que `request_logs` todavía conserva. Para pedir todo lo
  retenido, pasar `Logs.retention_cutoff/0`.

  Las keys con soft-hide (`hidden_at`) quedan fuera aunque su id venga en la
  lista: borrar oculta la fila en todas las superficies, incluida ésta. La
  atribución cruda en `request_logs` no se toca (esa tabla no tiene FK).
  """
  def spend_by_api_key(api_key_ids, from \\ nil) when is_list(api_key_ids) do
    # `from` cannot stay named `from`: it would shadow Ecto's `from` macro below.
    since = Logs.ensure_window!(%{from: from}, "Accounts.spend_by_api_key/2")[:from]
    hidden_keys = from ak in ApiKey, where: not is_nil(ak.hidden_at), select: ak.id

    rows =
      from(rl in RequestLog,
        where: rl.api_key_id in ^api_key_ids,
        where: rl.api_key_id not in subquery(hidden_keys),
        where: rl.inserted_at >= ^since,
        group_by: rl.api_key_id,
        select:
          {rl.api_key_id, count(rl.id), fragment("COALESCE(SUM(?), 0)", rl.provider_cost_usd)}
      )
      |> Repo.all()

    Map.new(rows, fn {id, requests, cost} ->
      {id, %{requests: requests, cost_usd: Decimal.new(to_string(cost))}}
    end)
  end

  def update_api_key(%ApiKey{} = api_key, attrs) do
    api_key
    |> ApiKey.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes a key: **soft-hide**, identical to `hide_api_key/1`.

  Kept as the name the callers already use. It no longer removes the row — the
  row must survive so `request_logs` keeps its attribution — it sets
  `hidden_at` and revokes it, which removes it from every listing and from
  `spend_by_api_key/2`.
  """
  def delete_api_key(%ApiKey{} = api_key), do: hide_api_key(api_key)

  @doc """
  Limpia las sticky routes de un **usuario** — todas sus keys, no una sola.

  Las sticky se llavean por `{api_key_hash, model_id}` y un usuario tiene N keys
  activas, así que limpiar «su» stickiness es limpiar la de todas ellas. Fuerza
  que su próxima petición re-evalúe proveedores en vez de quedarse pegado a uno
  degradado. Devuelve `:ok` sin keys o sin entradas.
  """
  def clear_user_sticky_routes(user_id) when is_binary(user_id) do
    user_id
    |> list_api_keys_for_user()
    |> Enum.map(& &1.key_hash)
    |> then(&Tokengate.Routing.StickyTracker.clear_all_for_api_key_hashes/1)

    :ok
  end

  @doc """
  Limpia las sticky routes de un **servicio** — todas sus keys.

  Un servicio tiene N keys activas con label, así que limpiar «su» stickiness es
  limpiar la de todas ellas. Devuelve `:ok` sin keys o sin entradas.
  """
  def clear_service_sticky_routes(service_id) when is_binary(service_id) do
    service_id
    |> active_service_key_hashes()
    |> then(&Tokengate.Routing.StickyTracker.clear_all_for_api_key_hashes/1)

    :ok
  end

  # `list_api_keys_for_service/1` no selecciona `key_hash` (el panel no lo
  # renderiza), y limpiar la stickiness necesita exactamente ese hash.
  defp active_service_key_hashes(service_id) do
    Repo.all(
      from ak in ApiKey,
        where: ak.service_id == ^service_id and ak.status == "active" and is_nil(ak.hidden_at),
        select: ak.key_hash
    )
  end

  # ---------------------------------------------------------------------------
  # Services
  # ---------------------------------------------------------------------------

  def get_service!(id), do: Repo.get!(Service, id)

  def get_service(id), do: Repo.get(Service, id)

  @doc """
  Lists services ordered by name, capped at `limit` (default 500).

  Used by the surfaces that need the whole list at once. The admin services
  table pages in the database — see `list_services_page/1`.
  """
  def list_services(limit \\ 500) do
    Repo.all(from s in Service, order_by: [asc: s.name], limit: ^limit)
  end

  # Columns the admin services table reads. Explicit so a page load never drags
  # associations or columns the table does not render into the socket.
  @service_page_fields ~w(id name concurrency_limit rpm_limit monthly_spend_limit_usd
    unlimited_spend router_enabled inserted_at updated_at)a

  @service_page_default_per_page 30
  @service_page_max_per_page 100

  # Sort keys that resolve to real SQL expressions — they are ordered in the
  # DB, so the order is global across pages. Every other key (`limit`,
  # `requests`, `monthly_spend`, `total_spend`) is rendered text or an
  # aggregate computed outside Postgres: the caller orders the returned page
  # in memory (same documented limitation as the users table).
  @service_page_sql_sorts ~w(name inserted_at)a

  def service_page_sql_sorts, do: @service_page_sql_sorts

  @doc """
  Paginated service listing, resolved in the database.

  Returns `%{entries: [Service.t()], total: integer, page: integer,
  total_pages: integer, per_page: integer}`. Mirrors `list_users_page/1`: the
  search, the count, the page slice and the SQL sorts never leave Postgres, so
  the caller only pays for the rows it renders.

  ## Options

    * `:search` — free text matched case-insensitively as a substring of
      `name` or of the text the limit column renders (unlimited → "ilimitado",
      otherwise the cap as a decimal string, otherwise "No budget" — both
      locales of that label match, so the search does not depend on the UI
      language). `%` and `_` match literally, as in `list_users_page/1`.
    * `:page` / `:per_page` — 1-based page and page size (default
      #{@service_page_default_per_page}, capped at
      #{@service_page_max_per_page}).
    * `:sort_field` — one of `#{inspect(@service_page_sql_sorts)}` is ordered in
      SQL. Any other value falls back to the name order; the caller re-sorts
      the page in memory for those keys.
    * `:sort_direction` — `:asc` (default) or `:desc`.
  """
  def list_services_page(opts \\ []) do
    opts = Map.new(opts)

    per_page =
      opts
      |> Map.get(:per_page, @service_page_default_per_page)
      |> clamp_service_per_page()

    sort_field = Map.get(opts, :sort_field)
    sort_direction = Map.get(opts, :sort_direction, :asc)

    base =
      from s in Service,
        as: :service,
        select: map(s, ^@service_page_fields)

    base =
      base
      |> maybe_service_search(Map.get(opts, :search))
      |> maybe_service_filter(Map.get(opts, :filter))

    total = Repo.aggregate(base, :count, :id, timeout: :timer.seconds(15))
    total_pages = max(1, div(total + per_page - 1, per_page))
    page = opts |> Map.get(:page, 1) |> parse_page() |> min(total_pages)

    entries =
      base
      |> order_services_page(sort_field, sort_direction)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all(timeout: :timer.seconds(15))
      |> Enum.map(&struct(Service, &1))

    %{entries: entries, total: total, page: page, total_pages: total_pages, per_page: per_page}
  end

  defp clamp_service_per_page(n) when is_integer(n) and n > 0,
    do: min(n, @service_page_max_per_page)

  defp clamp_service_per_page(_), do: @service_page_default_per_page

  defp maybe_service_search(query, search) when is_binary(search) do
    search = search |> String.trim() |> String.downcase()

    if search == "" do
      query
    else
      pattern = "%" <> escape_like(search) <> "%"

      # `position` is a literal substring match (no LIKE wildcards), so the
      # limit text needs no escaping. The CASE mirrors the limit column's
      # rendering: unlimited wins over the cap, and a cap-less service reads as
      # the no-budget label.
      where(
        query,
        [s],
        ilike(s.name, ^pattern) or
          fragment(
            """
            position(? in CASE
              WHEN ? THEN 'ilimitado unlimited'
              WHEN ? IS NULL THEN 'no budget sin presupuesto'
              ELSE CAST(? AS text)
            END) > 0
            """,
            ^search,
            s.unlimited_spend,
            s.monthly_spend_limit_usd,
            s.monthly_spend_limit_usd
          )
      )
    end
  end

  defp maybe_service_search(query, _), do: query

  defp maybe_service_filter(query, "budgeted") do
    where(query, [s], s.unlimited_spend == false and not is_nil(s.monthly_spend_limit_usd))
  end

  defp maybe_service_filter(query, "unlimited") do
    where(query, [s], s.unlimited_spend == true)
  end

  defp maybe_service_filter(query, "no_budget") do
    where(query, [s], s.unlimited_spend == false and is_nil(s.monthly_spend_limit_usd))
  end

  defp maybe_service_filter(query, "no_keys") do
    where(
      query,
      [s],
      not exists(
        from k in ApiKey,
          where:
            k.service_id == parent_as(:service).id and k.status == "active" and
              is_nil(k.hidden_at),
          select: 1
      )
    )
  end

  defp maybe_service_filter(query, _), do: query

  # Nils sort last in both directions; ties fall back to the lowercased name and
  # then the id, so the order is stable across pages.
  defp order_services_page(query, field, direction) when field in @service_page_sql_sorts do
    case field do
      :inserted_at ->
        case direction do
          :desc -> order_by(query, [s], desc: s.inserted_at, desc: s.id)
          _ -> order_by(query, [s], asc: s.inserted_at, asc: s.id)
        end

      :name ->
        dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

        query
        |> order_by([s], [{^dir, fragment("lower(coalesce(?, ''))", s.name)}])
        |> order_by([s], asc: s.id)
    end
  end

  # Rendered-text / aggregate-backed columns: the page is fetched in name order
  # and the caller re-sorts it.
  defp order_services_page(query, _field, _direction) do
    order_by(query, [s], asc: fragment("lower(coalesce(?, ''))", s.name), asc: s.id)
  end

  def create_service(attrs) do
    %Service{}
    |> Service.changeset(attrs)
    |> Repo.insert()
  end

  def update_service(%Service{} = service, attrs) do
    service
    |> Service.changeset(attrs)
    |> Repo.update()
    |> invalidate_member_auth_cache(service.id)
  end

  def delete_service(%Service{} = service) do
    alias Tokengate.Providers.ServiceModel

    service = Repo.preload(service, [:models])

    Repo.transaction(fn ->
      # Delete service_models
      from(sma in ServiceModel, where: sma.service_id == ^service.id)
      |> Repo.delete_all()

      # Delete ALL api keys of the service: un servicio tiene N claves con
      # etiqueta, igual que un usuario. Borrar solo una dejaría huérfanas.
      from(ak in ApiKey, where: ak.service_id == ^service.id)
      |> Repo.delete_all()

      # Delete the service itself
      service
      |> Repo.delete()
      |> case do
        {:ok, service} -> service
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> invalidate_member_auth_cache(service.id)
  end

  def change_service(%Service{} = service, attrs \\ %{}) do
    Service.changeset(service, attrs)
  end

  # ---------------------------------------------------------------------------
  # Service API keys (tabla unificada api_keys, subject_type "service")
  # ---------------------------------------------------------------------------

  def get_service_api_key(id), do: Repo.get(ApiKey, id)

  @doc """
  Looks up a service by a presented API key token.
  Returns `{:ok, service}` only when the token matches an active API key
  of subject_type "service". The returned service has `:api_key` preloaded
  con la clave **presentada**.
  Returns `{:error, :not_found}` otherwise.

  Un servicio tiene N claves activas, así que la clave se resuelve por hash y
  viaja en el servicio (misma forma que `get_group_member_by_api_key/1` para
  usuarios): el proxy llavea el bucket de límites y la atribución del log por
  esa key, y precargar la asociación `has_one` devolvería una cualquiera de las
  N.
  """
  def get_service_by_api_key(token) when is_binary(token) do
    key_hash = hash_api_key(token)

    with %ApiKey{subject_type: "service", service_id: service_id} = api_key <-
           Repo.one(
             from ak in ApiKey,
               where: ak.key_hash == ^key_hash and ak.status == "active",
               where: ak.subject_type == "service",
               where: is_nil(ak.hidden_at)
           ),
         %Service{} = service <-
           Repo.one(from s in Service, where: s.id == ^service_id) do
      {:ok, %{service | api_key: api_key}}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Generates or replaces the API key for a service.
  Returns `{:ok, api_key, new_token}` or `{:error, changeset}`.
  """
  def generate_service_api_key(%Service{id: service_id} = service) do
    {new_token, new_hash, new_prefix} = generate_api_key_material()

    service = Repo.preload(service, [:api_key])
    old_hash = service.api_key && service.api_key.key_hash

    result =
      if service.api_key do
        service.api_key
        |> ApiKey.changeset(%{
          "key_hash" => new_hash,
          "key_prefix" => new_prefix,
          "status" => "active"
        })
        |> Repo.update()
        |> case do
          {:ok, api_key} -> {:ok, api_key, new_token}
          {:error, changeset} -> {:error, changeset}
        end
      else
        %ApiKey{}
        |> ApiKey.changeset(%{
          "subject_type" => "service",
          "service_id" => service_id,
          "key_hash" => new_hash,
          "key_prefix" => new_prefix,
          "status" => "active"
        })
        |> Repo.insert()
        |> case do
          {:ok, api_key} -> {:ok, api_key, new_token}
          {:error, changeset} -> {:error, changeset}
        end
      end

    case result do
      {:ok, _api_key, _token} ->
        ApiKeyCache.invalidate_hash(old_hash)
        ApiKeyCache.invalidate_member(service_id)

      _ ->
        :ok
    end

    result
  end

  @doc """
  Revokes the API key for a service.
  Returns `{:ok, api_key}` or `{:error, changeset}`.
  """
  def revoke_service_api_key(%ApiKey{} = api_key) do
    api_key
    |> ApiKey.changeset(%{status: "revoked"})
    |> Repo.update()
    |> tap_invalidate_service_api_key(api_key)
  end

  # ---------------------------------------------------------------------------
  # Service supervisors
  # ---------------------------------------------------------------------------

  @doc """
  Adds a supervisor (user) to a service. Idempotent: when the pair already
  exists, returns `{:ok, existing}` instead of an error.

  Strategy: try the insert; if a unique-constraint violation fires on
  `[service_id, user_id]`, fetch and return the existing row. Any other
  changeset error is returned as `{:error, changeset}`.

  On success it broadcasts `{:supervisor_added, service_id}` on the user's
  topic, so a page the supervisor already has open picks up the new service
  without a reload.
  """
  def add_service_supervisor(service_id, user_id)
      when is_binary(service_id) and is_binary(user_id) do
    %ServiceSupervisor{}
    |> ServiceSupervisor.changeset(%{service_id: service_id, user_id: user_id})
    |> Repo.insert()
    |> case do
      {:ok, %ServiceSupervisor{} = supervisor} ->
        broadcast_supervisor_change(user_id, {:supervisor_added, service_id})
        {:ok, supervisor}

      {:error, changeset} ->
        if unique_violation_on_pair?(changeset) do
          {:ok, fetch_service_supervisor!(service_id, user_id)}
        else
          {:error, changeset}
        end
    end
  end

  @doc """
  Removes a supervisor (user) from a service. Idempotent: returns
  `{:ok, :not_found}` if the pair doesn't exist, `{:ok, :removed}` otherwise.

  Removing the row is what revokes the supervisor's access to that service's
  read-only stats — so on an actual removal it broadcasts
  `{:supervisor_removed, service_id}` on the user's topic. Any LiveView of the
  supervised area for that user reacts in the same instant instead of waiting
  for the next navigation or socket reconnect.
  """
  def remove_service_supervisor(service_id, user_id)
      when is_binary(service_id) and is_binary(user_id) do
    case Repo.get_by(ServiceSupervisor, service_id: service_id, user_id: user_id) do
      nil ->
        {:ok, :not_found}

      %ServiceSupervisor{} = supervisor ->
        Repo.delete(supervisor)
        |> case do
          {:ok, _} ->
            broadcast_supervisor_change(user_id, {:supervisor_removed, service_id})
            {:ok, :removed}

          {:error, changeset} ->
            {:error, changeset}
        end
    end
  end

  @doc """
  PubSub topic carrying the supervision changes of one user.

  Both events — `{:supervisor_added, service_id}` and
  `{:supervisor_removed, service_id}` — are published here, so the supervised
  area has a single subscription point per user.
  """
  def supervised_services_topic(user_id) when is_binary(user_id),
    do: "supervised_services:" <> user_id

  @doc """
  Whether the user supervises that service **right now**.

  This is the single source of truth for the read-only supervised area: access
  is granted by the `service_supervisors` row, never by the user's global role,
  so removing the row removes the access on the next mount (and in-flight
  views react through the PubSub broadcast).
  """
  def supervises_service?(user_id, service_id)
      when is_binary(user_id) and is_binary(service_id) do
    Repo.exists?(
      from ss in ServiceSupervisor,
        where: ss.user_id == ^user_id and ss.service_id == ^service_id
    )
  end

  def supervises_service?(_, _), do: false

  defp broadcast_supervisor_change(user_id, event) do
    Phoenix.PubSub.broadcast(
      Tokengate.PubSub,
      supervised_services_topic(user_id),
      event
    )
  end

  @doc """
  Lists the services a user supervises, preloaded with `:api_key`, ordered
  by name. Used to scope the supervisor's view of services.
  """
  def services_for_supervisor(user_id) when is_binary(user_id) do
    Repo.all(
      from s in Service,
        join: ss in assoc(s, :supervisors),
        where: ss.user_id == ^user_id,
        order_by: [asc: s.name],
        preload: [:api_key]
    )
  end

  @doc """
  Number of services a user supervises. Lightweight count (no joins, no
  preloads) used where only "does this user supervise anything?" matters —
  e.g. the sidebar entry for the read-only supervised view.
  """
  def count_services_for_supervisor(user_id) when is_binary(user_id) do
    Repo.one(
      from ss in ServiceSupervisor,
        where: ss.user_id == ^user_id,
        select: count(ss.id)
    )
  end

  def count_services_for_supervisor(_), do: 0

  @doc """
  Returns the user_ids (binary_ids) that supervise the given service.
  """
  def service_supervisor_ids(service_id) when is_binary(service_id) do
    Repo.all(
      from ss in ServiceSupervisor,
        where: ss.service_id == ^service_id,
        select: ss.user_id
    )
  end

  @doc """
  Returns the `%ServiceSupervisor{}` rows for a service with `:user` preloaded,
  for the admin management panel.
  """
  def service_supervisors(service_id) when is_binary(service_id) do
    Repo.all(
      from ss in ServiceSupervisor,
        where: ss.service_id == ^service_id,
        preload: [:user]
    )
  end

  @service_supervisor_page_default_per_page 30
  @service_supervisor_page_max_per_page 100
  @service_supervisor_page_sql_sorts ~w(email name inserted_at)a

  @doc """
  Paginated supervisor listing for a service (`service_id`), resolved in the
  database with `:user` preloaded.

  Returns `%{entries: [ServiceSupervisor.t()], total: integer, page: integer,
  total_pages: integer, per_page: integer}`.

  ## Options

    * `:search` — free text matched case-insensitively as a substring of
      `user.email` or `user.name` (`%` and `_` are escaped).
    * `:page` / `:per_page` — 1-based page and page size (default
      #{@service_supervisor_page_default_per_page}, capped at
      #{@service_supervisor_page_max_per_page}).
    * `:sort_field` — one of `#{inspect(@service_supervisor_page_sql_sorts)}`
      is ordered in SQL. Any other value falls back to email order.
    * `:sort_direction` — `:asc` (default) or `:desc`.
  """
  def list_service_supervisors_page(service_id, opts \\ []) when is_binary(service_id) do
    opts = Map.new(opts)

    per_page =
      opts
      |> Map.get(:per_page, @service_supervisor_page_default_per_page)
      |> clamp_per_page_limit(
        @service_supervisor_page_default_per_page,
        @service_supervisor_page_max_per_page
      )

    sort_field = Map.get(opts, :sort_field)
    sort_direction = Map.get(opts, :sort_direction, :asc)

    base =
      from(ss in ServiceSupervisor,
        as: :supervisor,
        join: u in assoc(ss, :user),
        as: :user,
        where: ss.service_id == ^service_id
      )
      |> maybe_joined_user_search(Map.get(opts, :search))

    total = Repo.aggregate(base, :count, :id, timeout: :timer.seconds(15))
    total_pages = max(1, div(total + per_page - 1, per_page))
    page = opts |> Map.get(:page, 1) |> parse_page() |> min(total_pages)

    entries =
      base
      |> order_service_supervisors_page(sort_field, sort_direction)
      |> preload([user: u], user: u)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> Repo.all(timeout: :timer.seconds(15))

    %{entries: entries, total: total, page: page, total_pages: total_pages, per_page: per_page}
  end

  defp order_service_supervisors_page(query, :inserted_at, :desc),
    do: order_by(query, [supervisor: ss], desc: ss.inserted_at, desc: ss.id)

  defp order_service_supervisors_page(query, :inserted_at, _direction),
    do: order_by(query, [supervisor: ss], asc: ss.inserted_at, asc: ss.id)

  defp order_service_supervisors_page(query, :name, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([user: u], [{^dir, fragment("lower(coalesce(?, ''))", u.name)}])
    |> order_by([supervisor: ss, user: u],
      asc: fragment("lower(coalesce(?, ''))", u.email),
      asc: ss.id
    )
  end

  defp order_service_supervisors_page(query, :email, direction) do
    dir = if direction == :desc, do: :desc_nulls_last, else: :asc_nulls_last

    query
    |> order_by([user: u], [{^dir, fragment("lower(coalesce(?, ''))", u.email)}])
    |> order_by([supervisor: ss], asc: ss.id)
  end

  defp order_service_supervisors_page(query, _field, _direction) do
    order_by(query, [supervisor: ss, user: u],
      asc: fragment("lower(coalesce(?, ''))", u.email),
      asc: ss.id
    )
  end

  defp fetch_service_supervisor!(service_id, user_id) do
    Repo.get_by!(ServiceSupervisor, service_id: service_id, user_id: user_id)
  end

  defp unique_violation_on_pair?(%Ecto.Changeset{} = changeset) do
    case changeset.errors do
      errors when is_list(errors) ->
        Enum.any?(errors, fn
          {:service_id, {_, opts}} when is_list(opts) ->
            Keyword.get(opts, :constraint) == :unique

          {:user_id, {_, opts}} when is_list(opts) ->
            Keyword.get(opts, :constraint) == :unique

          _ ->
            false
        end)

      _ ->
        false
    end
  end

  # ---------------------------------------------------------------------------
  # Effective limits
  # ---------------------------------------------------------------------------

  @doc """
  Computes the effective per-request limits for a **sujeto** with one rule,
  the same for usuario and servicio:

      propio || contenedor || default

  - **usuario (miembro)**: `user.default_concurrency_limit` /
    `user.default_rpm_limit` (propio) → `group.default_*` (contenedor) →
    default del módulo (5 conc / 60 rpm).
  - **servicio**: `service.concurrency_limit` / `service.rpm_limit` (propio)
    → default del módulo (5/60). Un servicio no tiene contenedor.

  Los límites son **absolutos, nunca aditivos**: el extra por miembro que se
  sumaba al default del perfil de límites ya no existe (migración
  `fold_member_extras_into_user` lo plegó al default propio del usuario).

  Spending is **not** here: budgets are credit subscriptions (`Tokengate.Credits`),
  enforced separately in the proxy.

  Service virtual members (GroupMember with the backing Service's id) are
  resolved to their Service limits so the proxy controller can use a single
  code path.
  """
  # Service virtual member — resolve the backing service for its absolute
  # limits.
  def effective_limits(%GroupMember{group: nil, id: id}) do
    case get_service(id) do
      %Service{} = service -> effective_limits(service)
      nil -> default_limits()
    end
  end

  # Service virtual member with its real group loaded: the limits live on
  # the backing Service, not on the virtual member, so delegate to the
  # Service branch.
  def effective_limits(%GroupMember{service_name: name} = member)
      when is_binary(name) do
    case get_service(member.id) do
      %Service{} = service -> effective_limits(service)
      nil -> effective_limits(%{member | service_name: nil})
    end
  end

  # Miembro sin precargar: se traen contenedor y dueño juntos.
  def effective_limits(%GroupMember{group: %Ecto.Association.NotLoaded{}} = group_member) do
    group_member = Repo.preload(group_member, [:group, :user])
    effective_limits(group_member)
  end

  def effective_limits(%GroupMember{user: %Ecto.Association.NotLoaded{}} = group_member) do
    group_member = Repo.preload(group_member, [:user])
    effective_limits(group_member)
  end

  # Miembro real: `propio` del usuario, si no `contenedor` del perfil de límites, si no el
  # default del módulo. `member_for_key/1` ya preloardea ambos.
  def effective_limits(%GroupMember{} = group_member) do
    %{
      concurrency_limit:
        resolve_limit(
          own_limit(group_member.user, :default_concurrency_limit),
          container_limit(group_member.group, :default_concurrency_limit),
          :concurrency_limit
        ),
      rpm_limit:
        resolve_limit(
          own_limit(group_member.user, :default_rpm_limit),
          container_limit(group_member.group, :default_rpm_limit),
          :rpm_limit
        )
    }
  end

  def effective_limits(%Service{} = service) do
    %{
      concurrency_limit: resolve_limit(service.concurrency_limit, nil, :concurrency_limit),
      rpm_limit: resolve_limit(service.rpm_limit, nil, :rpm_limit)
    }
  end

  # ---------------------------------------------------------------------------
  # SmartRouter access
  # ---------------------------------------------------------------------------

  @doc """
  SmartRouter access for an auth subject — the single place the tri-state is
  resolved.

  `member.router_enabled` wins when set (`true` allows · `false` denies);
  `nil` inherits `group.router_enabled`. A service's virtual member carries
  `group: nil` and its own flag copied from the `%Service{}`, so the same
  predicate answers for users and machine consumers.

  The flag defaults to deny: a subject with no resolvable end (no loaded
  profile and no own flag) is answered `false`, so the router is never opened by
  omission. A member whose profile was not preloaded is loaded here instead of
  being silently denied.

  Edits to any of the three flags invalidate `ApiKeyCache` (`update_group/2`,
  `update_group_member/2` and `update_service/2` already pipe into the
  invalidation helpers), so the resolved value is immediate across nodes.
  """
  @spec router_enabled?(GroupMember.t() | Service.t() | Group.t() | nil) :: boolean()
  def router_enabled?(%GroupMember{router_enabled: flag}) when is_boolean(flag), do: flag

  def router_enabled?(%GroupMember{group: %Group{router_enabled: flag}}), do: flag == true

  def router_enabled?(%GroupMember{group: %Ecto.Association.NotLoaded{}} = member),
    do: router_enabled?(Repo.preload(member, :group))

  def router_enabled?(%Service{router_enabled: flag}), do: flag == true

  def router_enabled?(%Group{router_enabled: flag}), do: flag == true

  def router_enabled?(_), do: false

  @doc """
  The subject's savings baseline — `groups.router_baseline_model_id`.

  `nil` for services (they own no profile) and for a profile that has not
  picked one: the router then falls back to `router_configs.baseline_model_id`,
  and when neither exists no saving percentage is reported (a baseline is never
  invented).
  """
  @spec router_baseline_model_id(GroupMember.t() | Group.t() | Service.t() | nil) ::
          binary() | nil
  def router_baseline_model_id(%Group{router_baseline_model_id: id}), do: id

  def router_baseline_model_id(%GroupMember{group: %Group{router_baseline_model_id: id}}),
    do: id

  def router_baseline_model_id(%GroupMember{group: %Ecto.Association.NotLoaded{}} = member),
    do: router_baseline_model_id(Repo.preload(member, :group))

  def router_baseline_model_id(_), do: nil

  # La regla única: propio, si no contenedor, si no default del módulo.
  defp resolve_limit(own, _container, _key) when is_integer(own), do: own

  defp resolve_limit(nil, container, _key) when is_integer(container), do: container

  defp resolve_limit(nil, nil, key), do: Map.fetch!(Service.default_limits(), key)

  # `:user` precargado → sus defaults propios; nil/NotLoaded → sin propio.
  defp own_limit(%User{} = user, field), do: Map.get(user, field)
  defp own_limit(_user, _field), do: nil

  # `:group` precargado → sus defaults; nil/NotLoaded → sin contenedor.
  defp container_limit(%Group{} = group, field), do: Map.get(group, field)
  defp container_limit(_group, _field), do: nil

  # Sujeto sin propio ni contenedor: solo el default del módulo.
  defp default_limits do
    %{
      concurrency_limit: Map.fetch!(Service.default_limits(), :concurrency_limit),
      rpm_limit: Map.fetch!(Service.default_limits(), :rpm_limit)
    }
  end

  # ---------------------------------------------------------------------------
  # API key generation helpers
  # ---------------------------------------------------------------------------

  @doc """
  Generates API key material. Returns `{token, key_hash, key_prefix}` where:
  - `token` is the plaintext key shown to the user once ("tg-" <> base64url).
  - `key_hash` is the sha256 hex of the token (for storage/lookup).
  - `key_prefix` is the first 8 chars of the token (for display).
  """
  def generate_api_key_material do
    token = "tg-" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    key_hash = hash_api_key(token)
    key_prefix = String.slice(token, 0, 8)
    {token, key_hash, key_prefix}
  end

  @doc """
  Computes the sha256 hex hash of an API key token for storage / lookup.
  """
  def hash_api_key(token) when is_binary(token) do
    :crypto.hash(:sha256, token)
    |> Base.encode16(case: :lower)
  end

  # ---------------------------------------------------------------------------
  # API key auth cache — proxy hot path
  # ---------------------------------------------------------------------------

  @doc """
  Resolves the auth entry (`%{member, limits}`) for a presented API key
  token, served from `Tokengate.Accounts.ApiKeyCache` on hits.

  Used by `TokengateWeb.Plugs.ApiAuth` — returns the entry map or `:error`
  for unknown/inactive keys. Errors are never cached so brute-force probes
  always pay a DB lookup and can't fill the cache with junk.
  """
  def resolve_auth_by_api_key(token) when is_binary(token) do
    key_hash = hash_api_key(token)

    ApiKeyCache.fetch(key_hash, fn ->
      build_auth_entry(token)
    end)
  end

  defp build_auth_entry(token) do
    case get_group_member_by_api_key(token) do
      {:ok, %GroupMember{} = member} ->
        %{member: member, limits: member_limits_with_plan(member), subject_type: "user"}

      _ ->
        case get_service_by_api_key(token) do
          {:ok, service} ->
            member =
              TokengateWeb.Plugs.ApiAuth.service_to_virtual_member(service)

            %{
              member: member,
              limits:
                Map.put(
                  effective_limits(service),
                  :credit_plan,
                  Tokengate.Credits.plan(service)
                ),
              subject_type: "service"
            }

          _ ->
            :error
        end
    end
  end

  # Effective limits + the resolved spend plan the member debits (monthly limit
  # + top-ups in draining order). Cached alongside the limits; staleness bounded
  # by the ApiKeyCache TTL.
  defp member_limits_with_plan(%GroupMember{} = member) do
    member
    |> effective_limits()
    |> Map.put(:credit_plan, Tokengate.Credits.plan(member))
  end

  # Invalidation helpers — piped after Repo writes that change auth-relevant
  # state. All are best-effort: the ETS table may not exist yet in early boot.
  defp invalidate_member_auth_cache({:ok, _} = result, member_id) do
    safe_invalidate(fn -> ApiKeyCache.invalidate_member(member_id) end)
    result
  end

  defp invalidate_member_auth_cache(result, _member_id), do: result

  # A member can move between groups (group_id is a permitted attr): the
  # accessible-models routing cache is keyed by (group_id, member_id), so the
  # entry for the old group would survive until node restart without this.
  defp invalidate_member_routing_cache({:ok, _} = result, member_id) do
    safe_invalidate(fn ->
      Tokengate.Routing.Cache.invalidate_accessible_models(nil, member_id)
    end)

    result
  end

  defp invalidate_member_routing_cache(result, _member_id), do: result

  defp invalidate_group_auth_cache({:ok, _} = result, group_id) do
    safe_invalidate(fn -> ApiKeyCache.invalidate_group(group_id) end)
    result
  end

  defp invalidate_group_auth_cache(result, _group_id), do: result

  # Los defaults propios del usuario (conc/RPM) son el primer eslabón de
  # `effective_limits/1`, y ese map viaja cacheado en cada entry de sus API
  # keys: editar el usuario debe tumbar todas sus entradas — no basta con la
  # invalidación por perfil de límites, que solo cubre el contenedor.
  defp invalidate_user_auth_cache({:ok, _} = result, user_id) do
    safe_invalidate(fn -> ApiKeyCache.invalidate_user(user_id) end)
    result
  end

  defp tap_invalidate_api_key({:ok, _} = result, %ApiKey{} = key) do
    safe_invalidate(fn ->
      ApiKeyCache.invalidate_hash(key.key_hash)
      ApiKeyCache.invalidate_member(key.group_member_id)
    end)

    result
  end

  defp tap_invalidate_api_key(result, _key), do: result

  # Soft-hide kills the presented token: drop the entry by the OLD hash and by
  # the subject owner (a hidden key must not keep authenticating until the TTL).
  defp tap_invalidate_hidden_key({:ok, %ApiKey{} = key} = result, %ApiKey{} = previous) do
    safe_invalidate(fn ->
      ApiKeyCache.invalidate_hash(previous.key_hash)
      invalidate_key_subject(key)
    end)

    result
  end

  defp tap_invalidate_hidden_key(result, _previous), do: result

  # Al crear o reactivar una key hay que tumbar el cache por hash y por sujeto
  # dueño: el entry guarda la key resuelta y el plan, así que una key nueva (o
  # el mismo sujeto con otra key) no debe seguir sirviendo el entry viejo.
  defp tap_invalidate_key_subject({:ok, %ApiKey{} = key} = result) do
    safe_invalidate(fn ->
      ApiKeyCache.invalidate_hash(key.key_hash)
      invalidate_key_subject(key)
    end)

    result
  end

  defp tap_invalidate_key_subject(result), do: result

  defp invalidate_key_subject(%ApiKey{user_id: user_id}) when is_binary(user_id) do
    ApiKeyCache.invalidate_user(user_id)
  end

  defp invalidate_key_subject(%ApiKey{service_id: service_id}) when is_binary(service_id) do
    ApiKeyCache.invalidate_member(service_id)
  end

  defp invalidate_key_subject(%ApiKey{group_member_id: member_id}) when is_binary(member_id) do
    ApiKeyCache.invalidate_member(member_id)
  end

  defp invalidate_key_subject(_), do: :ok

  defp tap_invalidate_service_api_key({:ok, _} = result, %ApiKey{} = key) do
    safe_invalidate(fn ->
      ApiKeyCache.invalidate_hash(key.key_hash)
      ApiKeyCache.invalidate_member(key.service_id)
    end)

    result
  end

  defp tap_invalidate_service_api_key(result, _key), do: result

  defp safe_invalidate(fun) do
    if :ets.whereis(ApiKeyCache.table()) != :undefined, do: fun.()
    :ok
  end
end
