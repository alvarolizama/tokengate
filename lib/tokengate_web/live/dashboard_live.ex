defmodule TokengateWeb.DashboardLive do
  @moduledoc """
  The personal dashboard: the user's own consumption first, the comparison with
  the rest of the instance after it, and the API keys at the end.

  Everything the page shows comes out of ONE call to
  `Tokengate.Metrics.Activity.for_subject/2` per period — the bundle carries the
  subject's totals, the previous window and the deltas, its series, its models,
  its per-key consumption, its position among its peers and the peers' ranking
  with the subject's own row flagged. No block of the page runs an aggregate of
  its own, and the template never queries.

  Reading order, top to bottom:

      * the header: the page, the canonical period selector (the period
        travels in the URL, `?period=week`; an out-of-set bookmark degrades to
        the default instead of raising) and the «My keys» button that opens the
        keys panel modal
      * "Your consumption" (`activity_totals` + `activity_chart`), headed by the
        budget strip (cap / spend / top-ups per limit profile, UTC month): what
        the window cost, consumed and served, with the change against the window
        before, the subject's series, the models it used and what each key spent
      * "Your position" (`activity_position`): rank and share of the instance
        for requests and for cost, and one row per model with its rank
      * "What the others consumed" (`activity_top`): the peers' ranking, the
        subject's row highlighted
      * the supervised-services shortcut and the accessible models catalogue
        (reference material, at the bottom)

  The API keys are NOT a card on the page anymore: the header button opens the
  shared `KeysPanel` modal, which owns the full lifecycle (create, rename,
  revoke, delete, sticky routing) and the one-time token display.

  The first paint never waits on Postgres: mount paints the shell and the
  skeleton, and the bundle is computed by an async task (`start_async/3`) whose
  result lands in `handle_async/3`. The bundle is cached in
  `Tokengate.Metrics.DashboardCache` (5s TTL, keyed by subject, period and
  timezone), so every viewer of the same subject shares one computation per TTL
  window. The previous window is part of the bundle — it is no longer a second
  query with its own cache entry.

  Real-time updates come from `Phoenix.PubSub` on the `"metrics:updated"`
  topic; the reload is debounced to one per `@reload_interval_ms` and reads
  from the cache first, so a burst of broadcasts collapses into one round of
  Postgres work. Only the activity bundle rides that tick: the personal slice
  (memberships, credit summaries, keys, accessible models) is period-
  independent, so it is read on mount and on a period change under a structural
  TTL and refreshed on demand by the events that mutate it.

  All UI strings are in Spanish (the app's UI language); the msgids are English.
  """

  use TokengateWeb, :live_view

  import TokengateWeb.KeysPanel

  # `period_selector/1` and the budget helpers come from the shared stats
  # helpers: the four canonical windows and the budget thresholds have ONE
  # source, and the dashboard must not grow its own copy.
  import TokengateWeb.StatsHelpers,
    only: [budget_badge: 1, budget_bar: 1, credit_pct: 1, period_selector: 1]

  alias Tokengate.Accounts
  alias Tokengate.Accounts.ApiKey
  alias Tokengate.Logs
  alias Tokengate.Metrics.Activity
  alias Tokengate.Metrics.DashboardCache
  alias Tokengate.Periods
  alias Tokengate.Providers
  alias Tokengate.Providers.Model
  alias TokengateWeb.ActivityChart
  alias TokengateWeb.ActivityConsumers
  alias TokengateWeb.ActivityPosition
  alias TokengateWeb.ActivityTop
  alias TokengateWeb.ActivityTotals
  alias TokengateWeb.ModelPicker
  alias TokengateWeb.StatsHelpers, as: Stats

  @pubsub Tokengate.PubSub
  @metrics_topic "metrics:updated"
  @reload_interval_ms 5_000

  # The personal slice (memberships, credit summaries, keys, accessible models)
  # is STRUCTURAL: it does not depend on the period on screen, so it keeps a TTL
  # far above the reload cadence instead of the cache's 5 s default — a TTL
  # equal to the cadence makes every `metrics:updated` tick a miss and pays the
  # ~10 queries of `build_personal_data/1` again per viewer. Events that mutate
  # it (revoke/hide/rename/create) invalidate the entry explicitly
  # (`reload_personal_data/2`), so a change never waits for this TTL.
  @personal_data_ttl_ms 60_000

  # The chart's metric selector travels as a string in the payload; the map is
  # the allowlist, so a forged value can never become an atom.
  @chart_metrics %{"requests" => :requests, "tokens" => :tokens, "cost" => :cost}
  @top_sorts %{"cost" => :cost, "requests" => :requests}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns[:current_user]

    socket =
      socket
      |> assign(:page_title, "Dashboard · Tokengate")
      |> assign(:is_admin, user.global_role == "admin")
      |> assign(:loading, true)
      |> assign(:displayed_period, nil)
      |> assign(:reload_scheduled, false)
      |> assign(:period, Periods.default_period())
      |> assign(:activity, nil)
      |> assign(:activity_metric, :cost)
      |> assign(:top_sort, :cost)
      |> assign(:scope_label, "Personal")
      |> assign(:new_token, nil)
      |> assign(:new_token_group, nil)
      |> assign(:supervised_services_count, count_supervised_services(user))
      |> assign(:accessible_models, [])
      |> assign(:accessible_models_query, "")
      |> assign(:api_base_url, TokengateWeb.Endpoint.url())
      |> assign(:keys_modal_open, false)
      |> assign(:keys, [])
      |> assign(:keys_spend, %{})
      |> assign(:new_key_token, nil)
      |> assign(:editing_key_id, nil)
      |> load_personal_data(user)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(@pubsub, @metrics_topic)
    end

    # Mount paints the shell only (skeleton): the activity bundle is kicked off
    # by `handle_params/3`, which LiveView runs right after mount on the
    # connected socket, so the Postgres work never blocks the first paint. The
    # dead render keeps the same skeleton until the socket connects.
    {:ok, socket}
  end

  # The active period lives in the URL. A bookmark (`?period=30d`) reopens the
  # same window; anything outside the canonical set — `?period=month`,
  # `?period=7d`, a forged non-binary — degrades to `Periods.default_period/0`
  # instead of being reinterpreted as another window.
  @impl true
  def handle_params(params, _uri, socket) do
    period = Periods.normalize_period(Map.get(params, "period"))
    user = socket.assigns[:current_user]

    socket = assign(socket, :period, period)

    # A patch that lands on the period already on screen must not re-query:
    # the selector also patches when the user re-clicks the active button.
    if socket.assigns.displayed_period == period do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> load_personal_data(user)
       |> load_activity_async()}
    end
  end

  @impl true
  def handle_async(:personal_bundle, {:ok, {period, bundle}}, socket) do
    # Stale-result guard: the user may have switched periods again while this
    # task was in flight. The newest request owns the socket; late arrivals
    # are dropped so an older period never overwrites a newer one.
    if socket.assigns[:period] == period do
      {:noreply, apply_activity_bundle(socket, bundle)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:personal_bundle, {:exit, reason}, socket) do
    require Logger
    Logger.warning("dashboard activity async load failed: #{inspect(reason)}")
    {:noreply, assign(socket, :loading, false)}
  end

  @impl true
  def handle_info({:metrics_updated, _lite}, socket) do
    # Coalesce reloads: every proxied request broadcasts on this topic, so a
    # busy proxy would otherwise trigger a full Postgres reload per request
    # per connected dashboard. Cap at one reload per @reload_interval_ms.
    if socket.assigns[:reload_scheduled] do
      {:noreply, socket}
    else
      Process.send_after(self(), :reload_metrics, @reload_interval_ms)
      {:noreply, assign(socket, :reload_scheduled, true)}
    end
  end

  def handle_info(:reload_metrics, socket) do
    # Refresh path: the activity bundle goes through `DashboardCache` first, so
    # a burst of pubsub broadcasts collapses into one computation per TTL
    # window (5s) and every viewer of the subject shares it. A miss lands
    # async, keeping the previous bundle on screen.
    #
    # The personal slice is deliberately NOT re-read here: it does not depend on
    # the metrics being broadcast, it keeps its own structural TTL and its
    # mutating events invalidate it explicitly.
    {:noreply,
     socket
     |> assign(:reload_scheduled, false)
     |> load_activity_async()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # ---------------------------------------------------------------------------
  # Scope helpers ----------------------------------------------------------
  # ---------------------------------------------------------------------------

  # Count of services the user supervises (read-only role). Used to show a
  # shortcut card on /dashboard when > 0.
  defp count_supervised_services(user) do
    Accounts.count_services_for_supervisor(user.id)
  end

  ## Events — membership key lifecycle --------------------------------------

  # Revoke = issue a new key and void the previous one. The row is NOT rotated in
  # place: a new `api_keys` row is inserted and the old one is flipped to
  # `revoked`, so `request_logs` keeps pointing at the token that was actually
  # used. The new token is shown once, in the one-time alert.
  #
  # The membership-scoped lifecycle lost its card with the redesign (keys are
  # managed from the always-visible user card), but the events stay wired and
  # keep their ownership check: a client that emits them never touches another
  # membership's key.
  def handle_event("revoke_key", %{"id" => member_id}, socket) do
    user = socket.assigns[:current_user]

    case find_membership(socket, member_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Not authorized."))}

      %{api_key: nil} ->
        {:noreply, put_flash(socket, :error, gettext("This membership has no key."))}

      member ->
        case Accounts.revoke_and_replace_api_key(member.api_key) do
          {:ok, replacement, new_token} ->
            audit(socket, "api_key.revoke", "api_key", member.api_key.id, %{
              "label" => member.api_key.label,
              "replacement_id" => replacement.id,
              "user_id" => user.id
            })

            {:noreply,
             socket
             |> assign(:new_token, new_token)
             |> assign(:new_token_group, member.group.name)
             |> reload_personal_data(user)
             |> reload_open_keys_panel(user)
             |> put_flash(:info, gettext("Key revoked. A new one was issued: copy it now."))}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, gettext("Could not revoke the key."))}
        end
    end
  end

  # Borrar = soft-hide: the row leaves every listing and stops authenticating,
  # but it is not deleted (its historical consumption stays attributed).
  def handle_event("hide_key", %{"id" => member_id}, socket) do
    user = socket.assigns[:current_user]

    case find_membership(socket, member_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Not authorized."))}

      %{api_key: nil} ->
        {:noreply, put_flash(socket, :error, gettext("This membership has no key."))}

      member ->
        case Accounts.hide_api_key(member.api_key) do
          {:ok, hidden} ->
            audit(socket, "api_key.hide", "api_key", hidden.id, %{
              "label" => hidden.label,
              "user_id" => user.id
            })

            {:noreply,
             socket
             |> reload_personal_data(user)
             |> reload_open_keys_panel(user)
             |> put_flash(:info, gettext("Key deleted."))}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, gettext("Could not delete the key."))}
        end
    end
  end

  # First key of a membership that has none (or whose key was hidden): issues a
  # fresh row instead of reviving the old one.
  def handle_event("generate_key", %{"id" => member_id}, socket) do
    user = socket.assigns[:current_user]

    case find_membership(socket, member_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Not authorized."))}

      member ->
        {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

        attrs = %{
          "subject_type" => "member",
          "user_id" => user.id,
          "group_member_id" => member.id,
          "key_hash" => key_hash,
          "key_prefix" => key_prefix,
          "status" => "active"
        }

        case Accounts.create_api_key(attrs) do
          {:ok, api_key} ->
            audit(socket, "api_key.create", "api_key", api_key.id, %{
              "label" => api_key.label,
              "user_id" => user.id
            })

            {:noreply,
             socket
             |> assign(:new_token, token)
             |> assign(:new_token_group, member.group.name)
             |> reload_personal_data(user)
             |> reload_open_keys_panel(user)
             |> put_flash(:info, gettext("Key created. Copy it now: it is not shown again."))}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, gettext("Could not create the key."))}
        end
    end
  end

  def handle_event("dismiss_token", _params, socket) do
    {:noreply, assign(socket, :new_token, nil)}
  end

  ## Events — my API keys (N keys with the logged-in user's label) -----------

  # La gestión es SIEMPRE del usuario logueado: el `current_user` del socket fija
  # el dueño, nunca un id que venga del cliente. El panel compartido
  # (`KeysPanel`) vive detrás del botón «My keys» del header: la tarjeta compacta
  # que antes listaba las claves en la página se retiró.
  @impl true
  def handle_event("manage_keys", _params, socket) do
    user = socket.assigns[:current_user]

    {:noreply,
     socket
     |> assign(:keys_modal_open, true)
     |> assign(:new_key_token, nil)
     |> load_user_keys(user.id)}
  end

  # Closing the panel does NOT unload the keys: the next open refetches them
  # anyway (`manage_keys`), and keeping the assign lets the pubsub reloads keep
  # the panel fresh while it stays open.
  def handle_event("cancel_manage_keys", _params, socket) do
    {:noreply,
     socket
     |> assign(:keys_modal_open, false)
     |> assign(:new_key_token, nil)}
  end

  def handle_event("create_key", %{"key" => key_params}, socket) do
    user = socket.assigns[:current_user]
    {token, key_hash, key_prefix} = Accounts.generate_api_key_material()

    attrs = %{
      "subject_type" => "member",
      "user_id" => user.id,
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
          "user_id" => user.id
        })

        {:noreply,
         socket
         |> assign(:new_key_token, token)
         |> put_flash(:info, gettext("Key created. Copy it now: it is not shown again."))
         |> load_user_keys(user.id)
         |> reload_personal_data(user)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Could not create the key."))}
    end
  end

  # Revoke = issue a new one and void the previous one — the same lifecycle the
  # group card and the service panel use. The previous row keeps its hash for
  # `request_logs` attribution; the token of the replacement is shown once in
  # the card and in the panel's `new_token` slot.
  def handle_event("revoke_user_key", %{"key-id" => api_key_id}, socket) do
    user = socket.assigns[:current_user]

    # The id arrives from the client: cast it first (a non-UUID used to raise
    # Ecto.Query.CastError and kill the LiveView) and check ownership before
    # touching the row.
    with {:ok, api_key_id} <- Ecto.UUID.cast(api_key_id),
         %{} = api_key <- Accounts.get_api_key(api_key_id),
         true <- api_key.user_id == user.id and is_nil(api_key.hidden_at),
         {:ok, _replacement, token} <- Accounts.revoke_and_replace_api_key(api_key) do
      audit(socket, "api_key.revoke", "api_key", api_key.id, %{
        "label" => api_key.label,
        "user_id" => user.id
      })

      {:noreply,
       socket
       |> assign(:new_key_token, token)
       |> put_flash(:info, gettext("Key revoked. A new one was issued: copy it now."))
       |> load_user_keys(user.id)
       |> reload_personal_data(user)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  # Borrar = soft-hide. The row disappears from the card and the panel; the
  # historical consumption stays attributed to it.
  def handle_event("hide_user_key", %{"key-id" => api_key_id}, socket) do
    user = socket.assigns[:current_user]

    with {:ok, api_key_id} <- Ecto.UUID.cast(api_key_id),
         %{} = api_key <- Accounts.get_api_key(api_key_id),
         true <- api_key.user_id == user.id and is_nil(api_key.hidden_at),
         {:ok, hidden} <- Accounts.hide_api_key(api_key) do
      audit(socket, "api_key.hide", "api_key", hidden.id, %{
        "label" => hidden.label,
        "user_id" => user.id
      })

      {:noreply,
       socket
       |> put_flash(:info, gettext("Key deleted."))
       |> load_user_keys(user.id)
       |> reload_personal_data(user)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Key not found."))}
    end
  end

  # Inline rename submit. Its pattern is a SUPERSET of the pencil click (the
  # submit payload also carries "key-id"), so this clause comes FIRST — Elixir
  # takes the first matching clause and a broader one above would no-op the
  # save. `rename_api_key/3` owns the ownership check and audits
  # `api_key.rename` with the old/new label, so users and services produce the
  # same entry.
  def handle_event("rename_user_key", %{"key-id" => key_id, "key" => %{"label" => label}}, socket)
      when is_binary(label) do
    user = socket.assigns[:current_user]

    with {:ok, key_id} <- Ecto.UUID.cast(key_id),
         {:ok, _renamed} <-
           Accounts.rename_api_key(%ApiKey{id: key_id}, label,
             user_id: user.id,
             actor: user
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Key renamed."))
       |> assign(:editing_key_id, nil)
       |> load_user_keys(user.id)
       |> reload_personal_data(user)}
    else
      _ -> {:noreply, put_flash(socket, :error, gettext("Could not rename the key."))}
    end
  end

  # Pencil: opens the inline editor for that row.
  def handle_event("rename_user_key", %{"key-id" => key_id}, socket) when is_binary(key_id) do
    {:noreply, assign(socket, :editing_key_id, key_id)}
  end

  def handle_event("rename_user_key", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_rename_key", _params, socket) do
    {:noreply, assign(socket, :editing_key_id, nil)}
  end

  def handle_event("dismiss_new_key_token", _params, socket) do
    {:noreply, assign(socket, :new_key_token, nil)}
  end

  def handle_event("clear_user_sticky_routes", _params, socket) do
    user = socket.assigns[:current_user]
    Accounts.clear_user_sticky_routes(user.id)

    audit(socket, "routing.clear_sticky", "user", user.id, %{"email" => user.email})

    {:noreply,
     socket
     |> put_flash(:info, gettext("Sticky routes cleared. Your next request will be re-routed."))
     |> load_user_keys(user.id)}
  end

  ## Events — the page's own controls ---------------------------------------

  # The chart's metric selector: the bundle is already loaded, so switching the
  # metric is an assign, never a query.
  def handle_event("chart_metric", %{"metric" => metric}, socket) when is_binary(metric) do
    case Map.fetch(@chart_metrics, metric) do
      {:ok, metric} -> {:noreply, assign(socket, :activity_metric, metric)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("chart_metric", _params, socket), do: {:noreply, socket}

  # The other users' ranking re-sorts in memory: one bundle per period, and the
  # toggle only decides the order the already-loaded rows render in.
  def handle_event("sort_top", %{"sort" => sort}, socket) when is_binary(sort) do
    case Map.fetch(@top_sorts, sort) do
      {:ok, sort} -> {:noreply, assign(socket, :top_sort, sort)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("sort_top", _params, socket), do: {:noreply, socket}

  def handle_event("search_accessible_models", params, socket) do
    q = Map.get(params, "q") || Map.get(params, "value") || ""
    {:noreply, assign(socket, :accessible_models_query, q)}
  end

  ## Data loading ---------------------------------------------------------

  defp load_personal_data(socket, user) do
    # The slice is period-independent and cached under a structural TTL
    # (`@personal_data_ttl_ms`): it is read on mount and on a period change, and
    # NEVER on the `metrics:updated` tick, so the cards that do not depend on
    # the bundle stop paying their ~10 queries per viewer per reload.
    data =
      DashboardCache.fetch_or_compute(
        {:dashboard_personal, user.id},
        fn -> build_personal_data(user) end,
        ttl: @personal_data_ttl_ms
      )

    socket
    |> assign(:memberships, data.memberships)
    |> assign(:groups, data.groups)
    |> assign(:accessible_models, Map.get(data, :accessible_models, []))
    # The keys travel with the personal data: one batched read, cached with
    # the rest. The open panel is refreshed by the key events
    # (`reload_open_keys_panel`); closing it does not unload them — the next
    # open refetches them (`manage_keys`).
    |> assign(:keys, Map.get(data, :keys, []))
    |> assign(:has_access, data.has_access)
  end

  # Explicit invalidation: events that mutate the membership or its key
  # (revoke/hide/rename) cannot wait for the TTL to show the change.
  defp reload_personal_data(socket, user) do
    DashboardCache.invalidate({:dashboard_personal, user.id})
    load_personal_data(socket, user)
  end

  # The full panel (sticky routing, the long form of the lifecycle) only
  # refreshes while it is open.
  defp reload_open_keys_panel(socket, user) do
    if socket.assigns[:keys_modal_open] do
      load_user_keys(socket, user.id)
    else
      socket
    end
  end

  defp find_membership(socket, member_id) when is_binary(member_id) do
    Enum.find(socket.assigns[:memberships] || [], &(&1.id == member_id))
  end

  defp find_membership(_socket, _member_id), do: nil

  # El resumen del sujeto (límite efectivo + top-ups) se resuelve en lote:
  # una pasada para todas las membresías, desde el agregado compartido
  # (`user_credit_aggregates/0`, 5s de TTL) en vez de re-agregar por usuario.
  defp build_personal_data(user) do
    memberships = Accounts.list_group_members_for_user(user.id)
    summaries = Tokengate.Credits.summaries(memberships, cached: true)
    # Revoking inserts a NEW row for the same membership. The compact keys card
    # lists the user's visible keys (keys belong to the user, not to the
    # profile), so they are resolved from ONE batched read.
    keys = Accounts.list_api_keys_for_user(user.id)

    groups =
      Enum.map(memberships, fn membership ->
        summary = Map.get(summaries, membership.id)

        %{
          membership: membership,
          group: membership.group,
          monthly_limit: summary && summary.limit_usd,
          monthly_spend: (summary && summary.spend_usd) || Decimal.new(0),
          credit: summary
        }
      end)

    %{
      memberships: memberships,
      groups: groups,
      accessible_models: build_accessible_models(memberships, groups),
      keys: keys,
      has_access: user.global_role == "admin" or groups != []
    }
  end

  @model_type_order ~w(llm decision embedding stt tts image rerank)

  defp build_accessible_models([], _groups), do: []

  defp build_accessible_models(memberships, groups) do
    models_by_member = Providers.list_accessible_models_for_members(memberships)
    labs_by_key = Map.new(Providers.list_labs(), &{&1.key, &1})
    group_name_by_member = Map.new(groups, &{&1.membership.id, &1.group.name})
    base_url = TokengateWeb.Endpoint.url()

    memberships
    |> Enum.flat_map(fn membership ->
      profile_name = Map.get(group_name_by_member, membership.id)

      models_by_member
      |> Map.get(membership.id, [])
      |> Enum.map(&{&1, profile_name})
    end)
    |> Enum.group_by(fn {model, _profile} -> model.id end)
    |> Enum.map(fn {_id, entries} ->
      {model, _} = hd(entries)
      profiles = entries |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      path = ModelPicker.type_endpoint_path(model.model_type)

      %{
        model: model,
        mark: Model.mark(model, labs_by_key),
        endpoint_path: path,
        api_url: if(path, do: base_url <> path, else: nil),
        profiles: profiles
      }
    end)
    |> Enum.sort_by(fn %{model: m} ->
      type_idx =
        Enum.find_index(@model_type_order, &(&1 == m.model_type)) || length(@model_type_order)

      {not m.pinned, type_idx, String.downcase(m.name || "")}
    end)
  end

  # Keys visibles del usuario logueado + consumo por key (una sola query por
  # lote) para el panel completo. La tarjeta de la página no paga este costo en
  # cada render: su columna de gasto sale del bundle del período. La ventana del
  # panel es toda la retenida: `request_logs` no conserva más.
  defp load_user_keys(socket, user_id) do
    keys = Accounts.list_api_keys_for_user(user_id)
    spend = cached_spend_by_api_key(keys)

    socket
    |> assign(:keys, keys)
    |> assign(:keys_spend, spend)
  end

  # 60s cache keyed by the sorted key ids (they change on create/revoke/hide, so
  # a mutation never reads the previous spend) and the retention window rounded
  # to the minute so repeated opens/events hit the cache instead of re-scanning
  # `request_logs`.
  defp cached_spend_by_api_key([]), do: %{}

  defp cached_spend_by_api_key(keys) do
    ids = keys |> Enum.map(& &1.id) |> Enum.sort()
    # `Logs.retention_cutoff/0` is midnight UTC (day edge): stable for the day.
    from = Logs.retention_cutoff()
    cache_key = {:spend_by_api_key, ids, DateTime.to_unix(from)}

    DashboardCache.fetch_or_compute(
      cache_key,
      fn -> Accounts.spend_by_api_key(ids, from) end,
      ttl: 60_000
    )
  end

  # Loads the activity bundle of the subject for the period on screen.
  #
  # Fast path: a DashboardCache hit applies the bundle synchronously — zero
  # Postgres queries.
  #
  # Slow path: a miss dispatches the Postgres work to `start_async/3` so the
  # render (first paint included) is never blocked; the bundle lands via
  # `handle_async/3` while `loading: true` keeps the skeleton (first load) or
  # the previous bundle (period switch) on screen. The task closure captures
  # only plain values (period, timezone, user id) — never the socket.
  #
  # On the dead render there is no LiveView process to receive the result, so
  # the task is only started once connected; `handle_params/3` runs again on
  # the connected mount and starts it then.
  defp load_activity_async(socket) do
    user = socket.assigns[:current_user]
    period = socket.assigns[:period] || Periods.default_period()
    timezone = socket.assigns[:timezone] || "Etc/UTC"
    cache_key = bundle_cache_key(user.id, period, timezone)

    case DashboardCache.fetch(cache_key) do
      {:ok, bundle} ->
        apply_activity_bundle(socket, bundle)

      :miss ->
        if connected?(socket) do
          socket
          |> assign(:loading, true)
          |> start_async(:personal_bundle, fn ->
            bundle =
              DashboardCache.fetch_or_compute(cache_key, fn ->
                compute_activity_bundle(user.id, period, timezone)
              end)

            {period, bundle}
          end)
        else
          socket
        end
    end
  end

  # Bundle cache key: the SUBJECT plus the WINDOW — never the socket. Every
  # socket of the same subject shares one entry per TTL window, and carrying
  # the subject in the key keeps one user's bundle from ever being served to
  # another.
  defp bundle_cache_key(user_id, period, timezone) do
    DashboardCache.build_key({:personal_activity, user_id}, period, timezone)
  end

  # Computes the subject's bundle. This is the expensive path — called only on
  # a cache miss, inside the async task. Runs on plain values (no socket) so it
  # is safe to execute in another process.
  defp compute_activity_bundle(user_id, period, timezone) do
    %{from: from, to: to} = Periods.period_bounds(period, timezone)

    Activity.for_subject({:user, user_id}, from: from, to: to)
  end

  # Applies the cached (or freshly computed) bundle to the socket. This is the
  # cheap path — no Postgres queries, just assigns. Also records which period
  # is now on screen: the template shows the full-screen skeleton only on the
  # very first load (`displayed_period == nil`); later period switches and
  # background reloads keep the old data visible while the new bundle arrives.
  defp apply_activity_bundle(socket, bundle) do
    socket
    |> assign(:activity, bundle)
    |> assign(:displayed_period, socket.assigns[:period])
    |> assign(:loading, false)
  end

  ## Template helpers (rendered in the .heex template) -----------------
  #
  # Every formatter below DELEGATES to the shared helpers: the dashboard, the
  # `/stats` hub and the drilled-down details must render the same number the
  # same way, so a copy that drifts is a bug in three pages at once.

  @doc "Adaptive-precision decimals — `TokengateWeb.StatsHelpers.format_decimal/1`."
  def format_decimal(value), do: Stats.format_decimal(value)

  @doc "Thousands-separated counters — `TokengateWeb.StatsHelpers.format_number/1`."
  def format_number(n), do: Stats.format_number(n)

  @doc "Compact notation for big counters: 32.7K, 1.2M, 3.4B."
  def format_compact(n), do: Stats.format_compact(n)

  @doc """
  The window of the bundle as `from → to`, in the user's timezone. The band and
  the chart both label themselves with it, so two blocks of the same period can
  never disagree about which days they cover.
  """
  def window_label(%{window: %{from: from, to: to}}, timezone)
      when not is_nil(from) and not is_nil(to) do
    "#{format_window_day(from, timezone)} → #{format_window_day(to, timezone)}"
  end

  def window_label(_bundle, _timezone), do: nil

  @doc """
  The step the subject's series was cut in (`:hour` up to a week, `:day`
  beyond it), read off the bundle itself: the page never guesses.
  """
  def series_interval(%{series: [%{interval: interval} | _rest]}), do: interval
  def series_interval(_bundle), do: :hour

  @doc "The period's left edge, for the chart's range label."
  def range_label(%{window: %{from: from}}) when not is_nil(from),
    do: Calendar.strftime(from, "%b %d, %H:%M")

  def range_label(_bundle), do: nil

  @doc "The period's right edge, for the chart's end label."
  def end_label(%{window: %{to: to}}, :hour) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d, %H:%M")

  def end_label(%{window: %{to: to}}, _interval) when not is_nil(to),
    do: Calendar.strftime(to, "%b %d")

  def end_label(_bundle, _interval), do: nil

  defp format_window_day(%DateTime{} = dt, timezone) do
    case DateTime.shift_zone(dt, timezone) do
      {:ok, local} -> Calendar.strftime(local, "%b %d, %H:%M")
      _other -> Calendar.strftime(dt, "%b %d, %H:%M")
    end
  end

  defp format_window_day(%NaiveDateTime{} = dt, _timezone),
    do: Calendar.strftime(dt, "%b %d, %H:%M")

  ## Credit helpers --------------------------------------------------------

  @doc "¿Hay límite mensual definido para el sujeto? (nil = sin límite)."
  def credit_visible?(%{limit_usd: limit}), do: not is_nil(limit)
  def credit_visible?(_), do: false

  @doc "Earliest expiration DateTime among active top-ups with positive remaining balance, or nil."
  def next_topup_expiry(%{topups: topups}) when is_list(topups) do
    topups
    |> Enum.filter(fn row ->
      Decimal.compare(row.remaining_usd, 0) == :gt and not is_nil(row.topup.expires_at)
    end)
    |> Enum.map(& &1.topup.expires_at)
    |> Enum.min(DateTime, fn -> nil end)
  end

  def next_topup_expiry(_), do: nil

  ## Componentes — marca del modelo ---------------------------------------

  # La marca del modelo: logo del lab cuando lo tiene, si no un hero icon.
  # Delega en el chip compartido (CoreComponents.logo_chip) — mismo criterio
  # que catálogo, stats y labs. Un modelo sin marca conocida (o fuera del
  # catálogo) cae al icono genérico.
  attr :mark, :any, default: nil
  attr :id, :string, required: true

  defp model_mark(assigns) do
    mark = assigns.mark || {:icon, Model.default_icon()}

    assigns =
      assign(assigns,
        logo_url: if(elem(mark, 0) == :logo, do: elem(mark, 1)),
        icon: if(elem(mark, 0) == :icon, do: elem(mark, 1), else: Model.default_icon())
      )

    ~H"""
    <.logo_chip id={@id} logo_url={@logo_url} icon={@icon} size="md" />
    """
  end

  defp filter_accessible_models(models, query) do
    needle = query |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      models
    else
      Enum.filter(models, fn %{model: m, api_url: url} ->
        String.contains?(String.downcase(m.name || ""), needle) or
          String.contains?(String.downcase(m.model_type || ""), needle) or
          String.contains?(String.downcase(m.lab_key || ""), needle) or
          String.contains?(String.downcase(url || ""), needle)
      end)
    end
  end

  defp format_market_price(nil), do: "—"

  defp format_market_price(%Decimal{} = d) do
    "$" <> (d |> Decimal.round(6) |> Decimal.normalize() |> Decimal.to_string(:normal))
  end
end
