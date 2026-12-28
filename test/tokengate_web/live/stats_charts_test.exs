defmodule TokengateWeb.StatsChartsTest do
  use TokengateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  alias Tokengate.{Accounts, Logs, Providers}

  defp register(role) do
    u = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.register_user(%{
        email: "chart-#{u}@example.com",
        name: "Chart #{u}",
        password: "password-secret-#{u}1",
        global_role: role
      })

    %{user: user, password: "password-secret-#{u}1"}
  end

  defp login(conn, user, password) do
    conn |> post(~p"/login", %{email: user.email, password: password}) |> recycle()
  end

  defp group_with_log(opts) do
    u = System.unique_integer([:positive])
    {:ok, group} = Accounts.create_group(%{name: "Chart Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "chart-owner-#{u}@example.com",
        name: "Owner #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, ma} = Providers.create_model(%{name: "model-#{u}", context_window: 128_000})

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        provider_id: provider.id,
        model_id: ma.id,
        model_requested: "model-#{u}",
        model_responded: "model-#{u}",
        agent_type: "api",
        status_code: 200,
        prompt_tokens: Map.get(opts, :prompt_tokens, 100),
        completion_tokens: Map.get(opts, :completion_tokens, 50),
        provider_cost_usd: Map.fetch!(opts, :cost),
        latency_ms: 42,
        streaming: false,
        inserted_at: Map.fetch!(opts, :inserted_at)
      })

    :ok
  end

  # Fixture built once, then N logs inserted against it. `group_with_log/1`
  # re-registers a user each call (bcrypt), which is far too slow to call
  # hundreds of times for a busy-peak scenario.
  defp log_fixture do
    u = System.unique_integer([:positive])
    {:ok, group} = Accounts.create_group(%{name: "Bulk Group #{u}"})

    {:ok, owner} =
      Accounts.register_user(%{
        email: "bulk-owner-#{u}@example.com",
        name: "Bulk #{u}",
        password: "password-secret-#{u}1"
      })

    {:ok, member} = Accounts.create_group_member(%{user_id: owner.id, group_id: group.id})

    {:ok, provider} =
      Providers.create_provider(%{name: "BulkProv #{u}", base_url: "http://localhost:1"})

    {:ok, ma} = Providers.create_model(%{name: "bulk-#{u}", context_window: 128_000})

    fn inserted_at ->
      {:ok, _} =
        Logs.log_request(%{
          group_member_id: member.id,
          provider_id: provider.id,
          model_id: ma.id,
          model_requested: "bulk-#{u}",
          model_responded: "bulk-#{u}",
          agent_type: "api",
          status_code: 200,
          prompt_tokens: 100,
          completion_tokens: 50,
          provider_cost_usd: Decimal.new("0.001"),
          latency_ms: 42,
          streaming: false,
          inserted_at: inserted_at
        })

      :ok
    end
  end

  # Bar heights as rendered in the single chart, in DOM order.
  defp chart_bars(view) do
    view |> element("#live-chart-bars") |> render()
  end

  defp bar_count(html), do: length(Regex.scan(~r/id="live-chart-bar-\d+"/, html))

  # Heights of the stacked segments (one per subject with traffic), as floats.
  defp segment_heights(html) do
    ~r/height:\s*([\d.]+)%/
    |> Regex.scan(html)
    |> Enum.map(fn [_, height] -> String.to_float(height) end)
  end

  # A served request of a service: the other subject the chart stacks.
  defp service_log(opts) do
    u = System.unique_integer([:positive])
    {:ok, service} = Accounts.create_service(%{name: "Chart Svc #{u}"})

    {:ok, provider} =
      Providers.create_provider(%{name: "Chart SvcProv #{u}", base_url: "http://localhost:1"})

    {:ok, model} = Providers.create_model(%{name: "chart-svc-#{u}", context_window: 128_000})

    {:ok, _log} =
      Logs.log_request(%{
        subject_type: "service",
        service_id: service.id,
        provider_id: provider.id,
        model_id: model.id,
        model_requested: model.name,
        model_responded: model.name,
        agent_type: "api",
        status_code: 200,
        prompt_tokens: 100,
        completion_tokens: 50,
        provider_cost_usd: Decimal.new("0.001"),
        latency_ms: 42,
        streaming: false,
        inserted_at: Map.fetch!(opts, :inserted_at)
      })

    :ok
  end

  describe "gráfica única de la última hora" do
    test "dibuja una barra por minuto con altura proporcional al tráfico", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      # 4 requests en un minuto, 1 en otro → la barra del pico al 100%.
      for _ <- 1..4 do
        group_with_log(%{
          cost: Decimal.new("0.001"),
          inserted_at: DateTime.add(now, -10, :second)
        })
      end

      group_with_log(%{cost: Decimal.new("0.001"), inserted_at: DateTime.add(now, -70, :second)})

      {:ok, view, _html} = live(conn, ~p"/stats")
      # The live band now arrives through `start_async`; wait for it before
      # reading the chart.
      _ = render_async(view, 2_000)

      html = chart_bars(view)

      # Una barra por minuto de la ventana, y exactamente dos pobladas: la del
      # pico al 100% y la del minuto suelto al 25%.
      assert bar_count(html) == 60
      assert Enum.sort(segment_heights(html), :desc) == [100.0, 25.0]

      # Con datos, el pie de "sin tráfico" desaparece.
      refute has_element?(view, "#live-chart-empty")
    end

    test "un minuto con tráfico nunca se dibuja a 0% (barra invisible)", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      insert = log_fixture()

      # Pico alto: 500 requests en un minuto. Un minuto con 1 request da
      # 0.2% crudo → redondeaba a 0% y la barra desaparecía, justo el caso
      # que el gráfico debería mostrar. Se insertan en lote: bcrypt por
      # request hacía el test inservible.
      for _ <- 1..500, do: insert.(DateTime.add(now, -10, :second))
      insert.(DateTime.add(now, -70, :second))

      {:ok, view, _html} = live(conn, ~p"/stats")
      # The live band now arrives through `start_async`; wait for it before
      # reading the chart.
      _ = render_async(view, 2_000)

      heights = view |> chart_bars() |> segment_heights()
      populated = Enum.reject(heights, &(&1 == 0.0))

      # Pico al 100% y el minuto de 1 request con altura visible (no 0).
      assert 100.0 in populated
      assert length(populated) == 2
      assert Enum.min(populated) >= 2.0
    end

    test "la barra del minuto vacío sí queda en 0% (relleno de la ventana)", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      now = DateTime.utc_now() |> DateTime.truncate(:second)

      group_with_log(%{cost: Decimal.new("0.001"), inserted_at: DateTime.add(now, -10, :second)})

      {:ok, view, _html} = live(conn, ~p"/stats")
      # The live band now arrives through `start_async`; wait for it before
      # reading the chart.
      _ = render_async(view, 2_000)

      html = chart_bars(view)

      # 59 buckets vacíos intactos (sin segmento, sólo su ranura) y el poblado
      # al 100.
      assert bar_count(html) == 60
      assert segment_heights(html) == [100.0]
    end

    test "apila usuarios y servicios dentro de la misma barra", %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      # El minuto anterior completo, así las dos filas caen siempre en la misma
      # cubeta (índice 58: la serie termina en el minuto en curso).
      minute =
        DateTime.utc_now()
        |> DateTime.truncate(:second)
        |> Map.put(:second, 0)
        |> DateTime.add(-60, :second)

      group_with_log(%{cost: Decimal.new("0.001"), inserted_at: minute})
      service_log(%{inserted_at: DateTime.add(minute, 5, :second)})

      {:ok, view, _html} = live(conn, ~p"/stats")
      # The live band now arrives through `start_async`; wait for it before
      # reading the chart.
      _ = render_async(view, 2_000)

      # Un usuario y un servicio en el mismo minuto: la barra se parte 50/50.
      assert has_element?(view, "#live-chart-bar-58-users[style*='height: 50.0%']")
      assert has_element?(view, "#live-chart-bar-58-services[style*='height: 50.0%']")

      # La leyenda declara el reparto.
      assert has_element?(view, "#live-chart-legend", "Users")
      assert has_element?(view, "#live-chart-legend", "Services")
    end
  end

  describe "DayHourChart eje Y sin encime" do
    test "añade separación vertical y ancho de eje para que los ticks no pisen subtítulo ni horas",
         %{conn: conn} do
      %{user: admin, password: password} = register("admin")
      conn = login(conn, admin, password)

      now = DateTime.utc_now() |> DateTime.truncate(:second)
      group_with_log(%{cost: Decimal.new("0.01"), inserted_at: DateTime.add(now, -10, :second)})

      {:ok, view, _html} = live(conn, ~p"/stats")
      # The live band now arrives through `start_async`; wait for it before
      # reading the chart.
      _ = render_async(view, 2_000)

      assert has_element?(view, "#live-day-hour-chart .mt-3.mb-1 .w-12")
      assert has_element?(view, "#live-day-hour-chart-hours.mt-2.ml-14")
    end
  end
end
