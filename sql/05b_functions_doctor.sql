-- ============================================================================
-- QuixiMind — 05b: Pure-SQL Doctor & Safe Self-Healing Repair
-- ============================================================================
-- Read-only diagnostics (`mind.doctor`) and dry-run-by-default safe repairs
-- (`mind.repair`). Works identically across Postgres 16+, Supabase, and PGLite.
-- ============================================================================

CREATE OR REPLACE FUNCTION mind.doctor(p_namespace TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_stuck_queue     INT;
    v_failed_queue    INT;
    v_pending_embed   INT;
    v_stale_nbrs      INT;
    v_expired_desk    INT;
    v_dangling_edges  INT;
    v_broken_chains   INT;
    v_rls_missing     INT;
    v_soft_deleted    INT;
    v_checks          JSONB := '[]'::jsonb;
    v_healthy         BOOLEAN := TRUE;
BEGIN
    -- 1. Stuck embedding_queue jobs (in_progress > 10 minutes)
    SELECT count(*) INTO v_stuck_queue
    FROM mind.embedding_queue
    WHERE status = 'in_progress'
      AND claimed_at < now() - interval '10 minutes';

    -- 2. Failed embedding_queue jobs
    SELECT count(*) INTO v_failed_queue
    FROM mind.embedding_queue
    WHERE status = 'failed';

    -- 3. Pending embedding backlog
    SELECT count(*) INTO v_pending_embed
    FROM mind.embedding_queue
    WHERE status = 'pending';

    -- 4. Stale precomputed neighborhoods
    SELECT count(*) INTO v_stale_nbrs
    FROM mind.memory_neighborhoods
    WHERE is_stale = TRUE;

    -- 5. Expired unpinned desk items waiting for GC
    SELECT count(*) INTO v_expired_desk
    FROM mind.desk_items
    WHERE pinned = FALSE
      AND expires_at IS NOT NULL
      AND expires_at <= now();

    -- 6. Dangling graph edges pointing at nonexistent memory UUIDs
    SELECT count(*) INTO v_dangling_edges
    FROM mind.edges e
    WHERE (p_namespace IS NULL OR e.namespace = p_namespace)
      AND (
          (e.src_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.src_id))
          OR (e.dst_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.dst_id))
      );

    -- 7. Belief-ledger hash-chain continuity check
    WITH ordered AS (
        SELECT
            memory_id,
            prior_hash,
            LAG(state_hash) OVER (PARTITION BY memory_id ORDER BY id ASC) AS expected_prior
        FROM mind.belief_events
        WHERE p_namespace IS NULL OR namespace = p_namespace
    )
    SELECT count(*) INTO v_broken_chains
    FROM ordered
    WHERE (expected_prior IS NOT NULL AND prior_hash IS DISTINCT FROM expected_prior)
       OR (expected_prior IS NULL AND prior_hash IS NOT NULL);

    -- 8. RLS posture guard across all tables in schema `mind`
    SELECT count(*) INTO v_rls_missing
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'mind'
      AND c.relkind = 'r'
      AND (NOT c.relrowsecurity OR NOT c.relforcerowsecurity);

    -- 9. Soft-deleted memories older than retention window (advisory only)
    SELECT count(*) INTO v_soft_deleted
    FROM mind.memories
    WHERE (p_namespace IS NULL OR namespace = p_namespace)
      AND deleted_at IS NOT NULL
      AND deleted_at < now() - make_interval(hours => mind._cfg_float('recall.soft_delete_hours', 72.0)::int);

    v_checks := jsonb_build_array(
        jsonb_build_object(
            'name', 'stuck_embedding_jobs',
            'status', CASE WHEN v_stuck_queue > 0 THEN 'warn' ELSE 'ok' END,
            'count', v_stuck_queue,
            'fix', CASE WHEN v_stuck_queue > 0 THEN 'SELECT mind.repair(true);' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'failed_embedding_jobs',
            'status', CASE WHEN v_failed_queue > 0 THEN 'warn' ELSE 'ok' END,
            'count', v_failed_queue,
            'fix', CASE WHEN v_failed_queue > 0 THEN 'Inspect embedding_queue.last_error, then run SELECT mind.repair(true);' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'pending_embeddings',
            'status', CASE WHEN v_pending_embed > 500 THEN 'warn' ELSE 'ok' END,
            'count', v_pending_embed,
            'fix', CASE WHEN v_pending_embed > 0 THEN 'Run embedding worker (bun run worker -- --once)' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'stale_neighborhoods',
            'status', CASE WHEN v_stale_nbrs > 100 THEN 'warn' ELSE 'ok' END,
            'count', v_stale_nbrs,
            'fix', CASE WHEN v_stale_nbrs > 0 THEN 'SELECT mind.repair(true);' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'expired_desk_items',
            'status', CASE WHEN v_expired_desk > 0 THEN 'warn' ELSE 'ok' END,
            'count', v_expired_desk,
            'fix', CASE WHEN v_expired_desk > 0 THEN 'SELECT mind.desk_gc();' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'dangling_edges',
            'status', CASE WHEN v_dangling_edges > 0 THEN 'warn' ELSE 'ok' END,
            'count', v_dangling_edges,
            'fix', CASE WHEN v_dangling_edges > 0 THEN 'SELECT mind.repair(true);' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'belief_ledger_hash_chain',
            'status', CASE WHEN v_broken_chains > 0 THEN 'error' ELSE 'ok' END,
            'count', v_broken_chains,
            'fix', CASE WHEN v_broken_chains > 0 THEN 'Investigate mind.belief_events integrity before trusting audit trail' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'rls_forced_on_all_tables',
            'status', CASE
                WHEN v_rls_missing = 0 THEN 'ok'
                WHEN current_user = 'postgres' THEN 'info'
                ELSE 'error'
            END,
            'count', v_rls_missing,
            'fix', CASE WHEN v_rls_missing > 0 THEN 'Apply sql/07_rls.sql so all mind.* tables enforce forced RLS' ELSE NULL END
        ),
        jsonb_build_object(
            'name', 'purge_eligible_soft_deletes',
            'status', 'ok',
            'count', v_soft_deleted,
            'fix', CASE WHEN v_soft_deleted > 0 THEN 'Explicitly review and call mind.purge(id, id::text) per memory' ELSE NULL END
        )
    );

    v_healthy := NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_checks) c
        WHERE c->>'status' IN ('warn', 'error')
    );

    RETURN jsonb_build_object(
        'tenant_id', mind.current_tenant(),
        'healthy', v_healthy,
        'memory', CASE WHEN mind.can_access_namespace(coalesce(p_namespace,'default')) THEN mind.memory_stats(jsonb_build_object('namespace',p_namespace)) END,
        'checks', v_checks
    );
END;
$$;

-- Safe, non-destructive self-healing repair (dry-run by default: p_apply = FALSE)
-- Never deletes user memories or purges soft-deleted rows.
CREATE OR REPLACE FUNCTION mind.repair(p_apply BOOLEAN DEFAULT FALSE)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_requeued_stuck  INT := 0;
    v_refreshed_nbrs  INT := 0;
    v_gc_desk         INT := 0;
    v_pruned_edges    INT := 0;
BEGIN
    IF NOT COALESCE(p_apply, FALSE) THEN
        SELECT count(*) INTO v_requeued_stuck
        FROM mind.embedding_queue
        WHERE (status = 'in_progress' AND claimed_at < now() - interval '10 minutes')
           OR status = 'failed';

        SELECT count(*) INTO v_refreshed_nbrs
        FROM mind.memory_neighborhoods
        WHERE is_stale = TRUE;

        SELECT count(*) INTO v_gc_desk
        FROM mind.desk_items
        WHERE pinned = FALSE AND expires_at IS NOT NULL AND expires_at <= now();

        SELECT count(*) INTO v_pruned_edges
        FROM mind.edges e
        WHERE (e.src_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.src_id))
           OR (e.dst_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.dst_id));

        RETURN jsonb_build_object(
            'mode', 'dry_run',
            'would_requeue_embeddings', v_requeued_stuck,
            'would_refresh_neighborhoods', v_refreshed_nbrs,
            'would_gc_desk_items', v_gc_desk,
            'would_prune_dangling_edges', v_pruned_edges,
            'next', 'Run SELECT mind.repair(true); to apply safe repairs'
        );
    END IF;

    -- 1. Requeue stuck or failed embedding jobs
    UPDATE mind.embedding_queue
    SET status = 'pending', claimed_at = NULL, last_error = NULL
    WHERE (status = 'in_progress' AND claimed_at < now() - interval '10 minutes')
       OR status = 'failed';
    GET DIAGNOSTICS v_requeued_stuck = ROW_COUNT;

    -- 2. Refresh stale neighborhoods
    v_refreshed_nbrs := mind.recompute_neighborhoods(500);

    -- 3. GC expired unpinned desk items
    v_gc_desk := mind.desk_gc();

    -- 4. Prune dangling memory edges
    DELETE FROM mind.edges e
    WHERE (e.src_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.src_id))
       OR (e.dst_type = 'memory' AND NOT EXISTS (SELECT 1 FROM mind.memories m WHERE m.id::text = e.dst_id));
    GET DIAGNOSTICS v_pruned_edges = ROW_COUNT;

    RETURN jsonb_build_object(
        'mode', 'applied',
        'requeued_embeddings', v_requeued_stuck,
        'refreshed_neighborhoods', v_refreshed_nbrs,
        'gc_desk_items', v_gc_desk,
        'pruned_dangling_edges', v_pruned_edges
    );
END;
$$;
