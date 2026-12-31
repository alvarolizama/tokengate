defmodule Tokengate.Observability.Destination do
  @moduledoc """
  An observability destination for exporting telemetry (OTLP webhooks, etc.).

  Un destino NO pertenece a ningún sujeto: la observabilidad es de toda la
  instalación, así que cada webhook recibe la telemetría de todos los
  miembros. (Antes colgaba de un perfil de límites y sólo recibía la suya.)
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @types ~w(otlp_webhook)

  schema "observability_destinations" do
    field :name, :string
    field :type, :string, default: "otlp_webhook"
    field :url, :string
    field :headers, :map, default: %{}
    field :enabled, :boolean, default: true

    timestamps(type: :utc_datetime)
  end

  @permitted ~w(name type url headers enabled)a
  @required ~w(name type url)a

  @doc false
  def changeset(destination, attrs) do
    destination
    |> cast(attrs, @permitted)
    |> update_change(:url, &trim_or_nil/1)
    |> validate_required(@required)
    |> validate_inclusion(:type, @types)
    |> validate_http_url(:url)
  end

  defp trim_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_or_nil(value), do: value

  defp validate_http_url(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if valid_http_url?(value) do
        []
      else
        [{field, "must be a valid http(s) URL"}]
      end
    end)
  end

  # http(s) with a host is accepted (local and internal destinations are a
  # real deployment shape), but whitespace/control characters and embedded
  # userinfo are rejected so a malformed or secret-bearing URL is never stored.
  defp valid_http_url?(value) when is_binary(value) do
    if String.match?(value, ~r/[\s[:cntrl:]]/) do
      false
    else
      case URI.parse(value) do
        %URI{scheme: scheme, host: host, userinfo: userinfo}
        when scheme in ["http", "https"] and is_binary(host) and host != "" and is_nil(userinfo) ->
          true

        _ ->
          false
      end
    end
  end

  defp valid_http_url?(_value), do: false
end
