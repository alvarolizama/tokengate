defmodule Tokengate.Providers.ModelRoute do
  @moduledoc """
  Ruteo de un alias (`models`) hacia una oferta upstream (`provider_models`).

  Antes esto era una sola tabla (`model_providers`) que mezclaba definición
  upstream y ruteo. Ahora el ruteo vive aquí: prioridad, enabled y scope.

  ## Scope exclusivo

    * `nil` / `nil` / `nil` — **global**: visible para todo consumidor con
      acceso al modelo.
    * `exclusive_to_group_member_id` — sólo ese miembro.
    * `exclusive_to_group_id` — sólo los miembros de ese grupo.
    * `exclusive_to_service_id` — sólo ese servicio.

  Las exclusividades son mutuamente excluyentes (la DB lo repite con
  `model_routes_exclusive_scope_check`). Hay a lo sumo UNA ruta exclusiva por
  (modelo, target), y una sola global por (modelo, oferta), garantizado por
  índices únicos parciales.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tokengate.Providers.{Model, ProviderModel}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @scopes ~w(global member group service)

  schema "model_routes" do
    field :priority, :integer, default: 1
    field :enabled, :boolean, default: true
    field :sticky_ttl_ms, :integer
    # Mirror in seconds for the form.
    field :sticky_ttl_seconds, :integer, virtual: true
    field :scope, :string, virtual: true, default: "global"

    belongs_to :model, Model
    belongs_to :provider_model, ProviderModel
    belongs_to :exclusive_to_group, Tokengate.Accounts.Group
    belongs_to :exclusive_to_group_member, Tokengate.Accounts.GroupMember
    belongs_to :exclusive_to_service, Tokengate.Accounts.Service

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
      :exclusive_to_group_id,
      :exclusive_to_group_member_id,
      :exclusive_to_service_id
    ])
    |> validate_required([:model_id, :provider_model_id, :priority, :enabled])
    # 0 is the floor: -1 is reserved at runtime for exclusive routes, so a
    # configured negative priority on a global row would outrank an exclusive.
    |> validate_number(:priority, greater_than_or_equal_to: 0)
    |> validate_number(:sticky_ttl_ms,
      greater_than_or_equal_to: 1_000,
      less_than_or_equal_to: 24 * 60 * 60 * 1000
    )
    |> validate_number(:sticky_ttl_seconds,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 24 * 60 * 60
    )
    |> validate_exclusive_scope()
    |> validate_model_type_match(model_ref, provider_model_ref)
    |> sync_sticky_ttl_fields()
    |> sync_scope_field()
    |> foreign_key_constraint(:model_id)
    |> foreign_key_constraint(:provider_model_id)
    |> foreign_key_constraint(:exclusive_to_group_id)
    |> foreign_key_constraint(:exclusive_to_group_member_id)
    |> foreign_key_constraint(:exclusive_to_service_id)
    |> unique_constraint([:model_id, :provider_model_id],
      name: :model_routes_global_unique_index,
      message: "this provider model is already a global route for the model"
    )
    |> unique_constraint(:exclusive_to_group_id,
      name: :model_routes_group_exclusive_target_unique_index,
      message: "this model already has an exclusive route for this group (only one is allowed)"
    )
    |> unique_constraint(:exclusive_to_group_member_id,
      name: :model_routes_member_exclusive_target_unique_index,
      message: "this model already has an exclusive route for this user (only one is allowed)"
    )
    |> unique_constraint(:exclusive_to_service_id,
      name: :model_routes_service_exclusive_target_unique_index,
      message: "this model already has an exclusive route for this service (only one is allowed)"
    )
  end

  @doc "List of valid scopes"
  def scopes, do: @scopes

  @doc """
  El scope de una ruta, en una sola lectura: `:member`, `:group`, `:service` o
  `:global`.
  """
  @spec scope(map()) :: :global | :member | :group | :service
  def scope(route) when is_map(route) do
    cond do
      not is_nil(Map.get(route, :exclusive_to_group_member_id)) -> :member
      not is_nil(Map.get(route, :exclusive_to_group_id)) -> :group
      not is_nil(Map.get(route, :exclusive_to_service_id)) -> :service
      true -> :global
    end
  end

  @doc "True cuando la ruta sirve a cualquier consumidor con acceso al modelo."
  @spec global_scope?(map()) :: boolean()
  def global_scope?(route) when is_map(route), do: scope(route) == :global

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

  defp validate_exclusive_scope(changeset) do
    member_id = get_field(changeset, :exclusive_to_group_member_id)
    group_id = get_field(changeset, :exclusive_to_group_id)
    service_id = get_field(changeset, :exclusive_to_service_id)
    set = Enum.count([member_id, group_id, service_id], &(&1 != nil))

    if set > 1 do
      add_error(
        changeset,
        :exclusive_to_group_member_id,
        "only one exclusive scope can be assigned at a time"
      )
    else
      changeset
    end
  end

  defp sync_scope_field(changeset) do
    member_id = get_field(changeset, :exclusive_to_group_member_id)
    group_id = get_field(changeset, :exclusive_to_group_id)
    service_id = get_field(changeset, :exclusive_to_service_id)

    scope =
      cond do
        member_id != nil -> "member"
        group_id != nil -> "group"
        service_id != nil -> "service"
        true -> "global"
      end

    put_change(changeset, :scope, scope)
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
end
