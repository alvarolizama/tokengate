defmodule TokengateWeb.StatsTotalTokensTest do
  @moduledoc """
  The «Tokens total» column of the /stats lists: input + output + cache
  writes over the selected period, with the header total, the sort and the
  CSV column.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Providers}

  # One request whose counters make the formula unambiguous: cache reads sit
  # inside the input and must not be added again, cache writes are extra.
  @prompt 1_001
  @completion 502
  @cache_read 303
  @cache_write 404
  @total @prompt + @completion + @cache_write

  defp unique, do: System.unique_integer([:positive])

  defp register_admin do
    u = unique()
    password = "password-secret-#{u}1"

    {:ok, user} =
      Accounts.register_user(%{
        email: "stats-total-#{u}@example.com",
        name: "Stats Total #{u}",
        password: password,
        global_role: "admin"
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    %{user: user, password: password}
  end

  defp login(conn, user, password) do
    conn
    |> post(~p"/login", %{email: user.email, password: password})
    |> recycle()
  end

  defp wait_stats_loaded(view, attempts \\ 200)

  defp wait_stats_loaded(view, attempts) when attempts > 0 do
    state = :sys.get_state(view.pid)

    case get_in(state, [Access.key(:socket), Access.key(:assigns), Access.key(:stats_loading)]) do
      false ->
        view

      _other ->
        Process.sleep(10)
        wait_stats_loaded(view, attempts - 1)
    end
  end

  defp wait_stats_loaded(_view, 0), do: raise("stats async data never loaded")

  # Group + owner + member + provider + model: the base of every /stats list.
  defp fixture do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "Total Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "stats-total-owner-#{u}@example.com",
        name: "Total Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Total Prov #{u}", base_url: "http://localhost:1"})

    {:ok, model} =
      Providers.create_model(%{name: "total-model-#{u}", context_window: 128_000})

    %{group: group, owner: owner, member: member, provider: provider, model: model}
  end

  defp add_member(%{group: group}, n) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "stats-total-member-#{u}@example.com",
        name: "Total Member #{u} #{n}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: user.id, group_id: group.id})
    %{user: user, member: member}
  end

  defp log(member, base, opts) do
    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: base.provider.id,
        model_id: base.model.id,
        model_requested: base.model.name,
        model_responded: base.model.name,
        agent_type: "api",
        status_code: 200,
        prompt_tokens: Keyword.get(opts, :prompt, @prompt),
        completion_tokens: Keyword.get(opts, :completion, @completion),
        cache_read_tokens: Keyword.get(opts, :cache_read, @cache_read),
        cache_creation_tokens: Keyword.get(opts, :cache_write, @cache_write),
        provider_cost_usd: Keyword.fetch!(opts, :cost),
        latency_ms: 42,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  defp open_list(conn, path) do
    {:ok, view, _html} = live(conn, path)
    wait_stats_loaded(view)
  end

  # A request served to a service instead of a group member.
  defp log_service(service, base) do
    {:ok, _log} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: base.provider.id,
        model_id: base.model.id,
        model_requested: base.model.name,
        status_code: 200,
        prompt_tokens: @prompt,
        completion_tokens: @completion,
        cache_read_tokens: @cache_read,
        cache_creation_tokens: @cache_write,
        provider_cost_usd: "0.010",
        latency_ms: 42,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  defp formatted(total), do: TokengateWeb.StatsHelpers.format_number(total)

  ## The column on every list -----------------------------------------------

  test "las seis listas traen la columna de tokens totales", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    log(base.member, base, cost: "0.010")

    # The services table only renders once a service has traffic in the period.
    {:ok, service} = Accounts.create_service(%{name: "total-svc-#{unique()}"})
    log_service(service, base)

    conn = login(conn, admin, password)

    for {path, table_id} <- [
          {~p"/stats/providers?period=today", "provider-table"},
          {~p"/stats/models?period=today", "model-table"},
          {~p"/stats/agents?period=today", "agents-table"},
          {~p"/stats/users?period=today", "user-table"},
          {~p"/stats/services?period=today", "service-table"},
          {~p"/stats/profiles?period=today", "group-table"}
        ] do
      view = open_list(conn, path)

      # The table id lives on the tbody; a sortable header is its sort button.
      assert has_element?(
               view,
               "button[phx-value-table='#{table_id}'][phx-value-field='total_tokens']"
             ),
             "#{table_id} does not carry the total column"
    end
  end

  test "la fila suma entrada, salida y escrituras de caché sin repetir las lecturas",
       %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    log(base.member, base, cost: "0.010")
    log(base.member, base, cost: "0.010")

    two_requests = 2 * @total
    conn = login(conn, admin, password)

    view = open_list(conn, ~p"/stats/users?period=today")
    row = render(element(view, "#bd-user-#{base.owner.id}"))
    assert row =~ formatted(two_requests)

    # The header total is the sum of the rows.
    assert render(view) =~
             ~r/Tokens total<\/span>\s*<span class="ml-1">#{formatted(two_requests)}<\/span>/
  end

  test "la lista de proveedores muestra entrada, salida, caché y total", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    log(base.member, base, cost: "0.010")

    conn = login(conn, admin, password)
    view = open_list(conn, ~p"/stats/providers?period=today")
    row = render(element(view, "#provider-ranking-row-#{base.provider.id}"))

    assert row =~ formatted(@prompt)
    assert row =~ formatted(@completion)
    assert row =~ TokengateWeb.StatsHelpers.cache_hit_pct(@prompt, @cache_read)
    assert row =~ formatted(@total)
  end

  ## The sort ------------------------------------------------------------------

  test "la tabla se ordena por tokens totales", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    other = add_member(base, 2)

    # The expensive request carries FEW tokens, the cheap one MANY: the money
    # order and the token order disagree, so the sort is proven for real.
    log(base.member, base, cost: "0.900")

    log(other.member, base,
      prompt: 5_000,
      completion: 100,
      cache_read: 0,
      cache_write: 0,
      cost: "0.100"
    )

    conn = login(conn, admin, password)
    view = open_list(conn, ~p"/stats/users?period=today")

    assert user_order(view) == [base.owner.id, other.user.id]

    render_click(view, "sort", %{"field" => "total_tokens", "table" => "user-table"})

    assert user_order(view) == [other.user.id, base.owner.id]
  end

  defp user_order(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#user-table tr[id]")
    |> Enum.map(fn row ->
      [id] = LazyHTML.attribute(row, "id")
      String.replace_prefix(id, "bd-user-", "")
    end)
    |> Enum.map(&Ecto.UUID.cast!/1)
  end

  ## The CSV -------------------------------------------------------------------

  test "el CSV lleva el total en la última columna con el mismo valor", %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    other = add_member(base, 2)
    log(base.member, base, cost: "0.900")

    log(other.member, base,
      prompt: 5_000,
      completion: 100,
      cache_read: 0,
      cache_write: 0,
      cost: "0.100"
    )

    conn = login(conn, admin, password)

    [header | rows] =
      conn
      |> get(~p"/stats/export?type=users&period=today")
      |> Map.fetch!(:resp_body)
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.reject(&(&1 == ""))

    assert List.last(String.split(header, ",")) == "tokens_total"

    row_for = fn email -> Enum.find(rows, &String.contains?(&1, email)) end
    assert row_for.(base.owner.email) |> String.split(",") |> List.last() == "#{@total}"
    assert row_for.(other.user.email) |> String.split(",") |> List.last() == "5100"
  end

  test "el CSV de proveedores añade los tokens al final sin mover sus columnas",
       %{conn: conn} do
    %{user: admin, password: password} = register_admin()
    base = fixture()
    log(base.member, base, cost: "0.010")

    conn = login(conn, admin, password)

    [header | [row | _]] =
      conn
      |> get(~p"/stats/export?type=providers&period=today")
      |> Map.fetch!(:resp_body)
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing(&1, "\r"))
      |> Enum.reject(&(&1 == ""))

    header_cols = String.split(header, ",")
    row_cols = String.split(row, ",")

    assert Enum.take(header_cols, 8) ==
             ~w(proveedor tier score requests fallos latencia_ms p95_ms ttft_ms)

    assert Enum.drop(header_cols, 8) == ~w(tokens_in tokens_out tokens_cache_read tokens_total)

    assert Enum.drop(row_cols, 8) == [
             "#{@prompt}",
             "#{@completion}",
             "#{@cache_read}",
             "#{@total}"
           ]
  end
end
