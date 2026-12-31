defmodule Tokengate.Providers.Provider do
  @moduledoc """
  A provider is an upstream LLM API that TokenGate routes requests to.

  Providers come in two flavours:

    * `builtin` — materialized from the models.dev catalog mirror
      (`catalog_providers` + the code customizations in
      `Tokengate.Providers.Catalog`) and kept in sync at boot by
      `Tokengate.Providers.CatalogSync`. Identity fields (`key`, `name`,
      `base_url`, `doc_url`, `logo_url`, `dialect`, `capabilities`) are
      catalog-owned and read-only for operators.
    * `custom` — operator-created rows with the same contract. Everything
      except `key` (nil for customs) is editable.

  The single `base_url` is the root for every endpoint; the adapter for
  the provider's `dialect` derives `/chat/completions`, `/models` and
  `/embeddings` from it, with the catalog code customizations and the
  operator's own overrides as the escape hatches (see
  `Tokengate.Providers.ProviderPaths`). Per-endpoint URLs are still not
  stored one by one: they are paths relative to the one base URL.

  Beyond its identity, a provider holds the operational limits
  (`max_rpm`, `max_concurrent`, `max_concurrent_per_user`,
  `receive_timeout_ms`) and its per-service `path_overrides` — both
  inherited by every one of its credentials, and both editable for builtins
  too. Identity is not.
  """

  use Ecto.Schema
  import Ecto.Changeset
  alias Tokengate.Providers.{Catalog, ProviderPaths}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(active disabled)

  schema "providers" do
    field :name, :string
    # Base URL root for every endpoint; the dialect adapter derives
    # /chat/completions, /models and /embeddings from it.
    field :base_url, :string
    # Catalog identity for display: the provider's docs and logo, stamped
    # from the models.dev mirror by CatalogSync (customs set them by hand).
    field :doc_url, :string
    field :logo_url, :string
    # Catalog identity: set for builtins, nil for customs.
    field :key, :string
    field :source, :string, default: "custom"
    field :dialect, :string, default: "openai"
    field :capabilities, {:array, :string}, default: ["llm"]
    field :status, :string, default: "active"

    # Operational limits, provider-wide: every credential of this provider
    # (which is only an alias + secret) inherits them. `nil` means unlimited,
    # except `receive_timeout_ms`, where `nil` means "use the global config
    # default" (see `Tokengate.Providers.ProviderLimits`).
    #
    # These are NOT identity fields: a builtin's name/base_url/dialect stay
    # catalog-owned (see `lock_builtin_identity/1`) while its throttle stays
    # operator-editable.
    field :max_rpm, :integer
    field :max_concurrent, :integer
    field :max_concurrent_per_user, :integer
    field :receive_timeout_ms, :integer
    # How long a streaming attempt waits for its FIRST chunk before the key is
    # excluded from the request (`nil` = global `FIRST_TOKEN_TIMEOUT_MS`). A slow
    # best-effort tier raises it per offer or per provider.
    field :first_token_timeout_ms, :integer

    # Per-service path suffixes, keyed by the closed vocabulary in
    # `ProviderPaths.keys/0` (chat, models, embeddings, stt, tts,
    # image). An absent key inherits — the catalog code
    # override first, then the generic adapter default. Not identity: a
    # builtin keeps its catalog name/base_url/dialect while the operator
    # tunes where each service lives.
    field :path_overrides, :map, default: %{}

    # The decisions wire, when the operator declares it explicitly: "openai"
    # (the request IS the wire) or "systemone" (the request translates).
    # nil inherits — the catalog code decides first and, for a key with no
    # code entry, the decisions path speaks. Operational, not identity: a
    # builtin without a catalog entry (a lab models.dev publishes with no
    # customization) can declare it too. A custom host (an oMLX relay) is the
    # main case: its row is the only place the wire can live when the path
    # does not already spell it out.
    field :decisions_shape, :string

    has_many :api_keys, Tokengate.Providers.ProviderApiKey
    has_many :provider_models, Tokengate.Providers.ProviderModel

    belongs_to :default_api_key, Tokengate.Providers.ProviderApiKey,
      foreign_key: :default_api_key_id

    timestamps(type: :utc_datetime)
  end

  @identity_fields [:key, :name, :base_url, :doc_url, :logo_url, :dialect, :capabilities]

  # `:source` decides who owns the row (catalog vs operator), so it is locked
  # with the same rules: a builtin cannot walk out of catalog ownership — and
  # out of the identity lock — with one submit.
  @ownership_fields [:source]

  # Operational (non-identity) fields, editable for builtins too:
  # `lock_builtin_identity/1` strips only the catalog-owned fields
  # (`@identity_fields` plus `@ownership_fields`), so a catalog provider keeps
  # its identity while the operator still tunes its limits and its per-service
  # paths.
  @limit_fields [
    :max_rpm,
    :max_concurrent,
    :max_concurrent_per_user,
    :receive_timeout_ms,
    :first_token_timeout_ms
  ]

  # The decisions wire values a row may declare. `nil` (absent) is the
  # inherited state, not a value here.
  @decisions_shapes ~w(openai systemone)

  @doc """
  Whether `value` is a well-formed http(s) base URL.

  Same rule the provider wizard enforces before creating a custom row:
  scheme `http` or `https` and a non-empty host, rejecting whitespace,
  control characters, backslashes or embedded credentials (`userinfo`).
  Loopback and private/LAN hosts stay allowed on purpose
  — the gateway serves local and VPN upstreams.
  """
  @spec valid_base_url?(term()) :: boolean()
  def valid_base_url?(value) when is_binary(value) do
    if String.match?(value, ~r/[\s[:cntrl:]]/) or String.contains?(value, "\\") do
      false
    else
      case URI.parse(value) do
        %URI{scheme: scheme, host: host, userinfo: nil}
        when scheme in ["http", "https"] and is_binary(host) and host != "" ->
          true

        _ ->
          false
      end
    end
  end

  def valid_base_url?(_value), do: false

  @doc false
  def changeset(provider, attrs) do
    provider
    |> cast(
      attrs,
      [
        :name,
        :base_url,
        :doc_url,
        :logo_url,
        :key,
        :source,
        :dialect,
        :capabilities,
        :status,
        :path_overrides,
        :decisions_shape
      ] ++ @limit_fields
    )
    |> validate_required([:name, :base_url])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:source, Catalog.sources())
    |> validate_inclusion(:dialect, Catalog.dialects())
    |> validate_subset(:capabilities, Catalog.capabilities())
    |> blank_shape_to_nil()
    |> validate_inclusion(:decisions_shape, @decisions_shapes)
    |> validate_path_overrides()
    |> validate_limits()
    |> put_default_source()
    |> normalize_urls()
    |> validate_base_url()
    |> unique_constraint(:name)
    |> unique_constraint(:key, name: :providers_builtin_key_unique_index)
    |> lock_builtin_identity()
  end

  # Blank means "no limit" (nil), never 0: a 0 limit would rate-limit or
  # block every single request instead of lifting the gate.
  defp validate_limits(changeset) do
    Enum.reduce(@limit_fields, changeset, fn field, acc ->
      validate_number(acc, field, greater_than: 0, message: "must be greater than 0")
    end)
  end

  # Path overrides are validated and normalized as one unit: the vocabulary is
  # closed (a typo becomes an error instead of a silently unused key) and a
  # blank value is dropped here, so the column only ever holds real overrides
  # and "empty" has exactly one representation.
  defp validate_path_overrides(changeset) do
    case get_change(changeset, :path_overrides) do
      %{} = overrides ->
        case ProviderPaths.normalize(overrides) do
          {:ok, normalized} ->
            changeset
            |> put_change(:path_overrides, normalized)
            |> validate_override_urls(normalized)

          {:error, message} ->
            add_error(changeset, :path_overrides, message)
        end

      _ ->
        changeset
    end
  end

  # An absolute URL in an override (a service living on another host) goes
  # through the same rule as `base_url`; relative paths are untouched.
  defp validate_override_urls(changeset, overrides) do
    invalid? =
      overrides
      |> Map.values()
      |> Enum.any?(&(String.contains?(&1, "://") and not valid_base_url?(&1)))

    if invalid? do
      add_error(changeset, :path_overrides, "must contain valid http(s) URLs")
    else
      changeset
    end
  end

  # Only a present value is checked: an absent `base_url` is reported by
  # `validate_required/2`, not here.
  defp validate_base_url(changeset) do
    validate_change(changeset, :base_url, fn :base_url, value ->
      if is_nil(value) or valid_base_url?(value) do
        []
      else
        [base_url: "must be a valid http(s) URL"]
      end
    end)
  end

  # The Capacidades selector sends "" (nothing picked) to mean "inherit";
  # like `normalize_urls`, empty has exactly one representation: NULL.
  defp blank_shape_to_nil(changeset) do
    case get_change(changeset, :decisions_shape) do
      "" -> put_change(changeset, :decisions_shape, nil)
      _ -> changeset
    end
  end

  # Fresh custom rows default to source custom / dialect openai / llm-only
  # when the attrs don't say otherwise.
  defp put_default_source(changeset) do
    changeset
    |> put_default(:source, "custom")
    |> put_default(:dialect, "openai")
  end

  defp put_default(changeset, field, default) do
    case get_field(changeset, field) do
      nil -> put_change(changeset, field, default)
      _ -> changeset
    end
  end

  # Builtin identity is catalog-owned: once a row is builtin, operators
  # can only flip its status (enable/disable) — name, base_url, dialect,
  # capabilities and the catalog key come from the catalog sync alone.
  #
  # The decision is taken on the PERSISTED row (`changeset.data`), never on the
  # cast result: reading `:source` after the cast let a single submit smuggle
  # `source: "custom"` next to `name: "renamed"` and rename a catalog provider,
  # because the lock saw the forged source and stepped aside. CatalogSync writes
  # builtins through `Ecto.Changeset.change/2`, so it never goes through here.
  defp lock_builtin_identity(%{data: %__MODULE__{source: "builtin"}} = changeset) do
    Enum.reduce(@identity_fields ++ @ownership_fields, changeset, fn field, acc ->
      if changing?(acc, field), do: delete_change(acc, field), else: acc
    end)
  end

  defp lock_builtin_identity(changeset), do: changeset

  defp changing?(changeset, field), do: Map.has_key?(changeset.changes, field)

  # Trim trailing slashes and normalize empty strings to nil on every URL
  # field, so the adapter falls back to the base_url-derived path.
  defp normalize_urls(changeset) do
    Enum.reduce([:base_url, :doc_url, :logo_url], changeset, fn field, acc ->
      case get_change(acc, field) do
        nil -> acc
        "" -> put_change(acc, field, nil)
        url -> put_change(acc, field, String.trim_trailing(url, "/"))
      end
    end)
  end
end
