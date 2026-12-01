defmodule Tokengate.Providers.ModelProvider do
  @moduledoc """
  Joins a Model to a Credential, specifying the actual model name
  at the provider (`provider_model`), priority for routing, and
  enabled flag.

  Each row pins ONE source of credentials: a single credential
  (`credential_id`) or a credential pool (`pool_id`) — never both, never
  neither. That lets a model mount N keys of the same provider as one lane
  that rotates between them, with the lane still owning priority, price and
  scope. The XOR is enforced in the DB (`model_providers_one_source_check`)
  and mirrored here by `validate_credential_source/1`.

  ## Exclusive scope

  A model_provider can be scoped to serve only specific consumers:

    * `nil` / `nil` — **global**: available to all group members with access.
    * `exclusive_to_group_member_id` set — **member exclusive**: only the
      specified group member sees this provider for the model.
    * `exclusive_to_group_id` set — **group exclusive**: only members of
      the specified group see this provider for the model.
    * `exclusive_to_service_id` set — **service exclusive**: only the
      specified service sees this provider for the model.

  The exclusive fields are mutually exclusive — you cannot set more than
  one. A credential can be used across different models.

  **One exclusive per (model, target).** For a given model there is at most
  ONE exclusive row per group, per member and per service — enforced by
  partial unique indexes (`*_exclusive_target_unique_index`). Trying to add
  a second exclusive for the same target errors out, even with a different
  credential. The global scope is unbounded (only the same credential for
  the same model is rejected).

  ## Routing order with several exclusives

  Exclusive rows are injected `priority: -1` at selection time, so they
  always outrank global rows. Among exclusives the effective order is:

    1. member-exclusive before group-exclusive (`ORDER BY
       exclusive_to_group_member_id ASC NULLS LAST` — a nil group member id
       sorts last, so the member row wins);
    2. within the same level, the configured `priority` ASC;
    3. final tiebreaker: `credential_id` ASC (deterministic, so sticky
       routing doesn't flip between equally-ranked providers).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tokengate.Providers.Pricing

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @scopes ~w(global member group service)

  schema "model_providers" do
    field :provider_model, :string
    field :priority, :integer
    field :enabled, :boolean, default: true
    field :sticky_ttl_ms, :integer
    # Manual pricing fallback (USD per the lane's token unit — see
    # `pricing_unit`: 1M for `per_1m_tokens`, 1K for `per_1k_tokens`). Used
    # when the upstream doesn't report a cost (e.g. LiteLLM streaming).
    # NULL = not set.
    #
    # These are the PARAMETERS OF THE TOKEN UNIT: they only mean anything
    # when `pricing_unit` is `per_1m_tokens` (or `per_1k_tokens`). A lane priced
    # per image/second/character uses `unit_cost` instead — see
    # `Tokengate.Providers.Pricing`.
    field :input_cost_per_million, :decimal
    field :output_cost_per_million, :decimal
    field :cache_cost_per_million, :decimal
    # Premium for tokens WRITTEN into the prompt cache
    # (`cache_creation_tokens`, from `prompt_tokens_details.cache_write_tokens`).
    # Optional: NULL keeps the historical formula (writes unbilled). Charged
    # only when the call reports creation tokens > 0, and added on top of the
    # prompt — the normalized counter is distinct, never a subset to subtract.
    field :cache_write_cost_per_million, :decimal
    # La unidad en la que ESTE lane cobra, y su precio por unidad. La unidad por
    # defecto es la de siempre (tokens por millón), así que un row que no la
    # toque se comporta exactamente como antes. El vocabulario es cerrado y vive
    # en `Pricing.units/0`.
    field :pricing_unit, :string, default: "per_1m_tokens"
    field :unit_cost, :decimal
    # Virtual mirror of `sticky_ttl_ms` in seconds — exposed to the LiveView
    # form so operators can type `900` instead of `900_000`. Synced by
    # `sync_sticky_ttl_fields/1` before saving.
    field :sticky_ttl_seconds, :integer, virtual: true
    # Per-upstream request overrides (defaults are no-ops):
    #   * extra_body — JSON merged into the upstream request body (e.g.
    #     Fireworks' `{"service_tier": "priority"}` serving-path opt-in).
    #   * omit_body_fields — keys stripped from the upstream body (e.g.
    #     Fireworks 400s on the OpenRouter-style `session_id` hint).
    #   * omit_headers — forwarded headers NOT sent to this upstream.
    #     Never applies to authorization / content-type.
    field :extra_body, :map, default: %{}
    field :omit_body_fields, {:array, :string}, default: []
    field :omit_headers, {:array, :string}, default: []
    # Form fields for the per-upstream overrides. The LiveView form submits
    # free text (JSON string for extra_body, comma-separated lists for the
    # omit fields); these virtual fields mirror the stored ones the same
    # way sticky_ttl_seconds mirrors sticky_ttl_ms. Programmatic writes may
    # set the real fields directly.
    field :extra_body_json, :string, virtual: true
    # Fireworks' serving-path opt-in checkbox; mirrors extra_body["service_tier"].
    # Only rendered for fireworks-backed model_providers in the admin form.
    # Defaults to CHECKED: priority is the recommended serving path (higher
    # reliability; the premium is per-model and usually small vs. a failed
    # request). The stored value is extra_body — this default only shapes the
    # unchecked form, and an explicit param always wins.
    field :service_tier_priority, :boolean, virtual: true, default: true
    field :omit_body_fields_csv, :string, virtual: true
    field :omit_headers_csv, :string, virtual: true
    field :scope, :string, virtual: true, default: "global"

    belongs_to :model, Tokengate.Providers.Model
    belongs_to :credential, Tokengate.Providers.Credential
    belongs_to :pool, Tokengate.Providers.CredentialPool
    belongs_to :exclusive_to_group_member, Tokengate.Accounts.GroupMember
    belongs_to :exclusive_to_group, Tokengate.Accounts.Group
    belongs_to :exclusive_to_service, Tokengate.Accounts.Service

    timestamps(type: :utc_datetime)
  end

  # Gateway-owned payload keys an operator override must never touch:
  # model mapping, passthrough body and usage accounting depend on them.
  @protected_body_keys ["model", "messages", "stream_options"]

  @doc """
  El scope de un lane, en una sola lectura: `:member`, `:group`, `:service` o
  `:global`. El esquema garantiza que sólo una exclusividad puede venir puesta
  (`validate_exclusive_scope/1`), así que el orden es sólo desempate.
  """
  @spec scope(map()) :: :global | :member | :group | :service
  def scope(lane) when is_map(lane) do
    cond do
      not is_nil(Map.get(lane, :exclusive_to_group_member_id)) -> :member
      not is_nil(Map.get(lane, :exclusive_to_group_id)) -> :group
      not is_nil(Map.get(lane, :exclusive_to_service_id)) -> :service
      true -> :global
    end
  end

  @doc """
  True cuando el lane sirve a cualquier consumidor con acceso al modelo (las
  tres exclusividades vacías).

  Es el filtro del precio de referencia: un lane exclusivo puede tener tarifa
  negociada para un perfil, miembro o servicio, y esa tarifa no es la que paga
  el consumidor común.
  """
  @spec global_scope?(map()) :: boolean()
  def global_scope?(lane) when is_map(lane), do: scope(lane) == :global

  @doc false
  def changeset(model_provider, attrs) do
    model_provider
    |> cast(attrs, [
      :model_id,
      :credential_id,
      :pool_id,
      :provider_model,
      :priority,
      :enabled,
      :sticky_ttl_ms,
      :sticky_ttl_seconds,
      :extra_body,
      :omit_body_fields,
      :omit_headers,
      :extra_body_json,
      :service_tier_priority,
      :omit_body_fields_csv,
      :omit_headers_csv,
      :input_cost_per_million,
      :output_cost_per_million,
      :cache_cost_per_million,
      :cache_write_cost_per_million,
      :pricing_unit,
      :unit_cost,
      :exclusive_to_group_member_id,
      :exclusive_to_group_id,
      :exclusive_to_service_id
    ])
    |> validate_required([:model_id, :provider_model, :enabled])
    # Exactamente una fuente por lane: una credencial o un pool, espejo del
    # CHECK `num_nonnulls(credential_id, pool_id) = 1`.
    |> validate_credential_source()
    # 0 is the floor: -1 is reserved at runtime for exclusive providers
    # (Router.inject_exclusive_priority/1), so a configured negative priority
    # on a global row would outrank an exclusive one.
    |> validate_number(:priority, greater_than_or_equal_to: 0)
    |> validate_number(:sticky_ttl_ms,
      greater_than_or_equal_to: 1_000,
      less_than_or_equal_to: 24 * 60 * 60 * 1000
    )
    |> validate_number(:sticky_ttl_seconds,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: 24 * 60 * 60
    )
    |> validate_inclusion(:pricing_unit, Pricing.units())
    # Ninguna tarifa puede ser negativa: una tarifa negativa produce un costo
    # negativo, que RESTA del presupuesto del sujeto y del contador durable
    # (crédito regalado). `min="0"` en el formulario es sólo display: un submit
    # forjado o una escritura programática lo saltan.
    |> validate_number(:input_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:output_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:cache_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:cache_write_cost_per_million, greater_than_or_equal_to: 0)
    |> validate_number(:unit_cost, greater_than_or_equal_to: 0)
    |> sync_sticky_ttl_fields()
    |> sync_override_fields()
    |> validate_exclusive_scope()
    |> foreign_key_constraint(:model_id)
    |> foreign_key_constraint(:credential_id)
    |> foreign_key_constraint(:pool_id)
    |> foreign_key_constraint(:exclusive_to_group_member_id)
    |> foreign_key_constraint(:exclusive_to_group_id)
    |> foreign_key_constraint(:exclusive_to_service_id)
    # Un exclusivo es único por (modelo, target): solo puede haber UNA fila
    # exclusiva por perfil de límites/usuario/servicio para un modelo. Y la misma
    # credencial no puede repetirse en scope global.
    |> unique_constraint(:exclusive_to_group_id,
      name: :model_providers_group_exclusive_target_unique_index,
      message:
        "this model already has an exclusive provider for this limit profile (only one is allowed)"
    )
    |> unique_constraint(:exclusive_to_group_member_id,
      name: :model_providers_member_exclusive_target_unique_index,
      message: "this model already has an exclusive provider for this user (only one is allowed)"
    )
    |> unique_constraint(:exclusive_to_service_id,
      name: :model_providers_service_exclusive_target_unique_index,
      message:
        "this model already has an exclusive provider for this service (only one is allowed)"
    )
    |> unique_constraint(:credential_id,
      name: :model_providers_global_credential_unique_index,
      message: "this credential is already global for this model"
    )
    |> unique_constraint(:pool_id,
      name: :model_providers_global_pool_unique_index,
      message: "this pool is already global for this model"
    )
    |> sync_scope_field()
  end

  @doc "List of valid scopes"
  def scopes, do: @scopes

  # -------------------------------------------------------------------
  # Validations
  # -------------------------------------------------------------------

  # Sync the virtual form fields into the stored ones. JSON/csv parsing
  # errors surface as changeset errors on the virtual field so they render
  # next to the input that produced them.
  defp sync_override_fields(changeset) do
    changeset
    |> sync_extra_body()
    # Header names are case-insensitive (normalized to lowercase); JSON
    # body keys are case-sensitive and kept as typed.
    |> sync_omit_list(:omit_body_fields_csv, :omit_body_fields, false)
    |> sync_omit_list(:omit_headers_csv, :omit_headers, true)
    |> sync_service_tier_priority()
  end

  # `service_tier: "priority"` is Fireworks' serving-path opt-in (higher
  # reliability during peak periods, priced at a premium). Exposed as a
  # checkbox that mirrors `extra_body["service_tier"]` so operators don't
  # hand-write JSON. The checkbox only rewrites the key it owns — a
  # hand-written extra_body JSON still wins when both are submitted (the
  # raw-JSON path runs first and this pass only touches the key when the
  # checkbox param is present).
  defp sync_service_tier_priority(changeset) do
    case param_submitted?(changeset, :service_tier_priority) do
      checked when checked in [true, "true", "on"] ->
        put_change(changeset, :extra_body, service_tier_merge(changeset, "priority"))

      # Absent param (programmatic update) leaves extra_body untouched;
      # a submitted-but-unchecked checkbox drops the key.
      :not_submitted ->
        changeset

      _unchecked ->
        put_change(changeset, :extra_body, service_tier_drop(changeset))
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
    # A map arriving through extra_body_json means a programmatic caller
    # passed the map directly — accept it (JSON round-trip safe).
    if is_map(other) and not Map.has_key?(other, :__struct__) do
      {:ok, other}
    else
      {:error, "an object was expected"}
    end
  end

  defp parse_json_object(json) do
    case Jason.decode(String.trim(json)) do
      {:ok, %{} = map} ->
        # Reject arrays decoded as maps with integer keys is unnecessary —
        # Jason decodes arrays to lists. A bare list or scalar is invalid.
        {:ok, map}

      {:ok, _other} ->
        {:error, "an object was expected"}

      {:error, %Jason.DecodeError{} = e} ->
        {:error, Exception.message(e)}
    end
  end

  @reserved_headers ["authorization", "content-type"]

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

  # A lane has exactly one credential source. `validate_required` can't express
  # "one of these two", so the XOR lives here — and the DB repeats it as a CHECK
  # so a programmatic write can't bypass the changeset.
  defp validate_credential_source(changeset) do
    credential_id = get_field(changeset, :credential_id)
    pool_id = get_field(changeset, :pool_id)

    case {credential_id, pool_id} do
      {nil, nil} ->
        add_error(changeset, :credential_id, "a lane needs a credential or a pool")

      {credential, pool} when not is_nil(credential) and not is_nil(pool) ->
        add_error(
          changeset,
          :pool_id,
          "a lane cannot use a credential and a pool at the same time"
        )

      _ ->
        changeset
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

  # Sync the virtual :scope field based on which FK is set, so the form
  # can use a single select to control scope.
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

  # Keep sticky_ttl_ms (stored) and sticky_ttl_seconds (form) coherent. The
  # form submits seconds; we multiply by 1000 to populate ms. If the user
  # submitted nil for both (no sticky override), we leave nil — StickyTracker
  # then falls back to its 15-min default.
  #
  # The submitted field WINS, even when it is empty: an operator who clears
  # "TTL sticky" is asking for NULL (back to the config default), and deriving
  # the value from the row's ms resurrected the old TTL silently.
  defp sync_sticky_ttl_fields(changeset) do
    seconds = get_field(changeset, :sticky_ttl_seconds)
    ms = get_field(changeset, :sticky_ttl_ms)

    case param_submitted?(changeset, :sticky_ttl_seconds) do
      :not_submitted ->
        # Programmatic write: derive the seconds from the stored ms so both
        # mirrors stay coherent.
        case {seconds, ms} do
          {nil, ms} when not is_nil(ms) ->
            changeset
            |> put_change(:sticky_ttl_seconds, div(ms, 1000))
            |> force_change(:sticky_ttl_ms, ms)

          {seconds, _} when not is_nil(seconds) ->
            ms_value = seconds * 1000

            changeset
            |> put_change(:sticky_ttl_ms, ms_value)
            |> force_change(:sticky_ttl_seconds, seconds)

          _ ->
            changeset
            |> put_change(:sticky_ttl_ms, nil)
            |> put_change(:sticky_ttl_seconds, nil)
        end

      _submitted ->
        # The form submitted the field: it owns the value, including "empty" =
        # NULL (back to the config default).
        ms_value = if is_nil(seconds), do: nil, else: seconds * 1000

        changeset
        |> put_change(:sticky_ttl_ms, ms_value)
        |> force_change(:sticky_ttl_seconds, seconds)
    end
  end
end
