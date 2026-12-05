defmodule Tokengate.Providers.CatalogSync do
  @moduledoc """
  Boot-time materialization of the provider catalog.

  Per mirror row in `catalog_providers` (models.dev identity + code
  customizations), it upserts the matching `providers` row by `key`:

    * `name`, `base_url`, `doc_url`, `logo_url`, `dialect` and `capabilities`
      are stamped from the catalog (`Catalog.base_url/1` applies the code
      override when a provider declares one);
    * a provider the gateway cannot serve (no base URL, or an npm package with
      no dialect) is SKIPPED — no row is materialized until it is supported;
    * rows are only written when a value actually changed, so a boot with an
      unchanged catalog issues zero updates;
    * `source: "custom"` rows are never touched, and nothing is ever deleted
      (a materialized provider may be serving traffic);
    * the decision offers the code declares (`ServiceModels.@known_ids`) are
      materialized as `provider_models` as well, INSERT-if-absent — the
      surface the gateway can route out of the box travels with the release.

  Also seeds the mirrors from the vendored snapshots when they are empty
  (providers and labs), so `sync/0` is the single entry point that makes a fresh
  instance usable.

  ## Two entry points, on purpose

  `sync/0` is the BOOT path: it seeds the two mirrors and then materializes.
  `materialize/0` is the REFRESH path (called by `CatalogRefreshWorker` after it
  wrote the mirror): it materializes only, and seeds nothing.

  The split matters because seeding from a snapshot is a boot concern. A refresh
  that seeded would write rows the live payload it just downloaded is about to
  describe — the operator would see counters for a run that wrote nothing (the
  snapshot did), and the refresh's own insert path would never run on a fresh
  database.

  Idempotent; failures are logged, not raised (the app must boot).
  """

  require Logger
  import Ecto.Query, only: [from: 2]

  alias Tokengate.Providers.{
    Catalog,
    CatalogProvider,
    CatalogSeed,
    Provider,
    ProviderModel,
    ServiceModels
  }

  alias Tokengate.Repo

  @doc "Boot path: seed the mirrors from the vendored snapshots, then materialize."
  def sync do
    CatalogSeed.seed_if_empty()
    CatalogSeed.seed_labs_if_empty()
    ensure_code_providers()
    materialize()
  end

  @doc """
  Materialize the mirror into the operator's `providers` table.

  Called at boot (after the seeds, via `sync/0`) and by the refresh worker right
  after it wrote the mirror — that is what makes a base URL fix land on a running
  instance without a restart. Seeds nothing: see the moduledoc.
  """
  def materialize do
    entries = Repo.all(from c in CatalogProvider, order_by: [asc: c.key])

    keys = Enum.map(entries, & &1.key)

    existing_providers =
      if keys == [] do
        %{}
      else
        from(p in Provider, where: p.key in ^keys)
        |> Repo.all()
        |> Map.new(&{&1.key, &1})
      end

    {materialized, skipped} =
      Enum.reduce(entries, {0, 0}, fn entry, {ok, skip} ->
        case materialize(entry, existing_providers) do
          :ok -> {ok + 1, skip}
          :skipped -> {ok, skip + 1}
        end
      end)

    materialize_seed_offers("decision")

    if skipped > 0 do
      Logger.debug("[catalog sync] #{materialized} provider(s) materialized, #{skipped} skipped")
    end

    :ok
  rescue
    e -> Logger.error("[catalog sync] failed: #{Exception.message(e)}")
  end

  # The offers the CODE itself declares, as provider_models.
  #
  # `ServiceModels.@known_ids` is the single code-level declaration of verified
  # upstream ids per provider — the same table the model alta reads when the
  # provider publishes no live catalogue — so the ids materialized here come
  # from that table, never restated. Materializing means the surface works
  # without an operator remembering to retype the id.
  #
  # Scope: ONLY the Token Plan. Its decision model exists as exactly ONE id
  # (`decision-model`, the wire's own contract with Model Studio), publishes no
  # per-service catalog to list it from, and there is nothing for the operator
  # to describe — leaving it out (or typing it by hand) is what made the
  # decisions surface dead on a fresh plan row. Every other seed in
  # `@known_ids` (TypeSafe's Jev aliases, the media ids…) stays picker-only:
  # which alias and what pricing are operator choices.
  #
  # INSERT-if-absent, race-free via the (provider_id, upstream_model) unique
  # index: an offer the operator already created, edited or disabled is theirs
  # and is never touched again.
  @code_offer_keys ~w(alibaba-token-plan alibaba-token-plan-cn)

  defp materialize_seed_offers(type) do
    providers =
      from(p in Provider, where: p.key in ^@code_offer_keys and p.source == "builtin")
      |> Repo.all()
      |> Map.new(&{&1.key, &1})

    Enum.each(@code_offer_keys, fn provider_key ->
      case Map.get(providers, provider_key) do
        nil ->
          :ok

        provider ->
          # The seed of the key WINS over the shared surface: the Token Plan
          # declares its own exactly because its subset differs from DashScope.
          Enum.each(ServiceModels.known_ids(provider_key, type), fn upstream_model ->
            ensure_seed_offer(provider, upstream_model, type)
          end)
      end
    end)

    :ok
  end

  defp ensure_seed_offer(provider, upstream_model, model_type) do
    %ProviderModel{provider_id: provider.id}
    |> Ecto.Changeset.change(%{
      upstream_model: upstream_model,
      model_type: model_type,
      enabled: true
    })
    |> Repo.insert(
      on_conflict: :nothing,
      conflict_target: [:provider_id, :upstream_model]
    )

    :ok
  end

  @doc """
  Upserts the CODE-OWNED provider rows into the mirror.

  A provider models.dev does not publish at all (its row, name, base URL and
  logo exist only in `Catalog.@code_providers`) still has to reach
  `catalog_providers`, because that mirror is the single input `materialize/0`
  reads.

  Two reasons this is not the vendored snapshot's job:

    * `CatalogSeed.seed_if_empty/0` only seeds an EMPTY table, so a running
      instance — which never goes back to empty — would never see the row;
    * `priv/models_dev/providers.json` is read at COMPILE time, so it is baked
      into the release image and a hand edit drifts from the code.

  Idempotent on the same rule as `apply_entries/1`: a row whose fingerprint
  already matches is not written, so an unchanged boot issues zero updates.
  Never raises — the app must boot.
  """
  @spec ensure_code_providers() :: :ok
  def ensure_code_providers do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    entries = Catalog.code_providers()
    keys = Enum.map(entries, & &1.key)

    existing_by_key =
      if keys == [] do
        %{}
      else
        from(c in CatalogProvider, where: c.key in ^keys)
        |> Repo.all()
        |> Map.new(&{&1.key, &1})
      end

    Enum.each(entries, fn entry ->
      attrs =
        entry
        |> Map.merge(%{fetched_at: now, status: "active"})
        |> Map.put(:fingerprint, CatalogProvider.fingerprint(entry))

      case Map.get(existing_by_key, entry.key) do
        nil ->
          %CatalogProvider{} |> CatalogProvider.changeset(attrs) |> Repo.insert()

        %CatalogProvider{fingerprint: fingerprint, status: "active"}
        when fingerprint == attrs.fingerprint ->
          :ok

        %CatalogProvider{} = row ->
          row |> CatalogProvider.changeset(attrs) |> Repo.update()
      end
    end)

    :ok
  rescue
    e ->
      Logger.error("[catalog sync] code-owned providers failed: #{Exception.message(e)}")
      :ok
  end

  # The lab mirror: upserts builtin rows from the vendored snapshot. Kept as a
  # separate entry point so `sync/0` stays the boot path for providers; the lab
  # half is covered by the seed + the refresh worker.
  def sync_labs do
    CatalogSeed.seed_labs_if_empty()
    :ok
  rescue
    e -> Logger.error("[catalog sync] labs failed: #{Exception.message(e)}")
  end

  # Only catalog rows still present upstream materialize. A "stale" row (gone
  # from models.dev) keeps whatever `providers` row it already has — deleting
  # it would cascade credentials.
  defp materialize(%CatalogProvider{status: "stale"}, _existing_providers), do: :skipped

  defp materialize(%CatalogProvider{} = entry, existing_providers) do
    case Catalog.unsupported_reason(entry) do
      nil ->
        upsert(entry, Map.get(existing_providers, entry.key))
        :ok

      reason ->
        Logger.debug("[catalog sync] #{entry.key} not materialized: #{reason}")
        :skipped
    end
  end

  defp upsert(entry, existing) do
    {:ok, dialect} = Catalog.dialect(entry)

    attrs = %{
      name: entry.name,
      base_url: Catalog.base_url(entry),
      doc_url: entry.doc_url,
      logo_url: entry.logo_url,
      dialect: dialect,
      capabilities: Catalog.capabilities(entry.key)
    }

    case existing do
      nil ->
        %Provider{}
        |> Ecto.Changeset.change(
          Map.merge(attrs, %{key: entry.key, source: "builtin", status: "active"})
        )
        |> Repo.insert()

      # A custom row that happens to carry this key is operator-owned.
      %Provider{source: "custom"} ->
        :ok

      %Provider{} = provider ->
        changes = Enum.reject(attrs, fn {field, value} -> Map.get(provider, field) == value end)

        if changes == [] do
          :ok
        else
          provider
          |> Ecto.Changeset.change(Map.new(changes))
          |> Repo.update()
        end
    end
  end

  def child_spec(_arg) do
    Supervisor.child_spec(
      {Task, fn -> sync() end},
      id: __MODULE__,
      restart: :temporary
    )
  end
end
