-- ============================================================================
-- QuixiMind — 03b: Consolidated RecMem (Conversation Turns) & Zero-Copy Desk
-- ============================================================================
-- Instead of a third storage silo, conversation turns are stored as Layer 1
-- verbatim evidence (`source_kind = 'conversation'`, `uri = 'session:<id>'`),
-- automatically sharing HNSW vectors, FTS, trigram, embedding_queue, and
-- `mind.memory_sources` provenance.
--
-- `mind.desk_items` holds zero-copy pointers to hot `source_chunks` or
-- `memories` for an active session, with pinning and idle GC.
-- ============================================================================

-- ----------------------------------------------------------------------------
CREATE INDEX IF NOT EXISTS host_message ON mind.source_chunks(source_id,(metadata->>'message_id'))
    WHERE metadata ? 'message_id';

-- 1. mind.record_turn — capture a conversation turn into Layer 1 (+ optional desk)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.record_turn(
    p_session_id  TEXT,
    p_content     TEXT,
    p_speaker     TEXT DEFAULT 'user',
    p_namespace   TEXT DEFAULT 'default',
    p_embedding   vector DEFAULT NULL,
    p_pin_to_desk BOOLEAN DEFAULT FALSE,
    p_metadata    JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_ns           TEXT := COALESCE(NULLIF(btrim(p_namespace), ''), 'default');
    v_uri          TEXT := 'session:' || btrim(p_session_id);
    v_source_id    UUID;
    v_chunk_id     UUID;
    v_content_hash TEXT := mind._sha256_hex(btrim(p_content));
    v_next_idx     INT;
    v_last_hash    TEXT;
    v_embed_stat   TEXT := CASE WHEN p_embedding IS NOT NULL THEN 'embedded' ELSE 'pending' END;
    v_meta         JSONB;
BEGIN
    IF NULLIF(btrim(COALESCE(p_session_id, '')), '') IS NULL THEN
        RAISE EXCEPTION 'p_session_id cannot be empty';
    END IF;
    IF NULLIF(btrim(COALESCE(p_content, '')), '') IS NULL THEN
        RAISE EXCEPTION 'p_content cannot be empty';
    END IF;
    PERFORM mind.require_write_access(v_ns);

    -- Ensure the session source exists and lock it FOR UPDATE so concurrent
    -- appends to the same session_id serialize cleanly on chunk_index
    INSERT INTO mind.sources (namespace, uri, source_kind, title, content, content_hash, trust, metadata)
    VALUES (
        v_ns, v_uri, 'conversation', 'Session ' || btrim(p_session_id),
        '', mind._sha256_hex(v_uri), 'external_raw',
        jsonb_build_object('session_id', btrim(p_session_id), 'project_id',p_metadata->>'project_id',
          'parent_session_id',p_metadata->>'parent_session_id','root_session_id',coalesce(p_metadata->>'root_session_id',btrim(p_session_id)))
    )
    ON CONFLICT (tenant_id, owner_id, namespace, uri) DO UPDATE SET
        updated_at = now(),
        deleted_at = NULL
    RETURNING id INTO v_source_id;

    PERFORM 1 FROM mind.sources WHERE id = v_source_id AND source_kind='conversation'
      AND metadata->>'project_id' IS NOT DISTINCT FROM p_metadata->>'project_id' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'session source belongs to another project or source kind'; END IF;

    IF p_metadata->>'message_id' IS NOT NULL THEN
        SELECT id,content_hash,metadata INTO v_chunk_id,v_last_hash,v_meta FROM mind.source_chunks
          WHERE source_id=v_source_id AND metadata ? 'message_id' AND metadata->>'message_id'=p_metadata->>'message_id';
        IF FOUND THEN
            IF v_last_hash<>v_content_hash OR v_meta->>'speaker' IS DISTINCT FROM p_speaker
              OR v_meta->>'participant_id' IS DISTINCT FROM p_metadata->>'participant_id'
              THEN RAISE EXCEPTION 'message id conflict'; END IF;
            RETURN jsonb_build_object('source_id',v_source_id,'chunk_id',v_chunk_id,'session_id',p_session_id,'deduplicated',true);
        END IF;
    END IF;
    -- Idempotency: skip if the immediately preceding turn has the exact same hash
    SELECT id, content_hash, metadata INTO v_chunk_id, v_last_hash, v_meta
    FROM mind.source_chunks
    WHERE source_id = v_source_id
    ORDER BY chunk_index DESC
    LIMIT 1;

    IF FOUND AND p_metadata->>'message_id' IS NULL AND v_last_hash = v_content_hash
      AND v_meta->>'speaker' = coalesce(nullif(btrim(p_speaker),''),'user')
      AND v_meta->>'participant_id' IS NOT DISTINCT FROM p_metadata->>'participant_id' THEN
        RETURN jsonb_build_object(
            'source_id', v_source_id,
            'chunk_id', v_chunk_id,
            'session_id', btrim(p_session_id),
            'deduplicated', TRUE
        );
    END IF;

    -- Approval covered only the previous snapshot. A raw append requires review again.
    UPDATE mind.sources SET trust='external_raw' WHERE id=v_source_id AND trust IN ('user_direct','verified_doc');
    SELECT COALESCE(MAX(chunk_index), -1) + 1 INTO v_next_idx
    FROM mind.source_chunks
    WHERE source_id = v_source_id;

    v_meta := COALESCE(p_metadata, '{}'::jsonb) || jsonb_build_object(
        'session_id', btrim(p_session_id),
        'speaker', COALESCE(NULLIF(btrim(p_speaker), ''), 'user'),
        'turn_at', coalesce((p_metadata->>'turn_at')::timestamptz, now())
    );

    INSERT INTO mind.source_chunks (
        source_id, chunk_index, content, content_hash,
        line_start, line_end, modality,
        embedding, embedding_model, embedding_status, embedded_at, metadata
    ) VALUES (
        v_source_id, v_next_idx, btrim(p_content), v_content_hash,
        v_next_idx + 1, v_next_idx + 1, 'text',
        p_embedding, CASE WHEN p_embedding IS NOT NULL THEN NULLIF(current_setting('mind.embedding_model', true), '') END,
        v_embed_stat, CASE WHEN p_embedding IS NOT NULL THEN now() ELSE NULL END, v_meta
    ) RETURNING id INTO v_chunk_id;

    IF p_embedding IS NULL THEN
        INSERT INTO mind.embedding_queue (target_kind, target_id, content)
        VALUES ('source_chunk', v_chunk_id, btrim(p_content))
        ON CONFLICT (tenant_id, target_kind, target_id) DO NOTHING;
    END IF;

    IF COALESCE(p_pin_to_desk, FALSE) THEN
        PERFORM mind.desk_load(btrim(p_session_id), ARRAY[v_chunk_id], NULL, TRUE);
    END IF;

    RETURN jsonb_build_object(
        'source_id', v_source_id,
        'chunk_id', v_chunk_id,
        'chunk_index', v_next_idx,
        'session_id', btrim(p_session_id),
        'embedding_status', v_embed_stat,
        'deduplicated', FALSE
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Working Desk operations (zero-copy pointers + pinning + idle GC)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.desk_load(
    p_session_id TEXT,
    p_chunk_ids  UUID[] DEFAULT NULL,
    p_memory_ids UUID[] DEFAULT NULL,
    p_pinned     BOOLEAN DEFAULT FALSE,
    p_ttl_hours  INT DEFAULT 24,
    p_note       TEXT DEFAULT ''
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_cid     UUID;
    v_mid     UUID;
    v_loaded  INT := 0;
    v_expires TIMESTAMPTZ := CASE WHEN COALESCE(p_pinned, FALSE) THEN NULL
                                  ELSE now() + make_interval(hours => GREATEST(1, COALESCE(p_ttl_hours, 24))) END;
BEGIN
    IF p_chunk_ids IS NOT NULL THEN
        FOREACH v_cid IN ARRAY p_chunk_ids LOOP
            INSERT INTO mind.desk_items (session_id, target_kind, source_chunk_id, pinned, note, expires_at)
            VALUES (btrim(p_session_id), 'source_chunk', v_cid, COALESCE(p_pinned, FALSE), COALESCE(p_note, ''), v_expires)
            ON CONFLICT (tenant_id, owner_id, session_id, source_chunk_id) WHERE source_chunk_id IS NOT NULL
            DO UPDATE SET
                pinned           = mind.desk_items.pinned OR EXCLUDED.pinned,
                note             = CASE WHEN EXCLUDED.note <> '' THEN EXCLUDED.note ELSE mind.desk_items.note END,
                last_accessed_at = now(),
                expires_at       = CASE WHEN (mind.desk_items.pinned OR EXCLUDED.pinned) THEN NULL ELSE EXCLUDED.expires_at END;
            v_loaded := v_loaded + 1;
        END LOOP;
    END IF;

    IF p_memory_ids IS NOT NULL THEN
        FOREACH v_mid IN ARRAY p_memory_ids LOOP
            INSERT INTO mind.desk_items (session_id, target_kind, memory_id, pinned, note, expires_at)
            VALUES (btrim(p_session_id), 'memory', v_mid, COALESCE(p_pinned, FALSE), COALESCE(p_note, ''), v_expires)
            ON CONFLICT (tenant_id, owner_id, session_id, memory_id) WHERE memory_id IS NOT NULL
            DO UPDATE SET
                pinned           = mind.desk_items.pinned OR EXCLUDED.pinned,
                note             = CASE WHEN EXCLUDED.note <> '' THEN EXCLUDED.note ELSE mind.desk_items.note END,
                last_accessed_at = now(),
                expires_at       = CASE WHEN (mind.desk_items.pinned OR EXCLUDED.pinned) THEN NULL ELSE EXCLUDED.expires_at END;
            v_loaded := v_loaded + 1;
        END LOOP;
    END IF;

    RETURN jsonb_build_object('session_id', btrim(p_session_id), 'loaded', v_loaded);
END;
$$;

CREATE OR REPLACE FUNCTION mind.desk_pin(p_desk_item_id UUID, p_pinned BOOLEAN DEFAULT TRUE)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_id UUID;
BEGIN
    UPDATE mind.desk_items
    SET pinned = COALESCE(p_pinned, TRUE),
        expires_at = CASE WHEN COALESCE(p_pinned, TRUE) THEN NULL ELSE now() + interval '24 hours' END,
        last_accessed_at = now()
    WHERE id = p_desk_item_id AND tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
    RETURNING id INTO v_id;

    RETURN jsonb_build_object('desk_item_id', p_desk_item_id, 'updated', v_id IS NOT NULL, 'pinned', COALESCE(p_pinned, TRUE));
END;
$$;

CREATE OR REPLACE FUNCTION mind.desk_list(p_session_id TEXT)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_items JSONB;
BEGIN
    UPDATE mind.desk_items
    SET last_accessed_at = now()
    WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND session_id = btrim(p_session_id)
      AND (pinned = TRUE OR expires_at IS NULL OR expires_at > now());

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'desk_item_id', d.id,
        'target_kind', d.target_kind,
        'pinned', d.pinned,
        'note', d.note,
        'expires_at', d.expires_at,
        'source_chunk_id', d.source_chunk_id,
        'memory_id', d.memory_id,
        'uri', s.uri,
        'title', COALESCE(m.title, s.title),
        'line_start', sc.line_start,
        'line_end', sc.line_end,
        'content', COALESCE(m.content, sc.content),
        'confidence', m.confidence
    ) ORDER BY d.pinned DESC, d.last_accessed_at DESC), '[]'::jsonb)
    INTO v_items
    FROM mind.desk_items d
    LEFT JOIN mind.source_chunks sc ON sc.id = d.source_chunk_id
    LEFT JOIN mind.sources s        ON s.id = sc.source_id
    LEFT JOIN mind.memories m       ON m.id = d.memory_id
    WHERE d.tenant_id=mind.current_tenant() AND d.owner_id IS NOT DISTINCT FROM mind.current_owner()
      AND d.session_id = btrim(p_session_id)
      AND (d.pinned = TRUE OR d.expires_at IS NULL OR d.expires_at > now())
      AND (d.target_kind <> 'source_chunk' OR (s.deleted_at IS NULL AND (s.owner_id IS NULL OR s.owner_id=mind.current_owner()) AND mind.can_access_namespace(s.namespace) AND mind.can_access_uri(s.uri)))
      AND (d.target_kind <> 'memory' OR (m.deleted_at IS NULL AND (m.owner_id IS NULL OR m.owner_id=mind.current_owner()) AND mind.can_access_namespace(m.namespace)));

    RETURN jsonb_build_object(
        'session_id', btrim(p_session_id),
        'count', jsonb_array_length(v_items),
        'items', v_items
    );
END;
$$;

CREATE OR REPLACE FUNCTION mind.desk_clear(p_session_id TEXT, p_include_pinned BOOLEAN DEFAULT FALSE)
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE
    v_count INT;
BEGIN
    DELETE FROM mind.desk_items
    WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND session_id = btrim(p_session_id)
      AND (COALESCE(p_include_pinned, FALSE) OR pinned = FALSE);
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION mind.desk_gc()
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE
    v_count INT;
BEGIN
    DELETE FROM mind.desk_items
    WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND pinned = FALSE
      AND expires_at IS NOT NULL
      AND expires_at <= now();
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. RecMem Consolidation: Find recurring unpromoted turns & promote to Layer 2
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.find_recurring_turns(
    p_min_similarity  FLOAT DEFAULT 0.45,
    p_min_occurrences INT DEFAULT 2,
    p_namespace       TEXT DEFAULT 'default',
    p_limit           INT DEFAULT 20
) RETURNS JSONB LANGUAGE sql STABLE AS $$
    WITH unpromoted AS (
        SELECT
            sc.id,
            s.uri,
            sc.content,
            sc.embedding, sc.embedding_model,
            sc.metadata->>'session_id' AS session_id,
            sc.created_at
        FROM mind.source_chunks sc
        JOIN mind.sources s ON s.id = sc.source_id
        WHERE s.namespace = COALESCE(NULLIF(btrim(p_namespace), ''), 'default')
          AND s.source_kind = 'conversation' AND mind.source_eligible(s) AND mind.screen(sc.content) IS NULL
          AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
          AND s.deleted_at IS NULL
          AND mind.can_access_namespace(s.namespace)
          AND NOT (sc.metadata ? 'promoted_memory_id')
    ),
    pairs AS (
        SELECT
            a.id AS anchor_id,
            a.content AS anchor_content,
            b.id AS match_id,
            CASE
                WHEN a.embedding IS NOT NULL AND b.embedding IS NOT NULL
                 AND a.embedding_model IS NOT DISTINCT FROM b.embedding_model
                THEN 1.0 - (a.embedding <=> b.embedding)
                ELSE similarity(a.content, b.content)
            END AS sim
        FROM unpromoted a
        JOIN unpromoted b ON b.id <> a.id AND b.session_id<>a.session_id
    ),
    grouped AS (
        SELECT
            anchor_id,
            anchor_content,
            count(*) + 1 AS occurrences,
            round(avg(sim)::numeric, 4) AS avg_similarity,
            array_agg(match_id ORDER BY sim DESC) AS related_chunk_ids
        FROM pairs
        WHERE sim >= p_min_similarity
        GROUP BY anchor_id, anchor_content
        HAVING count(*) + 1 >= GREATEST(2, COALESCE(p_min_occurrences, 2))
        ORDER BY count(*) DESC, avg(sim) DESC
        LIMIT LEAST(100, GREATEST(1, COALESCE(p_limit, 20)))
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'anchor_chunk_id', anchor_id,
        'sample_content', anchor_content,
        'occurrences', occurrences,
        'avg_similarity', avg_similarity,
        'chunk_ids', array_prepend(anchor_id, related_chunk_ids)
    )), '[]'::jsonb)
    FROM grouped;
$$;

CREATE OR REPLACE FUNCTION mind.promote_chunks(
    p_chunk_ids       UUID[],
    p_summary_content TEXT,
    p_type            mind.memory_type DEFAULT 'semantic',
    p_title           TEXT DEFAULT NULL,
    p_confidence      FLOAT DEFAULT 0.70,
    p_namespace       TEXT DEFAULT 'default',
    p_embedding       vector DEFAULT NULL,
    p_actor           TEXT DEFAULT 'recmem'
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_locked_ids     UUID[];
    v_existing_mem   UUID;
    v_source_refs    JSONB;
    v_mem_res        JSONB;
    v_mem_id         UUID;
    v_rec            RECORD;
BEGIN
    IF p_chunk_ids IS NULL OR array_length(p_chunk_ids, 1) IS NULL THEN
        RAISE EXCEPTION 'p_chunk_ids cannot be empty';
    END IF;
    PERFORM mind.require_write_access(COALESCE(p_namespace, 'default'));

    IF EXISTS (SELECT FROM unnest(p_chunk_ids) cid WHERE NOT EXISTS (
        SELECT FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
        WHERE c.id=cid AND s.namespace=p_namespace AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
          AND mind.source_eligible(s) AND mind.screen(c.content) IS NULL)) THEN RAISE EXCEPTION 'untrusted or missing promotion input'; END IF;
    -- Lock target chunks in deterministic UUID order (deadlock-free) so
    -- concurrent agents/workers cannot double-promote the same chunks.
    PERFORM id
    FROM mind.source_chunks
    WHERE id = ANY(p_chunk_ids)
    ORDER BY id ASC
    FOR UPDATE;

    SELECT array_agg(id) INTO v_locked_ids
    FROM mind.source_chunks
    WHERE id = ANY(p_chunk_ids)
      AND NOT (metadata ? 'promoted_memory_id');

    IF v_locked_ids IS NULL OR array_length(v_locked_ids, 1) IS NULL THEN
        SELECT (metadata->>'promoted_memory_id')::uuid INTO v_existing_mem
        FROM mind.source_chunks
        WHERE id = ANY(p_chunk_ids)
          AND metadata ? 'promoted_memory_id'
        LIMIT 1;

        RETURN jsonb_build_object(
            'already_promoted', TRUE,
            'memory_id', v_existing_mem,
            'promoted_chunks', 0
        );
    END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'ref', s.uri || '#chunk=' || sc.chunk_index,
        'chunk_id', sc.id, 'source_id', s.id,
        'trust', mind._trust_weight(s.trust)
    )), '[]'::jsonb)
    INTO v_source_refs
    FROM mind.source_chunks sc
    JOIN mind.sources s ON s.id = sc.source_id
    WHERE sc.id = ANY(v_locked_ids);

    v_mem_res := mind.remember(
        p_content     := p_summary_content,
        p_type        := p_type,
        p_title       := p_title,
        p_confidence  := p_confidence,
        p_trust       := 'agent_inferred',
        p_source_refs := v_source_refs,
        p_namespace   := p_namespace,
        p_embedding   := p_embedding,
        p_metadata    := jsonb_build_object('promoted_from_chunks', v_locked_ids,'review_only',p_actor='quiximind-mcp','project_id',
            (SELECT DISTINCT s.metadata->>'project_id' FROM mind.sources s JOIN mind.source_chunks c ON c.source_id=s.id
              WHERE c.id=ANY(v_locked_ids))),
        p_actor       := p_actor
    );
    v_mem_id := (v_mem_res->>'memory_id')::uuid;

    -- Record provenance in mind.memory_sources and mark chunks as promoted
    FOR v_rec IN
        SELECT sc.id AS chunk_id, sc.source_id
        FROM mind.source_chunks sc
        WHERE sc.id = ANY(v_locked_ids)
    LOOP
        INSERT INTO mind.memory_sources (memory_id, source_id, chunk_id, role)
        VALUES (v_mem_id, v_rec.source_id, v_rec.chunk_id, 'origin')
        ON CONFLICT (tenant_id, memory_id, source_id, role) DO NOTHING;

        UPDATE mind.source_chunks
        SET metadata = metadata || jsonb_build_object('promoted_memory_id', v_mem_id)
        WHERE id = v_rec.chunk_id;
    END LOOP;

    RETURN v_mem_res || jsonb_build_object(
        'already_promoted', FALSE,
        'promoted_chunks', array_length(v_locked_ids, 1)
    );
END;
$$;
