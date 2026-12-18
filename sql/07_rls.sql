-- ============================================================================
-- QuixiMind — 07: Strict Multi-Tenant + Owner-Scoped Row-Level Security
-- ============================================================================
-- Every table in `mind` has ENABLE + FORCE ROW LEVEL SECURITY.
--
-- 1. Tenant-level tables enforce:
--      tenant_id = mind.current_tenant()
-- 2. Owner-scoped cognitive tables (`sources`, `source_chunks`, `memories`,
--    `edges`, `belief_events`, `desk_items`) enforce:
--      - SELECT: tenant matches AND (current_owner IS NULL OR owner_id IS NULL OR owner_id = current_owner)
--        -> Agents/users see BOTH shared (owner_id IS NULL) AND their own private rows.
--      - INSERT / UPDATE / DELETE: tenant matches AND (current_owner IS NULL OR owner_id = current_owner)
--        -> Agents/users can only write/modify their own private rows; only org/admin
--           context (current_owner IS NULL) can write/modify shared (owner_id IS NULL) rows.
-- ============================================================================

DO $$
DECLARE
    v_tbl TEXT;
    v_tenant_only_tables TEXT[] := ARRAY[
        'config',
        'owners',
        'principals',
        'oauth_tokens',
        'memory_sources',
        'memory_neighborhoods',
        'memory_supersessions',
        'compression_receipts',
        'embedding_queue'
    ];
    v_owner_scoped_tables TEXT[] := ARRAY[
        'memory_metrics', 'memory_proposals', 'profile_state', 'roots', 'origins', 'intents', 'operations', 'suppression',
        'sources',
        'source_chunks',
        'memories',
        'edges',
        'belief_events',
        'desk_items'
    ];
BEGIN
    FOREACH v_tbl IN ARRAY v_tenant_only_tables LOOP
        EXECUTE format('ALTER TABLE mind.%I ENABLE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('ALTER TABLE mind.%I FORCE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON mind.%I', v_tbl);
        EXECUTE format(
            'CREATE POLICY tenant_isolation ON mind.%I
                AS PERMISSIVE
                FOR ALL
                USING (tenant_id = mind.current_tenant() OR session_user = ''quiximind_worker'')
                WITH CHECK (tenant_id = mind.current_tenant() OR session_user = ''quiximind_worker'')',
            v_tbl
        );
    END LOOP;

    FOREACH v_tbl IN ARRAY v_owner_scoped_tables LOOP
        EXECUTE format('ALTER TABLE mind.%I ENABLE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('ALTER TABLE mind.%I FORCE ROW LEVEL SECURITY', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS tenant_isolation ON mind.%I', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS owner_read ON mind.%I', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS owner_insert ON mind.%I', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS owner_update ON mind.%I', v_tbl);
        EXECUTE format('DROP POLICY IF EXISTS owner_delete ON mind.%I', v_tbl);

        EXECUTE format(
            'CREATE POLICY owner_read ON mind.%I
                AS PERMISSIVE FOR SELECT
                USING (
                    tenant_id = mind.current_tenant()
                    AND (mind.current_owner() IS NULL OR owner_id IS NULL OR owner_id = mind.current_owner())
                )',
            v_tbl
        );
        EXECUTE format(
            'CREATE POLICY owner_insert ON mind.%I
                AS PERMISSIVE FOR INSERT
                WITH CHECK (
                    tenant_id = mind.current_tenant()
                    AND (mind.current_owner() IS NULL OR owner_id = mind.current_owner())
                )',
            v_tbl
        );
        EXECUTE format(
            'CREATE POLICY owner_update ON mind.%I
                AS PERMISSIVE FOR UPDATE
                USING (
                    (tenant_id = mind.current_tenant() AND (mind.current_owner() IS NULL OR owner_id = mind.current_owner()))
                    OR session_user = ''quiximind_worker''
                )
                WITH CHECK (
                    (tenant_id = mind.current_tenant() AND (mind.current_owner() IS NULL OR owner_id = mind.current_owner()))
                    OR session_user = ''quiximind_worker''
                )',
            v_tbl
        );
        EXECUTE format(
            'CREATE POLICY owner_delete ON mind.%I
                AS PERMISSIVE FOR DELETE
                USING (
                    tenant_id = mind.current_tenant()
                    AND (mind.current_owner() IS NULL OR owner_id = mind.current_owner())
                )',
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
REVOKE ALL ON FUNCTION mind.worker_fail_embedding(TEXT, BIGINT, TEXT, INT) FROM PUBLIC, quiximind_app;
GRANT USAGE ON SCHEMA mind TO quiximind_worker;
GRANT EXECUTE ON FUNCTION mind.worker_claim_embeddings(INT) TO quiximind_worker;
GRANT EXECUTE ON FUNCTION mind.worker_store_embeddings(JSONB) TO quiximind_worker;
GRANT EXECUTE ON FUNCTION mind.worker_fail_embedding(TEXT, BIGINT, TEXT, INT) TO quiximind_worker;
