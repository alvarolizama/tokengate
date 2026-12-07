defmodule Tokengate.Proxy.CostCalculator do
  @moduledoc """
  Cost accounting for TokenGate.

  TokenGate tracks **one** cost dimension per request: `provider_cost_usd` —
  the amount the upstream charged for the request.

  ## Decision chain (first wins)

      1. Upstream-reported cost — `usage.cost` in the body or
         `x-litellm-response-cost` header. The upstream is the source of truth.
      2. Manual pricing fallback, in the unit the OFFER declared
         (`provider_models.pricing_unit`):
           * **token units** (`per_1m_tokens`, `per_1k_tokens`) —
             `input_cost_per_million`, `cache_cost_per_million`,
             `cache_write_cost_per_million` and `output_cost_per_million`
             multiplied by the token counts, divided by the unit's divisor
             (`Pricing.divisor/1`: 1M for `per_1m_tokens`, 1K for
             `per_1k_tokens`). Only applies when the upstream is silent AND the
             rates are set (input + output at least).
           * **any other unit** (`per_image`, `per_second`, `per_minute`,
             `per_1k_characters`, `per_megapixel`, `per_request`) —
             `unit_cost` multiplied by the billable quantity of the call
             (`ServiceUsage.quantities/3`). This is what lets image,
             tts and stt be priced at all, since their unit is not a
             token.
      3. $0 — honest fallback. We don't invent costs.

  Billing surface plays no part: a subscription provider is priced by the
  same chain as any other. If the upstream reports a cost, it is recorded;
  if it stays silent and there is no manual pricing, the cost is $0.

  ## Manual pricing formula

      divisor     = Pricing.divisor(pricing_unit)   # 1_000_000 or 1_000
      non_cached  = max(prompt_tokens - cache_read_tokens, 0)
      cost = (non_cached × input_rate
              + cache_read_tokens × cache_rate
              + cache_creation_tokens × cache_write_rate
              + completion_tokens × output_rate) / divisor

  `prompt_tokens` follows the OpenAI convention: it INCLUDES cached tokens
  (`UsageNormalizer` keeps the provider's raw total), so the formula
  subtracts the cached subset to price it at the cache rate.

  **Cache writes are additive, never subtracted.** `cache_creation_tokens`
  is a separate counter in the normalized usage — the provider reports the
  tokens it wrote into the cache, not a subset of `prompt_tokens` — so the
  write term is added on top. We do NOT subtract it from the prompt: there
  is no declared "creation ⊆ prompt" invariant to rely on, and assuming one
  would silently under-charge cache hits. When the upstream folds writes
  into the prompt, the overcount is bounded by the write rate and the
  upstream-reported cost still wins.

  Fallbacks, in this order:

    * `cache_cost_per_million` nil but input+output set → 2 terms (all prompt
      tokens at the input rate; overestimates slightly on cache hits, but
      better than $0).
    * `cache_write_cost_per_million` nil or `cache_creation_tokens == 0` →
      the write term is omitted (the historical 2/3-term formula, unchanged).

  All returned values are `Decimal.t()`. The proxy/controller path forwards
  the result to the `request_logs.provider_cost_usd` column (`numeric(12,6)`).

  ## Cost provenance — `resolve/2`

  The amount on its own collapses three different explanations of `$0`, so
  `resolve/2` walks the SAME chain and also returns WHERE the amount came
  from: `{Decimal.t(), :upstream | :manual | :unpriced}`. The provenance is
  stamped into `request_logs.cost_source` at INSERT time; it is never
  recomputed (a later join against today's pricing would rewrite history).

      | situation                                        | amount            | provenance |
      |--------------------------------------------------|-------------------|------------|
      | upstream reported a parseable cost (0 included)  | the report        | `:upstream` |
      | reported value present but unparseable           | `$0`              | `:unpriced` |
      | silent upstream + usable manual tariff           | computed (even 0) | `:manual`   |
      | non-token unit with `unit_cost`, quantity == 0   | `$0`              | `:manual`   |
      | silent upstream + incomplete tariff              | `$0`              | `:unpriced` |

  The frontier between `:manual` and `:unpriced` is the TARIFF, not the
  amount: an explicit zero tariff or a zero quantity is still priced (at
  $0), so it stays `:manual`. Only a missing full tariff — input+output for
  token units, `unit_cost` for other units — or a reported cost in an
  unparseable type is `:unpriced`. When the upstream speaks, it WINS: an
  explicit `0` is `:upstream`, not `:unpriced`.

  `provider_cost/2` stays the single-`Decimal` contract on top of `resolve/2`
  (same amount, provenance discarded) so its counterfactual callers —
  `router_baseline_cost/2` and `SmartRouter.ShadowEvaluator` — behave
  exactly as before.
  """

  alias Tokengate.Providers.Pricing

  @zero Decimal.new(0)

  @doc """
  Returns the billed amount AND its provenance for a single request:
  `{Decimal.t(), :upstream | :manual | :unpriced}`.

  Same arguments as `provider_cost/2`; see the moduledoc's provenance table
  for how each chain branch maps to a source. The saturation (never
  negative, capped at the `numeric(12,6)` maximum) applies to the AMOUNT
  only — the provenance describes how it was obtained.
  """
  @spec resolve(term(), keyword()) :: {Decimal.t(), :upstream | :manual | :unpriced}
  def resolve(reported, opts \\ []) do
    {amount, source} = base_cost(reported, opts)
    {non_negative(amount), source}
  end

  @doc """
  Computes the real provider cost for a single request.

  ## Arguments

    * `provider_reported_cost` — Decimal/number/string the upstream returned
      via `usage.cost` / top-level `cost` (when present), or `nil` when the
      upstream doesn't report a cost.
    * `manual_pricing` — optional map with `:input_cost_per_million`,
      `:output_cost_per_million`, `:cache_cost_per_million` and
      `:cache_write_cost_per_million` (Decimal or nil), expressed in the
      divisor of the lane's `pricing_unit`.
    * `usage` — optional map with `:prompt_tokens`, `:completion_tokens`,
      `:cache_read_tokens` and `:cache_creation_tokens` (integers).

  Returns a `Decimal.t()` — always a valid Decimal. An unparseable reported
  cost degrades to $0 (never trust unreviewed input). The provenance of the
  same numbers lives one level deeper: `resolve/2`.
  """
  @spec provider_cost(term(), keyword()) :: Decimal.t()
  def provider_cost(reported, opts \\ []) do
    # Wrapper that keeps the single-Decimal contract of the counterfactual
    # callers (`router_baseline_cost/2`, `SmartRouter.ShadowEvaluator`):
    # same amount as `resolve/2`, provenance thrown away exactly as before.
    {amount, _source} = resolve(reported, opts)
    amount
  end

  # Ambos extremos importan y por razones distintas:
  #
  #   * por abajo, un costo negativo RESTARÍA del presupuesto y del contador
  #     durable (crédito regalado, top-up con remanente mayor al otorgado);
  #   * por arriba, `request_logs.provider_cost_usd` es `numeric(12,6)`
  #     (máx $999,999.999999): un costo reportado mayor cobra el settle y luego
  #     el INSERT revienta por overflow, así que la fila se pierde y lo cobrado
  #     no queda registrado en ninguna parte. Se satura al máximo de la columna
  #     para que lo cobrado y lo persistido sean SIEMPRE el mismo número.
  @max_cost Decimal.new("999999.999999")

  defp non_negative(%Decimal{} = value) do
    cond do
      Decimal.compare(value, @zero) == :lt -> @zero
      Decimal.compare(value, @max_cost) == :gt -> @max_cost
      true -> value
    end
  end

  # La cadena de decisión que antes devolvía sólo el monto: ahora la misma
  # cadena etiqueta también DE DÓNDE salió. `nil` significa "el upstream no
  # habló" y baja a la tarifa manual; un valor PRESENTE pero involable
  # (tipo/valor no parseable) no baja a la manual — se cobra $0 y se declara
  # `:unpriced`, exactamente el monto que `provider_cost/2` siempre pagó.
  defp base_cost(nil, opts) do
    unit = Keyword.get(opts, :pricing_unit) || Pricing.default_unit()

    if Pricing.token_unit?(unit) do
      token_pricing(Keyword.get(opts, :manual_pricing), Keyword.get(opts, :usage, %{}), unit)
    else
      unit_pricing(unit, Keyword.get(opts, :unit_cost), Keyword.get(opts, :quantities, %{}))
    end
  end

  defp base_cost(%Decimal{} = reported, _opts), do: {Decimal.round(reported, 6), :upstream}

  defp base_cost(reported, _opts) when is_number(reported) do
    reported
    |> to_string()
    |> Decimal.new()
    |> Decimal.round(6)
    |> then(fn amount -> {amount, :upstream} end)
  end

  defp base_cost(reported, _opts) when is_binary(reported) do
    case Decimal.parse(reported) do
      {decimal, ""} -> {Decimal.round(decimal, 6), :upstream}
      _ -> {@zero, :unpriced}
    end
  end

  # Anything else (a map, a list, a bad atom) → $0, sin precio.
  defp base_cost(_reported, _opts), do: {@zero, :unpriced}

  # Token pricing: the `*_cost_per_million` columns are the PARAMETERS of the
  # token unit, so the rates are read verbatim and scaled by the unit's own
  # divisor (`per_1m_tokens` → 1M, `per_1k_tokens` → 1K). Dividing by a fixed
  # 1M made a per-1K lane bill 1000× less than its declared unit.
  defp token_pricing(
         %{input_cost_per_million: %Decimal{} = inp, output_cost_per_million: %Decimal{} = out} =
           pricing,
         usage,
         unit
       ) do
    rates = %{
      input: inp,
      output: out,
      cache_read: decimal_or_nil(Map.get(pricing, :cache_cost_per_million)),
      cache_write: decimal_or_nil(Map.get(pricing, :cache_write_cost_per_million))
    }

    token_cost(usage, rates, Decimal.new(Pricing.divisor(unit)))
    |> then(fn amount -> {amount, :manual} end)
  end

  # Falta la tarifa COMPLETA (input+output son los mínimos cobrables): $0 y
  # sin precio. Con tarifa completa pero cero tokens el monto da 0 y la
  # procedencia SIGUE siendo `:manual` — la tarifa existe, el costo es la
  # tarifa aplicada, no la ausencia de una.
  defp token_pricing(_pricing, _usage, _unit), do: {@zero, :unpriced}

  # Unit pricing: the lane is priced per image/second/character/…, so the cost
  # is `quantity × rate / divisor`. The quantity comes from the call itself
  # (`ServiceUsage.quantities/3`) and the unit from the lane's `pricing_unit`;
  # `per_1k_characters` is the same formula with a divisor of 1000.
  #
  # A missing rate is `$0` — we never invent a price. With a rate but a zero
  # quantity the amount is $0 and the provenance STAYS `:manual`: an explicit
  # tariff exists, so the $0 is a priced zero, not a missing price.
  defp unit_pricing(unit, %Decimal{} = rate, quantities) do
    quantity = Map.get(quantities, unit, 0)

    amount =
      if quantity == 0 do
        @zero
      else
        "#{quantity}"
        |> Decimal.new()
        |> Decimal.mult(rate)
        |> Decimal.div(Decimal.new(Pricing.divisor(unit)))
        |> Decimal.round(6)
      end

    {amount, :manual}
  end

  # Sin `unit_cost` no hay tarifa utilizable: $0 y sin precio.
  defp unit_pricing(_unit, _rate, _quantities), do: {@zero, :unpriced}

  # The manual token formula. `cache_read` nil → 2-term (all prompt at the
  # input rate); present → prompt is split so the cached subset bills at the
  # cache rate. `cache_write` adds a separate term over the creation tokens —
  # they are NOT part of `prompt_tokens` in the normalized contract, so there
  # is no subtraction (and no double charge): one count, one rate.
  defp token_cost(usage, rates, divisor) do
    prompt = tokens(usage, :prompt_tokens)
    cached = tokens(usage, :cache_read_tokens)
    creation = tokens(usage, :cache_creation_tokens)
    completion = tokens(usage, :completion_tokens)

    prompt_cost =
      case rates.cache_read do
        nil ->
          scaled(prompt, rates.input, divisor)

        cache_rate ->
          non_cached = Decimal.sub(prompt, cached) |> Decimal.max(@zero)

          Decimal.add(
            scaled(non_cached, rates.input, divisor),
            scaled(cached, cache_rate, divisor)
          )
      end

    write_cost =
      case rates.cache_write do
        nil -> @zero
        write_rate -> scaled(creation, write_rate, divisor)
      end

    prompt_cost
    |> Decimal.add(write_cost)
    |> Decimal.add(scaled(completion, rates.output, divisor))
    |> Decimal.round(6)
  end

  # tokens × rate / divisor, at full precision (rounding happens once, at the
  # end, so no term loses a fraction to an early round).
  defp scaled(count, rate, divisor) do
    count
    |> Decimal.div(divisor)
    |> Decimal.mult(rate)
  end

  defp tokens(usage, key) do
    Decimal.new("#{Map.get(usage, key, 0) || 0}")
  end

  defp decimal_or_nil(%Decimal{} = value), do: value
  defp decimal_or_nil(_), do: nil
end
