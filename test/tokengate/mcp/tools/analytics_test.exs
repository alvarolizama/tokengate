defmodule Tokengate.MCP.Tools.AnalyticsTest do
  @moduledoc """
  Contract tests for the analytics MCP family: minimal params answered with
  the expected keys from the real DB (the test env reads `hybrid: false`, so
  raw `request_logs`), period resolution errors as domain errors, and cost
  coverage riding every money-bearing response.
  """

  use Tokengate.DataCase, async: false

  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Periods
  alias Tokengate.Providers

  alias Tokengate.MCP.Tools.Analytics.AgentUsageTool
  alias Tokengate.MCP.Tools.Analytics.BudgetRisk
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.MCP.Tools.Analytics.ComparePeriods
  alias Tokengate.MCP.Tools.Analytics.CostByDimension
  alias Tokengate.MCP.Tools.Analytics.CostCoverageTool
  alias Tokengate.MCP.Tools.Analytics.CostSeries
  alias Tokengate.MCP.Tools.Analytics.Efficiency
  alias Tokengate.MCP.Tools.Analytics.ErrorsTool
  alias Tokengate.MCP.Tools.Analytics.Finops
  alias Tokengate.MCP.Tools.Analytics.Latency
  alias Tokengate.MCP.Tools.Analytics.LoadProfile
  alias Tokengate.MCP.Tools.Analytics.PeriodBundle
  alias Tokengate.MCP.Tools.Analytics.PeriodSummary
  alias Tokengate.MCP.Tools.Analytics.TopSpenders

  # ---------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------

  defp call(module, params) do
    module.execute(params, Frame.new())
    |> reply_payload()
  end

  defp reply_payload({:reply, %Response{} = response, _frame}) do
    [content | _] = response.content
    {:ok, Map.fetch!(content, "text") |> JSON.decode!()}
  end

  defp reply_payload({:error, %Anubis.MCP.Error{} = error, _frame}), do: {:error, error}

  # El `message` del error es el genérico del protocolo; el detalle del
  # dominio viaja en `data` (atom keys en el caller directo).
  defp error_detail(%Anubis.MCP.Error{data: data}) do
    Map.get(data, :message) || Map.get(data, "message")
  end

  defp uniq, do: System.unique_integer([:positive])

  defp iso(dt), do: DateTime.to_iso8601(dt)

  # Usuario suelto (para memberships adicionales de un grupo ya creado).
  defp user_fixture do
    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-#{uniq()}@example.com",
        name: "MCP User",
        password: "ValidPassword123"
      })

    user
  end

  # request_count de una serie compuesta por buckets (hour/day): lo que la
  # INVARIANTE compara contra `cost_coverage.request_count`.
  defp series_request_count(rows) do
    Enum.reduce(rows, 0, fn row, acc -> acc + row["request_count"] end)
  end

  defp member_fixture do
    {:ok, group} = Accounts.create_group(%{name: "mcp-group-#{uniq()}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "mcp-#{uniq()}@example.com",
        name: "MCP User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    {member, group, user}
  end

  defp service_fixture do
    {:ok, service} = Accounts.create_service(%{name: "mcp-svc-#{uniq()}"})
    service
  end

  defp model_fixture do
    {:ok, model} =
      Providers.create_model(%{
        name: "mcp-model-#{uniq()}",
        context_window: 128_000,
        model_type: "llm"
      })

    model
  end

  defp provider_fixture do
    {:ok, provider} =
      Providers.create_provider(%{
        name: "mcp-provider-#{uniq()}",
        base_url: "https://example.com",
        status: "active"
      })

    provider
  end

  @base_attrs %{
    model_requested: "gpt-4",
    status_code: 200,
    prompt_tokens: 100,
    completion_tokens: 50,
    provider_cost_usd: Decimal.new("1.500000"),
    latency_ms: 500,
    agent_type: "api",
    client_agent: "cli/1.0"
  }

  # user_id viaja EN la fila (en producción lo puebla el proxy/WriteWorker):
  # los breakdowns por usuario agrupan la columna durable.
  defp log(member, at, overrides \\ %{}) do
    attrs =
      @base_attrs
      |> Map.merge(Map.new(overrides))
      |> Map.put(:group_member_id, member.id)
      |> Map.put(:user_id, member.user_id)
      |> Map.put(:inserted_at, at)

    {:ok, _} = Logs.log_request(attrs)
  end

  defp service_log(service, at, overrides \\ %{}) do
    attrs =
      @base_attrs
      |> Map.merge(Map.new(overrides))
      |> Map.put(:subject_type, "service")
      |> Map.put(:service_id, service.id)
      |> Map.put(:inserted_at, at)

    {:ok, _} = Logs.log_request(attrs)
  end

  # Ventana custom cerrada de 2 h terminando ahora: explícita para que ningún
  # test dependa de dónde cae la medianoche de la ventana canónica.
  defp custom_window do
    to = DateTime.utc_now() |> DateTime.truncate(:second)
    %{from: DateTime.add(to, -2 * 3600, :second), to: to}
  end

  defp custom_params(overrides \\ %{}) do
    w = custom_window()
    params = %{"period" => "custom", "from" => iso(w.from), "to" => iso(w.to)}
    Map.merge(params, overrides)
  end

  # Un instante dentro del día UTC en curso, siempre que quepa al menos un
  # minuto: para logs que deben caer en la ventana "today".
  defp early_today do
    bounds = Periods.period_bounds("today", "Etc/UTC")

    if DateTime.diff(bounds.to, bounds.from) >= 120 do
      DateTime.add(bounds.from, 90, :second)
    else
      bounds.from
    end
  end

  # ---------------------------------------------------------------------
  # Common: resolución de ventana (errores de dominio, nunca 500s)
  # ---------------------------------------------------------------------

  describe "Common.resolve_window/2" do
    test "unknown period is a domain error" do
      assert {:error, message} = Common.resolve_window(%{"period" => "forever_and_ever"})
      assert message =~ "unknown period"
    end

    test "custom without from is an error" do
      assert {:error, message} = Common.resolve_window(%{"period" => "custom"})
      assert message =~ "requires explicit"
    end

    test "unknown timezone is an error" do
      assert {:error, message} = Common.resolve_window(%{"timezone" => "Mars/Olympus"})
      assert message =~ "timezone"
    end

    test "canonical label resolves through Periods" do
      assert {:ok, window} = Common.resolve_window(%{"period" => "week"})
      assert window.period == "week"
      assert window.from != nil
    end
  end

  # ---------------------------------------------------------------------
  # period_summary
  # ---------------------------------------------------------------------

  describe "PeriodSummary" do
    test "KPIs of the window, the previous window and the cost coverage" do
      {member, _group, _user} = member_fixture()
      params = custom_params()

      from = custom_window().from
      log(member, DateTime.add(from, 60, :second))

      log(member, DateTime.add(from, 120, :second), %{
        status_code: 500,
        provider_cost_usd: Decimal.new("0.250000")
      })

      # Antes de la ventana: cae en la previous.
      log(member, DateTime.add(from, -900, :second))

      assert {:ok, payload} = call(PeriodSummary, params)

      assert payload["summary"]["request_count"] == 2
      assert payload["summary"]["error_count"] == 1
      # Decimales viajan como string (docs/mcp.md §9.3).
      assert is_binary(payload["summary"]["total_cost_usd"])

      assert payload["previous_window"]["from"] != nil
      assert payload["period_resolved"]["period"] == "custom"

      # Dinero sin cobertura no viaja: el tool la trae siempre.
      assert payload["cost_coverage"]["request_count"] == 2
      assert payload["cost_coverage"]["billable_requests"] == 2
    end

    test "unknown period is a domain error, not a crash" do
      assert {:error, error} = call(PeriodSummary, %{"period" => "bogus_window"})
      assert error.reason == :invalid_params
      assert error_detail(error) =~ "unknown period"
    end

    # INVARIANTE: el KPI y su cobertura describen la MISMA población. Antes,
    # `group_id` anunciado no llegaba ni al summary ni a la cobertura.
    test "group_id scopes the summary AND its coverage onto the same population" do
      {member_a, group_a, _user_a} = member_fixture()
      {member_b, _group_b, _user_b} = member_fixture()
      from = custom_window().from
      log(member_a, DateTime.add(from, 60, :second))
      log(member_b, DateTime.add(from, 90, :second))

      assert {:ok, payload} = call(PeriodSummary, custom_params(%{"group_id" => group_a.id}))

      assert payload["summary"]["request_count"] == 1
      assert payload["cost_coverage"]["request_count"] == 1
    end
  end

  # ---------------------------------------------------------------------
  # period_bundle
  # ---------------------------------------------------------------------

  describe "PeriodBundle" do
    test "the same shape Activity.period renders, JSON-safe" do
      {member, _group, _user} = member_fixture()
      service = service_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 30, :second))
      service_log(service, DateTime.add(from, 45, :second))

      assert {:ok, payload} = call(PeriodBundle, params)

      activity = payload["activity"]
      assert activity["mode"] == "period"
      assert activity["totals"]["requests"] == 2
      assert activity["providers"] != nil
      assert activity["totals"]["cost_usd"] == "3.000000"
      assert payload["cost_coverage"]["request_count"] == 2
    end
  end

  # ---------------------------------------------------------------------
  # cost_by_dimension
  # ---------------------------------------------------------------------

  describe "CostByDimension" do
    test "service dimension answers service rows only" do
      service = service_fixture()
      params = custom_params(%{"dimension" => "service"})
      from = custom_window().from
      service_log(service, DateTime.add(from, 60, :second))

      assert {:ok, payload} = call(CostByDimension, params)

      [row] = payload["rows"]
      assert row["service_id"] == service.id
      assert row["cost_usd"] == "1.500000"
      assert payload["cost_coverage"]["billable_requests"] == 1
    end

    test "user dimension attributed by the durable user, email NEVER leaves" do
      {member, _group, user} = member_fixture()
      params = custom_params(%{"dimension" => "user"})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second))

      assert {:ok, payload} = call(CostByDimension, params)
      [row] = payload["rows"]
      assert row["user_id"] == user.id
      assert row["request_count"] == 1
      assert row["user_email"] == nil
      assert row["email"] == nil
    end

    test "member dimension keyed by group membership" do
      {member, group, _user} = member_fixture()
      params = custom_params(%{"dimension" => "member", "group_id" => group.id})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second))

      assert {:ok, payload} = call(CostByDimension, params)
      [row] = payload["rows"]
      assert row["group_member_id"] == member.id
      assert row["group_name"] == group.name
    end

    test "model dimension rows carry the model name" do
      {member, _group, _user} = member_fixture()
      model = model_fixture()
      params = custom_params(%{"dimension" => "model"})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second), %{model_id: model.id})

      assert {:ok, payload} = call(CostByDimension, params)
      [row] = payload["rows"]
      assert row["model_id"] == model.id
      assert row["model_name"] == model.name
    end

    test "provider dimension rows and unknown dimension error" do
      {member, _group, _user} = member_fixture()
      provider = provider_fixture()
      params = custom_params(%{"dimension" => "provider"})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second), %{provider_id: provider.id})

      assert {:ok, payload} = call(CostByDimension, params)
      [row] = payload["rows"]
      assert row["provider_id"] == provider.id

      assert {:error, error} = call(CostByDimension, custom_params(%{"dimension" => "galaxy"}))
      assert error.reason == :invalid_params
      assert error_detail(error) =~ "dimension"
    end

    test "agent dimension keyed by agent_type x client_agent" do
      {member, _group, _user} = member_fixture()
      params = custom_params(%{"dimension" => "agent"})
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{
        agent_type: "claude-code",
        client_agent: "claude-code/2.0"
      })

      assert {:ok, payload} = call(CostByDimension, params)
      [row] = payload["rows"]
      assert row["agent_type"] == "claude-code"
      assert row["client_agent"] == "claude-code/2.0"
    end
  end

  # ---------------------------------------------------------------------
  # cost_series
  # ---------------------------------------------------------------------

  describe "CostSeries" do
    test "hourly shape: the bucket carries the request and its cost" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second))

      assert {:ok, payload} = call(CostSeries, params)
      assert payload["shape"] == "hourly"
      assert [%{"cost_usd" => "1.500000", "request_count" => 1}] = payload["series"]
      assert payload["cost_coverage"]["request_count"] == 1
    end

    test "daily shape: day x provider rows" do
      {member, _group, _user} = member_fixture()
      provider = provider_fixture()
      params = custom_params(%{"granularity" => "day"})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second), %{provider_id: provider.id})

      assert {:ok, payload} = call(CostSeries, params)
      assert payload["shape"] == "daily_by_provider"
      [row] = payload["series"]
      assert row["provider_id"] == provider.id
      assert row["request_count"] == 1
    end

    test "stack_by model: composition per model with provider segments" do
      {member, _group, _user} = member_fixture()
      model = model_fixture()
      params = custom_params(%{"stack_by" => "model"})
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second), %{model_id: model.id})

      assert {:ok, payload} = call(CostSeries, params)
      assert payload["shape"] == "model_provider_composition"
      assert payload["granularity_applies"] == false
      [row] = payload["series"]
      assert row["model_id"] == model.id
      assert row["total_cost_usd"] == "1.500000"
      assert [%{"cost_usd" => "1.500000"}] = row["providers"]
    end

    test "stack_by provider with hour granularity is an honest domain error" do
      assert {:error, error} = call(CostSeries, custom_params(%{"stack_by" => "provider"}))
      assert error.reason == :invalid_params
      assert error_detail(error) =~ "hour"
    end

    # -------------------------------------------------------------------
    # INVARIANTE de población: con un scope puesto, la serie y su cobertura
    # reportan el MISMO request_count. Este test es la razón de ser del
    # arreglo: scopes ignorados en silencio describían poblaciones distintas
    # (la serie sin filtrar, la cobertura filtrada) y el agente no tenía
    # forma de enterarse.
    # -------------------------------------------------------------------
    test "hour + group_id: series and coverage count the SAME population" do
      {member_a, group_a, _user_a} = member_fixture()
      {member_b, _group_b, _user_b} = member_fixture()
      from = custom_window().from
      log(member_a, DateTime.add(from, 60, :second))
      log(member_b, DateTime.add(from, 90, :second))

      assert {:ok, payload} = call(CostSeries, custom_params(%{"group_id" => group_a.id}))
      assert payload["shape"] == "hourly"

      assert series_request_count(payload["series"]) == 1
      assert payload["cost_coverage"]["request_count"] == 1
    end

    test "hour rejects the scopes the hourly reader cannot filter" do
      {member, group, _user} = member_fixture()
      model = model_fixture()
      from = custom_window().from
      log(member, DateTime.add(from, 60, :second))

      for params <- [
            custom_params(%{"member_ids" => [member.id]}),
            custom_params(%{"group_id" => group.id, "member_ids" => [member.id]}),
            custom_params(%{"model_id" => model.id}),
            custom_params(%{"provider_id" => "1a1a1a1a-1a1a-1a1a-1a1a-1a1a1a1a1a1a"})
          ] do
        assert {:error, error} = call(CostSeries, params)
        assert error.reason == :invalid_params
        assert error_detail(error) =~ "cannot filter by"
      end
    end

    test "unknown group_id is a domain error, not an empty population" do
      assert {:error, error} =
               call(
                 CostSeries,
                 custom_params(%{"group_id" => "1a1a1a1a-1a1a-1a1a-1a1a-1a1a1a1a1a1a"})
               )

      assert error_detail(error) =~ "unknown group_id"
    end

    test "day + member_ids: series and coverage count the SAME population" do
      {member_a, group_a, _user_a} = member_fixture()
      user_two = user_fixture()

      {:ok, member_b} =
        Accounts.create_group_member(%{group_id: group_a.id, user_id: user_two.id})

      from = custom_window().from
      log(member_a, DateTime.add(from, 60, :second))
      log(member_b, DateTime.add(from, 90, :second))

      # Intersección: grupo completo, pero la población explicita es member_a.
      params =
        custom_params(%{
          "granularity" => "day",
          "group_id" => group_a.id,
          "member_ids" => [member_a.id]
        })

      assert {:ok, payload} = call(CostSeries, params)
      assert payload["shape"] == "daily_by_provider"

      assert series_request_count(payload["series"]) == 1
      assert payload["cost_coverage"]["request_count"] == 1
    end

    test "day rejects model_id/service_id/provider_id: no half of the daily reader filters them" do
      assert {:error, error} =
               call(
                 CostSeries,
                 custom_params(%{
                   "granularity" => "day",
                   "provider_id" => "1a1a1a1a-1a1a-1a1a-1a1a-1a1a1a1a1a1a"
                 })
               )

      assert error.reason == :invalid_params
      assert error_detail(error) =~ "`provider_id`"
    end

    test "stack_by model + group_id: composition and coverage count the SAME population" do
      {member_a, group_a, _user_a} = member_fixture()
      {member_b, _group_b, _user_b} = member_fixture()
      model = model_fixture()
      from = custom_window().from
      log(member_a, DateTime.add(from, 60, :second), %{model_id: model.id})
      log(member_b, DateTime.add(from, 90, :second), %{model_id: model.id})

      assert {:ok, payload} =
               call(CostSeries, custom_params(%{"stack_by" => "model", "group_id" => group_a.id}))

      assert [%{"total_requests" => 1}] = payload["series"]
      assert payload["cost_coverage"]["request_count"] == 1
    end

    test "stack_by model rejects model_id/service_id/provider_id beyond the member ids" do
      model = model_fixture()

      for params <- [
            custom_params(%{"stack_by" => "model", "model_id" => model.id}),
            custom_params(%{
              "stack_by" => "model",
              "service_id" => "1a1a1a1a-1a1a-1a1a-1a1a-1a1a1a1a1a1a"
            })
          ] do
        assert {:error, error} = call(CostSeries, params)
        assert error.reason == :invalid_params
        assert error_detail(error) =~ "cannot filter by"
      end
    end
  end

  # ---------------------------------------------------------------------
  # compare_periods
  # ---------------------------------------------------------------------

  describe "ComparePeriods" do
    test "two labels, each read on its own window" do
      {member, _group, _user} = member_fixture()

      yesterday = Periods.period_bounds("yesterday", "Etc/UTC")
      log(member, DateTime.add(yesterday.from, 3600, :second))
      log(member, early_today())

      assert {:ok, payload} =
               call(ComparePeriods, %{"period_a" => "yesterday", "period_b" => "today"})

      assert payload["period_a"]["summary"]["request_count"] == 1
      assert payload["period_b"]["summary"]["request_count"] == 1
      assert payload["period_a"]["rows"] == nil
      assert payload["period_a"]["cost_coverage"] != nil
    end

    test "with a dimension, the rows are keyed on each side's own window" do
      {member, _group, _user} = member_fixture()

      yesterday = Periods.period_bounds("yesterday", "Etc/UTC")
      provider = provider_fixture()
      log(member, DateTime.add(yesterday.from, 3600, :second), %{provider_id: provider.id})

      assert {:ok, payload} =
               call(
                 ComparePeriods,
                 %{"period_a" => "yesterday", "period_b" => "today", "dimension" => "provider"}
               )

      assert [%{"provider_id" => provider_pid, "cost_usd" => "1.500000"}] =
               payload["period_a"]["rows"]

      assert provider_pid == provider.id
      assert payload["period_b"]["rows"] == []
      assert payload["period_b"]["summary"]["request_count"] == 0
    end

    # INVARIANTE en los lados A/B: los scopes del request LLEGAN a las
    # ventanas de etiqueta (antes se perdían en silencio: se construían con
    # period/timezone solos) y summary y cobertura describen la MISMA
    # población en cada lado.
    test "group_id reaches the label windows: summary and coverage on the same population" do
      {member_a, group_a, _user_a} = member_fixture()
      {member_b, _group_b, _user_b} = member_fixture()
      log(member_a, early_today())
      log(member_b, early_today())

      assert {:ok, payload} =
               call(
                 ComparePeriods,
                 %{
                   "period_a" => "today",
                   "period_b" => "yesterday",
                   "group_id" => group_a.id
                 }
               )

      assert payload["period_a"]["summary"]["request_count"] == 1
      assert payload["period_a"]["cost_coverage"]["request_count"] == 1
      assert payload["period_b"]["summary"]["request_count"] == 0
      assert payload["period_b"]["cost_coverage"]["request_count"] == 0
    end

    test "a scope the dimension rows cannot honor is an explicit error" do
      {member, _group, _user} = member_fixture()

      params =
        %{
          "period_a" => "today",
          "period_b" => "yesterday",
          "dimension" => "provider",
          "member_ids" => [member.id]
        }

      assert {:error, error} = call(ComparePeriods, params)
      assert error.reason == :invalid_params
      assert error_detail(error) =~ "cannot filter by"
    end
  end

  # ---------------------------------------------------------------------
  # finops
  # ---------------------------------------------------------------------

  describe "Finops" do
    test "the anatomy: subject series and request-type breakdown arrive" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{think: true})

      log(member, DateTime.add(from, 120, :second), %{
        status_code: 502,
        provider_cost_usd: Decimal.new("0.400000")
      })

      assert {:ok, payload} = call(Finops, params)

      assert is_map(payload["overview"]["overall"])
      assert is_list(payload["subject_series"])
      assert is_list(payload["request_types"])

      assert Decimal.equal?(
               Decimal.new(payload["overview"]["overall"]["error_cost_usd"]),
               Decimal.new("0.400000")
             )

      assert payload["cost_coverage"]["request_count"] == 2
    end
  end

  # ---------------------------------------------------------------------
  # cost_coverage
  # ---------------------------------------------------------------------

  describe "CostCoverageTool" do
    test "billable vs unpriced vs honestly-free on the window" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{provider_cost_usd: Decimal.new("0.020000")})

      log(member, DateTime.add(from, 120, :second), %{
        provider_cost_usd: Decimal.new("0.000000"),
        cost_source: "unpriced"
      })

      log(member, DateTime.add(from, 180, :second), %{
        provider_cost_usd: Decimal.new("0.000000"),
        cost_source: "upstream"
      })

      assert {:ok, payload} = call(CostCoverageTool, params)

      coverage = payload["cost_coverage"]
      assert coverage["request_count"] == 3
      assert coverage["billable_requests"] == 1
      assert coverage["unpriced_requests"] == 1
      # Gratis = servido no billable ni sin precio (cubos exhaustivos).
      assert coverage["zero_cost_requests"] == 1
    end
  end

  # ---------------------------------------------------------------------
  # top_spenders
  # ---------------------------------------------------------------------

  describe "TopSpenders" do
    test "user dimension: limit, share of the period and change vs previous" do
      {member_a, _group, user_a} = member_fixture()
      {member_b, _group, _user_b} = member_fixture()
      params = custom_params(%{"dimension" => "user", "limit" => 1})
      from = custom_window().from

      log(member_a, DateTime.add(from, 60, :second))
      log(member_a, DateTime.add(from, 120, :second))
      log(member_b, DateTime.add(from, 180, :second))
      # El tramo previo tiene a member_a: la variación del top existe.
      log(member_a, DateTime.add(from, -900, :second))

      assert {:ok, payload} = call(TopSpenders, params)

      [row] = payload["rows"]
      assert row["key"] == user_a.id
      # member_a mide 3.00 de los 4.50 del período (66.7%).
      assert Decimal.equal?(
               Decimal.new(payload["period_total_cost_usd"]),
               Decimal.new("4.500000")
             )

      assert row["percent_of_period_cost"] == 66.7
      assert row["previous_cost_usd"] == "1.500000"
      assert is_number(row["cost_change_pct"])
    end

    test "unknown dimension is a domain error; a huge limit does not explode" do
      assert {:error, error} = call(TopSpenders, custom_params(%{"dimension" => "aliens"}))
      assert error_detail(error) =~ "dimension"

      assert {:ok, payload} =
               call(TopSpenders, custom_params(%{"dimension" => "user", "limit" => 500}))

      assert is_list(payload["rows"])
    end

    # INVARIANTE: total, filas y cobertura describen la MISMA población. Antes,
    # el ranking (provider_ranking) filtraba por group_id y el total NO: el
    # `percent_of_period_cost` quedaba por el suelo.
    test "provider dimension + group_id: total, rows and coverage are the same population" do
      {member_a, group_a, _user_a} = member_fixture()
      {member_b, _group_b, _user_b} = member_fixture()
      provider = provider_fixture()
      from = custom_window().from

      log(member_a, DateTime.add(from, 60, :second), %{provider_id: provider.id})
      log(member_b, DateTime.add(from, 90, :second), %{provider_id: provider.id})

      assert {:ok, payload} =
               call(
                 TopSpenders,
                 custom_params(%{"dimension" => "provider", "group_id" => group_a.id})
               )

      assert Decimal.equal?(
               Decimal.new(payload["period_total_cost_usd"]),
               Decimal.new("1.500000")
             )

      [ranked] = payload["rows"]
      assert ranked["row"]["provider_id"] == provider.id
      # La única fila del período filtrado ES el período: 100%.
      assert ranked["percent_of_period_cost"] == 100.0
      assert payload["cost_coverage"]["request_count"] == 1
    end

    test "a scope the dimension rows cannot honor is an explicit error" do
      {member, _group, _user} = member_fixture()

      assert {:error, error} =
               call(
                 TopSpenders,
                 custom_params(%{"dimension" => "provider", "member_ids" => [member.id]})
               )

      assert error.reason == :invalid_params
      assert error_detail(error) =~ "cannot filter by"
    end
  end

  # ---------------------------------------------------------------------
  # budget_risk
  # ---------------------------------------------------------------------

  describe "BudgetRisk" do
    test "members/services/groups arrive keyed, with no emails and the path verdict" do
      {member, group, user} = member_fixture()
      service = service_fixture()

      assert {:ok, payload} = call(BudgetRisk, %{"timezone" => "Etc/UTC"})

      member_rows = Enum.filter(payload["members"], &(&1["member_id"] == member.id))
      assert [member_row] = member_rows
      assert member_row["group_id"] == group.id
      assert member_row["user_id"] == user.id
      assert member_row["email"] == nil
      # Sin límite definido y sin top-ups vigentes: NO queda camino de gasto
      # (misma respuesta 402 del proxy).
      assert member_row["has_path?"] == false

      assert service.id in Enum.map(payload["services"], & &1["service_id"])
      assert is_integer(payload["exhausted_count"])
    end

    test "unknown timezone is a domain error" do
      assert {:error, error} = call(BudgetRisk, %{"timezone" => "Mars/Hellas"})
      assert error_detail(error) =~ "timezone"
    end
  end

  # ---------------------------------------------------------------------
  # load_profile
  # ---------------------------------------------------------------------

  describe "LoadProfile" do
    test "peak concurrency over overlapping requests and busiest buckets" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      # Dos requests en vuelo: arranques casi simultáneos, 10 s de latencia.
      at = DateTime.add(from, 60, :second)
      log(member, at, %{latency_ms: 10_000})
      log(member, DateTime.add(at, 1, :second), %{latency_ms: 10_000})
      log(member, DateTime.add(from, 300, :second))

      assert {:ok, payload} = call(LoadProfile, params)

      assert payload["peak_concurrency"]["max_concurrent"] == 2
      assert payload["peak_concurrency"]["at"] != nil
      # Los tres caen en el MISMO bucket horario (el corte depende de dónde
      # cae la hora), el top lo dice: >= 2 en el primer bucket.
      assert Enum.any?(payload["busiest_hours"], &(&1["request_count"] >= 2))
    end

    test "the live RPM read arrives with its honest note" do
      assert {:ok, payload} = call(LoadProfile, custom_params())
      assert payload["requests_per_minute"]["note"] =~ "live"
      assert is_list(payload["requests_per_minute"]["series"])
    end
  end

  # ---------------------------------------------------------------------
  # errors
  # ---------------------------------------------------------------------

  describe "ErrorsTool" do
    test "top codes, wasted cost and per-provider outages" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{
        status_code: 429,
        provider_cost_usd: Decimal.new("0.300000")
      })

      log(member, DateTime.add(from, 120, :second), %{
        status_code: 429,
        provider_cost_usd: Decimal.new("0.200000")
      })

      log(member, DateTime.add(from, 180, :second), %{status_code: 500})
      log(member, DateTime.add(from, 240, :second), %{status_code: 502})

      assert {:ok, payload} = call(ErrorsTool, params)

      assert [%{"status_code" => 429, "error_count" => 2} | _] = payload["top_errors"]
      waste = payload["waste"]
      # 429x2, 500, 502: los CUATRO son errores del lector (>= 400).
      assert waste["error_requests"] == 4
      # El costo incinerado incluye el default de los 500/502.
      assert Decimal.equal?(Decimal.new(waste["error_cost_usd"]), Decimal.new("3.500000"))
      assert Enum.all?(payload["providers"], &(&1["outages"]["opens"] == 0))
      assert payload["cost_coverage"] != nil
    end
  end

  # ---------------------------------------------------------------------
  # latency
  # ---------------------------------------------------------------------

  describe "Latency" do
    test "per-provider p95 and the running day's p95, marked as today" do
      {member, _group, _user} = member_fixture()
      provider = provider_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{provider_id: provider.id, latency_ms: 100})

      assert {:ok, payload} = call(Latency, params)

      [row] = payload["providers"]
      assert row["provider_id"] == provider.id
      # provider_ranking trae su propio p95/avg del período; el del día viaja
      # etiquetado como LECTURA DE HOY (contrato del lector).
      assert row["p95_latency_ms"] != nil
      assert payload["today"]["note"] =~ "day"
      assert is_list(payload["models"])
    end
  end

  # ---------------------------------------------------------------------
  # efficiency
  # ---------------------------------------------------------------------

  describe "Efficiency" do
    test "the waste split and the member tiers" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{think: true})
      log(member, DateTime.add(from, 120, :second), %{status_code: 500})

      assert {:ok, payload} = call(Efficiency, params)

      spend = payload["spend"]
      assert Decimal.equal?(Decimal.new(spend["think_cost_usd"]), Decimal.new("1.500000"))
      # El error sí quemó su costo default (1.500000): se cuenta aquí.
      assert Decimal.equal?(Decimal.new(spend["error_cost_usd"]), Decimal.new("1.500000"))
      assert spend["error_requests"] == 1
      assert is_list(payload["member_tiers"])
      assert payload["cost_coverage"] != nil
    end
  end

  # ---------------------------------------------------------------------
  # agent_usage
  # ---------------------------------------------------------------------

  describe "AgentUsageTool" do
    test "per agent within the window ONLY" do
      {member, _group, _user} = member_fixture()
      params = custom_params()
      from = custom_window().from

      log(member, DateTime.add(from, 60, :second), %{
        agent_type: "desktop",
        client_agent: "hermes/1.0"
      })

      # Histórico INFINITO no aparece: el lector está acotado a la ventana.
      log(member, DateTime.add(from, -90_000, :second), %{
        agent_type: "ghost",
        client_agent: "ghost/0.1"
      })

      assert {:ok, payload} = call(AgentUsageTool, params)

      agent_types = Enum.map(payload["rows"], & &1["agent_type"])
      assert "desktop" in agent_types
      refute "ghost" in agent_types
      assert Enum.all?(payload["rows"], &(&1["client_agent"] == "hermes/1.0"))
      assert payload["cost_coverage"] != nil
    end
  end
end
