defmodule Tokengate.MCP.Tools.Subjects.SetLimit do
  @moduledoc """
  **Write.** Sets the monthly spend cap (or `unlimited_spend`) of a service, a
  user or a group.

  Same door the UI uses: `Tokengate.Accounts.update_service/2`,
  `admin_update_user/2` and `update_group/2`, so every validation the admin form
  enforces (non-negative amount, cast rules) applies here too — the tool never
  writes a column directly.

  `monthly_spend_limit_usd: null` with `unlimited_spend: false` is refused: it
  would leave the subject with no cap AND no explicit unlimited flag, which is
  a different thing from "no limit" and would be read as one.

  The answer echoes the subject AFTER the write, read back from the same budget
  snapshot the proxy enforces, so the caller never has to trust "ok" alone.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Accounts
  alias Tokengate.Budgets
  alias Tokengate.MCP.Tools.Analytics.Common
  alias Tokengate.Periods

  @kinds ~w(service user group)

  schema do
    field(:kind, {:enum, @kinds}, default: "service")
    field(:id, :string, required: true, description: "service_id, user_id or group_id")
    field(:monthly_spend_limit_usd, :string, description: "monthly cap in USD (decimal string)")
    field(:unlimited_spend, :boolean, description: "true removes the monthly cap")
    field(:timezone, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, kind} <- Common.dimension_param(params, :kind, @kinds),
         {:ok, id} <- subject_id(params),
         {:ok, attrs} <- limit_attrs(params) do
      kind = kind || "service"
      tz = Common.param(params, :timezone) || Periods.default_timezone()

      case apply_limit(kind, id, attrs) do
        {:ok, _subject} ->
          Common.reply(
            %{
              ok: true,
              kind: kind,
              id: id,
              applied: Common.serialize(attrs),
              state: state(kind, id, tz)
            },
            frame
          )

        {:error, :not_found} ->
          Common.error_reply("unknown #{kind} `#{id}`: nothing to update with that id", frame)

        {:error, %Ecto.Changeset{} = changeset} ->
          Common.error_reply("refused: #{changeset_message(changeset)}", frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp apply_limit("service", id, attrs) do
    with %{} = service <- Accounts.get_service(id) do
      Accounts.update_service(service, attrs)
    else
      nil -> {:error, :not_found}
    end
  end

  defp apply_limit("user", id, attrs) do
    with %{} = user <- Accounts.get_user(id) do
      Accounts.admin_update_user(user, attrs)
    else
      nil -> {:error, :not_found}
    end
  end

  defp apply_limit("group", id, attrs) do
    with %{} = group <- Accounts.get_group(id) do
      Accounts.update_group(group, attrs)
    else
      nil -> {:error, :not_found}
    end
  end

  defp state("service", id, _tz) do
    Budgets.list_service_budgets()
    |> Enum.find(&(&1.service.id == id))
    |> normalize_state("service", id)
  end

  defp state("user", id, tz) do
    Budgets.list_member_budgets(tz)
    |> Enum.find(&(&1.member.user_id == id))
    |> normalize_state("user", id)
  end

  defp state("group", id, tz) do
    Budgets.list_group_budgets(tz)
    |> Enum.find(fn row -> Map.get(row, :group) && row.group.id == id end)
    |> normalize_state("group", id)
  end

  # El shape que el tool publica, no el del reader: los tres budgets nombran el
  # "sin techo" distinto (`unlimited?` en member/service, `has_unlimited?` en
  # group) y devolver el mapa crudo dejaría la respuesta del write diciendo
  # `unlimited?` mientras el list dice `unlimited`.
  defp normalize_state(nil, _kind, _id), do: nil

  defp normalize_state(row, kind, id) do
    %{
      kind: kind,
      id: id,
      monthly_spend_usd: Map.get(row, :monthly_spend_usd),
      monthly_limit_usd: Map.get(row, :monthly_limit_usd),
      monthly_pct: Map.get(row, :monthly_pct),
      unlimited: Map.get(row, :unlimited?) || Map.get(row, :has_unlimited?) || false,
      exhausted: Map.get(row, :exhausted?) || Map.get(row, :monthly_exhausted?) || false
    }
    |> Common.serialize()
  end

  defp subject_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the subject whose cap is being set"}
    end
  end

  # Al menos un campo, y nunca el par que deja al sujeto sin cap ni bandera.
  defp limit_attrs(params) do
    limit = Common.param(params, :monthly_spend_limit_usd)
    unlimited = Common.param(params, :unlimited_spend)

    cond do
      is_nil(limit) and is_nil(unlimited) ->
        {:error, "pass `monthly_spend_limit_usd` and/or `unlimited_spend`: nothing to write"}

      is_nil(limit) and unlimited == false ->
        {:error,
         "`unlimited_spend: false` without `monthly_spend_limit_usd` would leave the subject " <>
           "with no cap and no explicit flag — send the cap, or `unlimited_spend: true`"}

      true ->
        {:ok, attrs(limit, unlimited)}
    end
  end

  defp attrs(limit, unlimited) do
    []
    |> then(&if(is_nil(limit), do: &1, else: Keyword.put(&1, :monthly_spend_limit_usd, limit)))
    |> then(&if(is_nil(unlimited), do: &1, else: Keyword.put(&1, :unlimited_spend, unlimited)))
    |> Map.new()
  end

  defp changeset_message(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.map_join(", ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end
end
