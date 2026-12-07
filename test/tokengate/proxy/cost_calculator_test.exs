defmodule Tokengate.Proxy.CostCalculatorTest do
  use ExUnit.Case, async: true
  alias Tokengate.Proxy.CostCalculator

  describe "provider_cost/2 — billing surface no longer exempts" do
    test "reported cost is recorded for every provider" do
      # There is no billing_mode argument anymore: a subscription provider is
      # priced by the same chain. A reported cost is never forced to $0.
      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.5"), []),
               Decimal.new("0.5")
             )
    end

    test "manual pricing applies for every provider" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # 1000×2.50 + 500×10.00 = 7500 / 1M = 0.0075
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.0075"))
    end
  end

  describe "provider_cost/2 — reported cost" do
    test "reported Decimal takes precedence over manual pricing" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.003"), opts),
               Decimal.new("0.003")
             )
    end

    test "rounds to 6 decimal places" do
      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.003123456"), []),
               Decimal.new("0.003123")
             )
    end

    test "accepts numeric input" do
      assert Decimal.equal?(CostCalculator.provider_cost(0.0125, []), Decimal.new("0.0125"))
    end

    test "accepts binary input" do
      assert Decimal.equal?(CostCalculator.provider_cost("0.0007", []), Decimal.new("0.0007"))
    end

    test "unparseable binary: $0 fallback" do
      assert Decimal.equal?(CostCalculator.provider_cost("not a number", []), Decimal.new(0))
    end
  end

  describe "provider_cost/2 — 3-term manual fallback (input + cache + output)" do
    test "3-term: non_cached × input + cached × cache + completion × output" do
      # prompt=113, cached=64, completion=10
      # non_cached=49, input=$0.14, cache=$0.026, output=$0.44 per 1M
      # = (49×0.14 + 64×0.026 + 10×0.44) / 1M = 12.924 / 1M = 0.000012924
      # Rounded to 6 decimal places (numeric(12,6)): 0.000013
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026")
        },
        usage: %{prompt_tokens: 113, completion_tokens: 10, cache_read_tokens: 64}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.000013"))
    end

    test "cache hit prices cached tokens at the cache rate (validated)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026")
        },
        usage: %{prompt_tokens: 113, completion_tokens: 10, cache_read_tokens: 64}
      ]

      result = CostCalculator.provider_cost(nil, opts)
      assert Decimal.equal?(result, Decimal.new("0.000013"))
    end

    test "no cache prices all prompt tokens at input rate (validated)" do
      # 113 prompt, 0 cached, 10 completion
      # = (113×0.14 + 0×0.026 + 10×0.44) / 1M = 20.22 / 1M = 0.000020220
      # Rounded to 6 decimal places: 0.000020
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026")
        },
        usage: %{prompt_tokens: 113, completion_tokens: 10, cache_read_tokens: 0}
      ]

      result = CostCalculator.provider_cost(nil, opts)
      assert Decimal.equal?(result, Decimal.new("0.000020"))
    end
  end

  describe "provider_cost/2 — 2-term fallback (no cache cost set)" do
    test "2-term: all prompt × input + completion × output" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: nil
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500, cache_read_tokens: 200}
      ]

      # 1000×2.50 + 500×10.00 = 2500 + 5000 = 7500 / 1M = 0.0075
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.0075"))
    end

    test "2-term with zero tokens: $0" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: nil
        },
        usage: %{prompt_tokens: 0, completion_tokens: 0}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end
  end

  describe "provider_cost/2 — edge cases" do
    test "only input set (output nil): $0 (both required)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: nil,
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "no manual_pricing in opts: $0" do
      assert Decimal.equal?(CostCalculator.provider_cost(nil, []), Decimal.new(0))
    end

    test "empty manual_pricing map: $0" do
      opts = [manual_pricing: %{}, usage: %{prompt_tokens: 1000, completion_tokens: 500}]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "non-parsable reported value (map/list): $0 fallback" do
      assert Decimal.equal?(CostCalculator.provider_cost(%{cost: 1}, []), Decimal.new(0))
      assert Decimal.equal?(CostCalculator.provider_cost([1, 2], []), Decimal.new(0))
    end
  end

  describe "provider_cost/2 — precio por unidad (image/tts/stt)" do
    # `pricing_unit` no es token: la cantidad facturable la produce
    # `ServiceUsage` (imágenes, segundos, caracteres…) y el precio es
    # `unit_cost`. Sin esta ruta esos tipos sólo se cobraban si el upstream
    # reportaba el coste.

    test "per_image: cantidad × precio, sin divisor" do
      opts = [
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04"),
        quantities: %{"per_image" => 3, "per_request" => 1}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.12"))
    end

    test "per_megapixel: cantidad fraccionaria × precio" do
      opts = [
        pricing_unit: "per_megapixel",
        unit_cost: Decimal.new("0.02"),
        quantities: %{"per_megapixel" => 2.0}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.04"))
    end

    test "per_second: cantidad fraccionaria × precio" do
      opts = [
        pricing_unit: "per_second",
        unit_cost: Decimal.new("0.09"),
        quantities: %{"per_second" => 12.5}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("1.125"))
    end

    test "per_minute" do
      opts = [
        pricing_unit: "per_minute",
        unit_cost: Decimal.new("0.006"),
        quantities: %{"per_minute" => 2}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.012"))
    end

    test "per_1k_characters: el divisor de 1000 entra en la fórmula" do
      opts = [
        pricing_unit: "per_1k_characters",
        unit_cost: Decimal.new("0.015"),
        quantities: %{"per_1k_characters" => 4000}
      ]

      # 4000 × 0.015 / 1000 = 0.06
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.06"))
    end

    test "per_request: la cantidad es la llamada misma (1)" do
      opts = [
        pricing_unit: "per_request",
        unit_cost: Decimal.new("0.25"),
        quantities: %{"per_request" => 1}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.25"))
    end

    test "sin precio unitario: $0 (nunca se inventa)" do
      opts = [pricing_unit: "per_image", quantities: %{"per_image" => 3}]
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "cantidad 0: $0" do
      opts = [
        pricing_unit: "per_second",
        unit_cost: Decimal.new("0.09"),
        quantities: %{"per_second" => 0}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "unidad que no está en las cantidades de la llamada: $0" do
      opts = [
        pricing_unit: "per_minute",
        unit_cost: Decimal.new("0.006"),
        quantities: %{"per_image" => 3}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "el coste reportado por el upstream SIGUE ganando a la unidad" do
      opts = [
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04"),
        quantities: %{"per_image" => 3}
      ]

      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.99"), opts),
               Decimal.new("0.99")
             )
    end
  end

  describe "provider_cost/2 — la ruta por tokens no cambia" do
    test "sin pricing_unit explícito se asume la unidad de siempre (tokens)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.0075"))
    end

    test "pricing_unit token explícito usa los tres campos de token, no unit_cost" do
      opts = [
        pricing_unit: "per_1m_tokens",
        unit_cost: Decimal.new("999"),
        quantities: %{"per_1m_tokens" => 100},
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # gana la fórmula de tokens: unit_cost no participa.
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.0075"))
    end

    test "per_1k_tokens es token: lee manual_pricing con el divisor de SU unidad" do
      opts = [
        pricing_unit: "per_1k_tokens",
        unit_cost: Decimal.new("999"),
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: nil
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # 2-term con el divisor de 1K: (1000×2.50 + 500×10.00)/1000 = 7.5.
      # Antes dividía por 1M y daba 0.0075 — 1000× menos que la unidad
      # declarada; esa era la semántica rota que este cambio corrige.
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("7.5"))
    end
  end

  describe "provider_cost/2 — cache write premium (optional fourth term)" do
    # `cache_creation_tokens` es un contador DISTINTO en el usage normalizado
    # (no un subconjunto de prompt), así que se cobra SUMANDO su término: ni se
    # resta del prompt ni se cobra dos veces.
    test "creation × write rate se suma al prompt sin restarlo" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026"),
          cache_write_cost_per_million: Decimal.new("0.175")
        },
        usage: %{
          prompt_tokens: 113,
          completion_tokens: 10,
          cache_read_tokens: 64,
          cache_creation_tokens: 20
        }
      ]

      # 49×0.14 + 64×0.026 + 20×0.175 + 10×0.44 = 16.424 / 1M = 0.000016424
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.000016"))

      # Y es EXACTAMENTE la base de tres términos más el término de escritura:
      # si la creación se restara del prompt, el resultado sería menor.
      baseline = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026")
        },
        usage: %{prompt_tokens: 113, completion_tokens: 10, cache_read_tokens: 64}
      ]

      assert Decimal.gt?(
               CostCalculator.provider_cost(nil, opts),
               CostCalculator.provider_cost(nil, baseline)
             )
    end

    test "sin cache_creation_tokens: la fórmula histórica de tres términos, intacta" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026"),
          cache_write_cost_per_million: Decimal.new("0.175")
        },
        usage: %{prompt_tokens: 113, completion_tokens: 10, cache_read_tokens: 64}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.000013"))
    end

    test "sin write rate: los tokens de creación NO se cobran (comportamiento previo)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_cost_per_million: Decimal.new("0.026"),
          cache_write_cost_per_million: nil
        },
        usage: %{
          prompt_tokens: 113,
          completion_tokens: 10,
          cache_read_tokens: 64,
          cache_creation_tokens: 20
        }
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.000013"))
    end

    test "write rate con la ruta de dos términos (sin cache read rate)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: nil,
          cache_write_cost_per_million: Decimal.new("0.30")
        },
        usage: %{
          prompt_tokens: 1000,
          completion_tokens: 500,
          cache_read_tokens: 200,
          cache_creation_tokens: 200
        }
      ]

      # (1000×2.50 + 200×0.30 + 500×10.00) / 1M = (2500 + 60 + 5000)/1M = 0.00756
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.00756"))
    end

    test "el coste reportado por el upstream sigue ganando al premium de escritura" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.14"),
          output_cost_per_million: Decimal.new("0.44"),
          cache_write_cost_per_million: Decimal.new("0.175")
        },
        usage: %{prompt_tokens: 113, cache_creation_tokens: 20}
      ]

      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.0009"), opts),
               Decimal.new("0.0009")
             )
    end
  end

  describe "provider_cost/2 — unidad per_1k_tokens" do
    # `Pricing.divisor/1` promete 1M para `per_1m_tokens` y 1K para
    # `per_1k_tokens`; el calculador dividía siempre por 1M, así que un lane
    # per-1K cobraba 1000× menos de lo que declara su unidad.
    @per_1m [
      manual_pricing: %{
        input_cost_per_million: Decimal.new("2.50"),
        output_cost_per_million: Decimal.new("10.00"),
        cache_cost_per_million: Decimal.new("0.50")
      },
      usage: %{prompt_tokens: 1000, completion_tokens: 500}
    ]

    test "tarifas equivalentes en 1M y 1K dan el mismo coste" do
      per_1k = [
        pricing_unit: "per_1k_tokens",
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.0025"),
          output_cost_per_million: Decimal.new("0.01"),
          cache_cost_per_million: Decimal.new("0.0005")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # ambas: (1000×2.50 + 500×10.00) / 1M = 0.0075
      assert Decimal.equal?(CostCalculator.provider_cost(nil, @per_1m), Decimal.new("0.0075"))
      assert Decimal.equal?(CostCalculator.provider_cost(nil, per_1k), Decimal.new("0.0075"))
    end

    test "la MISMA tarifa numérica en per_1k vale 1000× el coste de per_1m" do
      per_1k = [
        pricing_unit: "per_1k_tokens",
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00"),
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # (2500 + 5000) / 1K = 7.5
      assert Decimal.equal?(CostCalculator.provider_cost(nil, per_1k), Decimal.new("7.5"))
    end

    test "el término de cache write también usa el divisor de la unidad" do
      opts = [
        pricing_unit: "per_1k_tokens",
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0.0025"),
          output_cost_per_million: Decimal.new("0.01"),
          cache_write_cost_per_million: Decimal.new("0.003")
        },
        usage: %{prompt_tokens: 0, completion_tokens: 0, cache_creation_tokens: 100}
      ]

      # 100 × 0.003 / 1K = 0.0003
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new("0.0003"))
    end
  end

  # Un costo negativo no es un reembolso: si se persistiera, RESTARÍA del
  # presupuesto del sujeto y del contador durable, regalando crédito por encima
  # del monto otorgado. La cadena entera clampa a 0.
  describe "costo reportado negativo" do
    test "un costo reportado negativo vale 0" do
      assert Decimal.equal?(CostCalculator.provider_cost(Decimal.new("-2.5")), Decimal.new(0))
      assert Decimal.equal?(CostCalculator.provider_cost(-2.5), Decimal.new(0))
      assert Decimal.equal?(CostCalculator.provider_cost("-2.5"), Decimal.new(0))
    end

    test "una tarifa manual negativa no produce costo negativo" do
      opts = [
        pricing_unit: "per_1m_tokens",
        manual_pricing: %{
          input_cost_per_million: Decimal.new("-1.00"),
          output_cost_per_million: Decimal.new("-1.00")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 1000}
      ]

      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), Decimal.new(0))
    end

    test "un costo positivo sigue pasando intacto" do
      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("0.1234567")),
               Decimal.new("0.123457")
             )
    end

    test "un costo reportado absurdo se satura al máximo de numeric(12,6)" do
      # Más que esto no cabe en `request_logs.provider_cost_usd`: el settle
      # cobraría y el INSERT del log reventaría por overflow, dejando dinero
      # cobrado sin fila durable. Se satura, así cobrado == persistido.
      assert Decimal.equal?(
               CostCalculator.provider_cost(Decimal.new("1000000")),
               Decimal.new("999999.999999")
             )
    end
  end

  # ---------------------------------------------------------------------------
  # `resolve/2` — la procedencia del costo. La cadena de decisión es la MISMA
  # que `provider_cost/2` cobra; resolve también dice de dónde salió el monto,
  # y `provider_cost/2` conserva su contrato de un solo Decimal encima.
  # ---------------------------------------------------------------------------
  describe "resolve/2 — procedencia" do
    # `==` sobre Decimal compara exponente ("0.003000" ≠ "0.003"); el monto se
    # compara por valor y la procedencia por átomo.
    defp assert_resolve(result, expected_amount, expected_source) do
      assert {amount, source} = result
      assert source == expected_source
      assert Decimal.equal?(amount, expected_amount)
    end

    test "costo reportado, incluso 0 explícito, es :upstream" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      assert_resolve(
        CostCalculator.resolve(Decimal.new("0.003"), opts),
        Decimal.new("0.003"),
        :upstream
      )

      # El 0 explícito del upstream es un hecho reportado, no una falta de
      # precio: gana el upstream siempre.
      assert_resolve(CostCalculator.resolve(Decimal.new(0), opts), Decimal.new(0), :upstream)
    end

    test "valor reportado no parseable es :unpriced (mismo $0 de siempre)" do
      assert_resolve(CostCalculator.resolve("not a number"), Decimal.new(0), :unpriced)
      assert_resolve(CostCalculator.resolve(%{cost: 1}), Decimal.new(0), :unpriced)
      assert_resolve(CostCalculator.resolve([1, 2]), Decimal.new(0), :unpriced)
    end

    test "tarifa manual aplicada es :manual — y también cuando el cálculo da 0 (tarifa en cero)" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # 1000×2.50 + 500×10.00 = 7500 / 1M = 0.0075
      assert_resolve(CostCalculator.resolve(nil, opts), Decimal.new("0.0075"), :manual)

      zero_tariff = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("0"),
          output_cost_per_million: Decimal.new("0")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      # La tarifa existe; el $0 es la tarifa aplicada, no la ausencia de una.
      assert_resolve(CostCalculator.resolve(nil, zero_tariff), Decimal.new(0), :manual)
    end

    test "cero tokens con tarifa completa también es :manual" do
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00")
        },
        usage: %{prompt_tokens: 0, completion_tokens: 0}
      ]

      assert_resolve(CostCalculator.resolve(nil, opts), Decimal.new(0), :manual)
    end

    test "unidad no-token con unit_cost explícito es :manual, incluso con cantidad 0" do
      # La tarifa existe; la llamada no consumió nada (o el upstream la
      # contó en 0): $0 es un precio calculado en cero, no un sin-precio.
      zero_qty = [
        pricing_unit: "per_second",
        unit_cost: Decimal.new("0.09"),
        quantities: %{"per_second" => 0}
      ]

      assert_resolve(CostCalculator.resolve(nil, zero_qty), Decimal.new(0), :manual)

      priced = [
        pricing_unit: "per_image",
        unit_cost: Decimal.new("0.04"),
        quantities: %{"per_image" => 3}
      ]

      assert_resolve(CostCalculator.resolve(nil, priced), Decimal.new("0.12"), :manual)
    end

    test "unidad no-token que no está en las cantidades de la llamada es :manual" do
      # El unit_cost existe: la unidad simplemente no facturó cantidad. Es un
      # hueco de LECTURA de la llamada, no de la tarifa.
      opts = [
        pricing_unit: "per_minute",
        unit_cost: Decimal.new("0.006"),
        quantities: %{"per_image" => 3}
      ]

      assert_resolve(CostCalculator.resolve(nil, opts), Decimal.new(0), :manual)
    end

    test "sin unidad en las cantidades y SIN unit_cost sería :unpriced (tarifa ausente)" do
      opts = [pricing_unit: "per_image", quantities: %{"per_image" => 3}]
      assert_resolve(CostCalculator.resolve(nil, opts), Decimal.new(0), :unpriced)
    end

    test "sin tarifa completa es :unpriced" do
      # Input sin output: el mínimo cobrable no está completo.
      incomplete = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: nil,
          cache_cost_per_million: Decimal.new("0.50")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      assert_resolve(CostCalculator.resolve(nil, incomplete), Decimal.new(0), :unpriced)

      # Sin manual_pricing en absoluto.
      assert_resolve(CostCalculator.resolve(nil, []), Decimal.new(0), :unpriced)

      # Mapa vacío.
      assert_resolve(
        CostCalculator.resolve(nil, manual_pricing: %{}, usage: %{prompt_tokens: 1}),
        Decimal.new(0),
        :unpriced
      )
    end

    test "la saturación conserva los dos extremos y NO cambia la procedencia" do
      # Un monto negativo de una tarifa forjada se clampa a $0, y su $0 lleva
      # la procedencia de la rama que lo calculó (manual).
      negative = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("-1.00"),
          output_cost_per_million: Decimal.new("-1.00")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 1000}
      ]

      assert_resolve(CostCalculator.resolve(nil, negative), Decimal.new(0), :manual)

      # Un reportado absurdo se satura al máximo de numeric(12,6): sigue
      # siendo un monto REPORTADO por el upstream.
      assert_resolve(
        CostCalculator.resolve(Decimal.new("1000000")),
        Decimal.new("999999.999999"),
        :upstream
      )
    end

    test "provider_cost/2 sigue devolviendo SÓLO el Decimal (contrato intacto)" do
      assert match?(%Decimal{}, CostCalculator.provider_cost(Decimal.new("0.003")))
      assert match?(%Decimal{}, CostCalculator.provider_cost(nil))

      # Y el monto es el MISMO que resolve calculó.
      opts = [
        manual_pricing: %{
          input_cost_per_million: Decimal.new("2.50"),
          output_cost_per_million: Decimal.new("10.00")
        },
        usage: %{prompt_tokens: 1000, completion_tokens: 500}
      ]

      {amount, _} = CostCalculator.resolve(nil, opts)
      assert Decimal.equal?(CostCalculator.provider_cost(nil, opts), amount)
    end
  end
end
