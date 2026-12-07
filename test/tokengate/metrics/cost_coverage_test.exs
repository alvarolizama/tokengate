defmodule Tokengate.Metrics.CostCoverageTest do
  @moduledoc """
  La lectura híbrida de cobertura de coste (`Rollup.cost_coverage/1`) y las
  columnas de cobertura que el desglose por modelo lleva a través del merge
  híbrido (`StatsQueries.breakdown_by_model/2` + `sum_row/2`).

  Siembran las CUATRO procedencias (pagado upstream, gratis manual, sin
  precio, `'none'`/legada NULL —que entra en gratis—) repartidas entre la
  ventana cerrada (agregada al rollup) y la cola fresca ≤3 h, y verifican:

    * la identidad `request_count = pagado + gratis + sin precio` contra el
      `request_count` que la misma lectura devuelve;
    * los cubos exactos y sus tokens (gratis/sin precio) en el híbrido;
    * que el fallback (rollup sin respaldo) responde lo mismo desde el crudo;
    * el scoping por miembro;
    * que el desglose híbrido de modelos PRESERVA los cubos de cada mitad.
  """

  # async: false — voltea la bandera global :stats_rollup (híbrido) y llena
  # buckets del rollup, igual que los tests de paridad vecinos.
  use Tokengate.DataCase, async: false

  alias Tokengate.Accounts
  alias Tokengate.Logs
  alias Tokengate.Metrics.Rollup
  alias Tokengate.Metrics.Rollup.HourlyAggregate
  alias Tokengate.Metrics.StatsQueries

  @paid_prompt 100
  @paid_completion 60
  @free_prompt 40
  @free_completion 25
  @unpriced_prompt 30
  @unpriced_completion 10
  @none_prompt 10
  @none_completion 5
  @legacy_prompt 5
  @legacy_completion 2
  @tail_unpriced_prompt 20
  @tail_unpriced_completion 8
  @tail_paid_prompt 60
  @tail_paid_completion 30

  setup do
    original = Application.get_env(:tokengate, :stats_rollup)
    Application.put_env(:tokengate, :stats_rollup, hybrid: true)
    on_exit(fn -> Application.put_env(:tokengate, :stats_rollup, original) end)
    :ok
  end

  # Ventana híbrida: `from` bien atrás (30 h) y `to` presente, el FORMATO
  # que el hub pide. Todo lo más viejo que el corte fresco (3 h) queda
  # cubierto por la mitad rollup; lo de la cola fresca va crudo.
  defp coverage_opts(member_ids) when is_nil(member_ids) or is_list(member_ids) do
    [
      from: hours_ago(30),
      to: DateTime.utc_now() |> DateTime.truncate(:second)
    ]
    |> Kernel.then(fn opts ->
      if member_ids, do: Keyword.put(opts, :member_ids, member_ids), else: opts
    end)
  end

  describe "cost_coverage/1 híbrida sobre las cuatro procedencias" do
    test "cuadra con request_count y reparte los cubos exactos (rollup + cola fresca)" do
      %{member: member} = seed_four_sources()

      coverage = Rollup.cost_coverage(coverage_opts([member.id]))

      assert coverage.request_count == 7
      # Identidad contra el request_count de la MISMA lectura:
      assert coverage.request_count ==
               coverage.billable_requests + coverage.zero_cost_requests +
                 coverage.unpriced_requests

      assert coverage.billable_requests == 2
      # Gratis absorbe el resto $0: 1 manual + 'none' + legada NULL.
      assert coverage.zero_cost_requests == 3
      assert coverage.unpriced_requests == 2

      assert coverage.zero_cost_prompt_tokens == @free_prompt
      assert coverage.zero_cost_completion_tokens == @free_completion
      assert coverage.billable_prompt_tokens == @paid_prompt + @tail_paid_prompt
      assert coverage.billable_completion_tokens == @paid_completion + @tail_paid_completion

      assert coverage.effective_zero_cost_prompt_tokens ==
               @free_prompt + @none_prompt + @legacy_prompt

      assert coverage.effective_zero_cost_completion_tokens ==
               @free_completion + @none_completion + @legacy_completion

      assert coverage.billable_prompt_tokens + coverage.effective_zero_cost_prompt_tokens +
               coverage.unpriced_prompt_tokens == coverage.prompt_tokens

      assert coverage.billable_completion_tokens + coverage.effective_zero_cost_completion_tokens +
               coverage.unpriced_completion_tokens == coverage.completion_tokens

      # gratis + sin precio, cerrado y fresco suman por cubo:
      assert coverage.unpriced_prompt_tokens == @unpriced_prompt + @tail_unpriced_prompt

      assert coverage.unpriced_completion_tokens ==
               @unpriced_completion + @tail_unpriced_completion

      assert coverage.prompt_tokens == 265
      assert coverage.completion_tokens == 140
    end

    test "el fallback (sin rollup que respalde) responde lo mismo desde el crudo" do
      # Sin `aggregate_hours`: la reconciliación del guard falla (0 buckets
      # contra filas crudas) y `finops_rollup_span/2` cae la ventana ENTERA
      # al crudo — nunca una cola subcontada silenciosa.
      %{member: member} = seed_four_sources()

      fallback = Rollup.cost_coverage(coverage_opts([member.id]))

      assert fallback.request_count == 7
      assert fallback.billable_requests == 2
      assert fallback.zero_cost_requests == 3
      assert fallback.unpriced_requests == 2
      assert fallback.unpriced_prompt_tokens == @unpriced_prompt + @tail_unpriced_prompt
      assert fallback.zero_cost_prompt_tokens == @free_prompt
      assert fallback.billable_prompt_tokens == @paid_prompt + @tail_paid_prompt
      assert fallback.billable_completion_tokens == @paid_completion + @tail_paid_completion

      assert fallback.effective_zero_cost_prompt_tokens ==
               @free_prompt + @none_prompt + @legacy_prompt
    end

    test "buckets históricos con billable_prompt_tokens NULL caen a crudo", %{} do
      %{member: member} = seed_four_sources()

      Tokengate.Repo.update_all(Tokengate.Metrics.RequestMetricsHourly,
        set: [billable_prompt_tokens: nil, billable_completion_tokens: nil]
      )

      stale_fallback = Rollup.cost_coverage(coverage_opts([member.id]))

      assert stale_fallback.billable_prompt_tokens == @paid_prompt + @tail_paid_prompt
      assert stale_fallback.billable_completion_tokens == @paid_completion + @tail_paid_completion
      assert stale_fallback.prompt_tokens == 265
      assert stale_fallback.completion_tokens == 140
    end

    test "el scoping por miembro excluye el tráfico ajeno" do
      %{member: member, model: model} = seed_four_sources()
      other_member = other_member_fixture()

      seed_log(other_member, model, hours_ago(28), %{
        provider_cost_usd: Decimal.new("3.000000"),
        cost_source: "upstream"
      })

      scoped = Rollup.cost_coverage(coverage_opts([member.id]))
      assert scoped.request_count == 7
      assert scoped.billable_requests == 2

      org_wide = Rollup.cost_coverage(coverage_opts(nil))
      assert org_wide.request_count == 8
      assert org_wide.billable_requests == 3
    end
  end

  describe "breakdown_by_model preserva la cobertura a través del híbrido" do
    test "cada mitad mantiene sus cubos y el merge no los descarta" do
      %{member: member, model: model} = seed_four_sources()

      # La mitad rollup sola (ventana cerrada): 5 request con 1 de cada uno.
      rollup_rows =
        Rollup.breakdown_by_model_from_rollup(
          from: hours_ago(30),
          to: hours_ago(3)
        )

      rollup_row = Enum.find(rollup_rows, &(&1.model_id == model.id))

      assert rollup_row.request_count == 5
      assert rollup_row.billable_request_count == 1
      assert rollup_row.zero_cost_request_count == 1
      assert rollup_row.unpriced_request_count == 1

      # Ruta cruda completa (la MISMA población sin filtro de decisión):
      # la cuadratura es contra el request_count de la MISMA ruta — las dos
      # filas $0 quedan fuera de los tres cubos publicados (el resto entra
      # en gratis al leer la cobertura agregada).
      raw_rows = Rollup.breakdown_by_model(nil, member_ids: [member.id], from: hours_ago(30))
      raw_row = Enum.find(raw_rows, &(&1.model_id == model.id))

      assert raw_row.billable_request_count == 2
      assert raw_row.zero_cost_request_count == 1
      assert raw_row.unpriced_request_count == 2
      # Sin clasificar = el resto contra el request_count de esta ruta:
      assert raw_row.request_count - raw_row.billable_request_count -
               raw_row.zero_cost_request_count - raw_row.unpriced_request_count == 2

      # Híbrido (rollup + cola cruda dentro de `sum_row/2`): los cubos
      # suman las dos mitades y la identidad sigue cuadrando con el
      # request_count del merge.
      hybrid = StatsQueries.breakdown_by_model(nil, coverage_opts([member.id]))
      merged = Enum.find(hybrid, &(&1.model_id == model.id))

      assert merged.request_count == 7
      assert merged.billable_request_count == 2
      assert merged.zero_cost_request_count == 1
      assert merged.unpriced_request_count == 2

      # La identidad del merge: las dos filas $0 (ambas en la ventana
      # cerrada) quedan como resto contra el request_count del merge — el
      # resto entra en gratis al leer la cobertura.
      assert merged.request_count - merged.billable_request_count -
               merged.zero_cost_request_count - merged.unpriced_request_count == 2
    end

    test "rollup y cobertura por modelo descienden de los mismos predicados" do
      %{member: member} = seed_four_sources()

      coverage = Rollup.cost_coverage(coverage_opts([member.id]))
      rows = StatsQueries.breakdown_by_model(nil, coverage_opts([member.id]))

      assert Enum.sum(Enum.map(rows, & &1.request_count)) ==
               coverage.request_count

      assert Enum.sum(Enum.map(rows, &(&1.billable_request_count || 0))) ==
               coverage.billable_requests

      # Gratis de la lectura = gratis conocido de las filas + el resto $0
      # ('none'/legada) que entra como gratis.
      known_free = Enum.sum(Enum.map(rows, &(&1.zero_cost_request_count || 0)))

      assert known_free +
               (coverage.request_count - coverage.billable_requests -
                  coverage.unpriced_requests - known_free) ==
               coverage.zero_cost_requests

      assert Enum.sum(Enum.map(rows, &(&1.unpriced_request_count || 0))) ==
               coverage.unpriced_requests
    end
  end

  ## Semillas ----------------------------------------------------------------

  defp seed_four_sources do
    {:ok, group} =
      Accounts.create_group(%{name: "coverage-#{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "coverage-#{System.unique_integer([:positive])}@example.com",
        name: "Coverage User",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})

    {:ok, model} =
      Tokengate.Providers.create_model(%{
        "name" => "coverage-#{System.unique_integer([:positive])}",
        "context_window" => 128_000
      })

    {:ok, provider} =
      Tokengate.Providers.create_provider(%{
        "name" => "coverage-prov-#{System.unique_integer([:positive])}",
        "base_url" => "http://coverage.test"
      })

    closed = hours_ago(28)
    fresh = hours_ago(1)

    # Ventana cerrada: las cuatro procedencias.
    seed_log(member, model, closed, %{
      provider_id: provider.id,
      cost_source: "upstream",
      provider_cost_usd: Decimal.new("1.500000"),
      prompt_tokens: @paid_prompt,
      completion_tokens: @paid_completion
    })

    seed_log(member, model, closed, %{
      provider_id: provider.id,
      cost_source: "manual",
      provider_cost_usd: Decimal.new("0"),
      prompt_tokens: @free_prompt,
      completion_tokens: @free_completion
    })

    seed_log(member, model, closed, %{
      provider_id: provider.id,
      cost_source: "unpriced",
      provider_cost_usd: Decimal.new("0"),
      prompt_tokens: @unpriced_prompt,
      completion_tokens: @unpriced_completion
    })

    seed_log(member, model, closed, %{
      provider_id: provider.id,
      cost_source: "none",
      provider_cost_usd: Decimal.new("0"),
      prompt_tokens: @none_prompt,
      completion_tokens: @none_completion
    })

    # Legada: fila $0 sin `cost_source` — entra en gratis.
    seed_log(member, model, closed, %{
      provider_id: provider.id,
      provider_cost_usd: Decimal.new("0"),
      prompt_tokens: @legacy_prompt,
      completion_tokens: @legacy_completion
    })

    # Cola fresca (≤3 h): cruda en el híbrido.
    seed_log(member, model, fresh, %{
      provider_id: provider.id,
      cost_source: "unpriced",
      provider_cost_usd: Decimal.new("0"),
      prompt_tokens: @tail_unpriced_prompt,
      completion_tokens: @tail_unpriced_completion
    })

    seed_log(member, model, fresh, %{
      provider_id: provider.id,
      cost_source: "upstream",
      provider_cost_usd: Decimal.new("0.500000"),
      prompt_tokens: @tail_paid_prompt,
      completion_tokens: @tail_paid_completion
    })

    # El rollup cubre TODO el pasado visible (incluida la cola): la mitad
    # cerrada del span queda por arriba del corte fresco y la cola fresca
    # no entra en el span del guard.
    {:ok, _} =
      HourlyAggregate.aggregate_hours(hours_ago(30), DateTime.utc_now())

    %{member: member, model: model, group: group, provider: provider}
  end

  defp other_member_fixture do
    {:ok, group} =
      Accounts.create_group(%{name: "coverage-o-#{System.unique_integer([:positive])}"})

    {:ok, user} =
      Accounts.register_user(%{
        email: "coverage-o-#{System.unique_integer([:positive])}@example.com",
        name: "Coverage Other",
        password: "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{group_id: group.id, user_id: user.id})
    member
  end

  defp seed_log(member, model, at, overrides) do
    attrs =
      Map.merge(
        %{
          group_member_id: member.id,
          model_id: model.id,
          model_requested: model.name,
          model_responded: model.name,
          status_code: 200,
          prompt_tokens: 0,
          completion_tokens: 0,
          latency_ms: 100,
          streaming: false,
          inserted_at: at
        },
        Map.new(overrides)
      )

    {:ok, _log} = Logs.log_request(attrs)
    :ok
  end

  defp hours_ago(h),
    do: DateTime.utc_now() |> DateTime.add(-h * 3600, :second) |> DateTime.truncate(:second)
end
