defmodule Tokengate.Providers.ProviderModel do
  @moduledoc """
  Una oferta upstream concreta: el nombre real del modelo en un proveedor
  (`upstream_model`) junto con su tipo, su pricing y sus overrides de payload.

  Antes esta información vivía mezclada con el ruteo por alias en
  `model_providers`. Ahora `provider_models` es sólo la OFERTA y
  `model_routes` es el RUTEO: un alias (`models`) monta una o más ofertas.

  ## API keys

  `use_default_api_key` decide de dónde salen las keys del lane:

    * `true`  — hereda `provider.default_api_key`.
    * `false` — usa el pool ordenado de `provider_model_api_keys`
      (`position ASC`), que permite rotar varias keys del mismo proveedor.

  Un `provider_model` sin keys efectivas no puede servir tráfico: el contexto
  lo deja con `enabled: false` (`Tokengate.Providers.sync_provider_model_activation/1`).

  ## Límites

  Los límites override son opcionales: `nil` hereda el valor del proveedor
  (`Tokengate.Providers.ProviderLimits.effective_limits/2`).

  ## Overrides de payload

  Los mismos que tenía un lane: `extra_body`, `omit_body_fields`,
  `omit_headers`, más `service_tier` como espejo de
  `extra_body["service_tier"]` en el formulario (los tiers que cada proveedor
  ofrece viven en `Tokengate.Providers.ServiceTiers`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tokengate.Providers.{Model, Pricing, ServiceTiers}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "provider_models" do
    field :upstream_model, :string
    field :display_name, :string
    field :model_type, :string, default: "llm"
    field :enabled, :boolean, default: true
    field :use_default_api_key, :boolean, default: true

    # Manual pricing fallback (USD per the lane's token unit — see
    # `pricing_unit`). Used when the upstream doesn't report a cost.
    field :input_cost_per_million, :decimal
    field :output_cost_per_million, :decimal
    field :cache_cost_per_million, :decimal
    field :cache_write_cost_per_million, :decimal
    field :pricing_unit, :string, default: "per_1m_tokens"
    field :unit_cost, :decimal

    # Overrides operativos; NULL = hereda del proveedor.
    field :max_rpm, :integer
    field :max_concurrent, :integer
    field :max_concurrent_per_user, :integer
    field :receive_timeout_ms, :integer
    # How long the streaming attempt waits for its first chunk (NULL inherits
    # the provider, then the global `FIRST_TOKEN_TIMEOUT_MS`).
    field :first_token_timeout_ms, :integer

    # Operator-declared best-effort tier (flex/spot): a 429/5xx from this offer
    # is attributed to the OFFER — excluded with a cooldown — instead of being
    # counted against the shared credential's breaker.
    field :best_effort_tier, :boolean, default: false

    # Tope diario de consumo de ESTA oferta, medido en el día UTC. `nil` en la
    # unidad = sin tope (ilimitado). No es heredable ni se reparte entre rutas:
    # todas las rutas y todas las keys que montan esta fila suman al mismo
    # contador (ver `Tokengate.Limits.TokenBudget`).
    field :daily_limit_unit, :string
    field :daily_limit_amount, :decimal

    # Desde cuándo cuenta el tope: lo estampa el changeset cada vez que cambia
    # la unidad o el monto. El contador siembra desde `max(00:00 UTC, esto)`, así
    # que topar una oferta que ya quemó 4M hoy significa "de aquí en adelante,
    # 280k" y no "estás 14× arriba hasta medianoche". El día sigue reabriendo a
    # las 00:00 UTC. `nil` = cuenta desde el inicio del día (comportamiento
    # viejo, para filas anteriores a la columna).
    field :daily_limit_since, :utc_datetime

    # Per-upstream request overrides (defaults are no-ops).
    field :extra_body, :map, default: %{}
    field :omit_body_fields, {:array, :string}, default: []
    field :omit_headers, {:array, :string}, default: []

    # Form mirror of the token cap: the operator types MILLIONS (5 = 5M tokens,
    # 0.28 = 280 000) and the changeset writes `daily_limit_amount` in tokens.
    # Decimal, not integer: a cheap offer's cap is often a few hundred thousand
    # tokens, and with an integer field the browser plus `cast/3` rejected
    # `.28`, so the only way to cap 280k was to round it to 0 or 1 million.
    # Only the token unit uses it; the dollar unit types the amount directly.
    field :daily_limit_millions, :decimal, virtual: true

    field :extra_body_json, :string, virtual: true
    field :omit_body_fields_csv, :string, virtual: true
    field :omit_headers_csv, :string, virtual: true

    # The select's mirror of `extra_body["service_tier"]`: "" is Standard (the
    # key is dropped), anything else is a tier the catalog knows.
    field :service_tier, :string, virtual: true

    belongs_to :provider, Tokengate.Providers.Provider

    has_many :api_key_links, Tokengate.Providers.ProviderModelApiKey,
      foreign_key: :provider_model_id

    has_many :api_keys, through: [:api_key_links, :api_key]

    has_many :routes, Tokengate.Providers.ModelRoute, foreign_key: :provider_model_id

    timestamps(type: :utc_datetime)
  end

  # Gateway-owned payload keys an operator override must never touch:
  # model mapping, passthrough body and usage accounting depend on them.
  @protected_body_keys ["model", "messages", "stream_options"]

  @reserved_headers ["authorization", "content-type"]

  @doc """
  Reinicia el contador del tope diario de esta oferta: el arranque pasa a ser
  AHORA, así que lo consumido hoy deja de contar contra el tope.

  No borra `request_logs` ni toca el histórico: los reportes siguen mostrando
  todo el consumo. Lo único que cambia es desde cuándo se cuenta.
  """
  def reset_daily_limit_counter(%__MODULE__{} = provider_model) do
    changeset = change(provider_model)

    if get_field(changeset, :daily_limit_unit) do
      put_change(changeset, :daily_limit_since, DateTime.utc_now() |> DateTime.truncate(:second))
    else
      add_error(changeset, :daily_limit_unit, "there is no daily cap to reset")
    end
  end

  @doc false
  def changeset(provider_model, attrs) do
    provider_model
    |> cast(attrs, [
      :upstream_model,
      :display_name,
      :model_type,
      :enabled,
      :use_default_api_key,
      :extra_body,
      :omit_body_fields,
      :omit_headers,
      :extra_body_json,
      :service_tier,
      :omit_body_fields_csv,
      :omit_headers_csv,
      :input_cost_per_million,
      :output_cost_per_million,
      :cache_cost_per_million,
      :cache_write_cost_per_million,
      :pricing_unit,
      :unit_cost,
      :max_rpm,
      :max_concurrent,
      :max_concurrent_per_user,
      :receive_timeout_ms,
      :first_token_timeout_ms,
      :best_effort_tier,
      :daily_limit_unit,
      :daily_limit_amount,
      :daily_limit_millions
    ])
    |> validate_required([
      :provider_id,
      :upstream_model,
      :model_type,
      :enabled,
      :use_default_api_key
    ])
    |> validate_inclusion(:model_type, Model.model_types())
    |> validate_inclusion(:pricing_unit, Pricing.units())
    # The form only offers the provider's own tiers; this rejects any other
    # value that reaches the changeset ("" casts to nil and is skipped).
    |> validate_inclusion(:service_tier, ServiceTiers.known_values())
    |> default_rerank_output_cost()
    |> validate_number(:max_rpm, greater_than: 0)
    |> validate_number(:max_concurrent, greater_than: 0)
    |> validate_number(:max_concurrent_per_user, greater_than: 0)
    |> validate_number(:receive_timeout_ms, greater_than: 0)
    |> validate_number(:first_token_timeout_ms, greater_than: 0)
    # Ninguna tarifa puede ser negativa: una tarifa negativa produce un costo
    # negativo, que RESTA del presupuesto del sujeto.
    |> validate_number(:input_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:output_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:cache_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:cache_write_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:unit_cost, greater_than_or_equal_to: 0)
    |> normalize_daily_limit_unit()
    |> sync_daily_limit_millions()
    |> validate_daily_limit()
    |> stamp_daily_limit_since()
    |> sync_override_fields()
    |> foreign_key_constraint(:provider_id)
    |> unique_constraint(:upstream_model,
      name: :provider_models_provider_id_upstream_model_index,
      message: "this model is already offered by this provider"
    )
  end

  @doc false
  def default_rerank_output_cost(%Ecto.Changeset{} = changeset) do
    type = get_field(changeset, :model_type)
    unit = get_field(changeset, :pricing_unit) || Pricing.default_unit_for_type(type)

    if type == "rerank" and Pricing.token_unit?(unit) and
         is_nil(get_field(changeset, :output_cost_per_million)) do
      # Rerankers never emit output tokens: CostCalculator.token_pricing/3 and
      # `pricing_state/1` require input AND output rates on token units, so a
      # rerank lane with only an input rate would otherwise book $0 (`:unpriced`).
      put_change(changeset, :output_cost_per_million, Decimal.new(0))
    else
      changeset
    end
  end

  @doc """
  Unidades válidas del tope diario de una oferta. `nil` en la columna es
  "sin tope": ni tokens ni dólares, la oferta sirve mientras el upstream
  responda.
  """
  def daily_limit_units, do: ["tokens", "usd"]

  # El select del form manda `""` cuando el operador elige "sin tope" y el
  # navegador siempre envía la opción elegida —vacía incluida—, así que el
  # blanco se normaliza a NULL aquí: la columna no guarda `""` (el CHECK de la
  # base sólo acepta `tokens`, `usd` o NULL) y la validación no lo ve como una
  # unidad inválida.
  defp normalize_daily_limit_unit(changeset) do
    case get_field(changeset, :daily_limit_unit) do
      "" -> put_change(changeset, :daily_limit_unit, nil)
      _unit -> changeset
    end
  end

  # El form pide MILLONES para los tokens (5 = 5M): el espejo manda y escribe el
  # monto en tokens. Un campo enviado y vacío limpia el tope (mismo contrato que
  # `sticky_ttl_seconds` en la ruta). Con la unidad en dólares el espejo no se
  # toca: ahí el operador escribe el monto tal cual.
  #
  # Sin unidad NO hay monto, y eso se aplica SIEMPRE — no sólo cuando llega el
  # input de millones. Al elegir "sin tope" ese input deja de renderizarse, así
  # que no viaja en los params: sin este caso, el monto del tope anterior
  # sobrevivía y la validación lo rechazaba con "must be one of: tokens, usd"
  # (el par unidad+monto quedaba a medias y no había forma de quitar el tope).
  defp sync_daily_limit_millions(changeset) do
    params = changeset.params || %{}

    submitted? =
      Map.has_key?(params, "daily_limit_millions") or Map.has_key?(params, :daily_limit_millions)

    unit = get_field(changeset, :daily_limit_unit)
    millions = get_field(changeset, :daily_limit_millions)

    cond do
      # "Sin tope" en el form: la unidad VIENE en el cambio y quedó vacía. Ahí
      # el monto anterior se va con ella (el input de millones ya no se
      # renderiza, así que no viaja y no hay quien lo limpie).
      is_nil(unit) and Map.has_key?(changeset.changes, :daily_limit_unit) ->
        put_change(changeset, :daily_limit_amount, nil)

      unit != "tokens" ->
        changeset

      not submitted? ->
        changeset

      tokens = millions_to_tokens(millions) ->
        put_change(changeset, :daily_limit_amount, tokens)

      true ->
        put_change(changeset, :daily_limit_amount, nil)
    end
  end

  # Millions → tokens, rounded to whole tokens: `5` → 5 000 000, `0.28` →
  # 280 000. Returns `nil` when the value is absent, zero or negative, which is
  # what keeps the caller's "an empty field clears the cap" contract.
  #
  # The rounding is at the token boundary on purpose: 0.0000001 million is a
  # tenth of a token, and rounding it to 0 leaves the cap at zero so
  # `validate_daily_limit/1` rejects it — turning a cap into "unlimited" (what
  # `nil` means here) would be the wrong way to answer a typo.
  defp millions_to_tokens(%Decimal{} = millions) do
    if Decimal.compare(millions, 0) == :gt do
      millions |> Decimal.mult(1_000_000) |> Decimal.round(0)
    end
  end

  defp millions_to_tokens(millions) when is_integer(millions) and millions > 0,
    do: Decimal.new(millions * 1_000_000)

  defp millions_to_tokens(_millions), do: nil

  # El tope diario es un par: unidad + monto. Sin unidad no hay monto, con
  # unidad el monto es obligatorio y positivo, y en tokens además entero (el
  # form pide millones; medio token no existe). La base refuerza la misma
  # forma con un CHECK, así que una fila escrita por fuera tampoco se cuela.
  defp validate_daily_limit(changeset) do
    unit = get_field(changeset, :daily_limit_unit)
    amount = get_field(changeset, :daily_limit_amount)

    cond do
      is_nil(unit) and is_nil(amount) ->
        changeset

      # Un monto sin unidad no es una unidad inválida: es un par a medias, y el
      # mensaje tiene que decir eso (el viejo "must be one of: tokens, usd"
      # mandaba a buscar el problema al select cuando el que sobraba era el
      # monto).
      is_nil(unit) ->
        add_error(changeset, :daily_limit_amount, "needs a unit: pick tokens or usd, or clear it")

      unit not in daily_limit_units() ->
        add_error(changeset, :daily_limit_unit, "must be one of: %{units}",
          units: Enum.join(daily_limit_units(), ", ")
        )

      is_nil(amount) ->
        add_error(changeset, :daily_limit_amount, "required when a daily limit unit is set")

      not positive_decimal?(amount) ->
        add_error(changeset, :daily_limit_amount, "must be greater than 0")

      unit == "tokens" and not whole_decimal?(amount) ->
        add_error(changeset, :daily_limit_amount, "a token limit must be a whole number")

      true ->
        changeset
    end
  end

  # El tope empieza a contar cuando el operador lo guarda, no cuando arrancó el
  # día: topar una oferta que ya quemó 4M hoy con 280k la bloquearía al instante
  # por consumo que no tenía tope. Cada cambio de unidad o monto re-estampa el
  # arranque (y quitarlo lo limpia). El corte sigue siendo la medianoche UTC.
  defp stamp_daily_limit_since(changeset) do
    if Enum.any?([:daily_limit_unit, :daily_limit_amount], &Map.has_key?(changeset.changes, &1)) do
      since =
        if get_field(changeset, :daily_limit_unit) do
          DateTime.utc_now() |> DateTime.truncate(:second)
        end

      put_change(changeset, :daily_limit_since, since)
    else
      changeset
    end
  end

  defp positive_decimal?(%Decimal{} = amount), do: Decimal.compare(amount, 0) == :gt
  defp positive_decimal?(_amount), do: false

  defp whole_decimal?(%Decimal{} = amount), do: Decimal.equal?(amount, Decimal.round(amount, 0))

  @doc """
  Keys efectivas de un `provider_model`.

  Con `use_default_api_key: true` devuelve TODAS las keys del proveedor en
  orden de cadena (`position ASC`): la herencia sirve el fallback completo del
  proveedor y la default es sólo su primera posición. Con `false` devuelve las
  keys del pool ordenadas por `position ASC`. Requiere `api_key_links:
  :api_key` y `provider: :default_api_key` preloadeados — y `:api_keys` en el
  proveedor para la rama de herencia; si la asociación no está prelada, el
  resultado se limita a la default.
  """
  @spec effective_api_keys(%__MODULE__{}) :: [Tokengate.Providers.ProviderApiKey.t()]
  def effective_api_keys(%__MODULE__{use_default_api_key: true} = provider_model) do
    case provider_model.provider do
      %Tokengate.Providers.Provider{api_keys: keys} when is_list(keys) and keys != [] ->
        Enum.sort_by(keys, & &1.position)

      %Tokengate.Providers.Provider{default_api_key: %Tokengate.Providers.ProviderApiKey{} = key} ->
        [key]

      _ ->
        []
    end
  end

  def effective_api_keys(%__MODULE__{api_key_links: links}) when is_list(links) do
    links
    |> Enum.filter(&match?(%{api_key: %Tokengate.Providers.ProviderApiKey{}}, &1))
    |> Enum.sort_by(& &1.position)
    |> Enum.map(& &1.api_key)
  end

  def effective_api_keys(_provider_model), do: []

  # -------------------------------------------------------------------
  # Estado de cobro de la oferta (lo que `CostCalculator` cobraría por ella)
  # -------------------------------------------------------------------

  # La referencia de $0: el monto que NO mueve dinero.
  @zero Decimal.new("0")

  @doc """
  El estado de cobro de UNA oferta: `:paid`, `:free` o `:unpriced`, mirando
  exclusivamente sus tarifas — sin tocar la base.

  La regla de completitud es la de `Tokengate.Proxy.CostCalculator`, y
  depende de la unidad de cobro (`Tokengate.Providers.Pricing`)— la unidad
  dice EN QUÉ se cobra, no si hay tarifa:

    * en unidades de token (`Pricing.token_unit?/1`), `token_pricing/3`
      exige `input_cost_per_million` Y `output_cost_per_million` no nulos;
      con tarifa completa es **de pago** si alguna de sus tarifas (entrada,
      salida, caché o caché de escritura) es `> 0` y **gratis** cuando las
      requeridas van explícitamente en 0;
    * en el resto, la tarifa es `unit_cost`: no nulo y `> 0` es de pago,
      no nulo y en 0 es gratis, nulo es sin precio.

  Una tarifa que falta es `:unpriced`, NUNCA gratis — clasificar sin tarifas
  como gratis es la confusión que el proyecto está desarmando.

  No mira `enabled`: quien decide si la oferta sirve tráfico y puede volver
  «de pago» es el recorredor (`Tokengate.Providers.Model.pricing_status/1`).
  """
  @spec pricing_state(%__MODULE__{} | term()) :: :paid | :free | :unpriced
  def pricing_state(%__MODULE__{} = offer) do
    unit = offer.pricing_unit || Pricing.default_unit()

    if Pricing.token_unit?(unit),
      do: token_state(offer),
      else: unit_state(offer.unit_cost)
  end

  def pricing_state(_), do: :unpriced

  # En tokens hace falta la tarifa COMPLETA (entrada + salida son los mínimos
  # cobrables; `token_pricing/3` con una sola da $0): con las dos presentes
  # cualquier monto `> 0` es cobro, y todas en cero (las requeridas, con las
  # opcionales ausentes o en cero) es gratis.
  defp token_state(offer) do
    input = offer.input_cost_per_million
    output = offer.output_cost_per_million

    if is_struct(input, Decimal) and is_struct(output, Decimal) do
      charged_any? =
        [input, output, offer.cache_cost_per_million, offer.cache_write_cost_per_million]
        |> Enum.any?(&positive?/1)

      if charged_any?, do: :paid, else: :free
    else
      :unpriced
    end
  end

  defp unit_state(%Decimal{} = cost) do
    if positive?(cost), do: :paid, else: :free
  end

  defp unit_state(_), do: :unpriced

  defp positive?(%Decimal{} = amount), do: Decimal.gt?(amount, @zero)
  defp positive?(_), do: false

  # -------------------------------------------------------------------
  # Override parsing (same rules as the retired ModelProvider)
  # -------------------------------------------------------------------

  defp sync_override_fields(changeset) do
    changeset
    |> sync_extra_body()
    # Header names are case-insensitive (normalized to lowercase); JSON
    # body keys are case-sensitive and kept as typed.
    |> sync_omit_list(:omit_body_fields_csv, :omit_body_fields, false)
    |> sync_omit_list(:omit_headers_csv, :omit_headers, true)
    |> sync_service_tier()
  end

  @doc """
  El tier que esta oferta pide al upstream (`extra_body["service_tier"]`), o
  `nil` cuando sirve en el Standard del proveedor.
  """
  def service_tier(%__MODULE__{} = provider_model) do
    get_in(provider_model.extra_body || %{}, ["service_tier"])
  end

  # The select owns the key: "" (Standard) drops it so the upstream serves its
  # default, any other value writes it. When the select is not on screen (a
  # provider with a single tier) the param never travels and `extra_body` keeps
  # whatever the operator typed in the JSON field.
  defp sync_service_tier(changeset) do
    case param_submitted?(changeset, :service_tier) do
      :not_submitted ->
        changeset

      tier when tier in [nil, ""] ->
        put_change(changeset, :extra_body, service_tier_drop(changeset))

      tier ->
        # A value outside the catalog is already reported by
        # `validate_inclusion`; it never reaches the body.
        if tier in ServiceTiers.known_values() do
          put_change(changeset, :extra_body, service_tier_merge(changeset, tier))
        else
          changeset
        end
    end
  end

  defp service_tier_merge(changeset, tier) do
    (get_field(changeset, :extra_body) || %{})
    |> Map.put("service_tier", tier)
  end

  defp service_tier_drop(changeset) do
    (get_field(changeset, :extra_body) || %{})
    |> Map.delete("service_tier")
  end

  defp sync_extra_body(changeset) do
    case param_submitted?(changeset, :extra_body_json) do
      :not_submitted ->
        changeset

      submitted ->
        case json_extra_body(submitted) do
          {:ok, map} ->
            case Enum.find(Map.keys(map), &(&1 in @protected_body_keys)) do
              nil -> put_change(changeset, :extra_body, map)
              key -> add_error(changeset, :extra_body_json, "cannot overwrite %{key}", key: key)
            end

          {:error, reason} ->
            add_error(changeset, :extra_body_json, "invalid JSON: %{reason}", reason: reason)
        end
    end
  end

  # cast/3 converts submitted "" to nil for string fields, so emptiness is
  # indistinguishable from absence via get_field/2. The raw params keep the
  # distinction: absent key = programmatic update that must not touch the
  # stored value; present-but-empty = the form field was cleared.
  defp param_submitted?(changeset, field) do
    string_key = Atom.to_string(field)
    params = changeset.params

    cond do
      Map.has_key?(params, field) -> Map.get(params, field)
      Map.has_key?(params, string_key) -> Map.get(params, string_key)
      true -> :not_submitted
    end
  end

  defp json_extra_body(json) when is_binary(json) do
    if String.trim(json) == "" do
      {:ok, %{}}
    else
      parse_json_object(json)
    end
  end

  defp json_extra_body(nil), do: {:ok, %{}}

  defp json_extra_body(other) do
    if is_map(other) and not Map.has_key?(other, :__struct__) do
      {:ok, other}
    else
      {:error, "an object was expected"}
    end
  end

  defp parse_json_object(json) do
    case Jason.decode(String.trim(json)) do
      {:ok, %{} = map} ->
        {:ok, map}

      {:ok, _other} ->
        {:error, "an object was expected"}

      {:error, %Jason.DecodeError{} = e} ->
        {:error, Exception.message(e)}
    end
  end

  defp sync_omit_list(changeset, csv_field, stored_field, downcase?) do
    case param_submitted?(changeset, csv_field) do
      :not_submitted ->
        changeset

      submitted when is_binary(submitted) ->
        items =
          submitted
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.map(fn item -> if downcase?, do: String.downcase(item), else: item end)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        cond do
          stored_field == :omit_body_fields and Enum.any?(items, &(&1 in @protected_body_keys)) ->
            blocked = Enum.find(items, &(&1 in @protected_body_keys))

            add_error(changeset, csv_field, "cannot omit %{field}", field: blocked)

          true ->
            case Enum.find(items, &(&1 in @reserved_headers)) do
              nil ->
                put_change(changeset, stored_field, items)

              reserved ->
                add_error(changeset, csv_field, "cannot omit %{field}", field: reserved)
            end
        end

      other when is_list(other) ->
        items =
          Enum.map(other, fn item -> if downcase?, do: String.downcase(item), else: item end)

        put_change(changeset, stored_field, items)
    end
  end
end
