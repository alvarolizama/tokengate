defmodule Tokengate.Providers.ProviderModelDailyLimitTest do
  @moduledoc """
  Tope diario de consumo por oferta: la forma del par unidad+monto y su
  resolución para el gate.

  El tope vive en la OFERTA (`provider_models`), no en la ruta, y no se hereda
  del proveedor: aquí se fija el contrato del dato (P1) y lo que el gate lee
  (P2), sin tocar la base — el índice y el CHECK viven en la migración.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Providers.{Provider, ProviderLimits, ProviderModel}

  @provider_id "5b0c8f0e-1111-4000-8000-000000000001"

  # `provider_id` NO se castea (lo pone el contexto, no el params), así que la
  # fila se arma con el id ya puesto y el changeset sólo ve los campos del form.
  defp base_attrs do
    %{
      upstream_model: "gpt-4o-mini",
      model_type: "llm",
      enabled: true,
      use_default_api_key: true
    }
  end

  defp changeset(attrs) do
    ProviderModel.changeset(
      %ProviderModel{provider_id: @provider_id},
      Map.merge(base_attrs(), attrs)
    )
  end

  defp daily_limit_changeset(unit, amount) do
    changeset(%{daily_limit_unit: unit, daily_limit_amount: amount})
  end

  # Una fila YA guardada con tope: los obligatorios van puestos porque el
  # changeset los valida y sin ellos todo falla por la razón equivocada.
  defp stamped_model(unit, amount) do
    struct(
      ProviderModel,
      Map.merge(base_attrs(), %{
        provider_id: @provider_id,
        daily_limit_unit: unit,
        daily_limit_amount: amount,
        daily_limit_since: ~U[2026-12-08 14:00:00Z]
      })
    )
  end

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r/%{(\w+)}/, message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  describe "daily limit unit and amount (P1)" do
    test "clearing the unit clears the amount, so 'no cap' is savable" do
      stamped = stamped_model("tokens", Decimal.new("240000"))

      # "Sin tope" en el form manda la unidad vacía y el input de millones ya no
      # se renderiza, así que NO viaja: el monto anterior tiene que irse con la
      # unidad o el par queda a medias y el save falla.
      cs = ProviderModel.changeset(stamped, %{daily_limit_unit: ""})

      assert cs.valid?
      assert is_nil(Ecto.Changeset.get_field(cs, :daily_limit_unit))
      assert is_nil(Ecto.Changeset.get_field(cs, :daily_limit_amount))
      assert is_nil(Ecto.Changeset.get_field(cs, :daily_limit_since))
      assert ProviderLimits.daily_limit(Ecto.Changeset.apply_changes(cs)) == :none
    end

    test "an amount without a unit blames the amount, not the select" do
      cs =
        ProviderModel.changeset(%ProviderModel{provider_id: @provider_id}, %{
          daily_limit_amount: "10"
        })

      refute cs.valid?

      assert {"needs a unit: pick tokens or usd, or clear it", _opts} =
               cs.errors[:daily_limit_amount]
    end

    test "a new cap is stamped with the moment it starts counting" do
      cs = daily_limit_changeset("tokens", "280000")

      assert cs.valid?
      assert %DateTime{} = Ecto.Changeset.get_field(cs, :daily_limit_since)
    end

    test "re-saving the same cap does not move the start" do
      stamped = stamped_model("tokens", Decimal.new("280000"))

      # El form manda el par igual que está guardado: nada cambió, así que el
      # arranque tampoco.
      cs =
        ProviderModel.changeset(stamped, %{
          daily_limit_unit: "tokens",
          daily_limit_amount: "280000"
        })

      refute Map.has_key?(cs.changes, :daily_limit_since)
    end

    test "changing the amount re-stamps the start" do
      stamped = stamped_model("tokens", Decimal.new("280000"))

      cs =
        ProviderModel.changeset(stamped, %{
          daily_limit_unit: "tokens",
          daily_limit_amount: "500000"
        })

      assert %DateTime{} = Ecto.Changeset.get_field(cs, :daily_limit_since)

      assert DateTime.compare(
               Ecto.Changeset.get_field(cs, :daily_limit_since),
               ~U[2026-12-08 14:00:00Z]
             ) == :gt
    end

    test "removing the cap clears the start" do
      stamped = stamped_model("tokens", Decimal.new("280000"))

      cs = ProviderModel.changeset(stamped, %{daily_limit_unit: "", daily_limit_millions: ""})

      assert is_nil(Ecto.Changeset.get_field(cs, :daily_limit_since))
      assert ProviderLimits.daily_limit(%ProviderModel{daily_limit_unit: nil}) == :none
    end

    test "an offer without a daily limit is valid and stays uncapped" do
      changeset = changeset(%{})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :daily_limit_unit) == nil
      assert Ecto.Changeset.get_field(changeset, :daily_limit_amount) == nil
    end

    test "accepts a token cap as a whole number" do
      changeset = daily_limit_changeset("tokens", "5000000")

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :daily_limit_unit) == "tokens"
      assert Decimal.equal?(Ecto.Changeset.get_field(changeset, :daily_limit_amount), 5_000_000)
    end

    test "accepts a dollar cap with cents" do
      changeset = daily_limit_changeset("usd", "12.75")

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :daily_limit_unit) == "usd"
      assert Decimal.equal?(Ecto.Changeset.get_field(changeset, :daily_limit_amount), "12.75")
    end

    test "rejects a unit outside the closed vocabulary" do
      changeset = daily_limit_changeset("bananas", "10")

      refute changeset.valid?

      assert %{daily_limit_unit: [message]} = errors_on(changeset)
      assert message =~ "tokens"
      assert message =~ "usd"
    end

    test "rejects a unit without an amount" do
      changeset = changeset(%{daily_limit_unit: "tokens"})

      refute changeset.valid?
      assert %{daily_limit_amount: [_]} = errors_on(changeset)
    end

    test "rejects an amount without a unit" do
      changeset = changeset(%{daily_limit_amount: "1000"})

      refute changeset.valid?
      assert %{daily_limit_amount: [_]} = errors_on(changeset)
    end

    test "rejects a zero or negative amount in either unit" do
      for {unit, amount} <- [{"tokens", "0"}, {"usd", "0"}, {"usd", "-1"}],
          changeset = daily_limit_changeset(unit, amount) do
        refute changeset.valid?, "expected #{unit}=#{amount} to be rejected"
        assert %{daily_limit_amount: [_]} = errors_on(changeset)
      end
    end

    test "rejects a fractional token cap but allows fractional dollars" do
      refute daily_limit_changeset("tokens", "1.5").valid?
      assert daily_limit_changeset("usd", "1.5").valid?
    end
  end

  describe "resolution for the gate (P2)" do
    test "an offer without a cap resolves to :none and leaves RPM alone" do
      provider = %Provider{max_rpm: 60, max_concurrent: 8, max_concurrent_per_user: 2}
      offer = %ProviderModel{}

      assert ProviderLimits.daily_limit(offer) == :none

      limits = ProviderLimits.effective_limits(provider, offer)

      assert limits.daily_limit == :none
      assert limits.max_rpm == 60
      assert limits.max_concurrent == 8
      assert limits.max_concurrent_per_user == 2
      assert is_integer(limits.receive_timeout_ms)
    end

    test "a token cap resolves to an integer amount" do
      offer = %ProviderModel{
        daily_limit_unit: "tokens",
        daily_limit_amount: Decimal.new("5000000")
      }

      assert ProviderLimits.daily_limit(offer) == %{unit: :tokens, amount: 5_000_000, since: nil}
    end

    test "a dollar cap resolves to a Decimal amount" do
      offer = %ProviderModel{daily_limit_unit: "usd", daily_limit_amount: Decimal.new("3.25")}

      assert %{unit: :usd, amount: amount} = ProviderLimits.daily_limit(offer)
      assert Decimal.equal?(amount, "3.25")
    end

    test "a half-written row resolves to :none instead of raising" do
      assert ProviderLimits.daily_limit(%ProviderModel{daily_limit_unit: "tokens"}) == :none

      assert ProviderLimits.daily_limit(%ProviderModel{daily_limit_amount: Decimal.new("10")}) ==
               :none

      assert ProviderLimits.daily_limit(%ProviderModel{
               daily_limit_unit: "usd",
               daily_limit_amount: Decimal.new("0")
             }) == :none
    end

    test "the cap does not inherit from the provider: it is the offer's own" do
      provider = %Provider{max_rpm: 60}
      offer = %ProviderModel{daily_limit_unit: "tokens", daily_limit_amount: Decimal.new("10")}

      # Two offers of the same provider resolve independently, because the
      # number lives on the row and not on the provider.
      other_offer = %ProviderModel{}

      assert ProviderLimits.effective_limits(provider, offer).daily_limit == %{
               unit: :tokens,
               amount: 10,
               since: nil
             }

      assert ProviderLimits.effective_limits(provider, other_offer).daily_limit == :none
    end

    test "tolerates a plain map, so callers without the struct still resolve" do
      assert ProviderLimits.daily_limit(%{
               daily_limit_unit: "tokens",
               daily_limit_amount: 42
             }) == %{unit: :tokens, amount: 42, since: nil}
    end
  end
end
