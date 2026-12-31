defmodule Tokengate.MCP.Tools.UUIDParam do
  @moduledoc """
  Shared UUID validation for the id parameters of the MCP tools.

  Tools receive free-form strings from the wire and hand them to context
  functions that query `:binary_id` columns. Passing a non-UUID straight to
  `Repo.get/2` or a `where` raises `Ecto.Query.CastError`, which escapes the
  Anubis tool handler and kills the MCP session. These helpers cast first and
  return the same `{:error, message}` shape every tool already uses for
  invalid parameters.

  Absent (`nil`) optional values keep meaning "no filter"; only present but
  malformed strings are rejected.
  """

  @doc "Casts a value to its canonical UUID string, or `:error`."
  @spec cast(term()) :: {:ok, String.t()} | :error
  def cast(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> :error
    end
  end

  def cast(_value), do: :error

  @doc """
  Reads a required UUID parameter.

  `label` completes the existing "`key` is required" message of the caller, so
  a missing value keeps the tool's original wording.
  """
  @spec required(map(), atom(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def required(params, key, label) when is_map(params) and is_atom(key) do
    case param(params, key) do
      nil -> {:error, "`#{key}` is required: #{label}"}
      "" -> {:error, "`#{key}` is required: #{label}"}
      value -> cast_param(key, value)
    end
  end

  @doc "Reads an optional UUID parameter: `{:ok, nil}` when absent."
  @spec optional(map(), atom()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def optional(params, key) when is_map(params) and is_atom(key) do
    case param(params, key) do
      nil -> {:ok, nil}
      value -> cast_param(key, value)
    end
  end

  @doc "Reads an optional list of UUIDs; `[]` stays `[]`, `nil` stays `nil`."
  @spec list_optional(map(), atom()) ::
          {:ok, [String.t()] | nil} | {:error, String.t()}
  def list_optional(params, key) when is_map(params) and is_atom(key) do
    case param(params, key) do
      nil ->
        {:ok, nil}

      [] ->
        {:ok, []}

      list when is_list(list) ->
        Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
          case cast(item) do
            {:ok, uuid} ->
              {:cont, {:ok, [uuid | acc]}}

            :error ->
              {:halt, {:error, "`#{key}` must be a list of valid UUIDs, got #{inspect(item)}"}}
          end
        end)
        |> case do
          {:ok, uuids} -> {:ok, Enum.reverse(uuids)}
          error -> error
        end

      value ->
        {:error, "`#{key}` must be a list of valid UUIDs, got #{inspect(value)}"}
    end
  end

  defp cast_param(key, value) do
    case cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, "`#{key}` must be a valid UUID, got #{inspect(value)}"}
    end
  end

  # Tolerates atom-keyed (Peri-validated) and string-keyed (raw) params like
  # `Tokengate.MCP.Tools.Analytics.Common.param/2`.
  defp param(params, key) do
    Map.get(params, key) || Map.get(params, Atom.to_string(key))
  end
end
