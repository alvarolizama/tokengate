defmodule Tokengate.Providers.ProviderModelResetCounterTest do
  @moduledoc """
  Reiniciar el contador del tope diario de una oferta: el arranque pasa a ser
  ahora (el consumo de hoy deja de contar), y los `request_logs` se quedan donde
  están — lo que se reinicia es la ventana, no la evidencia.
  """
  use Tokengate.DataCase, async: false

  import Ecto.Query

  alias Tokengate.{Accounts, Logs, Providers}
  alias Tokengate.Limits.TokenBudget
  alias Tokengate.Providers.ProviderLimits
  alias Tokengate.Repo

  defp unique, do: System.unique_integer([:positive])

  defp group_member! do
    u = unique()
    {:ok, group} = Accounts.create_group(%{"name" => "reset-#{u}"})

    {:ok, user} =
      Accounts.register_user(%{
        "email" => "reset-#{u}@example.com",
        "name" => "Reset User",
        "password" => "ValidPassword123"
      })

    {:ok, member} = Accounts.create_group_member(%{"user_id" => user.id, "group_id" => group.id})
    member
  end

  defp offer_with_cap! do
    u = unique()

    {:ok, provider} =
      Providers.create_provider(%{name: "Prov #{u}", base_url: "http://localhost:1"})

    {:ok, offer} =
      Providers.create_provider_model(%{
        provider_id: provider.id,
        upstream_model: "upstream-#{u}",
        model_type: "llm",
        daily_limit_unit: "tokens",
        daily_limit_amount: "1000000"
      })

    offer
  end

  defp log!(provider_model_id, prompt_tokens, inserted_at) do
    member = group_member!()

    {:ok, _log} =
      Logs.log_request(%{
        group_member_id: member.id,
        subject_type: "user",
        model_requested: "gpt-4o-mini",
        status_code: 200,
        provider_model_id: provider_model_id,
        prompt_tokens: prompt_tokens,
        inserted_at: inserted_at
      })

    :ok
  end

  defp log_count(provider_model_id) do
    Repo.aggregate(
      from(l in "request_logs",
        where: l.provider_model_id == type(^provider_model_id, Ecto.UUID)
      ),
      :count,
      :id
    )
  end

  describe "Providers.reset_daily_limit_counter/1" do
    test "the counter starts over and the logs stay" do
      offer = offer_with_cap!()

      # El arranque se mueve 5 minutos atrás: el consumo de hace un minuto SÍ
      # cuenta contra el tope (si el arranque fuera "ahora", ese log quedaría
      # fuera de la ventana y la prueba no mediría nada).
      {:ok, offer} =
        offer
        |> Ecto.Changeset.change(
          daily_limit_since:
            DateTime.utc_now() |> DateTime.add(-300, :second) |> DateTime.truncate(:second)
        )
        |> Repo.update()

      log!(offer.id, 5_000, DateTime.utc_now() |> DateTime.add(-60, :second))

      limit = ProviderLimits.daily_limit(offer)
      TokenBudget.reseed(offer.id, :tokens, limit.since, force: true)

      # Antes: el consumo de hoy cuenta contra el tope.
      assert TokenBudget.status(offer.id, limit).used == 5_000
      assert log_count(offer.id) == 1

      {:ok, updated} = Providers.reset_daily_limit_counter(offer)

      # Después: el contador arranca de cero...
      new_limit = ProviderLimits.daily_limit(updated)
      assert TokenBudget.status(updated.id, new_limit).used == 0

      # ...y la evidencia sigue completa en request_logs.
      assert log_count(offer.id) == 1
    end

    test "the start stamp moves forward and the cap itself does not change" do
      offer = offer_with_cap!()

      {:ok, updated} = Providers.reset_daily_limit_counter(offer)

      assert updated.daily_limit_unit == "tokens"
      assert Decimal.equal?(updated.daily_limit_amount, 1_000_000)
      assert %DateTime{} = updated.daily_limit_since
      assert DateTime.compare(updated.daily_limit_since, DateTime.utc_now()) != :gt
    end

    test "an offer without a cap has nothing to reset" do
      u = unique()

      {:ok, provider} =
        Providers.create_provider(%{name: "NoCap #{u}", base_url: "http://localhost:1"})

      {:ok, offer} =
        Providers.create_provider_model(%{
          provider_id: provider.id,
          upstream_model: "nocap-#{u}",
          model_type: "llm"
        })

      assert {:error, changeset} = Providers.reset_daily_limit_counter(offer)
      assert changeset.errors[:daily_limit_unit]
    end

    test "resetting twice keeps the second stamp" do
      offer = offer_with_cap!()

      {:ok, first} = Providers.reset_daily_limit_counter(offer)
      {:ok, second} = Providers.reset_daily_limit_counter(first)

      assert DateTime.compare(second.daily_limit_since, first.daily_limit_since) in [:gt, :eq]
    end
  end
end
