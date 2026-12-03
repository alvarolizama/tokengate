defmodule Tokengate.Repo.Migrations.RefactorProvidersModelsAndRoutes do
  @moduledoc """
  S1: separa la oferta upstream (`provider_models` + `provider_model_api_keys`)
  del ruteo por alias (`model_routes`), renombra `provider_credentials` a
  `provider_api_keys` conservando UUIDs y elimina `credential_pools`,
  `credential_pool_members` y `model_providers`.

  Los `id` de `provider_api_keys` y de `model_routes` son los históricos: los
  logs siguen apuntando a ellos. `provider_models` es una tabla nueva y sus
  ids se generan aquí.
  """

  use Ecto.Migration

  def up do
    execute("""
    ALTER TABLE public.provider_credentials RENAME TO provider_api_keys
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_credentials_pkey TO provider_api_keys_pkey
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_credentials_status_check TO provider_api_keys_status_check
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_credentials_provider_id_fkey TO provider_api_keys_provider_id_fkey
    """)

    execute("""
    ALTER INDEX public.provider_credentials_id_provider_id_unique_index
      RENAME TO provider_api_keys_id_provider_id_unique_index
    """)

    execute("""
    ALTER INDEX public.provider_credentials_provider_id_index
      RENAME TO provider_api_keys_provider_id_index
    """)

    # ---------------------------------------------------------------
    # providers.default_api_key_id
    # ---------------------------------------------------------------
    execute("""
    ALTER TABLE public.providers
      ADD COLUMN default_api_key_id uuid NULL
      REFERENCES public.provider_api_keys(id) ON DELETE SET NULL
    """)

    execute("""
    CREATE INDEX providers_default_api_key_id_index ON public.providers (default_api_key_id)
    """)

    execute("""
    UPDATE public.providers p
    SET default_api_key_id = k.id
    FROM (
      SELECT DISTINCT ON (provider_id) id, provider_id
      FROM public.provider_api_keys
      ORDER BY provider_id,
        (CASE WHEN status = 'active' THEN 0 ELSE 1 END) ASC,
        inserted_at ASC,
        id ASC
    ) k
    WHERE p.id = k.provider_id AND p.default_api_key_id IS NULL
    """)

    # ---------------------------------------------------------------
    # provider_models
    # ---------------------------------------------------------------
    execute("""
    CREATE TABLE public.provider_models (
      id uuid PRIMARY KEY,
      provider_id uuid NOT NULL REFERENCES public.providers(id) ON DELETE RESTRICT,
      upstream_model varchar(255) NOT NULL,
      display_name varchar(255),
      model_type varchar(255) NOT NULL DEFAULT 'llm',
      enabled boolean NOT NULL DEFAULT true,
      use_default_api_key boolean NOT NULL DEFAULT true,
      pricing_unit varchar(255) NOT NULL DEFAULT 'per_1m_tokens',
      input_cost_per_million numeric(12,6),
      output_cost_per_million numeric(12,6),
      cache_cost_per_million numeric(12,6),
      cache_write_cost_per_million numeric(12,6),
      unit_cost numeric,
      max_rpm integer,
      max_concurrent integer,
      max_concurrent_per_user integer,
      receive_timeout_ms integer,
      extra_body jsonb NOT NULL DEFAULT '{}'::jsonb,
      omit_body_fields varchar(255)[] NOT NULL DEFAULT ARRAY[]::varchar(255)[],
      omit_headers varchar(255)[] NOT NULL DEFAULT ARRAY[]::varchar(255)[],
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL,
      CONSTRAINT provider_models_model_type_check
        CHECK (model_type IN ('llm', 'embedding', 'decision', 'stt', 'tts', 'image')),
      CONSTRAINT provider_models_pricing_unit_check
        CHECK (pricing_unit IN (
          'per_1m_tokens', 'per_1k_tokens', 'per_request', 'per_image', 'per_megapixel',
          'per_second', 'per_minute', 'per_1k_characters'
        )),
      CONSTRAINT provider_models_max_rpm_check CHECK (max_rpm IS NULL OR max_rpm > 0),
      CONSTRAINT provider_models_max_concurrent_check
        CHECK (max_concurrent IS NULL OR max_concurrent > 0),
      CONSTRAINT provider_models_max_concurrent_per_user_check
        CHECK (max_concurrent_per_user IS NULL OR max_concurrent_per_user > 0),
      CONSTRAINT provider_models_receive_timeout_ms_check
        CHECK (receive_timeout_ms IS NULL OR receive_timeout_ms > 0)
    )
    """)

    execute("""
    CREATE UNIQUE INDEX provider_models_provider_id_upstream_model_index
      ON public.provider_models (provider_id, upstream_model)
    """)

    execute("""
    CREATE UNIQUE INDEX provider_models_id_provider_id_index
      ON public.provider_models (id, provider_id)
    """)

    execute("""
    CREATE INDEX provider_models_provider_id_index ON public.provider_models (provider_id)
    """)

    # ---------------------------------------------------------------
    # provider_model_api_keys
    # ---------------------------------------------------------------
    execute("""
    CREATE TABLE public.provider_model_api_keys (
      id uuid PRIMARY KEY,
      provider_model_id uuid NOT NULL,
      api_key_id uuid NOT NULL,
      provider_id uuid NOT NULL,
      position integer NOT NULL,
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL,
      CONSTRAINT provider_model_api_keys_position_check CHECK (position >= 1),
      CONSTRAINT provider_model_api_keys_provider_model_id_provider_id_fkey
        FOREIGN KEY (provider_model_id, provider_id)
        REFERENCES public.provider_models(id, provider_id) ON DELETE CASCADE,
      CONSTRAINT provider_model_api_keys_api_key_id_provider_id_fkey
        FOREIGN KEY (api_key_id, provider_id)
        REFERENCES public.provider_api_keys(id, provider_id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE UNIQUE INDEX provider_model_api_keys_provider_model_id_api_key_id_index
      ON public.provider_model_api_keys (provider_model_id, api_key_id)
    """)

    execute("""
    CREATE UNIQUE INDEX provider_model_api_keys_provider_model_id_position_index
      ON public.provider_model_api_keys (provider_model_id, position)
    """)

    execute("""
    CREATE INDEX provider_model_api_keys_api_key_id_index
      ON public.provider_model_api_keys (api_key_id)
    """)

    # ---------------------------------------------------------------
    # model_routes
    # ---------------------------------------------------------------
    execute("""
    CREATE TABLE public.model_routes (
      id uuid PRIMARY KEY,
      model_id uuid NOT NULL REFERENCES public.models(id) ON DELETE CASCADE,
      provider_model_id uuid NOT NULL REFERENCES public.provider_models(id) ON DELETE RESTRICT,
      priority integer NOT NULL DEFAULT 1,
      enabled boolean NOT NULL DEFAULT true,
      sticky_ttl_ms integer,
      exclusive_to_group_id uuid REFERENCES public.groups(id) ON DELETE CASCADE,
      exclusive_to_group_member_id uuid REFERENCES public.group_members(id) ON DELETE CASCADE,
      exclusive_to_service_id uuid REFERENCES public.services(id) ON DELETE CASCADE,
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL,
      CONSTRAINT model_routes_priority_check CHECK (priority >= 0),
      CONSTRAINT model_routes_exclusive_scope_check
        CHECK (num_nonnulls(exclusive_to_group_id, exclusive_to_group_member_id, exclusive_to_service_id) <= 1)
    )
    """)

    execute("""
    CREATE UNIQUE INDEX model_routes_global_unique_index
      ON public.model_routes (model_id, provider_model_id)
      WHERE exclusive_to_group_id IS NULL
        AND exclusive_to_group_member_id IS NULL
        AND exclusive_to_service_id IS NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_routes_group_exclusive_target_unique_index
      ON public.model_routes (model_id, exclusive_to_group_id)
      WHERE exclusive_to_group_id IS NOT NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_routes_member_exclusive_target_unique_index
      ON public.model_routes (model_id, exclusive_to_group_member_id)
      WHERE exclusive_to_group_member_id IS NOT NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_routes_service_exclusive_target_unique_index
      ON public.model_routes (model_id, exclusive_to_service_id)
      WHERE exclusive_to_service_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX model_routes_model_id_index ON public.model_routes (model_id)
    """)

    execute("""
    CREATE INDEX model_routes_provider_model_id_index
      ON public.model_routes (provider_model_id)
    """)

    # ---------------------------------------------------------------
    # Backfill: provider_models (una fila por proveedor + modelo upstream)
    # ---------------------------------------------------------------
    execute("""
    WITH resolved AS (
      SELECT
        mp.id,
        mp.model_id,
        mp.provider_model,
        mp.priority,
        mp.enabled,
        mp.sticky_ttl_ms,
        mp.inserted_at,
        mp.updated_at,
        mp.pricing_unit,
        mp.input_cost_per_million,
        mp.output_cost_per_million,
        mp.cache_cost_per_million,
        mp.cache_write_cost_per_million,
        mp.unit_cost,
        mp.extra_body,
        mp.omit_body_fields,
        mp.omit_headers,
        mp.exclusive_to_group_id,
        mp.exclusive_to_group_member_id,
        mp.exclusive_to_service_id,
        COALESCE(c.provider_id, cp.provider_id) AS provider_id
      FROM public.model_providers mp
      LEFT JOIN public.provider_api_keys c ON c.id = mp.credential_id
      LEFT JOIN public.credential_pools cp ON cp.id = mp.pool_id
    ),
    ranked AS (
      SELECT DISTINCT ON (r.provider_id, r.provider_model)
        r.provider_id,
        r.provider_model,
        r.enabled,
        r.pricing_unit,
        r.input_cost_per_million,
        r.output_cost_per_million,
        r.cache_cost_per_million,
        r.cache_write_cost_per_million,
        r.unit_cost,
        r.extra_body,
        r.omit_body_fields,
        r.omit_headers,
        r.inserted_at,
        r.updated_at,
        COALESCE(m.model_type, 'llm') AS model_type
      FROM resolved r
      LEFT JOIN public.models m ON m.id = r.model_id
      WHERE r.provider_id IS NOT NULL
      ORDER BY
        r.provider_id ASC,
        r.provider_model ASC,
        (r.exclusive_to_group_id IS NULL
          AND r.exclusive_to_group_member_id IS NULL
          AND r.exclusive_to_service_id IS NULL) DESC,
        r.enabled DESC,
        r.priority ASC NULLS LAST,
        r.inserted_at ASC,
        r.id ASC
    )
    INSERT INTO public.provider_models (
      id, provider_id, upstream_model, display_name, model_type, enabled,
      use_default_api_key, pricing_unit, input_cost_per_million,
      output_cost_per_million, cache_cost_per_million,
      cache_write_cost_per_million, unit_cost, extra_body, omit_body_fields,
      omit_headers, inserted_at, updated_at
    )
    SELECT
      gen_random_uuid(), provider_id, provider_model, NULL, model_type, enabled,
      false, pricing_unit, input_cost_per_million, output_cost_per_million,
      cache_cost_per_million, cache_write_cost_per_million, unit_cost,
      extra_body, omit_body_fields, omit_headers, inserted_at, updated_at
    FROM ranked
    """)

    # ---------------------------------------------------------------
    # Backfill: provider_model_api_keys (orden determinista, position 1..N)
    # ---------------------------------------------------------------
    execute("""
    WITH resolved AS (
      SELECT
        mp.provider_model,
        COALESCE(mp.priority, 999999) AS priority,
        COALESCE(c.provider_id, cp.provider_id) AS provider_id,
        COALESCE(mp.credential_id, m.credential_id) AS api_key_id
      FROM public.model_providers mp
      LEFT JOIN public.provider_api_keys c ON c.id = mp.credential_id
      LEFT JOIN public.credential_pools cp ON cp.id = mp.pool_id
      LEFT JOIN public.credential_pool_members m ON m.pool_id = mp.pool_id
    ),
    keys AS (
      SELECT provider_id, provider_model, api_key_id, MIN(priority) AS priority
      FROM resolved
      WHERE api_key_id IS NOT NULL AND provider_id IS NOT NULL
      GROUP BY provider_id, provider_model, api_key_id
    ),
    ordered AS (
      SELECT
        provider_id,
        provider_model,
        api_key_id,
        ROW_NUMBER() OVER (
          PARTITION BY provider_id, provider_model
          ORDER BY priority ASC, api_key_id ASC
        ) AS position
      FROM keys
    )
    INSERT INTO public.provider_model_api_keys (
      id, provider_model_id, api_key_id, provider_id, position, inserted_at, updated_at
    )
    SELECT
      gen_random_uuid(), pm.id, o.api_key_id, o.provider_id, o.position, now(), now()
    FROM ordered o
    JOIN public.provider_models pm
      ON pm.provider_id = o.provider_id AND pm.upstream_model = o.provider_model
    """)

    # Un provider_model sin keys efectivas nunca sirve tráfico.
    execute("""
    UPDATE public.provider_models pm
    SET enabled = false, updated_at = now()
    WHERE pm.enabled = true
      AND NOT EXISTS (
        SELECT 1 FROM public.provider_model_api_keys k WHERE k.provider_model_id = pm.id
      )
    """)

    # ---------------------------------------------------------------
    # Backfill: model_routes (conserva el id de model_providers)
    # ---------------------------------------------------------------
    execute("""
    WITH resolved AS (
      SELECT
        mp.id,
        mp.model_id,
        mp.provider_model,
        mp.priority,
        mp.enabled,
        mp.sticky_ttl_ms,
        mp.inserted_at,
        mp.updated_at,
        mp.exclusive_to_group_id,
        mp.exclusive_to_group_member_id,
        mp.exclusive_to_service_id,
        COALESCE(c.provider_id, cp.provider_id) AS provider_id
      FROM public.model_providers mp
      LEFT JOIN public.provider_api_keys c ON c.id = mp.credential_id
      LEFT JOIN public.credential_pools cp ON cp.id = mp.pool_id
    ),
    winners AS (
      SELECT DISTINCT ON (r.model_id, r.provider_id, r.provider_model)
        r.*
      FROM resolved r
      WHERE r.exclusive_to_group_id IS NULL
        AND r.exclusive_to_group_member_id IS NULL
        AND r.exclusive_to_service_id IS NULL
      ORDER BY r.model_id ASC, r.provider_id ASC, r.provider_model ASC,
        r.enabled DESC, r.priority ASC NULLS LAST, r.id ASC
    ),
    exclusive AS (
      SELECT r.*
      FROM resolved r
      WHERE r.exclusive_to_group_id IS NOT NULL
        OR r.exclusive_to_group_member_id IS NOT NULL
        OR r.exclusive_to_service_id IS NOT NULL
    ),
    chosen AS (
      SELECT * FROM winners
      UNION ALL
      SELECT * FROM exclusive
    )
    INSERT INTO public.model_routes (
      id, model_id, provider_model_id, priority, enabled, sticky_ttl_ms,
      exclusive_to_group_id, exclusive_to_group_member_id,
      exclusive_to_service_id, inserted_at, updated_at
    )
    SELECT
      ch.id,
      ch.model_id,
      pm.id,
      COALESCE(ch.priority, 1),
      ch.enabled,
      ch.sticky_ttl_ms,
      ch.exclusive_to_group_id,
      ch.exclusive_to_group_member_id,
      ch.exclusive_to_service_id,
      ch.inserted_at,
      ch.updated_at
    FROM chosen ch
    JOIN public.provider_models pm
      ON pm.provider_id = ch.provider_id AND pm.upstream_model = ch.provider_model
    WHERE ch.provider_id IS NOT NULL
    """)

    # ---------------------------------------------------------------
    # request_logs.provider_model_id (sin FK: es evidencia histórica)
    # ---------------------------------------------------------------
    execute("""
    ALTER TABLE public.request_logs ADD COLUMN provider_model_id uuid NULL
    """)

    # ---------------------------------------------------------------
    # Fuera las tablas viejas
    # ---------------------------------------------------------------
    execute("DROP TABLE public.model_providers")
    execute("DROP TABLE public.credential_pool_members")
    execute("DROP TABLE public.credential_pools")
  end

  def down do
    # Vuelta estructural: se reconstruyen las tablas viejas y se re-pueblan
    # desde las nuevas (los UUID de model_providers se conservan porque
    # model_routes.id es el mismo).
    execute("""
    CREATE TABLE public.credential_pools (
      id uuid PRIMARY KEY,
      provider_id uuid NOT NULL REFERENCES public.providers(id) ON DELETE RESTRICT,
      name varchar(255) NOT NULL,
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX credential_pools_id_provider_id_unique_index
      ON public.credential_pools (id, provider_id)
    """)

    execute("""
    CREATE UNIQUE INDEX credential_pools_provider_id_name_unique_index
      ON public.credential_pools (provider_id, name)
    """)

    execute("""
    CREATE TABLE public.credential_pool_members (
      id uuid PRIMARY KEY,
      pool_id uuid NOT NULL,
      credential_id uuid NOT NULL,
      provider_id uuid NOT NULL,
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL,
      CONSTRAINT credential_pool_members_credential_id_provider_id_fkey
        FOREIGN KEY (credential_id, provider_id)
        REFERENCES public.provider_api_keys(id, provider_id) ON DELETE RESTRICT,
      CONSTRAINT credential_pool_members_pool_id_provider_id_fkey
        FOREIGN KEY (pool_id, provider_id)
        REFERENCES public.credential_pools(id, provider_id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE UNIQUE INDEX credential_pool_members_pool_id_credential_id_unique_index
      ON public.credential_pool_members (pool_id, credential_id)
    """)

    execute("""
    CREATE TABLE public.model_providers (
      id uuid PRIMARY KEY,
      model_id uuid NOT NULL,
      provider_model varchar(255) NOT NULL,
      priority integer,
      enabled boolean NOT NULL DEFAULT true,
      inserted_at timestamp(0) without time zone NOT NULL,
      updated_at timestamp(0) without time zone NOT NULL,
      credential_id uuid,
      exclusive_to_group_member_id uuid,
      exclusive_to_group_id uuid,
      sticky_ttl_ms integer,
      input_cost_per_million numeric(12,6),
      output_cost_per_million numeric(12,6),
      cache_cost_per_million numeric(12,6),
      exclusive_to_service_id uuid,
      extra_body jsonb NOT NULL DEFAULT '{}'::jsonb,
      omit_body_fields varchar(255)[] NOT NULL DEFAULT ARRAY[]::varchar(255)[],
      omit_headers varchar(255)[] NOT NULL DEFAULT ARRAY[]::varchar(255)[],
      pricing_unit varchar(255) NOT NULL DEFAULT 'per_1m_tokens',
      unit_cost numeric,
      cache_write_cost_per_million numeric(12,6),
      pool_id uuid,
      CONSTRAINT model_providers_one_source_check CHECK (num_nonnulls(credential_id, pool_id) = 1),
      CONSTRAINT model_providers_pricing_unit_check CHECK (pricing_unit IN (
        'per_1m_tokens', 'per_1k_tokens', 'per_request', 'per_image', 'per_megapixel',
        'per_second', 'per_minute', 'per_1k_characters'
      )),
      CONSTRAINT model_providers_credential_id_fkey
        FOREIGN KEY (credential_id) REFERENCES public.provider_api_keys(id),
      CONSTRAINT model_providers_model_alias_id_fkey
        FOREIGN KEY (model_id) REFERENCES public.models(id),
      CONSTRAINT model_providers_exclusive_to_group_id_fkey
        FOREIGN KEY (exclusive_to_group_id) REFERENCES public.groups(id) ON DELETE CASCADE,
      CONSTRAINT model_providers_exclusive_to_group_member_id_fkey
        FOREIGN KEY (exclusive_to_group_member_id) REFERENCES public.group_members(id) ON DELETE CASCADE,
      CONSTRAINT model_providers_exclusive_to_service_id_fkey
        FOREIGN KEY (exclusive_to_service_id) REFERENCES public.services(id) ON DELETE CASCADE,
      CONSTRAINT model_providers_pool_id_fkey
        FOREIGN KEY (pool_id) REFERENCES public.credential_pools(id) ON DELETE RESTRICT
    )
    """)

    execute("""
    CREATE UNIQUE INDEX model_providers_global_credential_unique_index
      ON public.model_providers (credential_id, model_id)
      WHERE exclusive_to_group_member_id IS NULL AND exclusive_to_group_id IS NULL
        AND exclusive_to_service_id IS NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_providers_global_pool_unique_index
      ON public.model_providers (pool_id, model_id)
      WHERE exclusive_to_group_member_id IS NULL AND exclusive_to_group_id IS NULL
        AND exclusive_to_service_id IS NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_providers_group_exclusive_target_unique_index
      ON public.model_providers (model_id, exclusive_to_group_id)
      WHERE exclusive_to_group_id IS NOT NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_providers_member_exclusive_target_unique_index
      ON public.model_providers (model_id, exclusive_to_group_member_id)
      WHERE exclusive_to_group_member_id IS NOT NULL
    """)

    execute("""
    CREATE UNIQUE INDEX model_providers_service_exclusive_target_unique_index
      ON public.model_providers (model_id, exclusive_to_service_id)
      WHERE exclusive_to_service_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX model_providers_model_id_index ON public.model_providers (model_id)
    """)

    # Re-poblado básico: un pool por provider_model con 2+ keys; una sola key
    # se monta directo en el lane.
    execute("""
    INSERT INTO public.credential_pools (id, provider_id, name, inserted_at, updated_at)
    SELECT
      gen_random_uuid(),
      pm.provider_id,
      'migrated-' || left(pm.id::text, 8),
      now(),
      now()
    FROM public.provider_models pm
    WHERE (
      SELECT count(*) FROM public.provider_model_api_keys k
      WHERE k.provider_model_id = pm.id
    ) > 1
    """)

    execute("""
    INSERT INTO public.credential_pool_members (
      id, pool_id, credential_id, provider_id, inserted_at, updated_at
    )
    SELECT
      gen_random_uuid(), cp.id, k.api_key_id, k.provider_id, now(), now()
    FROM public.provider_model_api_keys k
    JOIN public.provider_models pm ON pm.id = k.provider_model_id
    JOIN public.credential_pools cp
      ON cp.provider_id = pm.provider_id
      AND cp.name = 'migrated-' || left(pm.id::text, 8)
    """)

    execute("""
    INSERT INTO public.model_providers (
      id, model_id, provider_model, priority, enabled, inserted_at, updated_at,
      credential_id, exclusive_to_group_member_id, exclusive_to_group_id,
      sticky_ttl_ms, input_cost_per_million, output_cost_per_million,
      cache_cost_per_million, exclusive_to_service_id, extra_body,
      omit_body_fields, omit_headers, pricing_unit, unit_cost,
      cache_write_cost_per_million, pool_id
    )
    SELECT
      r.id,
      r.model_id,
      pm.upstream_model,
      r.priority,
      r.enabled,
      r.inserted_at,
      r.updated_at,
      CASE WHEN k.cnt = 1 THEN single.api_key_id ELSE NULL END,
      r.exclusive_to_group_member_id,
      r.exclusive_to_group_id,
      r.sticky_ttl_ms,
      pm.input_cost_per_million,
      pm.output_cost_per_million,
      pm.cache_cost_per_million,
      r.exclusive_to_service_id,
      pm.extra_body,
      pm.omit_body_fields,
      pm.omit_headers,
      pm.pricing_unit,
      pm.unit_cost,
      pm.cache_write_cost_per_million,
      CASE WHEN k.cnt > 1 THEN cp.id ELSE NULL END
    FROM public.model_routes r
    JOIN public.provider_models pm ON pm.id = r.provider_model_id
    LEFT JOIN LATERAL (
      SELECT count(*) AS cnt
      FROM public.provider_model_api_keys kk
      WHERE kk.provider_model_id = pm.id
    ) k ON true
    LEFT JOIN LATERAL (
      SELECT kk.api_key_id
      FROM public.provider_model_api_keys kk
      WHERE kk.provider_model_id = pm.id
      ORDER BY kk.position ASC
      LIMIT 1
    ) single ON k.cnt = 1
    LEFT JOIN public.credential_pools cp
      ON cp.provider_id = pm.provider_id
      AND cp.name = 'migrated-' || left(pm.id::text, 8)
      AND k.cnt > 1
    WHERE k.cnt >= 1
    """)

    execute("DROP TABLE public.model_routes")
    execute("DROP TABLE public.provider_model_api_keys")
    execute("DROP TABLE public.provider_models")

    execute("""
    ALTER TABLE public.request_logs DROP COLUMN provider_model_id
    """)

    execute("""
    ALTER TABLE public.providers DROP COLUMN default_api_key_id
    """)

    execute("""
    ALTER INDEX public.provider_api_keys_id_provider_id_unique_index
      RENAME TO provider_credentials_id_provider_id_unique_index
    """)

    execute("""
    ALTER INDEX public.provider_api_keys_provider_id_index
      RENAME TO provider_credentials_provider_id_index
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_api_keys_status_check TO provider_credentials_status_check
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_api_keys_provider_id_fkey TO provider_credentials_provider_id_fkey
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME CONSTRAINT provider_api_keys_pkey TO provider_credentials_pkey
    """)

    execute("""
    ALTER TABLE public.provider_api_keys RENAME TO provider_credentials
    """)
  end
end
