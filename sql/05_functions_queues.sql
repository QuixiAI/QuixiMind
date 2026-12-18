-- ============================================================================
-- QuixiMind — 05: Async Worker Queue Functions (SKIP LOCKED, Zero Broker)
-- ============================================================================

DROP FUNCTION IF EXISTS mind.claim_embedding_batch(INT);
CREATE OR REPLACE FUNCTION mind.claim_embedding_batch(p_limit INT DEFAULT 32)
RETURNS TABLE (
    queue_id    BIGINT,
    target_kind TEXT,
    target_id   UUID,
    content     TEXT,
    title       TEXT
) LANGUAGE plpgsql AS $$
BEGIN
    RETURN QUERY
    WITH claimed AS (
        SELECT q.id
        FROM mind.embedding_queue q
        WHERE q.status = 'pending'
        ORDER BY q.created_at ASC
        FOR UPDATE SKIP LOCKED
        LIMIT LEAST(256, GREATEST(1, COALESCE(p_limit, 32)))
    )
    UPDATE mind.embedding_queue q
    SET status = 'in_progress', attempts = q.attempts + 1, claimed_at = now()
    FROM claimed c
    WHERE q.id = c.id
    RETURNING q.id, q.target_kind, q.target_id, q.content, q.title;
END;
$$;

CREATE OR REPLACE FUNCTION mind.store_embeddings(p_items JSONB)
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE
    v_item  JSONB;
    v_vec   vector;
    v_count INT := 0;
BEGIN
    FOR v_item IN SELECT jsonb_array_elements(p_items) LOOP
        v_vec := mind._parse_embedding(v_item->>'embedding');

        IF v_item->>'target_kind' = 'memory' THEN
            UPDATE mind.memories
            SET embedding = v_vec,
                embedding_model = COALESCE(v_item->>'model', 'external'),
                embedding_status = 'embedded',
                embedded_at = now()
            WHERE id = (v_item->>'target_id')::uuid;
        ELSIF v_item->>'target_kind' = 'source_chunk' THEN
            UPDATE mind.source_chunks
            SET embedding = v_vec,
                embedding_model = COALESCE(v_item->>'model', 'external'),
                embedding_status = 'embedded',
                embedded_at = now()
            WHERE id = (v_item->>'target_id')::uuid;
        END IF;

        UPDATE mind.embedding_queue
        SET status = 'completed', last_error = NULL
        WHERE id = (v_item->>'queue_id')::bigint;

        v_count := v_count + 1;
    END LOOP;

    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION mind.recompute_neighborhoods(p_limit INT DEFAULT 100)
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE
    v_mid   UUID;
    v_nbrs  JSONB;
    v_count INT := 0;
BEGIN
    FOR v_mid IN
        SELECT memory_id
        FROM mind.memory_neighborhoods
        WHERE is_stale = TRUE
        ORDER BY computed_at ASC
        LIMIT LEAST(500, GREATEST(1, COALESCE(p_limit, 100)))
    LOOP
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'neighbor_id', n.neighbor_id,
            'rel_type', n.rel_type,
            'weight', n.weight
        )), '[]'::jsonb)
        INTO v_nbrs
        FROM (
            SELECT dst_id AS neighbor_id, rel_type, weight
            FROM mind.edges
            WHERE src_type = 'memory' AND src_id = v_mid::text
            UNION ALL
            SELECT src_id AS neighbor_id, rel_type, weight
            FROM mind.edges
            WHERE dst_type = 'memory' AND dst_id = v_mid::text
            ORDER BY weight DESC
            LIMIT 20
        ) n;

        UPDATE mind.memory_neighborhoods
        SET neighbors = v_nbrs, is_stale = FALSE, computed_at = now()
        WHERE memory_id = v_mid;

        v_count := v_count + 1;
    END LOOP;

    RETURN v_count;
END;
$$;

-- ============================================================================
-- Cross-Tenant Background Worker ABI (granted ONLY to `quiximind_worker`)
-- ============================================================================

DROP FUNCTION IF EXISTS mind.worker_claim_embeddings(INT);
CREATE OR REPLACE FUNCTION mind.worker_claim_embeddings(p_limit INT DEFAULT 32)
RETURNS TABLE (
    tenant_id   TEXT,
    queue_id    BIGINT,
    target_kind TEXT,
    target_id   UUID,
    content     TEXT,
    title       TEXT
) LANGUAGE plpgsql SECURITY DEFINER SET search_path = mind, pg_catalog, public AS $$
BEGIN
    RETURN QUERY
    WITH claimed AS (
        SELECT q.id
        FROM mind.embedding_queue q
        WHERE q.status = 'pending'
        ORDER BY q.created_at ASC
        FOR UPDATE SKIP LOCKED
        LIMIT LEAST(256, GREATEST(1, COALESCE(p_limit, 32)))
    )
    UPDATE mind.embedding_queue q
    SET status = 'in_progress', attempts = q.attempts + 1, claimed_at = now()
    FROM claimed c
    WHERE q.id = c.id
    RETURNING q.tenant_id, q.id, q.target_kind, q.target_id, q.content, q.title;
END;
$$;

CREATE OR REPLACE FUNCTION mind.worker_store_embeddings(p_items JSONB)
RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = mind, pg_catalog, public AS $$
DECLARE
    v_item   JSONB;
    v_tenant TEXT;
    v_vec    vector;
    v_count  INT := 0;
BEGIN
    FOR v_item IN SELECT jsonb_array_elements(p_items) LOOP
        v_tenant := NULLIF(btrim(v_item->>'tenant_id'), '');
        IF v_tenant IS NULL THEN
            RAISE EXCEPTION 'worker_store_embeddings item missing tenant_id';
        END IF;
        v_vec := mind._parse_embedding(v_item->>'embedding');

        IF v_item->>'target_kind' = 'memory' THEN
            UPDATE mind.memories
            SET embedding = v_vec,
                embedding_model = COALESCE(v_item->>'model', 'external'),
                embedding_status = 'embedded',
                embedded_at = now()
            WHERE tenant_id = v_tenant
              AND id = (v_item->>'target_id')::uuid;
        ELSIF v_item->>'target_kind' = 'source_chunk' THEN
            UPDATE mind.source_chunks
            SET embedding = v_vec,
                embedding_model = COALESCE(v_item->>'model', 'external'),
                embedding_status = 'embedded',
                embedded_at = now()
            WHERE tenant_id = v_tenant
              AND id = (v_item->>'target_id')::uuid;
        END IF;

        UPDATE mind.embedding_queue
        SET status = 'completed', last_error = NULL
        WHERE tenant_id = v_tenant
          AND id = (v_item->>'queue_id')::bigint;

        v_count := v_count + 1;
    END LOOP;

    RETURN v_count;
END;
$$;

-- Mark a failed embedding item (dead-letters to 'failed' after p_max_attempts,
-- otherwise returns to 'pending' for retry). Granted ONLY to quiximind_worker.
CREATE OR REPLACE FUNCTION mind.worker_fail_embedding(
    p_tenant_id    TEXT,
    p_queue_id     BIGINT,
    p_error        TEXT,
    p_max_attempts INT DEFAULT 5
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = mind, pg_catalog, public AS $$
DECLARE
    v_attempts INT;
    v_status   TEXT;
BEGIN
    UPDATE mind.embedding_queue
    SET status     = CASE WHEN attempts >= GREATEST(1, COALESCE(p_max_attempts, 5)) THEN 'failed' ELSE 'pending' END,
        last_error = left(COALESCE(p_error, 'unknown error'), 1000),
        claimed_at = NULL
    WHERE tenant_id = p_tenant_id
      AND id = p_queue_id
    RETURNING attempts, status INTO v_attempts, v_status;

    RETURN jsonb_build_object(
        'queue_id', p_queue_id,
        'attempts', v_attempts,
        'status', v_status
    );
END;
$$;
