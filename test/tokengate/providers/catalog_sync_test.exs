defmodule Tokengate.Providers.CatalogSyncTest do
  @moduledoc """
  El arranque materializa los proveedores que models.dev NO publica.

  `seed_if_empty/0` sólo actúa con la tabla VACÍA; en la instancia que ya sirve
  tráfico la tabla nunca vuelve a estar vacía, así que la fila del proveedor
  code-owned tiene que venir de código en CADA arranque y materializarse como
  builtin para llegar al picker de alta de proveedor.
  """

  use Tokengate.DataCase, async: true

  alias Tokengate.Providers.{
    CatalogProvider,
    CatalogSync
  }

  alias Tokengate.Providers.{Provider, ProviderModel}
  alias Tokengate.Repo
  alias Tokengate.SmartRouter

  describe "code-owned providers" do
    test "a NON-empty mirror still gets them (a live instance never re-seeds)" do
      assert Repo.aggregate(CatalogProvider, :count) > 0

      assert :ok = CatalogSync.ensure_code_providers()

      row = Repo.get!(CatalogProvider, "typesafe")
      assert row.status == "active"
      assert row.name == "TypeSafe"
      assert row.base_url == "https://api.typesafe.ai/v1"
      assert row.fetched_at != nil
    end

    test "it materializes as a builtin, so it lands in the provider picker" do
      assert :ok = CatalogSync.ensure_code_providers()
      assert :ok = CatalogSync.materialize()

      provider = Repo.get_by(Provider, key: "typesafe")

      assert provider
      assert provider.source == "builtin"
      assert provider.dialect == "typesafe"
      assert provider.base_url == "https://api.typesafe.ai/v1"
      assert provider.status == "active"
      assert "decision" in provider.capabilities
    end

    test "it is idempotent: a second run writes nothing" do
      assert :ok = CatalogSync.ensure_code_providers()
      first = Repo.get!(CatalogProvider, "typesafe")

      assert :ok = CatalogSync.ensure_code_providers()
      second = Repo.get!(CatalogProvider, "typesafe")

      assert second.fingerprint == first.fingerprint
      assert second.updated_at == first.updated_at
    end
  end

  describe "code-declared decision offers" do
    @plan_keys ~w(alibaba-token-plan alibaba-token-plan-cn)

    # The Token Plan serves its decision model at
    # `POST /compatible-mode/v1/systemone`, protocol TypeSafe System One,
    # upstream id `decision-model` (Model Studio). The sync materializes the
    # OFFER so the decisions surface works out of the box.
    test "the Token Plan serves decision-model in both regions after the sync" do
      assert :ok = CatalogSync.ensure_code_providers()
      assert :ok = CatalogSync.materialize()

      for key <- @plan_keys do
        provider = Repo.get_by!(Provider, key: key)

        offer =
          Repo.get_by!(ProviderModel,
            provider_id: provider.id,
            upstream_model: "decision-model"
          )

        assert offer.model_type == "decision"
        assert offer.enabled == true
      end
    end

    # The offer the operator already described (an edit, a rename, a disable)
    # is theirs: the sync only INSERTs what is missing.
    test "it is idempotent: an existing offer is never rewritten" do
      assert :ok = CatalogSync.ensure_code_providers()
      assert :ok = CatalogSync.materialize()

      provider = Repo.get_by!(Provider, key: "alibaba-token-plan")

      offer =
        Repo.get_by!(ProviderModel, provider_id: provider.id, upstream_model: "decision-model")

      {:ok, _} = offer |> Ecto.Changeset.change(enabled: false) |> Repo.update()

      assert :ok = CatalogSync.materialize()

      assert Repo.reload!(offer).enabled == false
    end

    # Routing side: /v1/decisions resolves a `decision` model through a
    # `model_routes` lane onto the offer the sync materialized.
    test "/v1/decisions routing resolves the Token Plan offer" do
      assert :ok = CatalogSync.ensure_code_providers()
      assert :ok = CatalogSync.materialize()

      provider = Repo.get_by!(Provider, key: "alibaba-token-plan")

      offer =
        Repo.get_by!(ProviderModel, provider_id: provider.id, upstream_model: "decision-model")

      # Mounting a key is operator-side, same as for every builtin offer
      # (TypeSafe's Jev included): the sync cannot own a secret.
      {:ok, _key} =
        Tokengate.Providers.create_api_key(%{
          provider_id: provider.id,
          api_key_encrypted: "«redacted:sk-sp-…»"
        })

      u = System.unique_integer([:positive])

      {:ok, model} =
        Tokengate.Providers.create_model(%{
          name: "plan-decision-#{u}",
          context_window: 128_000,
          model_type: "decision"
        })

      {:ok, _route} =
        Tokengate.Providers.create_route(%{
          model_id: model.id,
          provider_model_id: offer.id,
          priority: 1,
          enabled: true
        })

      assert {:ok, lane} = SmartRouter.resolve_decision_lane(model.id)
      assert lane.upstream_model == "decision-model"
      assert lane.provider_model.provider.key == "alibaba-token-plan"
      assert lane.model_type == "decision"
    end
  end
end
