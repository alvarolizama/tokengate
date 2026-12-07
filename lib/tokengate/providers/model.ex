defmodule Tokengate.Providers.Model do
  @moduledoc """
  A model model is a logical model name that maps to one or more
  provider-backed offers (`provider_models`) through ordered routes
  (`model_routes`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tokengate.Providers.Lab
  alias Tokengate.Providers.ProviderModel

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  # The full service surface of the gateway. Chat and embeddings route by
  # model_type; the three media services (stt, tts, image) persist their real
  # type too — `service_passthrough` passes it as the
  # routing capability, so a model registered as `stt` is only reachable from
  # the /audio/transcriptions endpoint (and vice versa). `decision` is
  # TypeSafe's System One surface: its PUBLIC endpoint is `/v1/decisions`
  # (the OpenAI Decisions shape, translated for System One providers), with
  # the chat path kept for compatibility — its own type so pickers and
  # grants distinguish it.
  @model_types ~w(llm embedding decision stt tts image)

  # Tipos donde el gateway LEE `context_window`: SmartRouter compara la ventana
  # con los tokens del prompt para descartar candidatos. En `stt`, `tts` e
  # `image` no existe: exigirlo obligaba a inventar un número que luego se
  # pintaba como "8K ctx".
  @context_window_types ~w(llm embedding decision)

  # Operator effort policy vocabulary (`models.effort_default` /
  # `effort_override`): the levels every mainstream upstream documents for
  # `reasoning_effort`. nil = no-op.
  @effort_levels ~w(low medium high)

  # Hero icon names, e.g. "hero-beaker" — same shape and same validation as a
  # lab's fallback icon.
  @icon_format ~r/^hero-[a-z0-9-]+$/

  # What the model card falls back to when it has neither a lab mark nor an
  # icon of its own (`ModelsLive` is the only reader today).
  @default_icon "hero-cpu-chip"

  # Marcas de fábrica reservadas por el gateway. `"router"` es un **alias
  # reservado del campo `model`**: `POST /v1/chat/completions` con
  # `"model": "router"` se intercepta antes de la cascada, así que una fila real
  # del catálogo con ese nombre taparía el alias. No es un `model_type` ni una
  # fila en `models`. La comparación es case-insensitive y con `trim`, porque
  # `" Router "` colisiona igual.
  @reserved_names ~w(router)

  schema "models" do
    field :name, :string
    field :context_window, :integer
    field :model_type, :string, default: "llm"
    field :guard_rails, :string
    field :prompt_cache_enabled, :boolean, default: false
    # Operator effort policy (chat models). `effort_default` substitutes a
    # client reasoning effort of `none`/`minimal` (values strict upstreams
    # reject with 400); `effort_override` replaces the client's effort
    # unconditionally. nil = no-op: the body travels as the client sent it.
    field :effort_default, :string
    field :effort_override, :string
    field :lazy_cleanup_enabled, :boolean, default: false
    field :pinned, :boolean, default: false
    # The lab that built the model, from the id's prefix (soft link to
    # `labs.key`: a lab row is not required for the model to exist).
    field :lab_key, :string
    # Fallback hero icon (`hero-cpu-chip`) for a model with no lab — or with a
    # lab that carries no mark. Operator-owned, like the lab's own `icon`; a
    # linked lab always wins in the UI.
    field :icon, :string
    # Informational market reference prices (USD per 1M tokens).
    # Display-only: CostCalculator, billing, and consumption rollups NEVER read
    # these fields — actual costs always come from upstream usage reports or
    # per-offer `provider_models` fallback pricing.
    field :market_input_price_per_1m, :decimal
    field :market_output_price_per_1m, :decimal
    field :market_cache_price_per_1m, :decimal
    field :market_price_source, :string
    field :market_price_synced_at, :utc_datetime

    has_many :routes, Tokengate.Providers.ModelRoute

    timestamps(type: :utc_datetime)
  end

  @market_price_sources ~w(models.dev manual)

  @doc false
  def changeset(model, attrs) do
    model
    |> cast(attrs, [
      :name,
      :context_window,
      :model_type,
      :guard_rails,
      :prompt_cache_enabled,
      :effort_default,
      :effort_override,
      :lazy_cleanup_enabled,
      :pinned,
      :lab_key,
      :icon,
      :market_input_price_per_1m,
      :market_output_price_per_1m,
      :market_cache_price_per_1m,
      :market_price_source,
      :market_price_synced_at
    ])
    |> validate_required([:name])
    |> validate_context_window()
    |> validate_reserved_name()
    |> validate_inclusion(:model_type, @model_types)
    |> validate_inclusion(:effort_default, @effort_levels)
    |> validate_inclusion(:effort_override, @effort_levels)
    |> validate_number(:market_input_price_per_1m, greater_than_or_equal_to: 0)
    |> validate_number(:market_output_price_per_1m, greater_than_or_equal_to: 0)
    |> validate_number(:market_cache_price_per_1m, greater_than_or_equal_to: 0)
    |> normalize_blank(:market_price_source)
    |> validate_inclusion(:market_price_source, @market_price_sources)
    |> validate_format(:icon, @icon_format,
      message: "must be a hero icon name, e.g. hero-cpu-chip"
    )
    |> normalize_icon()
    |> normalize_effort_policy()
    |> unique_constraint(:name)
  end

  @doc "True when at least one informational market price field is present."
  @spec has_market_prices?(%__MODULE__{} | map() | nil) :: boolean()
  def has_market_prices?(%__MODULE__{} = model) do
    not is_nil(model.market_input_price_per_1m) or
      not is_nil(model.market_output_price_per_1m) or
      not is_nil(model.market_cache_price_per_1m)
  end

  def has_market_prices?(_), do: false

  @doc "Valid reasoning effort levels for the operator policy"
  def effort_levels, do: @effort_levels

  @doc """
  Los tipos que declaran (y usan) un context window. El formulario esconde el
  campo para el resto y el changeset no lo exige.
  """
  def context_window_types, do: @context_window_types

  @doc """
  El estado de cobro del modelo: `:paid`, `:free`, `:unpriced` o `:mixed`,
  derivado AL INSTANTE de las ofertas (`provider_models`) de sus rutas YA
  PRECARGADAS — sin columnas guardadas (se quedan viejas en cuanto se edita
  una oferta) y sin consultar la base (el catálogo precarga
  `routes -> provider_model` en una sola query; esto lo recorre en memoria).

  Por oferta rige la MISMA regla de completitud que cobra
  `Tokengate.Proxy.CostCalculator`, con el vocabulario de
  `Tokengate.Providers.Pricing`:

    * unidad de token (`Pricing.token_unit?/1`) → tarifa completa exige
      `input_cost_per_million` Y `output_cost_per_million` no nulos;
    * cualquier otra unidad → tarifa completa es `unit_cost` no nulo
      (`Pricing.divisor/1` no entra: la unidad dice EN QUÉ se cobra, no si
      hay tarifa);
    * oferta con tarifa completa y algún monto `> 0` → `:paid`;
    * oferta con tarifa completa y TODAS las tarifas requeridas en `0` →
      `:free`;
    * oferta sin tarifa completa → `:unpriced` (una tarifa que falta no es
      una tarifa en cero).

  Sólo participan rutas HABILITADAS con ofertas HABILITADAS: una ruta o una
  oferta apagada no puede servir tráfico, así que no puede devolver «de
  pago» a un modelo (ni silenciar que el resto quedó sin precio).

    * `:unpriced` — no hay rutas habilitadas, o ninguna oferta habilitada
      tiene tarifa completa;
    * `:paid` — todas las ofertas con tarifa completa cobran algo;
    * `:free` — todas son gratis;
    * `:mixed` — conviven estados distintos (pago con gratis, pago con sin
      precio o gratis con sin precio). No se promedia: la oferta gratis no
      perdona a la que cobra ni al hueco de tarifas faltante.

  NOTA: este criterio es el del CONTRATO (habilitado de ruta y oferta); la
  tabla del catálogo además considera `active_route?/1` (key activa) y
  `ModelRoute.global_scope?/1` al resumir precios — ver
  `TokengateWeb.ModelsLive.price_summary/1`.
  """
  @spec pricing_status(%__MODULE__{} | map() | nil) :: :paid | :free | :unpriced | :mixed
  def pricing_status(%{routes: %Ecto.Association.NotLoaded{}}), do: :unpriced

  def pricing_status(%{routes: routes}) when is_list(routes) do
    routes
    |> Enum.filter(&match?(%{enabled: true}, &1))
    |> Enum.flat_map(fn
      %{provider_model: %ProviderModel{enabled: true} = offer} ->
        [ProviderModel.pricing_state(offer)]

      _ ->
        []
    end)
    |> Enum.uniq()
    |> case do
      [] -> :unpriced
      [state] -> state
      _distinct_states -> :mixed
    end
  end

  def pricing_status(_), do: :unpriced

  @doc """
  ¿La ventana de este modelo se anuncia en la UI?

  Se pregunta por el TIPO, no por el valor: una fila histórica de audio o
  imagen puede traer un número guardado de antes de que el campo fuera opcional,
  y anunciarlo en un modelo que no lo usa es ruido (o peor, una promesa falsa).
  """
  @spec uses_context_window?(map()) :: boolean()
  def uses_context_window?(%{} = model) do
    Map.get(model, :model_type) in @context_window_types and
      not is_nil(Map.get(model, :context_window))
  end

  def uses_context_window?(_), do: false

  @doc "List of valid model types"
  def model_types, do: @model_types

  @doc "The generic glyph of a model with no mark of its own (`hero-cpu-chip`)."
  def default_icon, do: @default_icon

  @doc """
  True when `name` is a reserved gateway alias (`"router"`, case-insensitive
  and trimmed).

  Public because the catalogue admin and the proxy both need the same answer
  about the same string — a second copy of the rule would drift.
  """
  @spec reserved_name?(term()) :: boolean()
  def reserved_name?(name) when is_binary(name),
    do: String.downcase(String.trim(name)) in @reserved_names

  def reserved_name?(_), do: false

  @doc "The aliases reserved by the gateway (never a row in `models`)."
  def reserved_names, do: @reserved_names

  @doc """
  The mark to render next to a model: its lab's mark when the lab is linked and
  known, else the model's own `icon`, else the generic one.

  `labs_by_key` is a `%{lab_key => %Lab{}}` index, so the caller resolves the
  soft link once instead of a query per row. A `lab_key` whose lab row does not
  exist (the link is soft) is not an error: the model falls back to its own
  icon.

      iex> lab = %Tokengate.Providers.Lab{key: "openai", logo_url: "https://x/o.svg"}
      iex> Tokengate.Providers.Model.mark(%Tokengate.Providers.Model{lab_key: "openai"}, %{"openai" => lab})
      {:logo, "https://x/o.svg"}

      iex> Tokengate.Providers.Model.mark(%Tokengate.Providers.Model{icon: "hero-fire"}, %{})
      {:icon, "hero-fire"}

      iex> Tokengate.Providers.Model.mark(%Tokengate.Providers.Model{}, %{})
      {:icon, "hero-cpu-chip"}
  """
  @spec mark(%__MODULE__{}, map() | nil) :: {:logo, String.t()} | {:icon, String.t()}
  def mark(%__MODULE__{} = model, labs_by_key) do
    case Map.get(labs_by_key || %{}, model.lab_key) do
      %Lab{} = lab -> Lab.mark(lab)
      _ -> {:icon, model.icon || @default_icon}
    end
  end

  # La ventana se exige SÓLO donde se lee (chat, embeddings, decisiones). Un
  # modelo de audio o imagen no tiene ventana: pedirla producía un número
  # inventado que además se anunciaba en la UI.
  defp validate_context_window(changeset) do
    if get_field(changeset, :model_type) in @context_window_types do
      validate_required(changeset, [:context_window])
    else
      changeset
    end
  end

  # El alias reservado se rechaza por nombre, sin importar mayúsculas ni
  # espacios: es la única forma de que ninguna fila del catálogo tape el alias
  # del router en la cascada.
  defp validate_reserved_name(changeset) do
    if reserved_name?(get_field(changeset, :name)) do
      add_error(
        changeset,
        :name,
        "is reserved by the gateway for the SmartRouter alias and cannot be a model name"
      )
    else
      changeset
    end
  end

  # An empty icon means "no fallback chosen": store nil, so "unset" has exactly
  # one representation and the UI can fall back to the default (same rule as
  # `Lab.normalize_icon/1`).
  defp normalize_icon(changeset) do
    case get_change(changeset, :icon) do
      nil -> changeset
      "" -> put_change(changeset, :icon, nil)
      icon -> put_change(changeset, :icon, String.trim(icon))
    end
  end

  # An empty effort policy means "not configured": store nil, so "unset" has
  # exactly one representation (the form's select prompt submits ""). Same
  # rule as `normalize_icon/1`.
  defp normalize_effort_policy(changeset) do
    for field <- [:effort_default, :effort_override], reduce: changeset do
      cs -> normalize_blank(cs, field)
    end
  end

  defp normalize_blank(changeset, field) do
    case get_change(changeset, field) do
      "" -> put_change(changeset, field, nil)
      value when is_binary(value) -> put_change(changeset, field, String.trim(value))
      _ -> changeset
    end
  end
end
