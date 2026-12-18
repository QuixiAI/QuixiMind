-- ============================================================================
-- QuixiMind — 00: Extensions, Schema, Domain Types, and Tenant/Principal Context
-- ============================================================================
-- Pure PostgreSQL cognitive memory kernel with fail-closed multi-tenant RLS
-- and optional per-member ACLs.
--
-- Runs identically on:
--   - Stock PostgreSQL 16+ (Docker, Supabase, Neon, AWS RDS, Homebrew)
--   - Embedded PGLite WASM (zero-Docker local onboarding)
--
-- Requires ONLY `vector` (pgvector) and `pg_trgm`. Uses core Postgres
-- `gen_random_uuid()` and `sha256()` (no `pgcrypto`, no Apache AGE, no `pg_http`).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE SCHEMA IF NOT EXISTS mind;

-- Fail-closed tenant context: returns NULL when unset, so RLS policies
-- (tenant_id = mind.current_tenant()) deny all reads and writes by default.
CREATE OR REPLACE FUNCTION mind.current_tenant()
RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(btrim(current_setting('mind.tenant_id', true)), '');
$$;

-- Optional principal context for team ACL enforcement (NULL = full tenant owner/local mode)
CREATE OR REPLACE FUNCTION mind.current_principal()
RETURNS UUID LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_raw TEXT := NULLIF(btrim(current_setting('mind.principal_id', true)), '');
BEGIN
    IF v_raw IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN v_raw::uuid;
EXCEPTION WHEN invalid_text_representation THEN
    RETURN NULL;
END;
$$;

-- Bind a session (p_local = false) or transaction (p_local = true) to a tenant
CREATE OR REPLACE FUNCTION mind.set_tenant(p_tenant_id TEXT, p_local BOOLEAN DEFAULT FALSE)
RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
    IF NULLIF(btrim(COALESCE(p_tenant_id, '')), '') IS NULL THEN
        RAISE EXCEPTION 'tenant_id cannot be empty';
    END IF;
    PERFORM set_config('mind.tenant_id', btrim(p_tenant_id), COALESCE(p_local, FALSE));
    RETURN btrim(p_tenant_id);
END;
$$;

-- Optional owner context within a tenant:
--   NULL = shared org-wide / admin context (sees all; writes shared owner_id IS NULL)
--   non-NULL (e.g. 'agent:coder-7', 'user:alice') = reads shared (NULL) + own,
--   writes only own private rows.
CREATE OR REPLACE FUNCTION mind.current_owner()
RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT NULLIF(btrim(current_setting('mind.owner_id', true)), '');
$$;

CREATE OR REPLACE FUNCTION mind.set_owner(p_owner_id TEXT DEFAULT NULL, p_local BOOLEAN DEFAULT FALSE)
RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE
    v_owner TEXT := NULLIF(btrim(COALESCE(p_owner_id, '')), '');
BEGIN
    PERFORM set_config('mind.owner_id', COALESCE(v_owner, ''), COALESCE(p_local, FALSE));
    RETURN v_owner;
END;
$$;

-- Bind tenant + optional principal + optional owner in one call
CREATE OR REPLACE FUNCTION mind.set_context(
    p_tenant_id    TEXT,
    p_principal_id UUID DEFAULT NULL,
    p_local        BOOLEAN DEFAULT TRUE,
    p_owner_id     TEXT DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_owner TEXT := NULLIF(btrim(COALESCE(p_owner_id, '')), '');
BEGIN
    PERFORM mind.set_tenant(p_tenant_id, p_local);
    PERFORM set_config('mind.principal_id', COALESCE(p_principal_id::text, ''), COALESCE(p_local, TRUE));
    PERFORM set_config('mind.owner_id', COALESCE(v_owner, ''), COALESCE(p_local, TRUE));
    RETURN jsonb_build_object(
        'tenant_id', btrim(p_tenant_id),
        'principal_id', p_principal_id,
        'owner_id', v_owner
    );
END;
$$;

-- Core-Postgres SHA-256 hex helper (works on PG11+ and PGLite without pgcrypto)
CREATE OR REPLACE FUNCTION mind._sha256_hex(p_text TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT encode(sha256(convert_to(COALESCE(p_text, ''), 'UTF8')), 'hex');
$$;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'mind' AND t.typname = 'memory_type'
    ) THEN
        CREATE TYPE mind.memory_type AS ENUM (
            'episodic',
            'semantic',
            'procedural',
            'preference',
            'goal'
        );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'mind' AND t.typname = 'memory_status'
    ) THEN
        CREATE TYPE mind.memory_status AS ENUM (
            'active',
            'archived',
            'superseded',
            'invalidated'
        );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname = 'mind' AND t.typname = 'trust_tier'
    ) THEN
        CREATE TYPE mind.trust_tier AS ENUM (
            'user_direct',
            'verified_doc',
            'agent_inferred',
            'external_raw',
            'quarantined'
        );
    END IF;
END;
$$;
