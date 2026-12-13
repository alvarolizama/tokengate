defmodule TokengateWeb.StatsSortsSearchTest do
  @moduledoc """
  Comportamiento compartido de las listas de /stats: el orden por tabla
  (una entrada por `<.table>`, acarreada en la URL) y el texto del
  buscador (`?q=`, que sobrevive el cambio de período). El fixture es
  pequeño pero con costes distinguibles para ordenar de verdad.
  """

  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Providers}

  defp unique, do: System.unique_integer([:positive])

  defp register(role) do
    u = unique()

    {:ok, user} =
      Accounts.register_user(%{
        email: "stats-sort-#{u}@example.com",
        name: "Stats Sort #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    {:ok, user} = Accounts.update_user_locale(user, "es")
    %{user: user, password: "password-secret-#{u}1"}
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

  defp log_serving(member, provider, model, opts) do
    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: model.id,
        model_provider_id: opts[:model_provider_id],
        model_requested: model.name,
        model_responded: opts[:model_responded] || model.name,
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 10,
        completion_tokens: 5,
        provider_cost_usd: opts[:cost],
        latency_ms: 42,
        streaming: false,
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    :ok
  end

  # Grupo + dueño + miembro + proveedor: la base de cualquier listado del
  # hub (las filas del Resumen nacen de logs de miembro).
  defp fixture do
    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "Sort Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "stats-sort-owner-#{u}@example.com",
        name: "Sort Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Sort Prov #{u}", base_url: "http://localhost:1"})

    %{group: group, owner: owner, member: member, provider: provider}
  end

  # Un segundo despliegue (proveedor + oferta + ruta) sirviendo el MISMO
  # modelo: la tabla del detalle de modelo agrupa por despliegue, así que
  # esta es la segunda fila de #model-providers.
  defp extra_deployment(%{member: member, model: model}, cost, n) do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Sort Prov B #{u}", base_url: "http://localhost:1"})

    {:ok, api_key} =
      Providers.create_api_key(%{
        provider_id: provider.id,
        api_key_encrypted: "sk-#{u}",
        status: "active"
      })

    {:ok, offer} =
      Providers.create_provider_model(
        %{
          provider_id: provider.id,
          upstream_model: "sort-upstream-#{u}",
          pricing_unit: "per_1m_tokens",
          use_default_api_key: false
        },
        [api_key.id]
      )

    {:ok, route} =
      Providers.create_route(%{
        model_id: model.id,
        provider_model_id: offer.id,
        priority: 1,
        enabled: true
      })

    Enum.each(1..n//1, fn _ ->
      log_serving(
        member,
        provider,
        model,
        cost: cost,
        model_responded: offer.upstream_model,
        model_provider_id: route.id
      )
    end)

    route
  end

  # Un miembro extra de otro grupo que también consumió el modelo: llena
  # la tabla de miembros del detalle con una segunda fila.
  defp extra_member_with_log(%{provider: provider, model: model}, cost) do
    u = unique()

    {:ok, group} = Accounts.create_group(%{name: "Sort Member Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "stats-sort-member-#{u}@example.com",
        name: "Sort Member #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})
    log_serving(member, provider, model, cost: cost)

    member
  end

  # Ids de fila de una tabla, en el orden en que el HTML los pinta.
  defp row_ids(view, table_selector, id_regex) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{table_selector} tr[id]")
    |> Enum.flat_map(fn row ->
      case LazyHTML.attribute(row, "id") |> List.wrap() do
        [id] ->
          case Regex.run(id_regex, id) do
            [_full, captured] -> [captured]
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  defp deployment_ids(view), do: row_ids(view, "#model-providers", ~r/bd-provider-(.+)/)
  defp model_member_ids(view), do: row_ids(view, "#model-members", ~r/bd-model-member-(.+)/)

  ## Período por defecto --------------------------------------------------------

  test "las cuatro LiveViews de /stats abren la MISMA ventana default", _conn do
    shared = TokengateWeb.StatsHelpers.default_period()

    assert shared == "today"

    # Ya no hay wrapper `default_period/0` por LiveView (murió con el clean-up):
    # las cuatro pantallas leen el default del MISMO módulo — StatsLive y
    # UserStatsLive al montar, Service y Supervised en `@default_period` — así
    # que no queda una copia que pueda desviarse. El default de `Periods` es
    # otro: el fallback de un bookmark fuera del vocabulario.
    assert Tokengate.Periods.default_period() == "week"
  end

  ## Orden por tabla ------------------------------------------------------------

  test "ordenar la tabla de proveedores del detalle no toca el resto de tablas, y el orden viaja en la URL",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    base = fixture()
    model = fixture_models(base)

    # Despliegue A (el del fixture): un request barato. Despliegue B: dos
    # requests caros → el costo desc por defecto lo pone primero.
    log_serving(base.member, base.provider, model, cost: "0.001")
    extra_deployment(%{member: base.member, model: model}, "0.500", 2)

    # Segunda fila en la tabla de miembros del detalle.
    extra_member_with_log(%{provider: base.provider, model: model}, "0.010")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models/#{model.id}?period=today")
    view = wait_stats_loaded(view)

    deployments_desc = deployment_ids(view)
    assert length(deployments_desc) == 2
    members = model_member_ids(view)
    assert length(members) == 2

    # Click en el encabezado Costo de SOLO la tabla de proveedores (el id
    # del componente `<.table>` vive en el tbody, así que el encabezado se
    # apunta por la entrada phx-value-table del payload).
    view
    |> element(
      "button[phx-click='sort'][phx-value-field='cost_usd'][phx-value-table='model-providers']"
    )
    |> render_click()

    # La tabla clickeada se volteó…
    deployments_asc = deployment_ids(view)
    assert deployments_asc == Enum.reverse(deployments_desc)

    # …y los demás desgloses quedan EXACTAMENTE en el mismo orden.
    assert model_member_ids(view) == members

    # La URL lleva la entrada por tabla (compartible, como el período).
    url = assert_patch(view)
    assert url =~ "sort%5Bmodel-providers%5D=cost_usd"
    assert url =~ "asc"
    assert url =~ "period=today"

    # Un tablero nuevo abre el mismo URL y la tabla ya llega con su orden.
    {:ok, shared, _html} = live(conn, url)
    shared = wait_stats_loaded(shared)

    assert deployment_ids(shared) == deployments_asc
    assert model_member_ids(shared) == members

    # Cambiar el período conserva el orden ganado (la entrada viaja en el
    # query del selector).
    view
    |> element("#period-week")
    |> render_click()

    patched = assert_patch(view)
    assert patched =~ "period=week"
    assert patched =~ "sort%5Bmodel-providers%5D=cost_usd"
    assert deployment_ids(view) == deployments_asc
  end

  ## Buscador en la URL ---------------------------------------------------------

  test "el texto del buscador viaja en ?q=, sobrevive el cambio de período y se comparte",
       %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    u = unique()
    {:ok, group} = Accounts.create_group(%{name: "Search Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "search-owner-#{u}@example.com",
        name: "Search Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Search Prov #{u}", base_url: "http://localhost:1"})

    {:ok, model_a} = Providers.create_model(%{name: "search-alpha-#{u}", context_window: 128_000})
    {:ok, model_b} = Providers.create_model(%{name: "search-beta-#{u}", context_window: 128_000})

    log_serving(member, provider, model_a, cost: "0.005")
    log_serving(member, provider, model_b, cost: "0.004")

    conn = login(conn, admin, password)
    {:ok, view, _html} = live(conn, ~p"/stats/models")
    view = wait_stats_loaded(view)

    assert has_element?(view, "#model-ranking-row-#{model_a.id}")
    assert has_element?(view, "#model-ranking-row-#{model_b.id}")

    # Escribir en el buscador sincroniza el texto con la URL (?q=).
    view |> element("#model-list-search-form") |> render_change(%{"value" => model_b.name})

    url = assert_patch(view)
    assert url =~ "q=search-beta-"

    # Sólo queda la fila que coincide…
    refute has_element?(view, "#model-ranking-row-#{model_a.id}")
    assert has_element?(view, "#model-ranking-row-#{model_b.id}")

    # …y cambiar el período conserva el texto del buscador.
    view |> element("#period-week") |> render_click()
    patched = assert_patch(view)

    assert patched =~ "period=week"
    assert patched =~ "q=search-beta-"
    assert has_element?(view, "#model-ranking-row-#{model_b.id}")

    # El tablero se comparte: abrir el URL con ?q= llega ya filtrado (el
    # filtro es socket-side: el patch no vuelve a tocar la base de datos).
    {:ok, shared, _html} = live(conn, ~p"/stats/models?period=week&q=#{model_b.name}")
    shared = wait_stats_loaded(shared)

    assert has_element?(shared, "#model-ranking-row-#{model_b.id}")
    refute has_element?(shared, "#model-ranking-row-#{model_a.id}")
  end

  ## Botón CSV compartido -------------------------------------------------------

  test "el Resumen y el detalle de modelo exponen el botón CSV compartido", %{conn: conn} do
    %{user: admin, password: password} = register("admin")

    base = fixture()
    model = fixture_models(base)
    log_serving(base.member, base.provider, model, cost: "0.005")

    conn = login(conn, admin, password)

    {:ok, overview, _html} = live(conn, ~p"/stats/overview")
    assert has_element?(overview, "#csv-overview")

    {:ok, detail, _html} = live(conn, ~p"/stats/models/#{model.id}")
    wait_stats_loaded(detail)

    assert has_element?(detail, "#csv-model")
  end

  defp fixture_models(%{member: member, provider: provider}) do
    u = unique()
    {:ok, model} = Providers.create_model(%{name: "sort-model-#{u}", context_window: 128_000})

    log_serving(member, provider, model, cost: "0.002")

    model
  end
end
