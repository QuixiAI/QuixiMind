-- ============================================================================
-- QuixiMind — 07: Strict Multi-Tenant Row-Level Security (Fail-Closed)
-- ============================================================================
-- Every table in the `mind` schema has:
--   1. `tenant_id TEXT NOT NULL DEFAULT mind.current_tenant()`
--   2. `ENABLE ROW LEVEL SECURITY` AND `FORCE ROW LEVEL SECURITY`
--   3. A fail-closed policy requiring `tenant_id = mind.current_tenant()`
--
-- Application clients MUST connect as a non-superuser role without BYPASSRLS
-- (such as `quiximind_app` created below) and bind a tenant per session or
-- transaction:
--   SELECT mind.set_tenant('acme');           -- session-scoped
--   SELECT mind.set_tenant('acme', true);     -- transaction-scoped (pooled)
--   SET LOCAL mind.tenant_id = 'acme';        -- raw SQL equivalent
-- ============================================================================

DO $$
DECLARE
    v_tbl TEXT;
    v_tables TEXT[] := ARRAY[
        'config',
        'principals',
        'oauth_tokens',
        'sources',
        'source_chunks',
        'memories',
        'memory_sources',
        'edges',
        'memory_neighborhoods',
        'belief_events',
        'memory_supersessions',
        'compression_receipts',
        'desk_items',
        'embedding_queue'
    ];
BEGIN
    FOREACH v_tbl IN ARRAY v_tables LOOP
        EXECUTE format('ALTER TABLE mind.%I ENABLE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('ALTER TABLE mind.%I FORCE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON mind.%I', v_tbl);
        EXECUTE format(
            'CREATE POLICY tenant_isolation ON mind.%I
                AS PERMISSIVE
                FOR ALL
                USING (tenant_id = mind.current_tenant())
                WITH CHECK (tenant_id = mind.current_tenant())',
            v_tbl
        );
    END LOOP;
END;
$$;

-- Create a dedicated non-superuser application role so RLS is always enforced.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quiximind_app') THEN
        CREATE ROLE quiximind_app
            LOGIN
            PASSWORD 'quiximind_app'
            NOSUPERUSER
            NOCREATEDB
            NOCREATEROLE
            NOREPLICATION
            NOBYPASSRLS;
    END IF;
END;
$$;

GRANT USAGE ON SCHEMA mind TO quiximind_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA mind TO quiximind_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA mind TO quiximind_app;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA mind TO quiximind_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA mind GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO quiximind_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA mind GRANT USAGE, SELECT ON SEQUENCES TO quiximind_app;
ALTER DEFAULT PRIVILEGES IN SCHEMA mind GRANT EXECUTE ON FUNCTIONS TO quiximind_app;

-- Create a narrow background worker role for cross-tenant embedding drains.
-- It has NO direct table access and can ONLY execute worker_claim/store_embeddings.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quiximind_worker') THEN
        CREATE ROLE quiximind_worker
            LOGIN
            PASSWORD 'quiximind_worker'
            NOSUPERUSER
            NOCREATEDB
            NOCREATEROLE
            NOREPLICATION
            NOBYPASSRLS;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION mind.worker_claim_embeddings(INT) FROM PUBLIC, quiximind_app;
REVOKE ALL ON FUNCTION mind.worker_store_embeddings(JSONB) FROM PUBLIC, quiximind_app;
GRANT USAGE ON SCHEMA mind TO quiximind_worker;
GRANT EXECUTE ON FUNCTION mind.worker_claim_embeddings(INT) TO quiximind_worker;
GRANT EXECUTE ON FUNCTION mind.worker_store_embeddings(JSONB) TO quiximind_worker;
