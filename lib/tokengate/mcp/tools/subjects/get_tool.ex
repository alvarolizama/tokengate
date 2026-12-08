defmodule Tokengate.MCP.Tools.Subjects.GetTool do
  @moduledoc """
  ONE subject with the limits that actually apply to it.

  Readers: `Tokengate.Accounts.get_service/1`, `get_user/1`,
  `Tokengate.Budgets.list_service_budgets/0`, `list_member_budgets/1` and
  `Tokengate.Accounts.effective_limits/1` — the same resolution the proxy uses
  before admitting a request. «Límite efectivo» means the inherited one counts:
  a member with no own cap answers with its profile's cap, and the tool says
  which one it came from.

  The keys travel as `id`, `label`, `key_prefix`, `status` and `inserted_at`.
  Never `key_hash`: it is not the secret, but it is the verifier, and it has no
  business leaving the database.
  """

  use Anubis.Server.Component, type: :tool

  alias Tokengate.Accounts
  alias Tokengate.Budgets
  alias Tokengate.MCP.Tools.Analytics.Common

  @kinds ~w(service user)

  schema do
    field(:kind, {:enum, @kinds}, default: "service")
    field(:id, :string, required: true, description: "service_id or user_id")
    field(:timezone, :string)
  end

  @impl true
  def execute(params, frame) do
    with {:ok, kind} <- Common.dimension_param(params, :kind, @kinds),
         {:ok, id} <- subject_id(params),
         {:ok, tz} <- Common.timezone_param(params) do
      case kind || "service" do
        "service" -> service(id, frame)
        "user" -> user(id, tz, frame)
      end
    else
      {:error, message} -> Common.error_reply(message, frame)
    end
  end

  defp service(id, frame) do
    case Accounts.get_service(id) do
      nil ->
        Common.error_reply("unknown service `#{id}`: no service exists with that id", frame)

      service ->
        budget = Enum.find(Budgets.list_service_budgets(), &(&1.service.id == service.id))

        Common.reply(
          %{
            kind: "service",
            service: Common.serialize(service),
            budget: Common.serialize(budget),
            effective_limits: Common.serialize(Accounts.effective_limits(service)),
            api_keys: api_keys(Accounts.list_api_keys_for_service_all(service.id))
          },
          frame
        )
    end
  end

  defp user(id, tz, frame) do
    case Accounts.get_user(id) do
      nil ->
        Common.error_reply("unknown user `#{id}`: no user exists with that id", frame)

      user ->
        memberships =
          Budgets.list_member_budgets(tz)
          |> Enum.filter(&(&1.member.user_id == user.id))

        Common.reply(
          %{
            kind: "user",
            user: Common.serialize(user),
            # Una fila por membresía, cada una con el límite EFECTIVO resuelto
            # (propio o heredado del perfil): es lo que el proxy evalúa.
            memberships:
              Enum.map(memberships, fn row ->
                %{
                  group_id: row.member.group_id,
                  group_name: row.member.group && row.member.group.name,
                  monthly_spend_usd: row.monthly_spend_usd,
                  monthly_limit_usd: row.monthly_limit_usd,
                  monthly_pct: row.monthly_pct,
                  exhausted: row.exhausted?,
                  unlimited: Map.get(row, :unlimited?, false),
                  remaining_topup_usd: Map.get(row, :remaining_topup_usd),
                  effective_limits: Accounts.effective_limits(row.member)
                }
                |> Common.serialize()
              end),
            api_keys: api_keys(Accounts.list_api_keys_for_user_all(user.id))
          },
          frame
        )
    end
  end

  defp subject_id(params) do
    case Common.param(params, :id) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> {:error, "`id` is required: the service_id or user_id to describe"}
    end
  end

  # Proyección explícita, nunca el struct entero: `key_hash` vive ahí.
  defp api_keys(keys) do
    Enum.map(keys, fn key ->
      %{
        id: key.id,
        label: key.label,
        key_prefix: key.key_prefix,
        status: key.status,
        subject_type: key.subject_type,
        inserted_at: Common.serialize(key.inserted_at)
      }
    end)
  end
end
