--
-- PostgreSQL database dump
--

\restrict sebSQ6NBX7E8H66hQJpHP71IVa74lpncKml9fitmNR9tyBsVc60ssHGSRYhhgHN

-- Dumped from database version 18.7 (Ubuntu 18.7-0ubuntu0.26.04.1)
-- Dumped by pg_dump version 18.7 (Ubuntu 18.7-0ubuntu0.26.04.1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: oban_job_state; Type: TYPE; Schema: public; Owner: -
--

CREATE TYPE public.oban_job_state AS ENUM (
    'available',
    'suspended',
    'scheduled',
    'executing',
    'retryable',
    'completed',
    'discarded',
    'cancelled'
);


--
-- Name: audit_logs_append_only(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.audit_logs_append_only() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF TG_OP = 'UPDATE'
     AND pg_trigger_depth() > 1
     AND OLD.user_id IS NOT NULL
     AND NEW.user_id IS NULL
     AND (to_jsonb(NEW) - 'user_id') = (to_jsonb(OLD) - 'user_id') THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'audit_logs is append-only (op: %)', TG_OP;
END;
$$;


--
-- Name: request_logs_bump_consumption_counters(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.request_logs_bump_consumption_counters() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  IF NEW.user_id IS NOT NULL THEN
    INSERT INTO consumption_counters AS c
      (user_id, day, request_count, error_count, spend_micro, limit_spend_micro,
       prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens,
       total_latency_ms, latency_count, total_ttft_ms, ttft_count)
    VALUES (
      NEW.user_id,
      (NEW.inserted_at)::date,
      1,
      CASE WHEN NEW.status_code >= 400 THEN 1 ELSE 0 END,
      COALESCE(ROUND(NEW.provider_cost_usd * 1000000), 0)::bigint,
      CASE WHEN NEW.credit_topup_id IS NULL
           THEN COALESCE(ROUND(NEW.provider_cost_usd * 1000000), 0)::bigint
           ELSE 0 END,
      COALESCE(NEW.prompt_tokens, 0),
      COALESCE(NEW.completion_tokens, 0),
      COALESCE(NEW.cache_read_tokens, 0),
      COALESCE(NEW.cache_creation_tokens, 0),
      -- `COALESCE(..., 0)` for the sum, an explicit 0/1 for the count:
      -- AVG() skips NULLs, so a failed request must not enter the divisor.
      COALESCE(NEW.latency_ms, 0)::bigint,
      CASE WHEN NEW.latency_ms IS NULL THEN 0 ELSE 1 END,
      COALESCE(NEW.ttft_ms, 0)::bigint,
      CASE WHEN NEW.ttft_ms IS NULL THEN 0 ELSE 1 END
    )
    ON CONFLICT (user_id, day) WHERE user_id IS NOT NULL DO UPDATE SET
      request_count         = c.request_count         + EXCLUDED.request_count,
      error_count           = c.error_count           + EXCLUDED.error_count,
      spend_micro           = c.spend_micro           + EXCLUDED.spend_micro,
      limit_spend_micro     = c.limit_spend_micro     + EXCLUDED.limit_spend_micro,
      prompt_tokens         = c.prompt_tokens         + EXCLUDED.prompt_tokens,
      completion_tokens     = c.completion_tokens     + EXCLUDED.completion_tokens,
      cache_read_tokens     = c.cache_read_tokens     + EXCLUDED.cache_read_tokens,
      cache_creation_tokens = c.cache_creation_tokens + EXCLUDED.cache_creation_tokens,
      total_latency_ms      = c.total_latency_ms      + EXCLUDED.total_latency_ms,
      latency_count         = c.latency_count         + EXCLUDED.latency_count,
      total_ttft_ms         = c.total_ttft_ms         + EXCLUDED.total_ttft_ms,
      ttft_count            = c.ttft_count            + EXCLUDED.ttft_count,
      updated_at            = (now() AT TIME ZONE 'utc');
  END IF;

  IF NEW.service_id IS NOT NULL THEN
    INSERT INTO consumption_counters AS c
      (service_id, day, request_count, error_count, spend_micro, limit_spend_micro,
       prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens,
       total_latency_ms, latency_count, total_ttft_ms, ttft_count)
    VALUES (
      NEW.service_id,
      (NEW.inserted_at)::date,
      1,
      CASE WHEN NEW.status_code >= 400 THEN 1 ELSE 0 END,
      COALESCE(ROUND(NEW.provider_cost_usd * 1000000), 0)::bigint,
      CASE WHEN NEW.credit_topup_id IS NULL
           THEN COALESCE(ROUND(NEW.provider_cost_usd * 1000000), 0)::bigint
           ELSE 0 END,
      COALESCE(NEW.prompt_tokens, 0),
      COALESCE(NEW.completion_tokens, 0),
      COALESCE(NEW.cache_read_tokens, 0),
      COALESCE(NEW.cache_creation_tokens, 0),
      COALESCE(NEW.latency_ms, 0)::bigint,
      CASE WHEN NEW.latency_ms IS NULL THEN 0 ELSE 1 END,
      COALESCE(NEW.ttft_ms, 0)::bigint,
      CASE WHEN NEW.ttft_ms IS NULL THEN 0 ELSE 1 END
    )
    ON CONFLICT (service_id, day) WHERE service_id IS NOT NULL DO UPDATE SET
      request_count         = c.request_count         + EXCLUDED.request_count,
      error_count           = c.error_count           + EXCLUDED.error_count,
      spend_micro           = c.spend_micro           + EXCLUDED.spend_micro,
      limit_spend_micro     = c.limit_spend_micro     + EXCLUDED.limit_spend_micro,
      prompt_tokens         = c.prompt_tokens         + EXCLUDED.prompt_tokens,
      completion_tokens     = c.completion_tokens     + EXCLUDED.completion_tokens,
      cache_read_tokens     = c.cache_read_tokens     + EXCLUDED.cache_read_tokens,
      cache_creation_tokens = c.cache_creation_tokens + EXCLUDED.cache_creation_tokens,
      total_latency_ms      = c.total_latency_ms      + EXCLUDED.total_latency_ms,
      latency_count         = c.latency_count         + EXCLUDED.latency_count,
      total_ttft_ms         = c.total_ttft_ms         + EXCLUDED.total_ttft_ms,
      ttft_count            = c.ttft_count            + EXCLUDED.ttft_count,
      updated_at            = (now() AT TIME ZONE 'utc');
  END IF;

  IF NEW.credit_topup_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM credit_topups cp WHERE cp.id = NEW.credit_topup_id) THEN
    INSERT INTO topup_consumption_counters AS t
      (topup_id, consumed_micro, request_count)
    VALUES (
      NEW.credit_topup_id,
      COALESCE(ROUND(NEW.provider_cost_usd * 1000000), 0)::bigint,
      1
    )
    ON CONFLICT (topup_id) DO UPDATE SET
      consumed_micro = t.consumed_micro + EXCLUDED.consumed_micro,
      request_count  = t.request_count  + EXCLUDED.request_count,
      updated_at     = (now() AT TIME ZONE 'utc');
  END IF;

  RETURN NULL;
END;
$$;


--
-- Name: request_logs_set_user_id(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.request_logs_set_user_id() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  SELECT gm.user_id INTO NEW.user_id
    FROM group_members gm
   WHERE gm.id = NEW.group_member_id;

  RETURN NEW;
END;
$$;


SET default_table_access_method = heap;

--
-- Name: api_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.api_keys (
    id uuid NOT NULL,
    group_member_id uuid,
    key_hash character varying(255) NOT NULL,
    key_prefix character varying(255) NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    subject_type character varying(255) DEFAULT 'member'::character varying NOT NULL,
    service_id uuid,
    user_id uuid,
    label character varying(255),
    hidden_at timestamp(0) without time zone
);


--
-- Name: audit_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs (
    id uuid CONSTRAINT audit_logs_parted_id_not_null NOT NULL,
    user_id uuid,
    actor_email character varying(255),
    actor_role character varying(255),
    acting_as_id uuid,
    acting_as_email character varying(255),
    action character varying(255),
    entity_type character varying(255),
    entity_id character varying(255),
    target_label character varying(255),
    origin character varying(255) DEFAULT 'web'::character varying,
    ip character varying(255),
    user_agent text,
    changes jsonb DEFAULT '{}'::jsonb,
    inserted_at timestamp(0) without time zone CONSTRAINT audit_logs_parted_inserted_at_not_null NOT NULL
)
PARTITION BY RANGE (inserted_at);


--
-- Name: audit_logs_default; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_logs_default (
    id uuid CONSTRAINT audit_logs_parted_id_not_null NOT NULL,
    user_id uuid,
    actor_email character varying(255),
    actor_role character varying(255),
    acting_as_id uuid,
    acting_as_email character varying(255),
    action character varying(255),
    entity_type character varying(255),
    entity_id character varying(255),
    target_label character varying(255),
    origin character varying(255) DEFAULT 'web'::character varying,
    ip character varying(255),
    user_agent text,
    changes jsonb DEFAULT '{}'::jsonb,
    inserted_at timestamp(0) without time zone CONSTRAINT audit_logs_parted_inserted_at_not_null NOT NULL
);


--
-- Name: breaker_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.breaker_events (
    id uuid NOT NULL,
    credential_id character varying(255) NOT NULL,
    previous_state character varying(255) NOT NULL,
    new_state character varying(255) NOT NULL,
    reason text,
    inserted_at timestamp without time zone NOT NULL
);


--
-- Name: catalog_providers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.catalog_providers (
    key character varying(255) NOT NULL,
    name character varying(255),
    base_url character varying(255),
    doc_url character varying(255),
    logo_url character varying(255),
    env character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    npm character varying(255),
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    fingerprint character varying(255),
    fetched_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: catalog_sync_state; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.catalog_sync_state (
    id integer NOT NULL,
    synced_at timestamp(0) without time zone,
    source character varying(255),
    inserted integer DEFAULT 0 NOT NULL,
    updated integer DEFAULT 0 NOT NULL,
    unchanged integer DEFAULT 0 NOT NULL,
    stale integer DEFAULT 0 NOT NULL,
    error character varying(255),
    warnings jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    labs_inserted integer DEFAULT 0 NOT NULL,
    labs_updated integer DEFAULT 0 NOT NULL,
    labs_stale integer DEFAULT 0 NOT NULL
);


--
-- Name: consumption_counters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.consumption_counters (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid,
    service_id uuid,
    day date NOT NULL,
    request_count bigint DEFAULT 0 NOT NULL,
    error_count bigint DEFAULT 0 NOT NULL,
    spend_micro bigint DEFAULT 0 NOT NULL,
    limit_spend_micro bigint DEFAULT 0 NOT NULL,
    prompt_tokens bigint DEFAULT 0 NOT NULL,
    completion_tokens bigint DEFAULT 0 NOT NULL,
    cache_read_tokens bigint DEFAULT 0 NOT NULL,
    cache_creation_tokens bigint DEFAULT 0 NOT NULL,
    inserted_at timestamp(0) without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
    updated_at timestamp(0) without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
    total_latency_ms bigint DEFAULT 0 NOT NULL,
    latency_count bigint DEFAULT 0 NOT NULL,
    total_ttft_ms bigint DEFAULT 0 NOT NULL,
    ttft_count bigint DEFAULT 0 NOT NULL,
    CONSTRAINT consumption_counters_subject_xor CHECK ((num_nonnulls(user_id, service_id) = 1))
);


--
-- Name: credit_topups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.credit_topups (
    id uuid NOT NULL,
    user_id uuid,
    service_id uuid,
    amount_usd numeric(12,6) NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    expires_in_days integer,
    expires_at timestamp(0) without time zone,
    label character varying(255),
    note character varying(255),
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    CONSTRAINT credit_topups_exactly_one_subject CHECK (((((user_id IS NOT NULL))::integer + ((service_id IS NOT NULL))::integer) = 1))
);


--
-- Name: group_member_denied_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_member_denied_models (
    id uuid NOT NULL,
    group_member_id uuid NOT NULL,
    model_id uuid NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: group_member_extra_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_member_extra_models (
    id uuid NOT NULL,
    group_member_id uuid NOT NULL,
    model_id uuid CONSTRAINT group_member_extra_models_model_alias_id_not_null NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: group_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_members (
    id uuid NOT NULL,
    user_id uuid NOT NULL,
    group_id uuid NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    router_enabled boolean
);


--
-- Name: group_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.group_models (
    id uuid NOT NULL,
    group_id uuid NOT NULL,
    model_id uuid CONSTRAINT group_models_model_alias_id_not_null NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: groups; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.groups (
    id uuid NOT NULL,
    name character varying(255) NOT NULL,
    default_concurrency_limit integer DEFAULT 5 NOT NULL,
    default_rpm_limit integer DEFAULT 60 NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    monthly_spend_limit_usd numeric(12,2),
    unlimited_spend boolean DEFAULT false NOT NULL,
    router_enabled boolean DEFAULT false NOT NULL,
    router_baseline_model_id uuid
);


--
-- Name: labs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.labs (
    key character varying(255) NOT NULL,
    name character varying(255) NOT NULL,
    logo_url character varying(255),
    icon character varying(255),
    source character varying(255) DEFAULT 'builtin'::character varying NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    model_count integer DEFAULT 0 NOT NULL,
    last_released character varying(255),
    last_updated character varying(255),
    fingerprint character varying(255),
    fetched_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: mcp_api_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.mcp_api_keys (
    id uuid NOT NULL,
    name character varying(100) NOT NULL,
    key_hash character varying(64) NOT NULL,
    key_prefix character varying(16) NOT NULL,
    scopes character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    tool_allowlist character varying(255)[],
    revoked_at timestamp(0) without time zone,
    last_used_at timestamp(0) without time zone,
    created_by_user_id uuid,
    expires_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: mcp_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.mcp_settings (
    id integer DEFAULT 1 NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    mode character varying(255) DEFAULT 'read_only'::character varying NOT NULL,
    rate_limit_per_min integer DEFAULT 120 NOT NULL,
    allowed_cidrs character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    tool_default_enabled boolean DEFAULT true NOT NULL,
    updated_by_user_id uuid,
    disabled_at timestamp(0) without time zone,
    enabled_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: mcp_tool_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.mcp_tool_settings (
    id uuid NOT NULL,
    tool_name character varying(64) NOT NULL,
    enabled boolean NOT NULL,
    updated_by_user_id uuid,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: model_route_targets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.model_route_targets (
    id uuid NOT NULL,
    model_route_id uuid NOT NULL,
    target_type character varying(255) NOT NULL,
    target_id uuid NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    CONSTRAINT model_route_targets_type_check CHECK (((target_type)::text = ANY ((ARRAY['group'::character varying, 'member'::character varying, 'service'::character varying])::text[])))
);


--
-- Name: model_routes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.model_routes (
    id uuid NOT NULL,
    model_id uuid NOT NULL,
    provider_model_id uuid NOT NULL,
    priority integer DEFAULT 1 NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    sticky_ttl_ms integer,
    exclusive_to_group_id uuid,
    exclusive_to_group_member_id uuid,
    exclusive_to_service_id uuid,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    exclusive_scope character varying(255) DEFAULT 'global'::character varying NOT NULL,
    CONSTRAINT model_routes_exclusive_scope_check CHECK ((num_nonnulls(exclusive_to_group_id, exclusive_to_group_member_id, exclusive_to_service_id) <= 1)),
    CONSTRAINT model_routes_exclusive_scope_kind_check CHECK (((exclusive_scope)::text = ANY ((ARRAY['global'::character varying, 'group'::character varying, 'member'::character varying, 'service'::character varying, 'router'::character varying])::text[]))),
    CONSTRAINT model_routes_priority_check CHECK ((priority >= 0))
);


--
-- Name: models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.models (
    id uuid CONSTRAINT model_aliases_id_not_null NOT NULL,
    name character varying(255) CONSTRAINT model_aliases_name_not_null NOT NULL,
    context_window integer,
    inserted_at timestamp(0) without time zone CONSTRAINT model_aliases_inserted_at_not_null NOT NULL,
    updated_at timestamp(0) without time zone CONSTRAINT model_aliases_updated_at_not_null NOT NULL,
    guard_rails text,
    prompt_cache_enabled boolean DEFAULT false CONSTRAINT model_aliases_prompt_cache_enabled_not_null NOT NULL,
    lazy_cleanup_enabled boolean DEFAULT false CONSTRAINT model_aliases_lazy_cleanup_enabled_not_null NOT NULL,
    model_type character varying(255) DEFAULT 'llm'::character varying CONSTRAINT model_aliases_model_type_not_null NOT NULL,
    pinned boolean DEFAULT false CONSTRAINT model_aliases_pinned_not_null NOT NULL,
    lab_key character varying(255),
    icon character varying(255),
    effort_default character varying(255),
    effort_override character varying(255),
    market_input_price_per_1m numeric(12,6),
    market_output_price_per_1m numeric(12,6),
    market_cache_price_per_1m numeric(12,6),
    market_price_source character varying(255),
    market_price_synced_at timestamp(0) without time zone,
    CONSTRAINT models_model_type_check CHECK (((model_type)::text = ANY (ARRAY[('llm'::character varying)::text, ('embedding'::character varying)::text, ('decision'::character varying)::text, ('stt'::character varying)::text, ('tts'::character varying)::text, ('image'::character varying)::text, ('rerank'::character varying)::text])))
);


--
-- Name: notification_deliveries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notification_deliveries (
    id uuid NOT NULL,
    notification_id uuid NOT NULL,
    link_id uuid NOT NULL,
    chat_id character varying(255) NOT NULL,
    thread_id character varying(255),
    status character varying(255) DEFAULT 'pending'::character varying NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    telegram_message_id character varying(255),
    error character varying(255),
    sent_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: notification_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notification_settings (
    id integer DEFAULT 1 NOT NULL,
    bot_token bytea,
    bot_username character varying(255),
    enabled_events jsonb DEFAULT '{}'::jsonb NOT NULL,
    quiet_hours_from character varying(255),
    quiet_hours_to character varying(255),
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: notifications; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.notifications (
    id uuid NOT NULL,
    event character varying(255) NOT NULL,
    severity character varying(255) DEFAULT 'info'::character varying NOT NULL,
    entity_type character varying(255),
    entity_id character varying(255),
    target_label character varying(255),
    payload jsonb DEFAULT '{}'::jsonb,
    status character varying(255) DEFAULT 'pending'::character varying NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    telegram_message_id character varying(255),
    error character varying(255),
    sent_at timestamp(0) without time zone,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: oban_jobs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.oban_jobs (
    id bigint NOT NULL,
    state public.oban_job_state DEFAULT 'available'::public.oban_job_state NOT NULL,
    queue text DEFAULT 'default'::text NOT NULL,
    worker text NOT NULL,
    args jsonb DEFAULT '{}'::jsonb NOT NULL,
    errors jsonb[] DEFAULT ARRAY[]::jsonb[] NOT NULL,
    attempt integer DEFAULT 0 NOT NULL,
    max_attempts integer DEFAULT 20 NOT NULL,
    inserted_at timestamp without time zone DEFAULT timezone('UTC'::text, now()) NOT NULL,
    scheduled_at timestamp without time zone DEFAULT timezone('UTC'::text, now()) NOT NULL,
    attempted_at timestamp without time zone,
    completed_at timestamp without time zone,
    attempted_by text[],
    discarded_at timestamp without time zone,
    priority integer DEFAULT 0 NOT NULL,
    tags text[] DEFAULT ARRAY[]::text[],
    meta jsonb DEFAULT '{}'::jsonb,
    cancelled_at timestamp without time zone,
    CONSTRAINT attempt_range CHECK (((attempt >= 0) AND (attempt <= max_attempts))),
    CONSTRAINT positive_max_attempts CHECK ((max_attempts > 0)),
    CONSTRAINT queue_length CHECK (((char_length(queue) > 0) AND (char_length(queue) < 128))),
    CONSTRAINT worker_length CHECK (((char_length(worker) > 0) AND (char_length(worker) < 128)))
);


--
-- Name: TABLE oban_jobs; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.oban_jobs IS '14';


--
-- Name: oban_jobs_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.oban_jobs_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: oban_jobs_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.oban_jobs_id_seq OWNED BY public.oban_jobs.id;


--
-- Name: oban_peers; Type: TABLE; Schema: public; Owner: -
--

CREATE UNLOGGED TABLE public.oban_peers (
    name text NOT NULL,
    node text NOT NULL,
    started_at timestamp without time zone NOT NULL,
    expires_at timestamp without time zone NOT NULL
);


--
-- Name: observability_destinations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.observability_destinations (
    id uuid NOT NULL,
    name character varying(255),
    type character varying(255) DEFAULT 'otlp_webhook'::character varying,
    url character varying(255),
    headers jsonb DEFAULT '{}'::jsonb,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    enabled boolean DEFAULT true NOT NULL
);


--
-- Name: provider_api_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.provider_api_keys (
    id uuid CONSTRAINT provider_credentials_id_not_null NOT NULL,
    provider_id uuid CONSTRAINT provider_credentials_provider_id_not_null NOT NULL,
    api_key_encrypted character varying(255) CONSTRAINT provider_credentials_api_key_encrypted_not_null NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying CONSTRAINT provider_credentials_status_not_null NOT NULL,
    inserted_at timestamp(0) without time zone CONSTRAINT provider_credentials_inserted_at_not_null NOT NULL,
    updated_at timestamp(0) without time zone CONSTRAINT provider_credentials_updated_at_not_null NOT NULL,
    name character varying(255),
    error_reason character varying(255),
    error_at timestamp(0) without time zone,
    error_message character varying(255),
    "position" integer DEFAULT 0 NOT NULL,
    CONSTRAINT provider_api_keys_status_check CHECK (((status)::text = ANY ((ARRAY['active'::character varying, 'disabled'::character varying, 'error'::character varying])::text[])))
);


--
-- Name: provider_model_api_keys; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.provider_model_api_keys (
    id uuid NOT NULL,
    provider_model_id uuid NOT NULL,
    api_key_id uuid NOT NULL,
    provider_id uuid NOT NULL,
    "position" integer NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    CONSTRAINT provider_model_api_keys_position_check CHECK (("position" >= 1))
);


--
-- Name: provider_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.provider_models (
    id uuid NOT NULL,
    provider_id uuid NOT NULL,
    upstream_model character varying(255) NOT NULL,
    display_name character varying(255),
    model_type character varying(255) DEFAULT 'llm'::character varying NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    use_default_api_key boolean DEFAULT true NOT NULL,
    pricing_unit character varying(255) DEFAULT 'per_1m_tokens'::character varying NOT NULL,
    input_cost_per_million numeric(12,6),
    output_cost_per_million numeric(12,6),
    cache_cost_per_million numeric(12,6),
    cache_write_cost_per_million numeric(12,6),
    unit_cost numeric,
    max_rpm integer,
    max_concurrent integer,
    max_concurrent_per_user integer,
    receive_timeout_ms integer,
    extra_body jsonb DEFAULT '{}'::jsonb NOT NULL,
    omit_body_fields character varying(255)[] DEFAULT (ARRAY[]::character varying[])::character varying(255)[] NOT NULL,
    omit_headers character varying(255)[] DEFAULT (ARRAY[]::character varying[])::character varying(255)[] NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    daily_limit_unit character varying(255),
    daily_limit_amount numeric,
    daily_limit_since timestamp(0) without time zone,
    first_token_timeout_ms integer,
    best_effort_tier boolean DEFAULT false NOT NULL,
    CONSTRAINT provider_models_daily_limit_shape CHECK ((((daily_limit_unit IS NULL) AND (daily_limit_amount IS NULL)) OR (((daily_limit_unit)::text = ANY ((ARRAY['tokens'::character varying, 'usd'::character varying])::text[])) AND (daily_limit_amount > (0)::numeric)))),
    CONSTRAINT provider_models_first_token_timeout_ms_check CHECK (((first_token_timeout_ms IS NULL) OR (first_token_timeout_ms > 0))),
    CONSTRAINT provider_models_max_concurrent_check CHECK (((max_concurrent IS NULL) OR (max_concurrent > 0))),
    CONSTRAINT provider_models_max_concurrent_per_user_check CHECK (((max_concurrent_per_user IS NULL) OR (max_concurrent_per_user > 0))),
    CONSTRAINT provider_models_max_rpm_check CHECK (((max_rpm IS NULL) OR (max_rpm > 0))),
    CONSTRAINT provider_models_model_type_check CHECK (((model_type)::text = ANY (ARRAY[('llm'::character varying)::text, ('embedding'::character varying)::text, ('decision'::character varying)::text, ('stt'::character varying)::text, ('tts'::character varying)::text, ('image'::character varying)::text, ('rerank'::character varying)::text]))),
    CONSTRAINT provider_models_pricing_unit_check CHECK (((pricing_unit)::text = ANY ((ARRAY['per_1m_tokens'::character varying, 'per_1k_tokens'::character varying, 'per_request'::character varying, 'per_image'::character varying, 'per_megapixel'::character varying, 'per_second'::character varying, 'per_minute'::character varying, 'per_1k_characters'::character varying])::text[]))),
    CONSTRAINT provider_models_receive_timeout_ms_check CHECK (((receive_timeout_ms IS NULL) OR (receive_timeout_ms > 0)))
);


--
-- Name: providers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.providers (
    id uuid NOT NULL,
    name character varying(255) NOT NULL,
    base_url character varying(255) NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    key character varying(255),
    source character varying(255) DEFAULT 'custom'::character varying NOT NULL,
    dialect character varying(255) DEFAULT 'openai'::character varying NOT NULL,
    capabilities character varying(255)[] DEFAULT ARRAY['llm'::character varying] NOT NULL,
    doc_url character varying(255),
    logo_url character varying(255),
    max_rpm integer,
    max_concurrent integer,
    max_concurrent_per_user integer,
    receive_timeout_ms integer,
    path_overrides jsonb DEFAULT '{}'::jsonb NOT NULL,
    default_api_key_id uuid,
    decisions_shape character varying(255),
    first_token_timeout_ms integer,
    CONSTRAINT providers_first_token_timeout_ms_check CHECK (((first_token_timeout_ms IS NULL) OR (first_token_timeout_ms > 0)))
);


--
-- Name: request_logs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.request_logs (
    id uuid NOT NULL,
    group_member_id uuid,
    provider_id uuid,
    model_id uuid,
    model_requested character varying(255) NOT NULL,
    model_responded character varying(255),
    agent_type character varying(255) DEFAULT 'unknown'::character varying NOT NULL,
    status_code integer,
    prompt_tokens integer DEFAULT 0 NOT NULL,
    completion_tokens integer DEFAULT 0 NOT NULL,
    provider_cost_usd numeric(12,6),
    latency_ms integer,
    streaming boolean DEFAULT false NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    ttft_ms integer,
    model_provider_id uuid,
    think boolean DEFAULT false NOT NULL,
    effort character varying(255),
    api_key_prefix character varying(255),
    credential_name character varying(255),
    provider_status_code integer,
    error_reason character varying(255),
    client_agent character varying(255),
    provider_key_prefix character varying(255),
    cache_read_tokens integer DEFAULT 0 NOT NULL,
    cache_creation_tokens integer DEFAULT 0 NOT NULL,
    request_type character varying(255) DEFAULT 'chat'::character varying NOT NULL,
    error_message character varying(255),
    credential_id uuid,
    service_id uuid,
    subject_type character varying(255) DEFAULT 'user'::character varying NOT NULL,
    credit_subscription_id uuid,
    session_id character varying(255),
    credit_topup_id uuid,
    api_key_id uuid,
    user_id uuid,
    oban_job_id bigint,
    effort_applied character varying(255),
    cache_hit boolean DEFAULT false NOT NULL,
    routed_via_router boolean DEFAULT false NOT NULL,
    model_resolved character varying(255),
    router_use_case_id uuid,
    router_use_case_key character varying(255),
    router_use_case_model_id uuid,
    router_effort_tier character varying(255),
    router_decision_source character varying(255),
    router_decision_ms integer,
    router_decision_cost_usd numeric(12,6),
    router_baseline_model_id uuid,
    router_baseline_cost_usd numeric(12,6),
    router_direct_access boolean,
    prompt_tokens_saved_est integer,
    router_config_id uuid,
    provider_model_id uuid,
    cost_source character varying(20),
    CONSTRAINT request_logs_cost_source_check CHECK (((cost_source)::text = ANY ((ARRAY['upstream'::character varying, 'manual'::character varying, 'unpriced'::character varying, 'none'::character varying])::text[])))
)
PARTITION BY RANGE (inserted_at);


--
-- Name: COLUMN request_logs.provider_model_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.request_logs.provider_model_id IS 'Oferta upstream que sirvio la request. Sostiene el tope diario por oferta: SUM por provider_model_id en el dia UTC.';


--
-- Name: request_logs_2026_07_26; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.request_logs_2026_07_26 (
    id uuid CONSTRAINT request_logs_id_not_null NOT NULL,
    group_member_id uuid,
    provider_id uuid,
    model_id uuid,
    model_requested character varying(255) CONSTRAINT request_logs_model_requested_not_null NOT NULL,
    model_responded character varying(255),
    agent_type character varying(255) DEFAULT 'unknown'::character varying CONSTRAINT request_logs_agent_type_not_null NOT NULL,
    status_code integer,
    prompt_tokens integer DEFAULT 0 CONSTRAINT request_logs_prompt_tokens_not_null NOT NULL,
    completion_tokens integer DEFAULT 0 CONSTRAINT request_logs_completion_tokens_not_null NOT NULL,
    provider_cost_usd numeric(12,6),
    latency_ms integer,
    streaming boolean DEFAULT false CONSTRAINT request_logs_streaming_not_null NOT NULL,
    inserted_at timestamp(0) without time zone CONSTRAINT request_logs_inserted_at_not_null NOT NULL,
    ttft_ms integer,
    model_provider_id uuid,
    think boolean DEFAULT false CONSTRAINT request_logs_think_not_null NOT NULL,
    effort character varying(255),
    api_key_prefix character varying(255),
    credential_name character varying(255),
    provider_status_code integer,
    error_reason character varying(255),
    client_agent character varying(255),
    provider_key_prefix character varying(255),
    cache_read_tokens integer DEFAULT 0 CONSTRAINT request_logs_cache_read_tokens_not_null NOT NULL,
    cache_creation_tokens integer DEFAULT 0 CONSTRAINT request_logs_cache_creation_tokens_not_null NOT NULL,
    request_type character varying(255) DEFAULT 'chat'::character varying CONSTRAINT request_logs_request_type_not_null NOT NULL,
    error_message character varying(255),
    credential_id uuid,
    service_id uuid,
    subject_type character varying(255) DEFAULT 'user'::character varying CONSTRAINT request_logs_subject_type_not_null NOT NULL,
    credit_subscription_id uuid,
    session_id character varying(255),
    credit_topup_id uuid,
    api_key_id uuid,
    user_id uuid,
    oban_job_id bigint,
    effort_applied character varying(255),
    cache_hit boolean DEFAULT false CONSTRAINT request_logs_cache_hit_not_null NOT NULL,
    routed_via_router boolean DEFAULT false CONSTRAINT request_logs_routed_via_router_not_null NOT NULL,
    model_resolved character varying(255),
    router_use_case_id uuid,
    router_use_case_key character varying(255),
    router_use_case_model_id uuid,
    router_effort_tier character varying(255),
    router_decision_source character varying(255),
    router_decision_ms integer,
    router_decision_cost_usd numeric(12,6),
    router_baseline_model_id uuid,
    router_baseline_cost_usd numeric(12,6),
    router_direct_access boolean,
    prompt_tokens_saved_est integer,
    router_config_id uuid,
    provider_model_id uuid,
    cost_source character varying(20),
    CONSTRAINT request_logs_cost_source_check CHECK (((cost_source)::text = ANY ((ARRAY['upstream'::character varying, 'manual'::character varying, 'unpriced'::character varying, 'none'::character varying])::text[])))
);


--
-- Name: request_logs_default; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.request_logs_default (
    id uuid CONSTRAINT request_logs_id_not_null NOT NULL,
    group_member_id uuid,
    provider_id uuid,
    model_id uuid,
    model_requested character varying(255) CONSTRAINT request_logs_model_requested_not_null NOT NULL,
    model_responded character varying(255),
    agent_type character varying(255) DEFAULT 'unknown'::character varying CONSTRAINT request_logs_agent_type_not_null NOT NULL,
    status_code integer,
    prompt_tokens integer DEFAULT 0 CONSTRAINT request_logs_prompt_tokens_not_null NOT NULL,
    completion_tokens integer DEFAULT 0 CONSTRAINT request_logs_completion_tokens_not_null NOT NULL,
    provider_cost_usd numeric(12,6),
    latency_ms integer,
    streaming boolean DEFAULT false CONSTRAINT request_logs_streaming_not_null NOT NULL,
    inserted_at timestamp(0) without time zone CONSTRAINT request_logs_inserted_at_not_null NOT NULL,
    ttft_ms integer,
    model_provider_id uuid,
    think boolean DEFAULT false CONSTRAINT request_logs_think_not_null NOT NULL,
    effort character varying(255),
    api_key_prefix character varying(255),
    credential_name character varying(255),
    provider_status_code integer,
    error_reason character varying(255),
    client_agent character varying(255),
    provider_key_prefix character varying(255),
    cache_read_tokens integer DEFAULT 0 CONSTRAINT request_logs_cache_read_tokens_not_null NOT NULL,
    cache_creation_tokens integer DEFAULT 0 CONSTRAINT request_logs_cache_creation_tokens_not_null NOT NULL,
    request_type character varying(255) DEFAULT 'chat'::character varying CONSTRAINT request_logs_request_type_not_null NOT NULL,
    error_message character varying(255),
    credential_id uuid,
    service_id uuid,
    subject_type character varying(255) DEFAULT 'user'::character varying CONSTRAINT request_logs_subject_type_not_null NOT NULL,
    credit_subscription_id uuid,
    session_id character varying(255),
    credit_topup_id uuid,
    api_key_id uuid,
    user_id uuid,
    oban_job_id bigint,
    effort_applied character varying(255),
    cache_hit boolean DEFAULT false CONSTRAINT request_logs_cache_hit_not_null NOT NULL,
    routed_via_router boolean DEFAULT false CONSTRAINT request_logs_routed_via_router_not_null NOT NULL,
    model_resolved character varying(255),
    router_use_case_id uuid,
    router_use_case_key character varying(255),
    router_use_case_model_id uuid,
    router_effort_tier character varying(255),
    router_decision_source character varying(255),
    router_decision_ms integer,
    router_decision_cost_usd numeric(12,6),
    router_baseline_model_id uuid,
    router_baseline_cost_usd numeric(12,6),
    router_direct_access boolean,
    prompt_tokens_saved_est integer,
    router_config_id uuid,
    provider_model_id uuid,
    cost_source character varying(20),
    CONSTRAINT request_logs_cost_source_check CHECK (((cost_source)::text = ANY ((ARRAY['upstream'::character varying, 'manual'::character varying, 'unpriced'::character varying, 'none'::character varying])::text[])))
);


--
-- Name: request_metrics_hourly; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.request_metrics_hourly (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    day date NOT NULL,
    hour_utc timestamp without time zone NOT NULL,
    group_member_id uuid,
    model_id uuid,
    provider_id uuid,
    request_count bigint DEFAULT 0 NOT NULL,
    error_count bigint DEFAULT 0 NOT NULL,
    prompt_tokens bigint DEFAULT 0 NOT NULL,
    completion_tokens bigint DEFAULT 0 NOT NULL,
    cache_read_tokens bigint DEFAULT 0 NOT NULL,
    cache_creation_tokens bigint DEFAULT 0 NOT NULL,
    cost_micro bigint DEFAULT 0 NOT NULL,
    total_latency_ms bigint DEFAULT 0 NOT NULL,
    latency_count bigint DEFAULT 0 NOT NULL,
    inserted_at timestamp without time zone DEFAULT now() NOT NULL,
    updated_at timestamp without time zone DEFAULT now() NOT NULL,
    user_id uuid,
    subject_type character varying(255),
    service_id uuid,
    request_type character varying(255),
    agent_type character varying(255),
    error_cost_micro bigint DEFAULT 0 NOT NULL,
    billable_request_count bigint DEFAULT 0 NOT NULL,
    fallback_recovered_count bigint DEFAULT 0 NOT NULL,
    think_count bigint DEFAULT 0 NOT NULL,
    think_cost_micro bigint DEFAULT 0 NOT NULL,
    think_cost_ok_micro bigint DEFAULT 0 NOT NULL,
    think_completion_tokens bigint DEFAULT 0 NOT NULL,
    local_cache_hit_count bigint DEFAULT 0 NOT NULL,
    topup_count bigint DEFAULT 0 NOT NULL,
    topup_cost_micro bigint DEFAULT 0 NOT NULL,
    prompt_tokens_saved_est bigint DEFAULT 0 NOT NULL,
    decision_count bigint DEFAULT 0 NOT NULL,
    decision_cost_micro bigint DEFAULT 0 NOT NULL,
    router_decision_cost_micro bigint DEFAULT 0 NOT NULL,
    zero_cost_request_count bigint DEFAULT 0 NOT NULL,
    zero_cost_prompt_tokens bigint DEFAULT 0 NOT NULL,
    zero_cost_completion_tokens bigint DEFAULT 0 NOT NULL,
    unpriced_request_count bigint DEFAULT 0 NOT NULL,
    unpriced_prompt_tokens bigint DEFAULT 0 NOT NULL,
    unpriced_completion_tokens bigint DEFAULT 0 NOT NULL,
    billable_prompt_tokens bigint,
    billable_completion_tokens bigint,
    ttft_count bigint,
    ttft_ms_total bigint
);


--
-- Name: rollup_watermarks; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rollup_watermarks (
    scope character varying(255) NOT NULL,
    hour_utc timestamp without time zone NOT NULL,
    raw_count bigint DEFAULT 0 NOT NULL,
    rollup_count bigint DEFAULT 0 NOT NULL,
    verified_at timestamp without time zone NOT NULL
);


--
-- Name: router_configs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.router_configs (
    id uuid NOT NULL,
    enabled boolean DEFAULT false NOT NULL,
    policy character varying(255) DEFAULT 'cost_first'::character varying NOT NULL,
    decision_timeout_ms integer DEFAULT 800 NOT NULL,
    decision_context_chars integer DEFAULT 1200 NOT NULL,
    fast_path_max_tokens integer DEFAULT 400 NOT NULL,
    sticky_ttl_seconds integer DEFAULT 900 NOT NULL,
    lock_tool_loops boolean DEFAULT true NOT NULL,
    charge_decision_to_subject boolean DEFAULT true NOT NULL,
    decision_model_id uuid,
    default_model_id uuid,
    baseline_model_id uuid,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    name character varying(255) DEFAULT 'Default (v1)'::character varying NOT NULL,
    description text,
    is_default boolean DEFAULT false NOT NULL,
    shadow_enabled boolean DEFAULT false NOT NULL,
    shadow_sample_pct integer DEFAULT 100 NOT NULL,
    archived_at timestamp(0) without time zone,
    CONSTRAINT router_configs_default_not_archived_check CHECK ((NOT (is_default AND (archived_at IS NOT NULL)))),
    CONSTRAINT router_configs_default_not_shadow_check CHECK ((NOT (is_default AND shadow_enabled))),
    CONSTRAINT router_configs_shadow_sample_pct_check CHECK (((shadow_sample_pct >= 1) AND (shadow_sample_pct <= 100)))
);


--
-- Name: router_rules; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.router_rules (
    id uuid NOT NULL,
    name character varying(255) NOT NULL,
    description text,
    priority integer DEFAULT 100 NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    match_conditions jsonb DEFAULT '{}'::jsonb NOT NULL,
    action character varying(255) NOT NULL,
    target_use_case_keys character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    router_config_id uuid NOT NULL,
    CONSTRAINT router_rules_action_check CHECK (((action)::text = ANY ((ARRAY['force_use_case'::character varying, 'restrict_use_cases'::character varying])::text[])))
);


--
-- Name: router_shadow_evaluations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.router_shadow_evaluations (
    id uuid NOT NULL,
    request_log_id uuid NOT NULL,
    request_inserted_at timestamp(0) without time zone NOT NULL,
    default_config_id uuid,
    shadow_config_id uuid NOT NULL,
    shadow_config_name character varying(255) NOT NULL,
    default_use_case_key character varying(255),
    default_effort_tier character varying(255),
    default_model_id uuid,
    default_model_name character varying(255),
    default_served_cost_usd numeric(12,6),
    use_case_key character varying(255),
    effort_tier character varying(255),
    model_id uuid,
    model_name character varying(255),
    decision_source character varying(255),
    decision_ms integer,
    decision_cost_usd numeric(12,6),
    prompt_tokens_saved_est integer,
    estimated_served_cost_usd numeric(12,6),
    matches_default_model boolean DEFAULT false NOT NULL,
    matches_default_tier boolean DEFAULT false NOT NULL,
    error_reason character varying(255),
    inserted_at timestamp(0) without time zone NOT NULL
);


--
-- Name: router_use_case_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.router_use_case_models (
    id uuid NOT NULL,
    router_use_case_id uuid NOT NULL,
    target_model_id uuid NOT NULL,
    effort_tier character varying(255) DEFAULT 'any'::character varying NOT NULL,
    effort_override character varying(255),
    supports_tools boolean DEFAULT false NOT NULL,
    supports_vision boolean DEFAULT false NOT NULL,
    supports_structured_output boolean DEFAULT false NOT NULL,
    min_confidence numeric(4,3),
    tags character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    flags jsonb DEFAULT '{}'::jsonb NOT NULL,
    priority integer DEFAULT 100 NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    CONSTRAINT router_use_case_models_effort_override_check CHECK (((effort_override IS NULL) OR ((effort_override)::text = ANY ((ARRAY['low'::character varying, 'medium'::character varying, 'high'::character varying])::text[])))),
    CONSTRAINT router_use_case_models_effort_tier_check CHECK (((effort_tier)::text = ANY ((ARRAY['low'::character varying, 'medium'::character varying, 'high'::character varying, 'any'::character varying])::text[]))),
    CONSTRAINT router_use_case_models_min_confidence_check CHECK (((min_confidence IS NULL) OR ((min_confidence >= (0)::numeric) AND (min_confidence <= (1)::numeric))))
);


--
-- Name: router_use_cases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.router_use_cases (
    id uuid NOT NULL,
    key character varying(255) NOT NULL,
    name character varying(255) NOT NULL,
    description text,
    tags character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
    requires_tools boolean DEFAULT false NOT NULL,
    requires_vision boolean DEFAULT false NOT NULL,
    requires_structured_output boolean DEFAULT false NOT NULL,
    critical_accuracy boolean DEFAULT false NOT NULL,
    allow_downgrade boolean DEFAULT true NOT NULL,
    pin_session boolean DEFAULT true NOT NULL,
    keep_last_n_images integer,
    max_history_turns integer,
    compact_json boolean DEFAULT false NOT NULL,
    stale_tool_trim_threshold_pct integer,
    priority integer DEFAULT 100 NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    fallback_model_id uuid,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    router_config_id uuid NOT NULL,
    CONSTRAINT router_use_cases_stale_tool_trim_pct_check CHECK (((stale_tool_trim_threshold_pct IS NULL) OR ((stale_tool_trim_threshold_pct >= 0) AND (stale_tool_trim_threshold_pct <= 100))))
);


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version bigint NOT NULL,
    inserted_at timestamp(0) without time zone
);


--
-- Name: service_models; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.service_models (
    id uuid CONSTRAINT service_model_aliases_id_not_null NOT NULL,
    service_id uuid CONSTRAINT service_model_aliases_service_id_not_null NOT NULL,
    model_id uuid CONSTRAINT service_model_aliases_model_alias_id_not_null NOT NULL,
    inserted_at timestamp(0) without time zone CONSTRAINT service_model_aliases_inserted_at_not_null NOT NULL,
    updated_at timestamp(0) without time zone CONSTRAINT service_model_aliases_updated_at_not_null NOT NULL
);


--
-- Name: service_supervisors; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.service_supervisors (
    id uuid NOT NULL,
    service_id uuid NOT NULL,
    user_id uuid NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: services; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.services (
    id uuid NOT NULL,
    name character varying(255) NOT NULL,
    concurrency_limit integer DEFAULT 5,
    rpm_limit integer DEFAULT 60,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    group_id uuid,
    monthly_spend_limit_usd numeric(12,2),
    unlimited_spend boolean DEFAULT false NOT NULL,
    router_enabled boolean DEFAULT false NOT NULL
);


--
-- Name: telegram_links; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.telegram_links (
    id uuid NOT NULL,
    chat_id character varying(255) NOT NULL,
    kind character varying(255) DEFAULT 'chat'::character varying NOT NULL,
    thread_id character varying(255),
    telegram_username character varying(255),
    label character varying(255),
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL
);


--
-- Name: topup_consumption_counters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.topup_consumption_counters (
    topup_id uuid NOT NULL,
    consumed_micro bigint DEFAULT 0 NOT NULL,
    request_count bigint DEFAULT 0 NOT NULL,
    inserted_at timestamp(0) without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL,
    updated_at timestamp(0) without time zone DEFAULT (now() AT TIME ZONE 'utc'::text) NOT NULL
);


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    id uuid NOT NULL,
    email character varying(255) NOT NULL,
    name character varying(255),
    password_hash character varying(255),
    global_role character varying(255) DEFAULT 'user'::character varying NOT NULL,
    inserted_at timestamp(0) without time zone NOT NULL,
    updated_at timestamp(0) without time zone NOT NULL,
    status character varying(255) DEFAULT 'active'::character varying NOT NULL,
    google_id character varying(255),
    avatar_url character varying(255),
    timezone character varying(255) DEFAULT 'Etc/UTC'::character varying NOT NULL,
    monthly_spend_limit_usd numeric(12,2),
    unlimited_spend boolean DEFAULT false NOT NULL,
    default_concurrency_limit integer,
    default_rpm_limit integer,
    locale character varying(255) DEFAULT 'en'::character varying NOT NULL,
    session_version integer DEFAULT 0 NOT NULL,
    read_only_operator boolean DEFAULT false NOT NULL
);


--
-- Name: audit_logs_default; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs ATTACH PARTITION public.audit_logs_default DEFAULT;


--
-- Name: request_logs_2026_07_26; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_logs ATTACH PARTITION public.request_logs_2026_07_26 FOR VALUES FROM ('2026-07-26 00:00:00') TO ('2026-07-27 00:00:00');


--
-- Name: request_logs_default; Type: TABLE ATTACH; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_logs ATTACH PARTITION public.request_logs_default DEFAULT;


--
-- Name: oban_jobs id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.oban_jobs ALTER COLUMN id SET DEFAULT nextval('public.oban_jobs_id_seq'::regclass);


--
-- Name: api_keys api_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.api_keys
    ADD CONSTRAINT api_keys_pkey PRIMARY KEY (id);


--
-- Name: audit_logs audit_logs_parted_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs
    ADD CONSTRAINT audit_logs_parted_pkey PRIMARY KEY (id, inserted_at);


--
-- Name: audit_logs_default audit_logs_default_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_logs_default
    ADD CONSTRAINT audit_logs_default_pkey PRIMARY KEY (id, inserted_at);


--
-- Name: breaker_events breaker_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.breaker_events
    ADD CONSTRAINT breaker_events_pkey PRIMARY KEY (id);


--
-- Name: catalog_providers catalog_providers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catalog_providers
    ADD CONSTRAINT catalog_providers_pkey PRIMARY KEY (key);


--
-- Name: catalog_sync_state catalog_sync_state_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catalog_sync_state
    ADD CONSTRAINT catalog_sync_state_pkey PRIMARY KEY (id);


--
-- Name: consumption_counters consumption_counters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consumption_counters
    ADD CONSTRAINT consumption_counters_pkey PRIMARY KEY (id);


--
-- Name: credit_topups credit_topups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.credit_topups
    ADD CONSTRAINT credit_topups_pkey PRIMARY KEY (id);


--
-- Name: group_member_denied_models group_member_denied_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_denied_models
    ADD CONSTRAINT group_member_denied_models_pkey PRIMARY KEY (id);


--
-- Name: group_member_extra_models group_member_extra_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_extra_models
    ADD CONSTRAINT group_member_extra_models_pkey PRIMARY KEY (id);


--
-- Name: group_members group_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_pkey PRIMARY KEY (id);


--
-- Name: group_models group_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_models
    ADD CONSTRAINT group_models_pkey PRIMARY KEY (id);


--
-- Name: groups groups_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.groups
    ADD CONSTRAINT groups_pkey PRIMARY KEY (id);


--
-- Name: labs labs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.labs
    ADD CONSTRAINT labs_pkey PRIMARY KEY (key);


--
-- Name: mcp_api_keys mcp_api_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.mcp_api_keys
    ADD CONSTRAINT mcp_api_keys_pkey PRIMARY KEY (id);


--
-- Name: mcp_settings mcp_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.mcp_settings
    ADD CONSTRAINT mcp_settings_pkey PRIMARY KEY (id);


--
-- Name: mcp_tool_settings mcp_tool_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.mcp_tool_settings
    ADD CONSTRAINT mcp_tool_settings_pkey PRIMARY KEY (id);


--
-- Name: model_route_targets model_route_targets_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_route_targets
    ADD CONSTRAINT model_route_targets_pkey PRIMARY KEY (id);


--
-- Name: model_routes model_routes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_pkey PRIMARY KEY (id);


--
-- Name: models models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.models
    ADD CONSTRAINT models_pkey PRIMARY KEY (id);


--
-- Name: oban_jobs non_negative_priority; Type: CHECK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.oban_jobs
    ADD CONSTRAINT non_negative_priority CHECK ((priority >= 0)) NOT VALID;


--
-- Name: notification_deliveries notification_deliveries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_pkey PRIMARY KEY (id);


--
-- Name: notification_settings notification_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notification_settings
    ADD CONSTRAINT notification_settings_pkey PRIMARY KEY (id);


--
-- Name: notifications notifications_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notifications
    ADD CONSTRAINT notifications_pkey PRIMARY KEY (id);


--
-- Name: oban_jobs oban_jobs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.oban_jobs
    ADD CONSTRAINT oban_jobs_pkey PRIMARY KEY (id);


--
-- Name: oban_peers oban_peers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.oban_peers
    ADD CONSTRAINT oban_peers_pkey PRIMARY KEY (name);


--
-- Name: observability_destinations observability_destinations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.observability_destinations
    ADD CONSTRAINT observability_destinations_pkey PRIMARY KEY (id);


--
-- Name: provider_api_keys provider_api_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_api_keys
    ADD CONSTRAINT provider_api_keys_pkey PRIMARY KEY (id);


--
-- Name: provider_model_api_keys provider_model_api_keys_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_model_api_keys
    ADD CONSTRAINT provider_model_api_keys_pkey PRIMARY KEY (id);


--
-- Name: provider_models provider_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_models
    ADD CONSTRAINT provider_models_pkey PRIMARY KEY (id);


--
-- Name: providers providers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.providers
    ADD CONSTRAINT providers_pkey PRIMARY KEY (id);


--
-- Name: request_logs request_logs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_logs
    ADD CONSTRAINT request_logs_pkey PRIMARY KEY (id, inserted_at);


--
-- Name: request_logs_2026_07_26 request_logs_2026_07_26_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_logs_2026_07_26
    ADD CONSTRAINT request_logs_2026_07_26_pkey PRIMARY KEY (id, inserted_at);


--
-- Name: request_logs_default request_logs_default_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_logs_default
    ADD CONSTRAINT request_logs_default_pkey PRIMARY KEY (id, inserted_at);


--
-- Name: request_metrics_hourly request_metrics_hourly_bucket_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_metrics_hourly
    ADD CONSTRAINT request_metrics_hourly_bucket_key UNIQUE NULLS NOT DISTINCT (day, hour_utc, user_id, group_member_id, model_id, provider_id, subject_type, service_id, request_type, agent_type);


--
-- Name: request_metrics_hourly request_metrics_hourly_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.request_metrics_hourly
    ADD CONSTRAINT request_metrics_hourly_pkey PRIMARY KEY (id);


--
-- Name: rollup_watermarks rollup_watermarks_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rollup_watermarks
    ADD CONSTRAINT rollup_watermarks_pkey PRIMARY KEY (scope, hour_utc);


--
-- Name: router_configs router_configs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_configs
    ADD CONSTRAINT router_configs_pkey PRIMARY KEY (id);


--
-- Name: router_rules router_rules_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_rules
    ADD CONSTRAINT router_rules_pkey PRIMARY KEY (id);


--
-- Name: router_shadow_evaluations router_shadow_evaluations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_shadow_evaluations
    ADD CONSTRAINT router_shadow_evaluations_pkey PRIMARY KEY (id);


--
-- Name: router_use_case_models router_use_case_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_case_models
    ADD CONSTRAINT router_use_case_models_pkey PRIMARY KEY (id);


--
-- Name: router_use_cases router_use_cases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_cases
    ADD CONSTRAINT router_use_cases_pkey PRIMARY KEY (id);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: service_models service_models_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_models
    ADD CONSTRAINT service_models_pkey PRIMARY KEY (id);


--
-- Name: service_supervisors service_supervisors_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_supervisors
    ADD CONSTRAINT service_supervisors_pkey PRIMARY KEY (id);


--
-- Name: services services_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.services
    ADD CONSTRAINT services_pkey PRIMARY KEY (id);


--
-- Name: telegram_links telegram_links_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.telegram_links
    ADD CONSTRAINT telegram_links_pkey PRIMARY KEY (id);


--
-- Name: topup_consumption_counters topup_consumption_counters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.topup_consumption_counters
    ADD CONSTRAINT topup_consumption_counters_pkey PRIMARY KEY (topup_id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (id);


--
-- Name: api_keys_key_hash_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX api_keys_key_hash_index ON public.api_keys USING btree (key_hash);


--
-- Name: api_keys_service_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX api_keys_service_idx ON public.api_keys USING btree (service_id, inserted_at DESC);


--
-- Name: api_keys_service_visible_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX api_keys_service_visible_idx ON public.api_keys USING btree (service_id, inserted_at) WHERE (hidden_at IS NULL);


--
-- Name: api_keys_user_active_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX api_keys_user_active_idx ON public.api_keys USING btree (user_id) WHERE ((status)::text = 'active'::text);


--
-- Name: api_keys_user_visible_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX api_keys_user_visible_idx ON public.api_keys USING btree (user_id, inserted_at) WHERE (hidden_at IS NULL);


--
-- Name: audit_logs_action_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_action_index ON ONLY public.audit_logs USING btree (action);


--
-- Name: audit_logs_actor_email_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_actor_email_index ON ONLY public.audit_logs USING btree (actor_email);


--
-- Name: audit_logs_default_action_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_action_idx ON public.audit_logs_default USING btree (action);


--
-- Name: audit_logs_default_actor_email_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_actor_email_idx ON public.audit_logs_default USING btree (actor_email);


--
-- Name: audit_logs_entity_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_entity_index ON ONLY public.audit_logs USING btree (entity_type, entity_id);


--
-- Name: audit_logs_default_entity_type_entity_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_entity_type_entity_id_idx ON public.audit_logs_default USING btree (entity_type, entity_id);


--
-- Name: audit_logs_inserted_id_desc_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_inserted_id_desc_idx ON ONLY public.audit_logs USING btree (inserted_at DESC, id DESC);


--
-- Name: audit_logs_default_inserted_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_inserted_at_id_idx ON public.audit_logs_default USING btree (inserted_at DESC, id DESC);


--
-- Name: audit_logs_ip_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_ip_index ON ONLY public.audit_logs USING btree (ip);


--
-- Name: audit_logs_default_ip_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_ip_idx ON public.audit_logs_default USING btree (ip);


--
-- Name: audit_logs_target_label_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_target_label_index ON ONLY public.audit_logs USING btree (target_label);


--
-- Name: audit_logs_default_target_label_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_target_label_idx ON public.audit_logs_default USING btree (target_label);


--
-- Name: audit_logs_user_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_user_id_index ON ONLY public.audit_logs USING btree (user_id);


--
-- Name: audit_logs_default_user_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX audit_logs_default_user_id_idx ON public.audit_logs_default USING btree (user_id);


--
-- Name: breaker_events_credential_id_inserted_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX breaker_events_credential_id_inserted_at_index ON public.breaker_events USING btree (credential_id, inserted_at);


--
-- Name: catalog_providers_status_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX catalog_providers_status_index ON public.catalog_providers USING btree (status);


--
-- Name: consumption_counters_service_day_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX consumption_counters_service_day_idx ON public.consumption_counters USING btree (service_id, day) WHERE (service_id IS NOT NULL);


--
-- Name: consumption_counters_user_day_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX consumption_counters_user_day_idx ON public.consumption_counters USING btree (user_id, day) WHERE (user_id IS NOT NULL);


--
-- Name: credit_topups_expires_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX credit_topups_expires_at_index ON public.credit_topups USING btree (expires_at);


--
-- Name: credit_topups_service_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX credit_topups_service_id_index ON public.credit_topups USING btree (service_id);


--
-- Name: credit_topups_user_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX credit_topups_user_id_index ON public.credit_topups USING btree (user_id);


--
-- Name: group_member_denied_models_group_member_id_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX group_member_denied_models_group_member_id_model_id_index ON public.group_member_denied_models USING btree (group_member_id, model_id);


--
-- Name: group_member_extra_models_group_member_id_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX group_member_extra_models_group_member_id_model_id_index ON public.group_member_extra_models USING btree (group_member_id, model_id);


--
-- Name: group_members_group_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX group_members_group_id_index ON public.group_members USING btree (group_id);


--
-- Name: group_members_user_group_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX group_members_user_group_unique_index ON public.group_members USING btree (user_id, group_id);


--
-- Name: group_members_user_id_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX group_members_user_id_unique_index ON public.group_members USING btree (user_id);


--
-- Name: group_models_group_id_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX group_models_group_id_model_id_index ON public.group_models USING btree (group_id, model_id);


--
-- Name: labs_source_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX labs_source_index ON public.labs USING btree (source);


--
-- Name: labs_status_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX labs_status_index ON public.labs USING btree (status);


--
-- Name: mcp_api_keys_created_by_user_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX mcp_api_keys_created_by_user_id_index ON public.mcp_api_keys USING btree (created_by_user_id);


--
-- Name: mcp_api_keys_key_hash_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX mcp_api_keys_key_hash_index ON public.mcp_api_keys USING btree (key_hash);


--
-- Name: mcp_api_keys_last_used_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX mcp_api_keys_last_used_at_index ON public.mcp_api_keys USING btree (last_used_at);


--
-- Name: mcp_tool_settings_tool_name_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX mcp_tool_settings_tool_name_index ON public.mcp_tool_settings USING btree (tool_name);


--
-- Name: model_route_targets_route_target_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_route_targets_route_target_unique_index ON public.model_route_targets USING btree (model_route_id, target_type, target_id);


--
-- Name: model_route_targets_target_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX model_route_targets_target_index ON public.model_route_targets USING btree (target_type, target_id);


--
-- Name: model_routes_global_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_routes_global_unique_index ON public.model_routes USING btree (model_id, provider_model_id) WHERE ((exclusive_scope)::text = 'global'::text);


--
-- Name: model_routes_group_exclusive_offer_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_routes_group_exclusive_offer_unique_index ON public.model_routes USING btree (model_id, exclusive_to_group_id, provider_model_id) WHERE (exclusive_to_group_id IS NOT NULL);


--
-- Name: model_routes_member_exclusive_offer_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_routes_member_exclusive_offer_unique_index ON public.model_routes USING btree (model_id, exclusive_to_group_member_id, provider_model_id) WHERE (exclusive_to_group_member_id IS NOT NULL);


--
-- Name: model_routes_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX model_routes_model_id_index ON public.model_routes USING btree (model_id);


--
-- Name: model_routes_provider_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX model_routes_provider_model_id_index ON public.model_routes USING btree (provider_model_id);


--
-- Name: model_routes_router_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_routes_router_unique_index ON public.model_routes USING btree (model_id, provider_model_id) WHERE ((exclusive_scope)::text = 'router'::text);


--
-- Name: model_routes_service_exclusive_offer_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX model_routes_service_exclusive_offer_unique_index ON public.model_routes USING btree (model_id, exclusive_to_service_id, provider_model_id) WHERE (exclusive_to_service_id IS NOT NULL);


--
-- Name: models_lab_key_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX models_lab_key_index ON public.models USING btree (lab_key);


--
-- Name: models_name_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX models_name_index ON public.models USING btree (name);


--
-- Name: notification_deliveries_notification_id_link_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX notification_deliveries_notification_id_link_id_index ON public.notification_deliveries USING btree (notification_id, link_id);


--
-- Name: notifications_event_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_event_index ON public.notifications USING btree (event);


--
-- Name: notifications_inserted_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_inserted_at_index ON public.notifications USING btree (inserted_at);


--
-- Name: notifications_status_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX notifications_status_index ON public.notifications USING btree (status);


--
-- Name: oban_jobs_args_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oban_jobs_args_index ON public.oban_jobs USING gin (args);


--
-- Name: oban_jobs_meta_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oban_jobs_meta_index ON public.oban_jobs USING gin (meta);


--
-- Name: oban_jobs_state_cancelled_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oban_jobs_state_cancelled_at_index ON public.oban_jobs USING btree (state, cancelled_at);


--
-- Name: oban_jobs_state_discarded_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oban_jobs_state_discarded_at_index ON public.oban_jobs USING btree (state, discarded_at);


--
-- Name: oban_jobs_state_queue_priority_scheduled_at_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX oban_jobs_state_queue_priority_scheduled_at_id_index ON public.oban_jobs USING btree (state, queue, priority, scheduled_at, id);


--
-- Name: provider_api_keys_id_provider_id_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX provider_api_keys_id_provider_id_unique_index ON public.provider_api_keys USING btree (id, provider_id);


--
-- Name: provider_api_keys_provider_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX provider_api_keys_provider_id_index ON public.provider_api_keys USING btree (provider_id);


--
-- Name: provider_api_keys_provider_id_position_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX provider_api_keys_provider_id_position_index ON public.provider_api_keys USING btree (provider_id, "position");


--
-- Name: provider_model_api_keys_api_key_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX provider_model_api_keys_api_key_id_index ON public.provider_model_api_keys USING btree (api_key_id);


--
-- Name: provider_model_api_keys_provider_model_id_api_key_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX provider_model_api_keys_provider_model_id_api_key_id_index ON public.provider_model_api_keys USING btree (provider_model_id, api_key_id);


--
-- Name: provider_model_api_keys_provider_model_id_position_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX provider_model_api_keys_provider_model_id_position_index ON public.provider_model_api_keys USING btree (provider_model_id, "position");


--
-- Name: provider_models_id_provider_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX provider_models_id_provider_id_index ON public.provider_models USING btree (id, provider_id);


--
-- Name: provider_models_provider_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX provider_models_provider_id_index ON public.provider_models USING btree (provider_id);


--
-- Name: provider_models_provider_id_upstream_model_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX provider_models_provider_id_upstream_model_index ON public.provider_models USING btree (provider_id, upstream_model);


--
-- Name: providers_builtin_key_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX providers_builtin_key_unique_index ON public.providers USING btree (key) WHERE (key IS NOT NULL);


--
-- Name: providers_default_api_key_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX providers_default_api_key_id_index ON public.providers USING btree (default_api_key_id);


--
-- Name: request_logs_agent_type_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_agent_type_idx ON ONLY public.request_logs USING btree (agent_type, inserted_at) WHERE (agent_type IS NOT NULL);


--
-- Name: request_logs_2026_07_26_agent_type_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_agent_type_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (agent_type, inserted_at) WHERE (agent_type IS NOT NULL);


--
-- Name: request_logs_api_key_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_api_key_inserted_idx ON ONLY public.request_logs USING btree (api_key_id, inserted_at) INCLUDE (id, provider_cost_usd);


--
-- Name: request_logs_2026_07_26_api_key_id_inserted_at_id_provider__idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_api_key_id_inserted_at_id_provider__idx ON public.request_logs_2026_07_26 USING btree (api_key_id, inserted_at) INCLUDE (id, provider_cost_usd);


--
-- Name: request_logs_credential_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_credential_inserted_idx ON ONLY public.request_logs USING btree (credential_id, inserted_at);


--
-- Name: request_logs_2026_07_26_credential_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_credential_id_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (credential_id, inserted_at);


--
-- Name: request_logs_topup_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_topup_inserted_idx ON ONLY public.request_logs USING btree (credit_topup_id, inserted_at) INCLUDE (provider_cost_usd) WHERE (credit_topup_id IS NOT NULL);


--
-- Name: request_logs_2026_07_26_credit_topup_id_inserted_at_provide_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_credit_topup_id_inserted_at_provide_idx ON public.request_logs_2026_07_26 USING btree (credit_topup_id, inserted_at) INCLUDE (provider_cost_usd) WHERE (credit_topup_id IS NOT NULL);


--
-- Name: request_logs_member_inserted_covering_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_member_inserted_covering_idx ON ONLY public.request_logs USING btree (group_member_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, ttft_ms, status_code, model_requested, api_key_prefix);


--
-- Name: request_logs_2026_07_26_group_member_id_inserted_at_id_prov_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_group_member_id_inserted_at_id_prov_idx ON public.request_logs_2026_07_26 USING btree (group_member_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, ttft_ms, status_code, model_requested, api_key_prefix);


--
-- Name: request_logs_inserted_id_desc_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_inserted_id_desc_idx ON ONLY public.request_logs USING btree (inserted_at DESC, id DESC);


--
-- Name: request_logs_2026_07_26_inserted_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_inserted_at_id_idx ON public.request_logs_2026_07_26 USING btree (inserted_at DESC, id DESC);


--
-- Name: request_logs_routed_via_router_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_routed_via_router_inserted_at_idx ON ONLY public.request_logs USING btree (inserted_at) WHERE (routed_via_router = true);


--
-- Name: request_logs_2026_07_26_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (inserted_at) WHERE (routed_via_router = true);


--
-- Name: request_logs_cost_source_unpriced_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_cost_source_unpriced_idx ON ONLY public.request_logs USING btree (inserted_at) WHERE ((cost_source)::text = 'unpriced'::text);


--
-- Name: request_logs_2026_07_26_inserted_at_idx1; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_inserted_at_idx1 ON public.request_logs_2026_07_26 USING btree (inserted_at) WHERE ((cost_source)::text = 'unpriced'::text);


--
-- Name: request_logs_errors_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_errors_idx ON ONLY public.request_logs USING btree (inserted_at) INCLUDE (status_code) WHERE (status_code >= 400);


--
-- Name: request_logs_2026_07_26_inserted_at_status_code_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_inserted_at_status_code_idx ON public.request_logs_2026_07_26 USING btree (inserted_at) INCLUDE (status_code) WHERE (status_code >= 400);


--
-- Name: request_logs_model_inserted_desc_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_model_inserted_desc_idx ON ONLY public.request_logs USING btree (model_id, inserted_at DESC);


--
-- Name: request_logs_2026_07_26_model_id_inserted_at_idx1; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_model_id_inserted_at_idx1 ON public.request_logs_2026_07_26 USING btree (model_id, inserted_at DESC);


--
-- Name: request_logs_model_provider_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_model_provider_inserted_idx ON ONLY public.request_logs USING btree (model_provider_id, inserted_at DESC);


--
-- Name: request_logs_2026_07_26_model_provider_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_model_provider_id_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (model_provider_id, inserted_at DESC);


--
-- Name: request_logs_oban_job_id_inserted_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX request_logs_oban_job_id_inserted_at_index ON ONLY public.request_logs USING btree (oban_job_id, inserted_at);


--
-- Name: request_logs_2026_07_26_oban_job_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX request_logs_2026_07_26_oban_job_id_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (oban_job_id, inserted_at);


--
-- Name: request_logs_provider_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_provider_inserted_idx ON ONLY public.request_logs USING btree (provider_id, inserted_at);


--
-- Name: request_logs_2026_07_26_provider_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_provider_id_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (provider_id, inserted_at);


--
-- Name: request_logs_provider_model_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_provider_model_inserted_at_idx ON ONLY public.request_logs USING btree (provider_model_id, inserted_at);


--
-- Name: request_logs_2026_07_26_provider_model_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_provider_model_id_inserted_at_idx ON public.request_logs_2026_07_26 USING btree (provider_model_id, inserted_at);


--
-- Name: request_logs_service_key_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_service_key_inserted_idx ON ONLY public.request_logs USING btree (service_id, api_key_id, inserted_at) INCLUDE (id, model_requested, provider_cost_usd, prompt_tokens, completion_tokens, request_type, status_code, api_key_prefix);


--
-- Name: request_logs_2026_07_26_service_id_api_key_id_inserted_at_i_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_service_id_api_key_id_inserted_at_i_idx ON public.request_logs_2026_07_26 USING btree (service_id, api_key_id, inserted_at) INCLUDE (id, model_requested, provider_cost_usd, prompt_tokens, completion_tokens, request_type, status_code, api_key_prefix);


--
-- Name: request_logs_service_spend_covering_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_service_spend_covering_idx ON ONLY public.request_logs USING btree (service_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, api_key_id, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, subject_type, request_type);


--
-- Name: request_logs_2026_07_26_service_id_inserted_at_id_provider__idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_service_id_inserted_at_id_provider__idx ON public.request_logs_2026_07_26 USING btree (service_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, api_key_id, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, subject_type, request_type);


--
-- Name: request_logs_user_spend_covering_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_user_spend_covering_idx ON ONLY public.request_logs USING btree (user_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, api_key_id, subject_type, request_type);


--
-- Name: request_logs_2026_07_26_user_id_inserted_at_id_provider_cos_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_2026_07_26_user_id_inserted_at_id_provider_cos_idx ON public.request_logs_2026_07_26 USING btree (user_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, api_key_id, subject_type, request_type);


--
-- Name: request_logs_default_agent_type_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_agent_type_inserted_at_idx ON public.request_logs_default USING btree (agent_type, inserted_at) WHERE (agent_type IS NOT NULL);


--
-- Name: request_logs_default_api_key_id_inserted_at_id_provider_cos_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_api_key_id_inserted_at_id_provider_cos_idx ON public.request_logs_default USING btree (api_key_id, inserted_at) INCLUDE (id, provider_cost_usd);


--
-- Name: request_logs_default_credential_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_credential_id_inserted_at_idx ON public.request_logs_default USING btree (credential_id, inserted_at);


--
-- Name: request_logs_default_credit_topup_id_inserted_at_provider_c_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_credit_topup_id_inserted_at_provider_c_idx ON public.request_logs_default USING btree (credit_topup_id, inserted_at) INCLUDE (provider_cost_usd) WHERE (credit_topup_id IS NOT NULL);


--
-- Name: request_logs_default_group_member_id_inserted_at_id_provide_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_group_member_id_inserted_at_id_provide_idx ON public.request_logs_default USING btree (group_member_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, ttft_ms, status_code, model_requested, api_key_prefix);


--
-- Name: request_logs_default_inserted_at_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_inserted_at_id_idx ON public.request_logs_default USING btree (inserted_at DESC, id DESC);


--
-- Name: request_logs_default_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_inserted_at_idx ON public.request_logs_default USING btree (inserted_at) WHERE (routed_via_router = true);


--
-- Name: request_logs_default_inserted_at_idx1; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_inserted_at_idx1 ON public.request_logs_default USING btree (inserted_at) WHERE ((cost_source)::text = 'unpriced'::text);


--
-- Name: request_logs_default_inserted_at_status_code_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_inserted_at_status_code_idx ON public.request_logs_default USING btree (inserted_at) INCLUDE (status_code) WHERE (status_code >= 400);


--
-- Name: request_logs_default_model_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_model_id_inserted_at_idx ON public.request_logs_default USING btree (model_id, inserted_at DESC);


--
-- Name: request_logs_default_model_provider_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_model_provider_id_inserted_at_idx ON public.request_logs_default USING btree (model_provider_id, inserted_at DESC);


--
-- Name: request_logs_default_oban_job_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX request_logs_default_oban_job_id_inserted_at_idx ON public.request_logs_default USING btree (oban_job_id, inserted_at);


--
-- Name: request_logs_default_provider_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_provider_id_inserted_at_idx ON public.request_logs_default USING btree (provider_id, inserted_at);


--
-- Name: request_logs_default_provider_model_id_inserted_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_provider_model_id_inserted_at_idx ON public.request_logs_default USING btree (provider_model_id, inserted_at);


--
-- Name: request_logs_default_service_id_api_key_id_inserted_at_id_m_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_service_id_api_key_id_inserted_at_id_m_idx ON public.request_logs_default USING btree (service_id, api_key_id, inserted_at) INCLUDE (id, model_requested, provider_cost_usd, prompt_tokens, completion_tokens, request_type, status_code, api_key_prefix);


--
-- Name: request_logs_default_service_id_inserted_at_id_provider_cos_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_service_id_inserted_at_id_provider_cos_idx ON public.request_logs_default USING btree (service_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, api_key_id, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, subject_type, request_type);


--
-- Name: request_logs_default_user_id_inserted_at_id_provider_cost_u_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_logs_default_user_id_inserted_at_id_provider_cost_u_idx ON public.request_logs_default USING btree (user_id, inserted_at) INCLUDE (id, provider_cost_usd, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, latency_ms, credit_topup_id, ttft_ms, status_code, model_requested, api_key_prefix, api_key_id, subject_type, request_type);


--
-- Name: request_metrics_hourly_hour_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_hour_idx ON public.request_metrics_hourly USING btree (day, hour_utc) INCLUDE (request_count, error_count, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, cost_micro, total_latency_ms, latency_count, provider_id, model_id);


--
-- Name: request_metrics_hourly_hour_utc_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_hour_utc_idx ON public.request_metrics_hourly USING btree (hour_utc) INCLUDE (request_count);


--
-- Name: request_metrics_hourly_member_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_member_idx ON public.request_metrics_hourly USING btree (day, hour_utc, group_member_id) INCLUDE (request_count, error_count, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, cost_micro, total_latency_ms, latency_count);


--
-- Name: request_metrics_hourly_model_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_model_idx ON public.request_metrics_hourly USING btree (day, hour_utc, model_id) INCLUDE (request_count, error_count, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, cost_micro, total_latency_ms, latency_count);


--
-- Name: request_metrics_hourly_provider_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_provider_idx ON public.request_metrics_hourly USING btree (day, hour_utc, provider_id) INCLUDE (request_count, error_count, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, cost_micro, total_latency_ms, latency_count);


--
-- Name: request_metrics_hourly_service_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_service_idx ON public.request_metrics_hourly USING btree (day, hour_utc, service_id);


--
-- Name: request_metrics_hourly_stale_billable_tokens_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_stale_billable_tokens_idx ON public.request_metrics_hourly USING btree (day) WHERE (billable_prompt_tokens IS NULL);


--
-- Name: request_metrics_hourly_stale_dimensions_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_stale_dimensions_idx ON public.request_metrics_hourly USING btree (day) WHERE (subject_type IS NULL);


--
-- Name: request_metrics_hourly_stale_ttft_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_stale_ttft_idx ON public.request_metrics_hourly USING btree (day) WHERE (ttft_count IS NULL);


--
-- Name: request_metrics_hourly_subject_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_subject_idx ON public.request_metrics_hourly USING btree (day, hour_utc, subject_type);


--
-- Name: request_metrics_hourly_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX request_metrics_hourly_user_idx ON public.request_metrics_hourly USING btree (user_id, day, hour_utc) INCLUDE (request_count, error_count, prompt_tokens, completion_tokens, cache_read_tokens, cache_creation_tokens, cost_micro, total_latency_ms, latency_count);


--
-- Name: router_configs_single_default_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX router_configs_single_default_idx ON public.router_configs USING btree (is_default) WHERE (is_default = true);


--
-- Name: router_rules_config_name_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX router_rules_config_name_unique_index ON public.router_rules USING btree (router_config_id, name);


--
-- Name: router_shadow_evaluations_config_req_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_shadow_evaluations_config_req_inserted_idx ON public.router_shadow_evaluations USING btree (shadow_config_id, request_inserted_at);


--
-- Name: router_shadow_evaluations_inserted_at_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_shadow_evaluations_inserted_at_index ON public.router_shadow_evaluations USING btree (inserted_at);


--
-- Name: router_shadow_evaluations_req_inserted_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_shadow_evaluations_req_inserted_idx ON public.router_shadow_evaluations USING btree (request_inserted_at);


--
-- Name: router_shadow_evaluations_request_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_shadow_evaluations_request_index ON public.router_shadow_evaluations USING btree (request_log_id, request_inserted_at);


--
-- Name: router_use_case_models_target_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_use_case_models_target_model_id_index ON public.router_use_case_models USING btree (target_model_id);


--
-- Name: router_use_case_models_use_case_target_tier_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX router_use_case_models_use_case_target_tier_unique_index ON public.router_use_case_models USING btree (router_use_case_id, target_model_id, effort_tier);


--
-- Name: router_use_cases_config_key_unique_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX router_use_cases_config_key_unique_index ON public.router_use_cases USING btree (router_config_id, key);


--
-- Name: router_use_cases_enabled_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX router_use_cases_enabled_index ON public.router_use_cases USING btree (enabled);


--
-- Name: service_models_service_id_model_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX service_models_service_id_model_id_index ON public.service_models USING btree (service_id, model_id);


--
-- Name: service_supervisors_service_id_user_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX service_supervisors_service_id_user_id_index ON public.service_supervisors USING btree (service_id, user_id);


--
-- Name: service_supervisors_user_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX service_supervisors_user_id_index ON public.service_supervisors USING btree (user_id);


--
-- Name: services_name_unique; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX services_name_unique ON public.services USING btree (name);


--
-- Name: telegram_links_chat_id_thread_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX telegram_links_chat_id_thread_id_index ON public.telegram_links USING btree (chat_id, thread_id);


--
-- Name: users_email_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX users_email_index ON public.users USING btree (email);


--
-- Name: users_google_id_index; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX users_google_id_index ON public.users USING btree (google_id);


--
-- Name: audit_logs_default_action_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_action_index ATTACH PARTITION public.audit_logs_default_action_idx;


--
-- Name: audit_logs_default_actor_email_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_actor_email_index ATTACH PARTITION public.audit_logs_default_actor_email_idx;


--
-- Name: audit_logs_default_entity_type_entity_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_entity_index ATTACH PARTITION public.audit_logs_default_entity_type_entity_id_idx;


--
-- Name: audit_logs_default_inserted_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_inserted_id_desc_idx ATTACH PARTITION public.audit_logs_default_inserted_at_id_idx;


--
-- Name: audit_logs_default_ip_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_ip_index ATTACH PARTITION public.audit_logs_default_ip_idx;


--
-- Name: audit_logs_default_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_parted_pkey ATTACH PARTITION public.audit_logs_default_pkey;


--
-- Name: audit_logs_default_target_label_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_target_label_index ATTACH PARTITION public.audit_logs_default_target_label_idx;


--
-- Name: audit_logs_default_user_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.audit_logs_user_id_index ATTACH PARTITION public.audit_logs_default_user_id_idx;


--
-- Name: request_logs_2026_07_26_agent_type_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_agent_type_idx ATTACH PARTITION public.request_logs_2026_07_26_agent_type_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_api_key_id_inserted_at_id_provider__idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_api_key_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_api_key_id_inserted_at_id_provider__idx;


--
-- Name: request_logs_2026_07_26_credential_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_credential_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_credential_id_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_credit_topup_id_inserted_at_provide_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_topup_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_credit_topup_id_inserted_at_provide_idx;


--
-- Name: request_logs_2026_07_26_group_member_id_inserted_at_id_prov_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_member_inserted_covering_idx ATTACH PARTITION public.request_logs_2026_07_26_group_member_id_inserted_at_id_prov_idx;


--
-- Name: request_logs_2026_07_26_inserted_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_inserted_id_desc_idx ATTACH PARTITION public.request_logs_2026_07_26_inserted_at_id_idx;


--
-- Name: request_logs_2026_07_26_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_routed_via_router_inserted_at_idx ATTACH PARTITION public.request_logs_2026_07_26_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_inserted_at_idx1; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_cost_source_unpriced_idx ATTACH PARTITION public.request_logs_2026_07_26_inserted_at_idx1;


--
-- Name: request_logs_2026_07_26_inserted_at_status_code_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_errors_idx ATTACH PARTITION public.request_logs_2026_07_26_inserted_at_status_code_idx;


--
-- Name: request_logs_2026_07_26_model_id_inserted_at_idx1; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_model_inserted_desc_idx ATTACH PARTITION public.request_logs_2026_07_26_model_id_inserted_at_idx1;


--
-- Name: request_logs_2026_07_26_model_provider_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_model_provider_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_model_provider_id_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_oban_job_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_oban_job_id_inserted_at_index ATTACH PARTITION public.request_logs_2026_07_26_oban_job_id_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_pkey ATTACH PARTITION public.request_logs_2026_07_26_pkey;


--
-- Name: request_logs_2026_07_26_provider_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_provider_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_provider_id_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_provider_model_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_provider_model_inserted_at_idx ATTACH PARTITION public.request_logs_2026_07_26_provider_model_id_inserted_at_idx;


--
-- Name: request_logs_2026_07_26_service_id_api_key_id_inserted_at_i_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_service_key_inserted_idx ATTACH PARTITION public.request_logs_2026_07_26_service_id_api_key_id_inserted_at_i_idx;


--
-- Name: request_logs_2026_07_26_service_id_inserted_at_id_provider__idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_service_spend_covering_idx ATTACH PARTITION public.request_logs_2026_07_26_service_id_inserted_at_id_provider__idx;


--
-- Name: request_logs_2026_07_26_user_id_inserted_at_id_provider_cos_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_user_spend_covering_idx ATTACH PARTITION public.request_logs_2026_07_26_user_id_inserted_at_id_provider_cos_idx;


--
-- Name: request_logs_default_agent_type_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_agent_type_idx ATTACH PARTITION public.request_logs_default_agent_type_inserted_at_idx;


--
-- Name: request_logs_default_api_key_id_inserted_at_id_provider_cos_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_api_key_inserted_idx ATTACH PARTITION public.request_logs_default_api_key_id_inserted_at_id_provider_cos_idx;


--
-- Name: request_logs_default_credential_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_credential_inserted_idx ATTACH PARTITION public.request_logs_default_credential_id_inserted_at_idx;


--
-- Name: request_logs_default_credit_topup_id_inserted_at_provider_c_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_topup_inserted_idx ATTACH PARTITION public.request_logs_default_credit_topup_id_inserted_at_provider_c_idx;


--
-- Name: request_logs_default_group_member_id_inserted_at_id_provide_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_member_inserted_covering_idx ATTACH PARTITION public.request_logs_default_group_member_id_inserted_at_id_provide_idx;


--
-- Name: request_logs_default_inserted_at_id_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_inserted_id_desc_idx ATTACH PARTITION public.request_logs_default_inserted_at_id_idx;


--
-- Name: request_logs_default_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_routed_via_router_inserted_at_idx ATTACH PARTITION public.request_logs_default_inserted_at_idx;


--
-- Name: request_logs_default_inserted_at_idx1; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_cost_source_unpriced_idx ATTACH PARTITION public.request_logs_default_inserted_at_idx1;


--
-- Name: request_logs_default_inserted_at_status_code_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_errors_idx ATTACH PARTITION public.request_logs_default_inserted_at_status_code_idx;


--
-- Name: request_logs_default_model_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_model_inserted_desc_idx ATTACH PARTITION public.request_logs_default_model_id_inserted_at_idx;


--
-- Name: request_logs_default_model_provider_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_model_provider_inserted_idx ATTACH PARTITION public.request_logs_default_model_provider_id_inserted_at_idx;


--
-- Name: request_logs_default_oban_job_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_oban_job_id_inserted_at_index ATTACH PARTITION public.request_logs_default_oban_job_id_inserted_at_idx;


--
-- Name: request_logs_default_pkey; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_pkey ATTACH PARTITION public.request_logs_default_pkey;


--
-- Name: request_logs_default_provider_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_provider_inserted_idx ATTACH PARTITION public.request_logs_default_provider_id_inserted_at_idx;


--
-- Name: request_logs_default_provider_model_id_inserted_at_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_provider_model_inserted_at_idx ATTACH PARTITION public.request_logs_default_provider_model_id_inserted_at_idx;


--
-- Name: request_logs_default_service_id_api_key_id_inserted_at_id_m_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_service_key_inserted_idx ATTACH PARTITION public.request_logs_default_service_id_api_key_id_inserted_at_id_m_idx;


--
-- Name: request_logs_default_service_id_inserted_at_id_provider_cos_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_service_spend_covering_idx ATTACH PARTITION public.request_logs_default_service_id_inserted_at_id_provider_cos_idx;


--
-- Name: request_logs_default_user_id_inserted_at_id_provider_cost_u_idx; Type: INDEX ATTACH; Schema: public; Owner: -
--

ALTER INDEX public.request_logs_user_spend_covering_idx ATTACH PARTITION public.request_logs_default_user_id_inserted_at_id_provider_cost_u_idx;


--
-- Name: audit_logs audit_logs_append_only_trigger; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER audit_logs_append_only_trigger BEFORE DELETE OR UPDATE ON public.audit_logs FOR EACH ROW EXECUTE FUNCTION public.audit_logs_append_only();


--
-- Name: request_logs request_logs_consumption_counters; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER request_logs_consumption_counters AFTER INSERT ON public.request_logs FOR EACH ROW EXECUTE FUNCTION public.request_logs_bump_consumption_counters();


--
-- Name: request_logs request_logs_set_user_id_trg; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER request_logs_set_user_id_trg BEFORE INSERT ON public.request_logs FOR EACH ROW WHEN (((new.user_id IS NULL) AND (new.group_member_id IS NOT NULL))) EXECUTE FUNCTION public.request_logs_set_user_id();


--
-- Name: api_keys api_keys_group_member_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.api_keys
    ADD CONSTRAINT api_keys_group_member_id_fkey FOREIGN KEY (group_member_id) REFERENCES public.group_members(id) ON DELETE CASCADE;


--
-- Name: api_keys api_keys_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.api_keys
    ADD CONSTRAINT api_keys_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: api_keys api_keys_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.api_keys
    ADD CONSTRAINT api_keys_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: audit_logs audit_logs_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.audit_logs
    ADD CONSTRAINT audit_logs_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE SET NULL;


--
-- Name: consumption_counters consumption_counters_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.consumption_counters
    ADD CONSTRAINT consumption_counters_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: credit_topups credit_topups_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.credit_topups
    ADD CONSTRAINT credit_topups_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: credit_topups credit_topups_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.credit_topups
    ADD CONSTRAINT credit_topups_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: group_member_denied_models group_member_denied_models_group_member_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_denied_models
    ADD CONSTRAINT group_member_denied_models_group_member_id_fkey FOREIGN KEY (group_member_id) REFERENCES public.group_members(id) ON DELETE CASCADE;


--
-- Name: group_member_denied_models group_member_denied_models_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_denied_models
    ADD CONSTRAINT group_member_denied_models_model_id_fkey FOREIGN KEY (model_id) REFERENCES public.models(id) ON DELETE CASCADE;


--
-- Name: group_member_extra_models group_member_extra_models_group_member_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_extra_models
    ADD CONSTRAINT group_member_extra_models_group_member_id_fkey FOREIGN KEY (group_member_id) REFERENCES public.group_members(id);


--
-- Name: group_member_extra_models group_member_extra_models_model_alias_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_member_extra_models
    ADD CONSTRAINT group_member_extra_models_model_alias_id_fkey FOREIGN KEY (model_id) REFERENCES public.models(id) ON DELETE CASCADE;


--
-- Name: group_members group_members_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(id);


--
-- Name: group_members group_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_members
    ADD CONSTRAINT group_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: group_models group_models_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_models
    ADD CONSTRAINT group_models_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(id);


--
-- Name: group_models group_models_model_alias_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.group_models
    ADD CONSTRAINT group_models_model_alias_id_fkey FOREIGN KEY (model_id) REFERENCES public.models(id) ON DELETE CASCADE;


--
-- Name: groups groups_router_baseline_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.groups
    ADD CONSTRAINT groups_router_baseline_model_id_fkey FOREIGN KEY (router_baseline_model_id) REFERENCES public.models(id) ON DELETE SET NULL;


--
-- Name: model_route_targets model_route_targets_model_route_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_route_targets
    ADD CONSTRAINT model_route_targets_model_route_id_fkey FOREIGN KEY (model_route_id) REFERENCES public.model_routes(id) ON DELETE CASCADE;


--
-- Name: model_routes model_routes_exclusive_to_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_exclusive_to_group_id_fkey FOREIGN KEY (exclusive_to_group_id) REFERENCES public.groups(id) ON DELETE CASCADE;


--
-- Name: model_routes model_routes_exclusive_to_group_member_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_exclusive_to_group_member_id_fkey FOREIGN KEY (exclusive_to_group_member_id) REFERENCES public.group_members(id) ON DELETE CASCADE;


--
-- Name: model_routes model_routes_exclusive_to_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_exclusive_to_service_id_fkey FOREIGN KEY (exclusive_to_service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: model_routes model_routes_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_model_id_fkey FOREIGN KEY (model_id) REFERENCES public.models(id) ON DELETE CASCADE;


--
-- Name: model_routes model_routes_provider_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.model_routes
    ADD CONSTRAINT model_routes_provider_model_id_fkey FOREIGN KEY (provider_model_id) REFERENCES public.provider_models(id) ON DELETE RESTRICT;


--
-- Name: notification_deliveries notification_deliveries_link_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_link_id_fkey FOREIGN KEY (link_id) REFERENCES public.telegram_links(id) ON DELETE CASCADE;


--
-- Name: notification_deliveries notification_deliveries_notification_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.notification_deliveries
    ADD CONSTRAINT notification_deliveries_notification_id_fkey FOREIGN KEY (notification_id) REFERENCES public.notifications(id) ON DELETE CASCADE;


--
-- Name: provider_api_keys provider_api_keys_provider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_api_keys
    ADD CONSTRAINT provider_api_keys_provider_id_fkey FOREIGN KEY (provider_id) REFERENCES public.providers(id);


--
-- Name: provider_model_api_keys provider_model_api_keys_api_key_id_provider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_model_api_keys
    ADD CONSTRAINT provider_model_api_keys_api_key_id_provider_id_fkey FOREIGN KEY (api_key_id, provider_id) REFERENCES public.provider_api_keys(id, provider_id) ON DELETE CASCADE;


--
-- Name: provider_model_api_keys provider_model_api_keys_provider_model_id_provider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_model_api_keys
    ADD CONSTRAINT provider_model_api_keys_provider_model_id_provider_id_fkey FOREIGN KEY (provider_model_id, provider_id) REFERENCES public.provider_models(id, provider_id) ON DELETE CASCADE;


--
-- Name: provider_models provider_models_provider_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.provider_models
    ADD CONSTRAINT provider_models_provider_id_fkey FOREIGN KEY (provider_id) REFERENCES public.providers(id) ON DELETE RESTRICT;


--
-- Name: providers providers_default_api_key_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.providers
    ADD CONSTRAINT providers_default_api_key_id_fkey FOREIGN KEY (default_api_key_id) REFERENCES public.provider_api_keys(id) ON DELETE SET NULL;


--
-- Name: request_logs request_logs_group_member_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.request_logs
    ADD CONSTRAINT request_logs_group_member_id_fkey FOREIGN KEY (group_member_id) REFERENCES public.group_members(id) ON DELETE SET NULL;


--
-- Name: request_logs request_logs_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE public.request_logs
    ADD CONSTRAINT request_logs_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: router_configs router_configs_baseline_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_configs
    ADD CONSTRAINT router_configs_baseline_model_id_fkey FOREIGN KEY (baseline_model_id) REFERENCES public.models(id) ON DELETE SET NULL;


--
-- Name: router_configs router_configs_decision_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_configs
    ADD CONSTRAINT router_configs_decision_model_id_fkey FOREIGN KEY (decision_model_id) REFERENCES public.models(id) ON DELETE SET NULL;


--
-- Name: router_configs router_configs_default_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_configs
    ADD CONSTRAINT router_configs_default_model_id_fkey FOREIGN KEY (default_model_id) REFERENCES public.models(id) ON DELETE SET NULL;


--
-- Name: router_rules router_rules_router_config_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_rules
    ADD CONSTRAINT router_rules_router_config_id_fkey FOREIGN KEY (router_config_id) REFERENCES public.router_configs(id) ON DELETE CASCADE;


--
-- Name: router_shadow_evaluations router_shadow_evaluations_shadow_config_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_shadow_evaluations
    ADD CONSTRAINT router_shadow_evaluations_shadow_config_id_fkey FOREIGN KEY (shadow_config_id) REFERENCES public.router_configs(id) ON DELETE CASCADE;


--
-- Name: router_use_case_models router_use_case_models_router_use_case_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_case_models
    ADD CONSTRAINT router_use_case_models_router_use_case_id_fkey FOREIGN KEY (router_use_case_id) REFERENCES public.router_use_cases(id) ON DELETE CASCADE;


--
-- Name: router_use_case_models router_use_case_models_target_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_case_models
    ADD CONSTRAINT router_use_case_models_target_model_id_fkey FOREIGN KEY (target_model_id) REFERENCES public.models(id) ON DELETE RESTRICT;


--
-- Name: router_use_cases router_use_cases_fallback_model_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_cases
    ADD CONSTRAINT router_use_cases_fallback_model_id_fkey FOREIGN KEY (fallback_model_id) REFERENCES public.models(id) ON DELETE SET NULL;


--
-- Name: router_use_cases router_use_cases_router_config_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.router_use_cases
    ADD CONSTRAINT router_use_cases_router_config_id_fkey FOREIGN KEY (router_config_id) REFERENCES public.router_configs(id) ON DELETE CASCADE;


--
-- Name: service_models service_model_aliases_model_alias_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_models
    ADD CONSTRAINT service_model_aliases_model_alias_id_fkey FOREIGN KEY (model_id) REFERENCES public.models(id) ON DELETE CASCADE;


--
-- Name: service_models service_model_aliases_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_models
    ADD CONSTRAINT service_model_aliases_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: service_supervisors service_supervisors_service_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_supervisors
    ADD CONSTRAINT service_supervisors_service_id_fkey FOREIGN KEY (service_id) REFERENCES public.services(id) ON DELETE CASCADE;


--
-- Name: service_supervisors service_supervisors_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.service_supervisors
    ADD CONSTRAINT service_supervisors_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.users(id) ON DELETE CASCADE;


--
-- Name: services services_group_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.services
    ADD CONSTRAINT services_group_id_fkey FOREIGN KEY (group_id) REFERENCES public.groups(id) ON DELETE RESTRICT;


--
-- Name: topup_consumption_counters topup_consumption_counters_topup_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.topup_consumption_counters
    ADD CONSTRAINT topup_consumption_counters_topup_id_fkey FOREIGN KEY (topup_id) REFERENCES public.credit_topups(id) ON DELETE CASCADE;


--
-- PostgreSQL database dump complete
--

\unrestrict sebSQ6NBX7E8H66hQJpHP71IVa74lpncKml9fitmNR9tyBsVc60ssHGSRYhhgHN

INSERT INTO public."schema_migrations" (version) VALUES (20260725210000);
INSERT INTO public."schema_migrations" (version) VALUES (20260725220000);
INSERT INTO public."schema_migrations" (version) VALUES (20260725220100);
INSERT INTO public."schema_migrations" (version) VALUES (20260725220200);
INSERT INTO public."schema_migrations" (version) VALUES (20260725220300);
INSERT INTO public."schema_migrations" (version) VALUES (20260725220400);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230001);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230002);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230003);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230004);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230005);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230006);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230007);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230008);
INSERT INTO public."schema_migrations" (version) VALUES (20260725230009);
INSERT INTO public."schema_migrations" (version) VALUES (20260726000001);
INSERT INTO public."schema_migrations" (version) VALUES (20260726000002);
INSERT INTO public."schema_migrations" (version) VALUES (20260726000003);
INSERT INTO public."schema_migrations" (version) VALUES (20260726202336);
INSERT INTO public."schema_migrations" (version) VALUES (20260726203708);
INSERT INTO public."schema_migrations" (version) VALUES (20260726214614);
INSERT INTO public."schema_migrations" (version) VALUES (20260726222126);
INSERT INTO public."schema_migrations" (version) VALUES (20260727005106);
INSERT INTO public."schema_migrations" (version) VALUES (20260727010611);
INSERT INTO public."schema_migrations" (version) VALUES (20260727014606);
INSERT INTO public."schema_migrations" (version) VALUES (20260727022339);
INSERT INTO public."schema_migrations" (version) VALUES (20260727031453);
INSERT INTO public."schema_migrations" (version) VALUES (20260727033325);
INSERT INTO public."schema_migrations" (version) VALUES (20260727035036);
INSERT INTO public."schema_migrations" (version) VALUES (20260727041837);
INSERT INTO public."schema_migrations" (version) VALUES (20260727050903);
INSERT INTO public."schema_migrations" (version) VALUES (20260727052739);
INSERT INTO public."schema_migrations" (version) VALUES (20260727125200);
INSERT INTO public."schema_migrations" (version) VALUES (20260727132747);
INSERT INTO public."schema_migrations" (version) VALUES (20260727173824);
INSERT INTO public."schema_migrations" (version) VALUES (20260728002914);
INSERT INTO public."schema_migrations" (version) VALUES (20260728010000);
INSERT INTO public."schema_migrations" (version) VALUES (20260728020000);
INSERT INTO public."schema_migrations" (version) VALUES (20260728030000);
INSERT INTO public."schema_migrations" (version) VALUES (20260728040000);
INSERT INTO public."schema_migrations" (version) VALUES (20260728042237);
INSERT INTO public."schema_migrations" (version) VALUES (20260728053658);
INSERT INTO public."schema_migrations" (version) VALUES (20260728053759);
INSERT INTO public."schema_migrations" (version) VALUES (20260728071514);
INSERT INTO public."schema_migrations" (version) VALUES (20260729024003);
INSERT INTO public."schema_migrations" (version) VALUES (20260729040427);
INSERT INTO public."schema_migrations" (version) VALUES (20260729064718);
INSERT INTO public."schema_migrations" (version) VALUES (20260729232802);
INSERT INTO public."schema_migrations" (version) VALUES (20260730212621);
INSERT INTO public."schema_migrations" (version) VALUES (20260731000001);
INSERT INTO public."schema_migrations" (version) VALUES (20260731044440);
INSERT INTO public."schema_migrations" (version) VALUES (20260731072524);
INSERT INTO public."schema_migrations" (version) VALUES (20260731080000);
INSERT INTO public."schema_migrations" (version) VALUES (20260731215806);
INSERT INTO public."schema_migrations" (version) VALUES (20260801011415);
INSERT INTO public."schema_migrations" (version) VALUES (20260801014104);
INSERT INTO public."schema_migrations" (version) VALUES (20260801184912);
INSERT INTO public."schema_migrations" (version) VALUES (20260801192304);
INSERT INTO public."schema_migrations" (version) VALUES (20260802003203);
INSERT INTO public."schema_migrations" (version) VALUES (20260802044536);
INSERT INTO public."schema_migrations" (version) VALUES (20260802185404);
INSERT INTO public."schema_migrations" (version) VALUES (20260802185818);
INSERT INTO public."schema_migrations" (version) VALUES (20260805025828);
INSERT INTO public."schema_migrations" (version) VALUES (20260805025829);
INSERT INTO public."schema_migrations" (version) VALUES (20260805191213);
INSERT INTO public."schema_migrations" (version) VALUES (20260808055508);
INSERT INTO public."schema_migrations" (version) VALUES (20260808062225);
INSERT INTO public."schema_migrations" (version) VALUES (20260811024436);
INSERT INTO public."schema_migrations" (version) VALUES (20260811081628);
INSERT INTO public."schema_migrations" (version) VALUES (20260811120000);
INSERT INTO public."schema_migrations" (version) VALUES (20260811120001);
INSERT INTO public."schema_migrations" (version) VALUES (20260812130000);
INSERT INTO public."schema_migrations" (version) VALUES (20260812140000);
INSERT INTO public."schema_migrations" (version) VALUES (20260813034138);
INSERT INTO public."schema_migrations" (version) VALUES (20260813192309);
INSERT INTO public."schema_migrations" (version) VALUES (20260813193646);
INSERT INTO public."schema_migrations" (version) VALUES (20260814000000);
INSERT INTO public."schema_migrations" (version) VALUES (20260814013243);
INSERT INTO public."schema_migrations" (version) VALUES (20260815233004);
INSERT INTO public."schema_migrations" (version) VALUES (20260815233006);
INSERT INTO public."schema_migrations" (version) VALUES (20260815233007);
INSERT INTO public."schema_migrations" (version) VALUES (20260815233008);
INSERT INTO public."schema_migrations" (version) VALUES (20260816000000);
INSERT INTO public."schema_migrations" (version) VALUES (20260816184212);
INSERT INTO public."schema_migrations" (version) VALUES (20260827045151);
INSERT INTO public."schema_migrations" (version) VALUES (20260827054110);
INSERT INTO public."schema_migrations" (version) VALUES (20260827133612);
INSERT INTO public."schema_migrations" (version) VALUES (20260827144702);
INSERT INTO public."schema_migrations" (version) VALUES (20260827150123);
INSERT INTO public."schema_migrations" (version) VALUES (20260901161239);
INSERT INTO public."schema_migrations" (version) VALUES (20260911141653);
INSERT INTO public."schema_migrations" (version) VALUES (20260912024032);
INSERT INTO public."schema_migrations" (version) VALUES (20260912042156);
INSERT INTO public."schema_migrations" (version) VALUES (20260912174033);
INSERT INTO public."schema_migrations" (version) VALUES (20260912181518);
INSERT INTO public."schema_migrations" (version) VALUES (20260912190432);
INSERT INTO public."schema_migrations" (version) VALUES (20260912193233);
INSERT INTO public."schema_migrations" (version) VALUES (20260912202852);
INSERT INTO public."schema_migrations" (version) VALUES (20260912213521);
INSERT INTO public."schema_migrations" (version) VALUES (20260913151500);
INSERT INTO public."schema_migrations" (version) VALUES (20260913151501);
INSERT INTO public."schema_migrations" (version) VALUES (20260913151502);
INSERT INTO public."schema_migrations" (version) VALUES (20260913160836);
INSERT INTO public."schema_migrations" (version) VALUES (20260913173840);
INSERT INTO public."schema_migrations" (version) VALUES (20260914044359);
INSERT INTO public."schema_migrations" (version) VALUES (20260914050417);
INSERT INTO public."schema_migrations" (version) VALUES (20260914205649);
INSERT INTO public."schema_migrations" (version) VALUES (20260914210000);
INSERT INTO public."schema_migrations" (version) VALUES (20260914232825);
INSERT INTO public."schema_migrations" (version) VALUES (20260915014829);
INSERT INTO public."schema_migrations" (version) VALUES (20260915020901);
INSERT INTO public."schema_migrations" (version) VALUES (20260915234500);
INSERT INTO public."schema_migrations" (version) VALUES (20260916010000);
INSERT INTO public."schema_migrations" (version) VALUES (20260916074346);
INSERT INTO public."schema_migrations" (version) VALUES (20260916075039);
INSERT INTO public."schema_migrations" (version) VALUES (20260916193823);
INSERT INTO public."schema_migrations" (version) VALUES (20260916193824);
INSERT INTO public."schema_migrations" (version) VALUES (20260916193825);
INSERT INTO public."schema_migrations" (version) VALUES (20260916193826);
INSERT INTO public."schema_migrations" (version) VALUES (20260916193827);
INSERT INTO public."schema_migrations" (version) VALUES (20260916205235);
INSERT INTO public."schema_migrations" (version) VALUES (20260916225300);
INSERT INTO public."schema_migrations" (version) VALUES (20260917011526);
INSERT INTO public."schema_migrations" (version) VALUES (20260917011527);
INSERT INTO public."schema_migrations" (version) VALUES (20260917033650);
INSERT INTO public."schema_migrations" (version) VALUES (20260917033703);
INSERT INTO public."schema_migrations" (version) VALUES (20260917063837);
INSERT INTO public."schema_migrations" (version) VALUES (20260917181748);
INSERT INTO public."schema_migrations" (version) VALUES (20260917183223);
INSERT INTO public."schema_migrations" (version) VALUES (20260917215600);
INSERT INTO public."schema_migrations" (version) VALUES (20260918023050);
INSERT INTO public."schema_migrations" (version) VALUES (20260918030249);
INSERT INTO public."schema_migrations" (version) VALUES (20260918040000);
INSERT INTO public."schema_migrations" (version) VALUES (20260918190744);
INSERT INTO public."schema_migrations" (version) VALUES (20260918190745);
INSERT INTO public."schema_migrations" (version) VALUES (20260919003854);
INSERT INTO public."schema_migrations" (version) VALUES (20260919021000);
INSERT INTO public."schema_migrations" (version) VALUES (20260919025919);
INSERT INTO public."schema_migrations" (version) VALUES (20260919043146);
INSERT INTO public."schema_migrations" (version) VALUES (20260919235558);
INSERT INTO public."schema_migrations" (version) VALUES (20260920031626);
INSERT INTO public."schema_migrations" (version) VALUES (20260920045843);
INSERT INTO public."schema_migrations" (version) VALUES (20261108162722);
INSERT INTO public."schema_migrations" (version) VALUES (20261108174830);
INSERT INTO public."schema_migrations" (version) VALUES (20261108184500);
INSERT INTO public."schema_migrations" (version) VALUES (20261108214419);
INSERT INTO public."schema_migrations" (version) VALUES (20261109003053);
INSERT INTO public."schema_migrations" (version) VALUES (20261110125929);
INSERT INTO public."schema_migrations" (version) VALUES (20261110125930);
INSERT INTO public."schema_migrations" (version) VALUES (20261112185805);
INSERT INTO public."schema_migrations" (version) VALUES (20261112185806);
INSERT INTO public."schema_migrations" (version) VALUES (20261112185807);
INSERT INTO public."schema_migrations" (version) VALUES (20261112203728);
INSERT INTO public."schema_migrations" (version) VALUES (20261112215758);
INSERT INTO public."schema_migrations" (version) VALUES (20261112231231);
INSERT INTO public."schema_migrations" (version) VALUES (20261112231844);
INSERT INTO public."schema_migrations" (version) VALUES (20261113031811);
INSERT INTO public."schema_migrations" (version) VALUES (20261113033304);
INSERT INTO public."schema_migrations" (version) VALUES (20261113033916);
INSERT INTO public."schema_migrations" (version) VALUES (20261117020312);
INSERT INTO public."schema_migrations" (version) VALUES (20261117134824);
INSERT INTO public."schema_migrations" (version) VALUES (20261117160000);
INSERT INTO public."schema_migrations" (version) VALUES (20261118045901);
INSERT INTO public."schema_migrations" (version) VALUES (20261118053814);
INSERT INTO public."schema_migrations" (version) VALUES (20261118054233);
INSERT INTO public."schema_migrations" (version) VALUES (20261118054234);
INSERT INTO public."schema_migrations" (version) VALUES (20261118072055);
INSERT INTO public."schema_migrations" (version) VALUES (20261122064158);
INSERT INTO public."schema_migrations" (version) VALUES (20261125064451);
INSERT INTO public."schema_migrations" (version) VALUES (20261125132500);
INSERT INTO public."schema_migrations" (version) VALUES (20261125220506);
INSERT INTO public."schema_migrations" (version) VALUES (20261125235741);
INSERT INTO public."schema_migrations" (version) VALUES (20261126023004);
INSERT INTO public."schema_migrations" (version) VALUES (20261126035813);
INSERT INTO public."schema_migrations" (version) VALUES (20261126035814);
INSERT INTO public."schema_migrations" (version) VALUES (20261126040500);
INSERT INTO public."schema_migrations" (version) VALUES (20261126040600);
INSERT INTO public."schema_migrations" (version) VALUES (20261126040700);
INSERT INTO public."schema_migrations" (version) VALUES (20261126132447);
INSERT INTO public."schema_migrations" (version) VALUES (20261126143457);
INSERT INTO public."schema_migrations" (version) VALUES (20261126154820);
INSERT INTO public."schema_migrations" (version) VALUES (20261201184037);
INSERT INTO public."schema_migrations" (version) VALUES (20261201210500);
INSERT INTO public."schema_migrations" (version) VALUES (20261203123000);
INSERT INTO public."schema_migrations" (version) VALUES (20261204012318);
INSERT INTO public."schema_migrations" (version) VALUES (20261205053524);
INSERT INTO public."schema_migrations" (version) VALUES (20261205061633);
INSERT INTO public."schema_migrations" (version) VALUES (20261205193403);
INSERT INTO public."schema_migrations" (version) VALUES (20261207060044);
INSERT INTO public."schema_migrations" (version) VALUES (20261207060456);
INSERT INTO public."schema_migrations" (version) VALUES (20261207061741);
INSERT INTO public."schema_migrations" (version) VALUES (20261207062048);
INSERT INTO public."schema_migrations" (version) VALUES (20261207154843);
INSERT INTO public."schema_migrations" (version) VALUES (20261207162302);
INSERT INTO public."schema_migrations" (version) VALUES (20261207194108);
INSERT INTO public."schema_migrations" (version) VALUES (20261208021716);
INSERT INTO public."schema_migrations" (version) VALUES (20261208021719);
INSERT INTO public."schema_migrations" (version) VALUES (20261208021720);
INSERT INTO public."schema_migrations" (version) VALUES (20261208042933);
INSERT INTO public."schema_migrations" (version) VALUES (20261208062809);
INSERT INTO public."schema_migrations" (version) VALUES (20261208181105);
INSERT INTO public."schema_migrations" (version) VALUES (20261208190159);
INSERT INTO public."schema_migrations" (version) VALUES (20261208200557);
INSERT INTO public."schema_migrations" (version) VALUES (20261209014342);
INSERT INTO public."schema_migrations" (version) VALUES (20261209120000);
INSERT INTO public."schema_migrations" (version) VALUES (20261209120100);
INSERT INTO public."schema_migrations" (version) VALUES (20261209120200);
INSERT INTO public."schema_migrations" (version) VALUES (20261209120300);
INSERT INTO public."schema_migrations" (version) VALUES (20261209145325);
INSERT INTO public."schema_migrations" (version) VALUES (20261212170759);
INSERT INTO public."schema_migrations" (version) VALUES (20261217034031);
INSERT INTO public."schema_migrations" (version) VALUES (20261231050716);
INSERT INTO public."schema_migrations" (version) VALUES (20261231050718);
INSERT INTO public."schema_migrations" (version) VALUES (20261231072244);
