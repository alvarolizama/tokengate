defmodule Tokengate.Providers.ModelTest do
  use ExUnit.Case, async: true

  alias Tokengate.Providers.{Lab, Model, ModelRoute}

  describe "mark/2" do
    test "el lab vinculado manda: su logo, si no su icono, si no el default del lab" do
      logo = %Lab{key: "openai", logo_url: "https://x/o.svg"}

      assert Model.mark(%Model{lab_key: "openai"}, %{"openai" => logo}) ==
               {:logo, "https://x/o.svg"}

      icon = %Lab{key: "openai", icon: "hero-fire"}
      assert Model.mark(%Model{lab_key: "openai"}, %{"openai" => icon}) == {:icon, "hero-fire"}

      bare = %Lab{key: "openai"}
      assert Model.mark(%Model{lab_key: "openai"}, %{"openai" => bare}) == {:icon, "hero-beaker"}
    end

    test "sin lab conocido cae al icono propio y, si tampoco hay, al genérico" do
      assert Model.mark(%Model{lab_key: "fantasma", icon: "hero-bolt"}, %{"otro" => %Lab{}}) ==
               {:icon, "hero-bolt"}

      assert Model.mark(%Model{}, %{}) == {:icon, Model.default_icon()}
      assert Model.mark(%Model{}, nil) == {:icon, Model.default_icon()}
    end
  end

  describe "changeset — icono" do
    test "vacío se guarda como nil: una sola representación de «sin icono»" do
      changeset = Model.changeset(%Model{}, %{name: "m", context_window: 1, icon: ""})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :icon) == nil
    end

    test "rechaza algo que no es un hero icon" do
      changeset = Model.changeset(%Model{}, %{name: "m", context_window: 1, icon: "beaker"})

      refute changeset.valid?

      assert {"must be a hero icon name, e.g. hero-cpu-chip", _} =
               changeset.errors[:icon]
    end
  end

  describe "changeset — effort policy" do
    test "acepta el vocabulario low/medium/high" do
      changeset =
        Model.changeset(%Model{}, %{
          name: "m",
          context_window: 1,
          effort_default: "low",
          effort_override: "high"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :effort_default) == "low"
      assert Ecto.Changeset.get_field(changeset, :effort_override) == "high"
    end

    test "rechaza valores fuera del vocabulario" do
      changeset =
        Model.changeset(%Model{}, %{name: "m", context_window: 1, effort_default: "max"})

      refute changeset.valid?
      assert {"is invalid", _} = changeset.errors[:effort_default]
    end

    test "vacío se guarda como nil: una sola representación de «sin política»" do
      changeset =
        Model.changeset(%Model{}, %{name: "m", context_window: 1, effort_default: ""})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :effort_default) == nil
    end
  end

  describe "changeset — model_type" do
    test "rerank vuelve a ser un tipo válido (sin context_window obligatorio)" do
      assert "rerank" in Model.model_types()

      changeset =
        Model.changeset(%Model{}, %{
          name: "qwen3-reranker-8b",
          model_type: "rerank"
        })

      assert changeset.valid?
    end

    test "un tipo fuera del vocabulario sigue siendo inválido" do
      changeset =
        Model.changeset(%Model{}, %{name: "m", context_window: 1, model_type: "video"})

      refute changeset.valid?
      assert {"is invalid", _} = changeset.errors[:model_type]
    end
  end

  ## pricing_status/1 ----------------------------------------------------

  alias Tokengate.Providers.ProviderModel

  @d0 Decimal.new("0")
  @d1 Decimal.new("0.15")
  @d60 Decimal.new("0.6")
  @d01 Decimal.new("0.01")

  defp paid_token_offer,
    do:
      struct!(ProviderModel, %{
        enabled: true,
        pricing_unit: "per_1m_tokens",
        input_cost_per_million: @d1,
        output_cost_per_million: @d60
      })

  defp route(offer, enabled \\ true),
    do: %ModelRoute{enabled: enabled, provider_model: offer}

  defp model_with(routes), do: %Model{routes: routes}

  describe "pricing_status/1 — un solo estado" do
    test "un modelo sin rutas es sin precio" do
      assert Model.pricing_status(model_with([])) == :unpriced
      assert Model.pricing_status(%Model{}) == :unpriced
      assert Model.pricing_status(nil) == :unpriced
    end

    test "una oferta de pago por tokens es de pago" do
      assert model_with([route(paid_token_offer())]) |> Model.pricing_status() == :paid
    end

    test "una oferta de token con las tarifas requeridas en cero es gratis" do
      offer = %{
        paid_token_offer()
        | input_cost_per_million: @d0,
          output_cost_per_million: @d0
      }

      assert model_with([route(offer)]) |> Model.pricing_status() == :free
    end

    test "una tarifa de token incompleta es sin precio, no gratis (trampa 1)" do
      # Sólo entrada: token_pricing/3 exige entrada Y salida.
      offer = struct!(ProviderModel, %{input_cost_per_million: @d1})
      assert model_with([route(offer)]) |> Model.pricing_status() == :unpriced

      # Sólo salida.
      offer = struct!(ProviderModel, %{output_cost_per_million: @d60})
      assert model_with([route(offer)]) |> Model.pricing_status() == :unpriced
    end

    test "una oferta no-token cobra por unit_cost, y también puede cobrar, ser gratis o quedarse sin precio" do
      image = struct!(ProviderModel, %{enabled: true, pricing_unit: "per_image", unit_cost: @d01})
      assert model_with([route(image)]) |> Model.pricing_status() == :paid

      free_image =
        struct!(ProviderModel, %{enabled: true, pricing_unit: "per_image", unit_cost: @d0})

      assert model_with([route(free_image)]) |> Model.pricing_status() == :free

      no_cost = struct!(ProviderModel, %{enabled: true, pricing_unit: "per_minute"})
      assert model_with([route(no_cost)]) |> Model.pricing_status() == :unpriced
    end

    test "una ruta deshabilitada no puede volver de pago al modelo (trampa 2)" do
      assert model_with([route(paid_token_offer(), false)]) |> Model.pricing_status() == :unpriced
    end

    test "una oferta deshabilitada tampoco" do
      disabled_put =
        struct!(ProviderModel, %{
          enabled: false,
          input_cost_per_million: @d1,
          output_cost_per_million: @d60
        })

      assert model_with([route(disabled_put)]) |> Model.pricing_status() == :unpriced
    end
  end

  describe "pricing_status/1 — mixto" do
    test "pago con gratis es mixto" do
      free_offer =
        struct!(ProviderModel, %{
          enabled: true,
          input_cost_per_million: @d0,
          output_cost_per_million: @d0
        })

      assert model_with([route(paid_token_offer()), route(free_offer)]) |> Model.pricing_status() ==
               :mixed
    end

    test "pago con sin precio es mixto" do
      incomplete = struct!(ProviderModel, %{input_cost_per_million: @d1})

      assert model_with([route(paid_token_offer()), route(incomplete)]) |> Model.pricing_status() ==
               :mixed
    end

    test "gratis con sin precio también es mixto" do
      free_offer =
        struct!(ProviderModel, %{
          enabled: true,
          input_cost_per_million: @d0,
          output_cost_per_million: @d0
        })

      incomplete = struct!(ProviderModel, %{input_cost_per_million: @d1})

      assert model_with([route(free_offer), route(incomplete)]) |> Model.pricing_status() ==
               :mixed
    end

    test "dos rutas del mismo estado no se vuelven mixtas" do
      paid_unit =
        struct!(ProviderModel, %{enabled: true, pricing_unit: "per_image", unit_cost: @d01})

      assert model_with([route(paid_token_offer()), route(paid_unit)]) |> Model.pricing_status() ==
               :paid
    end
  end

  describe "ProviderModel.pricing_state/1" do
    test "una tarifa de caché positiva también cobra" do
      offer =
        struct!(ProviderModel, %{
          input_cost_per_million: @d0,
          output_cost_per_million: @d0,
          cache_cost_per_million: @d01
        })

      assert ProviderModel.pricing_state(offer) == :paid
    end

    test "una struct que no es de oferta cae en sin precio sin explotar" do
      assert ProviderModel.pricing_state(nil) == :unpriced
      assert ProviderModel.pricing_state(%{}) == :unpriced
    end
  end
end
