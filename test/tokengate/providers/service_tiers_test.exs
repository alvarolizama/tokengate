defmodule Tokengate.Providers.ServiceTiersTest do
  @moduledoc """
  `service_tier` por oferta: qué tiers vende cada proveedor y el contrato del
  changeset — el select es dueño de `extra_body["service_tier"]`.
  """

  use ExUnit.Case, async: true

  alias Tokengate.Providers.{ProviderModel, ServiceTiers}

  @provider_id "5b0c8f0e-2222-4000-8000-000000000002"

  # `provider_id` NO se castea (lo pone el contexto, no el params), así que la
  # fila se arma con el id ya puesto y el changeset sólo ve los campos del form.
  defp base_attrs do
    %{
      upstream_model: "glm-5p3",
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

  # The form submits STRING keys; Ecto rejects a map that mixes both kinds,
  # so the base attrs follow whichever the test's own attrs use.
  defp form_changeset(attrs) when is_map_key(attrs, "service_tier") do
    string_base = Map.new(base_attrs(), fn {key, value} -> {Atom.to_string(key), value} end)

    ProviderModel.changeset(
      %ProviderModel{provider_id: @provider_id},
      Map.merge(string_base, attrs)
    )
  end

  # Una fila YA guardada, con su body extra.
  defp stored(extra_body) do
    struct(
      ProviderModel,
      Map.merge(base_attrs(), %{provider_id: @provider_id, extra_body: extra_body})
    )
  end

  describe "catálogo" do
    test "cada proveedor lista sus propios tiers y uno sin catálogo no ofrece ninguno" do
      assert ServiceTiers.values_for("fireworks-ai") == ~w(priority spot)
      assert ServiceTiers.values_for("openrouter") == ~w(default flex priority ultrafast)
      assert ServiceTiers.values_for("openai") == ~w(flex priority)

      assert ServiceTiers.values_for(nil) == []
      assert ServiceTiers.values_for("a-custom-provider") == []

      assert ServiceTiers.tiered?("fireworks-ai")
      refute ServiceTiers.tiered?("a-custom-provider")
    end

    test "known_values es la unión de todo lo que el form puede mandar" do
      assert ServiceTiers.known_values() == ~w(default flex priority spot ultrafast)
    end
  end

  describe "changeset" do
    test "el tier elegido se guarda en el body extra junto a los demás overrides" do
      changeset =
        form_changeset(%{"service_tier" => "spot", "extra_body" => %{"temperature" => 0.2}})

      assert changeset.valid?

      assert Ecto.Changeset.get_change(changeset, :extra_body) ==
               %{"service_tier" => "spot", "temperature" => 0.2}
    end

    test "Standard (vacío) borra la key y deja el resto del body extra" do
      changeset =
        %{"service_tier" => ""}
        |> then(
          &ProviderModel.changeset(stored(%{"service_tier" => "spot", "temperature" => 0.2}), &1)
        )

      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :extra_body) == %{"temperature" => 0.2}
    end

    test "un tier fuera del catálogo se rechaza y no toca el body extra" do
      changeset = changeset(%{service_tier: "turbo"})

      refute changeset.valid?
      assert [{"is invalid", _}] = Keyword.get_values(changeset.errors, :service_tier)
      refute Map.has_key?(changeset.changes, :extra_body)
    end

    test "sin el select en pantalla, el tier escrito a mano en el JSON se conserva" do
      changeset =
        ProviderModel.changeset(stored(%{"service_tier" => "priority", "temperature" => 0.2}), %{
          display_name: "Renamed"
        })

      assert changeset.valid?
      refute Map.has_key?(changeset.changes, :extra_body)
    end

    test "service_tier/1 lee el tier guardado" do
      assert ProviderModel.service_tier(stored(%{"service_tier" => "flex"})) == "flex"
      assert ProviderModel.service_tier(stored(%{"temperature" => 0.2})) == nil
      assert ProviderModel.service_tier(stored(nil)) == nil
    end
  end
end
