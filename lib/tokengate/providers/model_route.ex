defmodule Tokengate.Providers.ModelRoute do
  @moduledoc """
  Ruteo de un alias (`models`) hacia una oferta upstream (`provider_models`).

  Antes esto era una sola tabla (`model_providers`) que mezclaba definición
  upstream y ruteo. Ahora el ruteo vive aquí: prioridad, enabled y scope.

  ## Scope exclusivo

    * sin destinos — **global**: visible para todo consumidor con acceso al
      modelo.
    * destinos de tipo `member` — sólo esos usuarios.
    * destinos de tipo `group` — sólo los miembros de esos perfiles.
    * destinos de tipo `service` — sólo esos servicios.

  Los destinos de una ruta son todos del MISMO tipo y viven en
  `model_route_targets` (una ruta puede servir a varios perfiles). Las tres
  columnas `exclusive_to_*_id` son el espejo del PRIMER destino: lo único que
  necesita `scope/1`, que es puro y no preloadea.

  Un destino puede montar VARIAS ofertas — su cadena de fallback, ordenada por
  `priority` — pero una misma oferta no se repite en el mismo destino; en
  global tampoco se repite la oferta.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tokengate.Providers.{Model, ProviderModel}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @scopes ~w(global member group service router)

  schema "model_routes" do
    field :priority, :integer, default: 1
    field :enabled, :boolean, default: true
    field :sticky_ttl_ms, :integer

    # Gate de demanda: la ruta sólo sirve a quien trae más de
    # `demand_min_requests` requests en el último minuto (y, si está puesto,
    # más de `demand_min_tokens` tokens). `nil` en `demand_min_requests` = la
    # ruta no tiene gate y sirve como siempre. Al calificar, el sujeto queda
    # con un lease de `demand_lease_seconds`; al vencer se re-evalúa el último
    # minuto en vez de re-evaluar cada request.
    field :demand_min_requests, :integer
    field :demand_min_tokens, :integer
    field :demand_lease_seconds, :integer
    # Mirror in seconds for the form.
    field :sticky_ttl_seconds, :integer, virtual: true
    field :scope, :string, virtual: true, default: "global"
    # Tipo de scope persistido (`global | group | member | service | router`).
    # `scope` es el espejo del form; éste es el que manda.
    field :exclusive_scope, :string, default: "global"

    # Destinos que manda el form (multi-select). Se guardan en
    # `model_route_targets`; este campo sólo transporta el params.
    field :target_ids, {:array, :string}, virtual: true, default: []

    belongs_to :model, Model
    belongs_to :provider_model, ProviderModel
    belongs_to :exclusive_to_group, Tokengate.Accounts.Group
    belongs_to :exclusive_to_group_member, Tokengate.Accounts.GroupMember
    belongs_to :exclusive_to_service, Tokengate.Accounts.Service

    has_many :targets, Tokengate.Providers.ModelRouteTarget, on_replace: :delete

    timestamps(type: :utc_datetime)
  end

  @doc false
  def changeset(route, attrs) do
    {attrs, model_ref, provider_model_ref} = extract_refs(attrs)

    route
    |> cast(attrs, [
      :model_id,
      :provider_model_id,
      :priority,
      :enabled,
      :sticky_ttl_ms,
      :sticky_ttl_seconds,
      :demand_min_requests,
      :demand_min_tokens,
      :demand_lease_seconds,
      :scope,
      :target_ids,
      :exclusive_to_group_id,
      :exclusive_to_group_member_id,
      :exclusive_to_service_id
    ])
    |> validate_required([:model_id, :provider_model_id, :priority, :enabled])
    # 0 is the floor: a negative priority on a global row would jump the scope
    # tier and outrank an exclusive route.
    |> validate_number(:priority, greater_than_or_equal_to: 0)
    |> validate_number(:sticky_ttl_ms,
      greater_than_or_equal_to: 1_000,
      less_than_or_equal_to: 24 * 60 * 60 * 1000
    )
    |> validate_number(:sticky_ttl_seconds,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 24 * 60 * 60
    )
    |> validate_number(:demand_min_requests,
      greater_than: 0,
      less_than_or_equal_to: 100_000
    )
    |> validate_number(:demand_min_tokens, greater_than: 0)
    |> validate_number(:demand_lease_seconds,
      greater_than: 0,
      less_than_or_equal_to: 24 * 60 * 60
    )
    |> normalize_targets()
    |> validate_model_type_match(model_ref, provider_model_ref)
    |> sync_sticky_ttl_fields()
    |> sync_demand_fields()
    |> foreign_key_constraint(:model_id)
    |> foreign_key_constraint(:provider_model_id)
    |> foreign_key_constraint(:exclusive_to_group_id)
    |> foreign_key_constraint(:exclusive_to_group_member_id)
    |> foreign_key_constraint(:exclusive_to_service_id)
    |> unique_constraint([:model_id, :provider_model_id],
      name: :model_routes_global_unique_index,
      message: "this provider model is already a global route for the model"
    )
    |> unique_constraint([:model_id, :provider_model_id],
      name: :model_routes_router_unique_index,
      message: "this provider model is already the SmartRouter route for the model"
    )
    |> unique_constraint([:exclusive_to_group_id, :model_id, :provider_model_id],
      name: :model_routes_group_exclusive_offer_unique_index,
      message: "this offer is already routed to this profile"
    )
    |> unique_constraint([:exclusive_to_group_member_id, :model_id, :provider_model_id],
      name: :model_routes_member_exclusive_offer_unique_index,
      message: "this offer is already routed to this user"
    )
    |> unique_constraint([:exclusive_to_service_id, :model_id, :provider_model_id],
      name: :model_routes_service_exclusive_offer_unique_index,
      message: "this offer is already routed to this service"
    )
  end

  @doc "List of valid scopes"
  def scopes, do: @scopes

  @default_demand_min_requests 10
  @default_demand_lease_seconds 300

  @doc """
  ¿La ruta tiene gate de demanda? Es la presencia de `demand_min_requests`: sin
  ella la ruta sirve como siempre y esta funcionalidad no existe para ella.
  """
  @spec demand?(map()) :: boolean()
  def demand?(route) when is_map(route), do: not is_nil(Map.get(route, :demand_min_requests))

  @doc """
  La condición de demanda, en un mapa listo para el gate, o `nil` si la ruta no
  tiene una.

    * `:min_requests` — requests en el último minuto que el sujeto debe SUPERAR
      (la comparación es estricta: `> 10` no incluye 10).
    * `:min_tokens` — mínimo opcional de tokens en el mismo minuto; `nil` = no
      aplica.
    * `:lease_seconds` — lo que dura la calificación antes de volver a mirar.
  """
  @spec demand_config(map()) ::
          nil
          | %{
              min_requests: pos_integer(),
              min_tokens: pos_integer() | nil,
              lease_seconds: pos_integer()
            }
  def demand_config(route) when is_map(route) do
    requests = Map.get(route, :demand_min_requests)

    if is_nil(requests) do
      nil
    else
      %{
        min_requests: requests,
        min_tokens: Map.get(route, :demand_min_tokens),
        lease_seconds: Map.get(route, :demand_lease_seconds) || @default_demand_lease_seconds
      }
    end
  end

  @doc """
  El scope de una ruta, en una sola lectura: `:member`, `:group`, `:service` o
  `:global`.
  """
  @spec scope(map()) :: :global | :member | :group | :service | :router
  def scope(route) when is_map(route) do
    case Map.get(route, :exclusive_scope) do
      kind when is_binary(kind) -> safe_scope(kind)
      _ -> legacy_scope(route)
    end
  end

  defp safe_scope("member"), do: :member
  defp safe_scope("group"), do: :group
  defp safe_scope("service"), do: :service
  defp safe_scope("router"), do: :router
  defp safe_scope(_kind), do: :global

  # Filas leídas antes de existir la columna (o structs armados a mano).
  defp legacy_scope(route) do
    cond do
      not is_nil(Map.get(route, :exclusive_to_group_member_id)) -> :member
      not is_nil(Map.get(route, :exclusive_to_group_id)) -> :group
      not is_nil(Map.get(route, :exclusive_to_service_id)) -> :service
      true -> :global
    end
  end

  @doc """
  True cuando la ruta sólo aplica a peticiones que decidió el SmartRouter: la
  oferta que el operador amarró al modelo para cuando el ruteador lo elige.
  """
  @spec router_scope?(map()) :: boolean()
  def router_scope?(route) when is_map(route), do: scope(route) == :router

  @doc "True cuando la ruta sirve a cualquier consumidor con acceso al modelo."
  @spec global_scope?(map()) :: boolean()
  def global_scope?(route) when is_map(route), do: scope(route) == :global

  @doc """
  Todos los destinos de la ruta, como ids. Es la lista autoritativa cuando la
  asociación viene preloadeada; si no, cae al espejo de un solo destino.
  """
  @spec target_ids(map()) :: [binary()]
  def target_ids(route) when is_map(route) do
    case Map.get(route, :targets) do
      targets when is_list(targets) -> Enum.map(targets, & &1.target_id)
      _ -> mirrored_target_ids(route)
    end
  end

  defp mirrored_target_ids(route) do
    [
      Map.get(route, :exclusive_to_group_member_id),
      Map.get(route, :exclusive_to_group_id),
      Map.get(route, :exclusive_to_service_id)
    ]
    |> Enum.reject(&is_nil/1)
  end

  # Un modelo sólo puede rutear hacia ofertas de SU tipo: un alias `llm` no
  # puede montar un `upstream_model` de imagen. La comparación corre cuando el
  # caller pasa los structs (o vienen preloadeados en la fila).
  defp validate_model_type_match(changeset, model_ref, provider_model_ref) do
    model = struct_or_nil(model_ref) || association(changeset, :model)
    provider_model = struct_or_nil(provider_model_ref) || association(changeset, :provider_model)

    with %Model{model_type: model_type} <- model,
         %ProviderModel{model_type: provider_model_type} <- provider_model,
         true <- is_binary(model_type) and is_binary(provider_model_type),
         false <- model_type == provider_model_type do
      add_error(
        changeset,
        :provider_model_id,
        "model type mismatch: the model is %{model_type} and the provider model is %{pm_type}",
        model_type: model_type,
        pm_type: provider_model_type
      )
    else
      _ -> changeset
    end
  end

  # `%{model: %Model{}, provider_model: %ProviderModel{}}` is accepted beside
  # the ids so callers can express the type check without a second query.
  defp extract_refs(attrs) when is_map(attrs) do
    model = struct_or_nil(Map.get(attrs, :model) || Map.get(attrs, "model"))

    provider_model =
      struct_or_nil(Map.get(attrs, :provider_model) || Map.get(attrs, "provider_model"))

    # The structs are not params: they only feed the type check. The ids are
    # written in ONE key style — `cast/3` rejects maps that mix atom and string
    # keys.
    attrs = Map.drop(attrs, [:model, "model", :provider_model, "provider_model"])
    string_keys? = Enum.any?(Map.keys(attrs), &is_binary/1)

    attrs =
      attrs
      |> maybe_put_id(:model_id, model, string_keys?)
      |> maybe_put_id(:provider_model_id, provider_model, string_keys?)

    {attrs, model, provider_model}
  end

  defp extract_refs(attrs), do: {attrs, nil, nil}

  defp maybe_put_id(attrs, _key, nil, _string_keys?), do: attrs

  defp maybe_put_id(attrs, key, %{id: id}, string_keys?) do
    Map.put(attrs, if(string_keys?, do: Atom.to_string(key), else: key), id)
  end

  defp struct_or_nil(%Model{} = model), do: model
  defp struct_or_nil(%ProviderModel{} = provider_model), do: provider_model
  defp struct_or_nil(_), do: nil

  defp association(changeset, field) do
    case Map.get(changeset.changes, field) || Map.get(changeset.data, field) do
      %Model{} = model -> model
      %ProviderModel{} = provider_model -> provider_model
      _ -> nil
    end
  end

  # Normaliza los destinos y deja las tres columnas de la ruta como espejo del
  # PRIMER destino: `scope/1` es puro y las lee sin preload, mientras el
  # conjunto completo vive en `model_route_targets`.
  defp normalize_targets(changeset) do
    type = target_type(changeset)
    ids = submitted_target_ids(changeset) |> Enum.uniq()

    changeset
    |> validate_single_scope_choice()
    |> put_change(:scope, type)
    |> put_change(:exclusive_scope, type)
    |> put_change(:target_ids, ids)
    |> put_target_mirror(type, ids)
    |> validate_targets(type, ids)
  end

  # Un caller viejo puede mandar dos columnas de exclusividad a la vez (el form
  # ya no las usa): sólo cabe un tipo por ruta, así que se avisa en vez de dejar
  # que una gane en silencio.
  defp validate_single_scope_choice(changeset) do
    picked =
      Enum.count(
        [:exclusive_to_group_member_id, :exclusive_to_group_id, :exclusive_to_service_id],
        &(not is_nil(get_change(changeset, &1)))
      )

    if picked > 1 do
      add_error(
        changeset,
        :exclusive_to_group_member_id,
        "only one exclusive scope can be assigned at a time"
      )
    else
      changeset
    end
  end

  # El tipo lo manda el form (`scope`). Al editar sin mandarlo, se deduce de las
  # columnas que ya tenía la fila.
  defp target_type(changeset) do
    case get_change(changeset, :scope) do
      type when type in @scopes -> type
      _ -> legacy_type(changeset)
    end
  end

  defp legacy_type(changeset) do
    cond do
      get_field(changeset, :exclusive_to_group_member_id) != nil ->
        "member"

      get_field(changeset, :exclusive_to_group_id) != nil ->
        "group"

      get_field(changeset, :exclusive_to_service_id) != nil ->
        "service"

      true ->
        case get_field(changeset, :exclusive_scope) do
          kind when kind in @scopes -> kind
          _ -> "global"
        end
    end
  end

  # El multi-select llega como lista; los callers viejos (y las pruebas) siguen
  # mandando un solo id en la columna de su tipo.
  defp submitted_target_ids(changeset) do
    case get_field(changeset, :target_ids) do
      ids when is_list(ids) and ids != [] ->
        Enum.reject(ids, &(&1 in [nil, ""]))

      _ ->
        case legacy_type(changeset) do
          "member" -> [get_field(changeset, :exclusive_to_group_member_id)]
          "group" -> [get_field(changeset, :exclusive_to_group_id)]
          "service" -> [get_field(changeset, :exclusive_to_service_id)]
          _ -> []
        end
        |> Enum.reject(&is_nil/1)
    end
  end

  defp put_target_mirror(changeset, type, ids) do
    first = List.first(ids)

    changeset
    |> put_change(:exclusive_to_group_id, if(type == "group", do: first))
    |> put_change(:exclusive_to_group_member_id, if(type == "member", do: first))
    |> put_change(:exclusive_to_service_id, if(type == "service", do: first))
  end

  defp validate_targets(changeset, type, [] = _ids) do
    if type in ["global", "router"] do
      changeset
    else
      add_error(changeset, :target_ids, "pick at least one target for this scope")
    end
  end

  defp validate_targets(changeset, type, _ids) when type in ["global", "router"] do
    add_error(changeset, :target_ids, "a %{scope} route takes no target", scope: type)
  end

  defp validate_targets(changeset, _type, ids) do
    if Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) do
      changeset
    else
      add_error(changeset, :target_ids, "contains an invalid id")
    end
  end

  # The form submits seconds; the stored column is ms. A submitted (even
  # empty) field owns the value: clearing it means NULL = config default.
  defp sync_sticky_ttl_fields(changeset) do
    params = changeset.params || %{}

    submitted? =
      Map.has_key?(params, "sticky_ttl_seconds") or Map.has_key?(params, :sticky_ttl_seconds)

    seconds = get_field(changeset, :sticky_ttl_seconds)
    ms = get_field(changeset, :sticky_ttl_ms)

    ms_value =
      cond do
        submitted? and is_integer(seconds) -> seconds * 1000
        submitted? -> nil
        true -> ms
      end

    changeset = put_change(changeset, :sticky_ttl_ms, ms_value)

    if is_integer(ms_value) do
      put_change(changeset, :sticky_ttl_seconds, div(ms_value, 1000))
    else
      changeset
    end
  end

  # El gate se prende con la presencia de `demand_min_requests`; los otros dos
  # campos son opcionales y tienen default. Se rellenan sólo si el gate está
  # prendido y el campo vino vacío: así "requests = 10" y "lease = 5 min" son el
  # punto de partida del operador, no un valor invisible que aparece en la base.
  #
  # Ojo con el orden: si el operador sólo escribe el mínimo de tokens, el gate
  # se prende igual y toma el default de requests (10). Es lo que espera: pidió
  # "al menos estos tokens" y el umbral de requests no puede ser "ninguno".
  defp sync_demand_fields(changeset) do
    requests = get_field(changeset, :demand_min_requests)
    tokens = get_field(changeset, :demand_min_tokens)
    lease = get_field(changeset, :demand_lease_seconds)

    if is_nil(requests) and is_nil(tokens) do
      changeset
    else
      changeset
      |> fill_demand_default(:demand_min_requests, requests, @default_demand_min_requests)
      |> fill_demand_default(:demand_lease_seconds, lease, @default_demand_lease_seconds)
    end
  end

  defp fill_demand_default(changeset, field, current, default) do
    if is_nil(current), do: put_change(changeset, field, default), else: changeset
  end
end
