-- ============================================================================
-- QuixiMind — 03: Write Contract Functions
-- ============================================================================
-- Every cognitive mutation is atomic, audited, and language-agnostic.
-- ============================================================================

-- Helper: read float config for current tenant with fallback
CREATE OR REPLACE FUNCTION mind._cfg_float(p_key TEXT, p_default FLOAT)
RETURNS FLOAT LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        (SELECT (value #>> '{}')::float FROM mind.config WHERE tenant_id = mind.current_tenant() AND key = p_key),
        p_default
    );
$$;

-- Set a per-tenant config override
CREATE OR REPLACE FUNCTION mind.set_config(p_key TEXT, p_value JSONB, p_description TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_tenant TEXT := mind.current_tenant();
BEGIN
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'mind.tenant_id must be set before writing config';
    END IF;
    INSERT INTO mind.config (tenant_id, key, value, description)
    VALUES (v_tenant, p_key, p_value, p_description)
    ON CONFLICT (tenant_id, key) DO UPDATE SET
        value       = EXCLUDED.value,
        description = COALESCE(EXCLUDED.description, mind.config.description),
        updated_at  = now();
    RETURN jsonb_build_object('tenant_id', v_tenant, 'key', p_key, 'value', p_value);
END;
$$;

-- Register or update an owner (agent, user, role, team, service) in mind.owners
CREATE OR REPLACE FUNCTION mind.upsert_owner(
    p_id          TEXT,
    p_name        TEXT DEFAULT '',
    p_kind        TEXT DEFAULT 'agent',
    p_description TEXT DEFAULT '',
    p_metadata    JSONB DEFAULT '{}'::jsonb,
    p_active      BOOLEAN DEFAULT TRUE
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_tenant TEXT := mind.current_tenant();
    v_id     TEXT := btrim(COALESCE(p_id, ''));
BEGIN
    IF v_tenant IS NULL THEN
        RAISE EXCEPTION 'mind.tenant_id must be set before registering owners';
    END IF;
    IF v_id = '' THEN
        RAISE EXCEPTION 'owner id cannot be empty';
    END IF;

    INSERT INTO mind.owners (tenant_id, id, kind, name, description, active, metadata)
    VALUES (
        v_tenant, v_id, COALESCE(NULLIF(btrim(p_kind), ''), 'agent'),
        COALESCE(p_name, ''), COALESCE(p_description, ''),
        COALESCE(p_active, TRUE), COALESCE(p_metadata, '{}'::jsonb)
    )
    ON CONFLICT (tenant_id, id) DO UPDATE SET
        kind        = EXCLUDED.kind,
        name        = CASE WHEN EXCLUDED.name <> '' THEN EXCLUDED.name ELSE mind.owners.name END,
        description = CASE WHEN EXCLUDED.description <> '' THEN EXCLUDED.description ELSE mind.owners.description END,
        active      = EXCLUDED.active,
        metadata    = mind.owners.metadata || EXCLUDED.metadata,
        updated_at  = now();

    RETURN jsonb_build_object(
        'tenant_id', v_tenant,
        'id', v_id,
        'kind', COALESCE(NULLIF(btrim(p_kind), ''), 'agent'),
        'name', COALESCE(p_name, ''),
        'description', COALESCE(p_description, ''),
        'active', COALESCE(p_active, TRUE)
    );
END;
$$;

-- Helper: canonical dedupe key for an evidence source object
CREATE OR REPLACE FUNCTION mind._source_dedupe_key(p_source JSONB)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(
        NULLIF(btrim(p_source->>'ref'), ''),
        NULLIF(btrim(p_source->>'content_hash'), ''),
        NULLIF(btrim(p_source->>'label'), ''),
        mind._sha256_hex(COALESCE(p_source::text, '{}'))
    );
$$;

-- Helper: trust weight multiplier for calibrated belief revision & recall
CREATE OR REPLACE FUNCTION mind._trust_weight(p_trust mind.trust_tier)
RETURNS FLOAT LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_trust
        WHEN 'user_direct'    THEN 1.00
        WHEN 'verified_doc'   THEN 0.90
        WHEN 'agent_inferred' THEN 0.65
        WHEN 'external_raw'   THEN 0.35
        WHEN 'quarantined'    THEN 0.20
    END;
$$;

-- Helper: append a hash-chained event to mind.belief_events
CREATE OR REPLACE FUNCTION mind._record_belief_event(
    p_memory_id UUID,
    p_namespace TEXT,
    p_event_type TEXT,
    p_applied BOOLEAN,
    p_reason TEXT,
    p_prior_conf FLOAT,
    p_post_conf FLOAT,
    p_evidence JSONB,
    p_actor TEXT
) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE
    v_prior_hash TEXT;
    v_state_hash TEXT;
    v_event_id   BIGINT;
BEGIN
    SELECT state_hash INTO v_prior_hash
    FROM mind.belief_events
    WHERE memory_id = p_memory_id
    ORDER BY id DESC
    LIMIT 1;

    v_state_hash := mind._sha256_hex(
        COALESCE(v_prior_hash, 'GENESIS') || '|' ||
        p_memory_id::text || '|' ||
        p_event_type || '|' ||
        COALESCE(p_post_conf::text, 'null') || '|' ||
        COALESCE(p_evidence::text, '{}')
    );

    INSERT INTO mind.belief_events (
        memory_id, namespace, event_type, applied, reason,
        prior_confidence, posterior_confidence, evidence,
        actor, prior_hash, state_hash
    ) VALUES (
        p_memory_id, COALESCE(p_namespace, 'default'), p_event_type, p_applied,
        COALESCE(p_reason, ''), p_prior_conf, p_post_conf, COALESCE(p_evidence, '{}'::jsonb),
        COALESCE(NULLIF(btrim(p_actor), ''), 'system'), v_prior_hash, v_state_hash
    ) RETURNING id INTO v_event_id;

    RETURN v_event_id;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. mind.ingest_source — store verbatim document + auto-chunks + idempotent skip
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.ingest_source(
    p_uri       TEXT,
    p_content   TEXT,
    p_title     TEXT DEFAULT '',
    p_trust     mind.trust_tier DEFAULT 'verified_doc',
    p_namespace TEXT DEFAULT 'default',
    p_aliases   TEXT[] DEFAULT '{}',
    p_metadata  JSONB DEFAULT '{}'::jsonb,
    p_force     BOOLEAN DEFAULT FALSE
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_ns           TEXT := COALESCE(NULLIF(btrim(p_namespace), ''), 'default');
    v_source_id    UUID;
    v_existing_id  UUID;
    v_existing_h   TEXT;
    v_content_hash TEXT;
    v_chunk_text   TEXT;
    v_chunk_id     UUID;
    v_idx          INT := 0;
    v_chunks_count INT := 0;
BEGIN
    PERFORM mind.require_write_access(v_ns);
    v_content_hash := mind._sha256_hex(p_content);

    -- O(1) idempotent skip when content is unchanged (avoids re-embedding churn)
    SELECT id, content_hash INTO v_existing_id, v_existing_h
    FROM mind.sources
    WHERE tenant_id = mind.current_tenant()
      AND owner_id IS NOT DISTINCT FROM mind.current_owner()
      AND namespace = v_ns
      AND uri = p_uri
      AND deleted_at IS NULL;

    IF FOUND AND v_existing_h = v_content_hash AND NOT COALESCE(p_force, FALSE) THEN
        RETURN jsonb_build_object(
            'source_id', v_existing_id,
            'uri', p_uri,
            'owner_id', mind.current_owner(),
            'content_hash', v_content_hash,
            'unchanged', TRUE,
            'chunks_created', 0
        );
    END IF;

    INSERT INTO mind.sources (namespace, uri, title, content, content_hash, trust, aliases, metadata)
    VALUES (v_ns, p_uri, COALESCE(p_title, ''), p_content, v_content_hash, p_trust, COALESCE(p_aliases, '{}'), COALESCE(p_metadata, '{}'::jsonb))
    ON CONFLICT (tenant_id, owner_id, namespace, uri) DO UPDATE SET
        title        = EXCLUDED.title,
        content      = EXCLUDED.content,
        content_hash = EXCLUDED.content_hash,
        trust        = EXCLUDED.trust,
        aliases      = EXCLUDED.aliases,
        metadata     = (mind.sources.metadata - 'ingest_root' - 'ingest_prefix' - 'parser_version') || EXCLUDED.metadata,
        deleted_at   = NULL,
        updated_at   = now()
    RETURNING id INTO v_source_id;

    -- Clean up orphaned embedding_queue rows for old chunks before replacing them
    -- Fresh sources have no old jobs. Avoid scanning the queue during bulk loads.
    IF EXISTS (SELECT FROM mind.source_chunks WHERE source_id = v_source_id) THEN
        DELETE FROM mind.embedding_queue
        WHERE tenant_id = mind.current_tenant() AND target_kind = 'source_chunk'
          AND target_id = ANY(ARRAY(SELECT id FROM mind.source_chunks WHERE source_id = v_source_id));
        DELETE FROM mind.source_chunks WHERE source_id = v_source_id;
    END IF;

    FOR v_chunk_text IN
        SELECT btrim(part)
        FROM regexp_split_to_table(p_content, E'\n\\s*\n') AS part
        WHERE btrim(part) <> ''
    LOOP
        INSERT INTO mind.source_chunks (source_id, chunk_index, content, content_hash)
        VALUES (
            v_source_id, v_idx, v_chunk_text,
            mind._sha256_hex(v_chunk_text)
        ) RETURNING id INTO v_chunk_id;

        INSERT INTO mind.embedding_queue (target_kind, target_id, content, title)
        VALUES ('source_chunk', v_chunk_id, v_chunk_text, p_title)
        ON CONFLICT (tenant_id, target_kind, target_id) DO UPDATE SET
            content = EXCLUDED.content, title = EXCLUDED.title, status = 'pending', attempts = 0, last_error = NULL;

        v_idx := v_idx + 1;
        v_chunks_count := v_chunks_count + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'source_id', v_source_id,
        'uri', p_uri,
        'content_hash', v_content_hash,
        'unchanged', FALSE,
        'chunks_created', v_chunks_count
    );
END;
$$;

-- PGlite can trap in pgvector's text input routine inside a PL/pgSQL loop.
-- Use the array conversion for both JSON arrays and stringified vectors.
CREATE OR REPLACE FUNCTION mind._parse_embedding(p_value TEXT)
RETURNS vector LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
    SELECT translate(NULLIF(btrim(p_value), ''), '[]', '{}')::real[]::vector;
$$;

-- ----------------------------------------------------------------------------
-- 1b. mind.ingest_source_chunks — ingest with client-supplied chunks & line spans
-- ----------------------------------------------------------------------------
-- Supply passages in document order. Optional 1-based heading_lines distinguish repeated headings.
-- p_chunks: [{"content": "...", "heading_path": ["Guide", "Setup"], "heading_lines": [1, 4],
--             "line_start": 4, "line_end": 24, "metadata": {}, "embedding": "[...]"}]
CREATE OR REPLACE FUNCTION mind.ingest_source_chunks(
    p_uri            TEXT,
    p_content        TEXT,
    p_chunks         JSONB,
    p_title          TEXT DEFAULT '',
    p_trust          mind.trust_tier DEFAULT 'verified_doc',
    p_namespace      TEXT DEFAULT 'default',
    p_aliases        TEXT[] DEFAULT '{}',
    p_metadata       JSONB DEFAULT '{}'::jsonb,
    p_force          BOOLEAN DEFAULT FALSE,
    p_source_kind    TEXT DEFAULT 'markdown',
    p_mime_type      TEXT DEFAULT NULL,
    p_media_metadata JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_ns           TEXT := COALESCE(NULLIF(btrim(p_namespace), ''), 'default');
    v_kind         TEXT := COALESCE(NULLIF(btrim(p_source_kind), ''), 'markdown');
    v_source_id    UUID;
    v_existing_id  UUID;
    v_existing_h   TEXT;
    v_content_hash TEXT;
    v_item         JSONB;
    v_chunk_text   TEXT;
    v_chunk_id     UUID;
    v_vec          vector;
    v_embed_stat   TEXT;
    v_idx          INT := 0;
    v_chunks_count INT := 0;
    v_backfilled   INT := 0;
    v_path TEXT[];
    v_lines INT[];
    v_previous_path TEXT[] := '{}';
    v_previous_lines INT[] := '{}';
    v_parents UUID[] := '{}';
    v_depth INT;
    v_common INT;
    v_section_idx INT := 0;
BEGIN
    IF p_chunks IS NULL OR jsonb_typeof(p_chunks) <> 'array' THEN
        RAISE EXCEPTION 'p_chunks must be a JSONB array';
    END IF;
    PERFORM mind.require_write_access(v_ns);

    v_content_hash := mind._sha256_hex(p_content);

    SELECT id, content_hash INTO v_existing_id, v_existing_h
    FROM mind.sources
    WHERE tenant_id = mind.current_tenant()
      AND owner_id IS NOT DISTINCT FROM mind.current_owner()
      AND namespace = v_ns
      AND uri = p_uri
      AND deleted_at IS NULL;

    IF FOUND AND v_existing_h = v_content_hash AND NOT COALESCE(p_force, FALSE) THEN
        -- A later inline --embed pass may supply missing vectors for the
        -- same content. Keep chunk IDs and skip jobs already held by a worker.
        IF jsonb_path_exists(p_chunks, '$[*].embedding') THEN
            WITH incoming AS (
                SELECT item, row_number() OVER (ORDER BY ord) - 1 AS idx
                FROM jsonb_array_elements(p_chunks) WITH ORDINALITY AS x(item, ord)
                WHERE btrim(COALESCE(item->>'content', '')) <> ''
            ), pending AS (
                SELECT q.id AS job, c.id, i.item
                FROM incoming i
                JOIN mind.source_chunks c ON c.source_id = v_existing_id
                    AND c.chunk_index = i.idx AND c.content = btrim(i.item->>'content')
                JOIN mind.embedding_queue q ON q.tenant_id = c.tenant_id
                    AND q.target_kind = 'source_chunk' AND q.target_id = c.id
                WHERE c.embedding IS NULL AND q.status IN ('pending', 'failed')
                    AND NULLIF(btrim(i.item->>'embedding'), '') IS NOT NULL
                FOR UPDATE OF q SKIP LOCKED
            ), targets AS (
                SELECT * FROM pending
                UNION ALL
                -- Image metadata has no text job. A model change also needs a
                -- fresh vector even if the source content hash hasn't changed.
                SELECT NULL, c.id, i.item
                FROM incoming i
                JOIN mind.source_chunks c ON c.source_id = v_existing_id
                    AND c.chunk_index = i.idx AND c.content = btrim(i.item->>'content')
                WHERE NULLIF(btrim(i.item->>'embedding'), '') IS NOT NULL
                  AND NULLIF(i.item->>'embedding_model', '') IS NOT NULL
                  AND ((c.modality = 'image' AND c.embedding IS NULL)
                    OR (c.embedding IS NOT NULL AND c.embedding_model IS DISTINCT FROM i.item->>'embedding_model'))
            ), filled AS (
                UPDATE mind.source_chunks c
                SET embedding = mind._parse_embedding(p.item->>'embedding'),
                    embedding_model = COALESCE(p.item->>'embedding_model', 'external'),
                    embedding_status = 'embedded', embedded_at = now()
                FROM targets p WHERE c.id = p.id
                RETURNING p.job
            ), completed AS (
                UPDATE mind.embedding_queue q SET status = 'completed', last_error = NULL
                FROM filled f WHERE q.id = f.job
            )
            SELECT count(*) INTO v_backfilled FROM filled;
        END IF;
        RETURN jsonb_build_object(
            'source_id', v_existing_id,
            'uri', p_uri,
            'owner_id', mind.current_owner(),
            'source_kind', v_kind,
            'content_hash', v_content_hash,
            'unchanged', TRUE,
            'embeddings_backfilled', v_backfilled,
            'chunks_created', 0
        );
    END IF;

    INSERT INTO mind.sources (namespace, uri, source_kind, mime_type, title, content, content_hash, trust, aliases, media_metadata, metadata)
    VALUES (v_ns, p_uri, v_kind, p_mime_type, COALESCE(p_title, ''), p_content, v_content_hash, p_trust, COALESCE(p_aliases, '{}'), COALESCE(p_media_metadata, '{}'::jsonb), COALESCE(p_metadata, '{}'::jsonb))
    ON CONFLICT (tenant_id, owner_id, namespace, uri) DO UPDATE SET
        source_kind    = EXCLUDED.source_kind,
        mime_type      = EXCLUDED.mime_type,
        title          = EXCLUDED.title,
        content        = EXCLUDED.content,
        content_hash   = EXCLUDED.content_hash,
        trust          = EXCLUDED.trust,
        aliases        = EXCLUDED.aliases,
        media_metadata = mind.sources.media_metadata || EXCLUDED.media_metadata,
        metadata       = (mind.sources.metadata - 'ingest_root' - 'ingest_prefix' - 'parser_version') || EXCLUDED.metadata,
        deleted_at     = NULL,
        updated_at     = now()
    WHERE EXCLUDED.metadata->>'ingest_root' IS NULL
       OR mind.sources.metadata->>'ingest_root' IS NULL
       OR mind.sources.metadata->>'ingest_root' = EXCLUDED.metadata->>'ingest_root'
    RETURNING id INTO v_source_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Source % belongs to another import root. Retry the import.', p_uri;
    END IF;

    -- Fresh sources have no old jobs. Avoid scanning the queue during bulk loads.
    IF EXISTS (SELECT FROM mind.source_chunks WHERE source_id = v_source_id) THEN
        DELETE FROM mind.embedding_queue
        WHERE tenant_id = mind.current_tenant() AND target_kind = 'source_chunk'
          AND target_id = ANY(ARRAY(SELECT id FROM mind.source_chunks WHERE source_id = v_source_id));
        DELETE FROM mind.source_chunks WHERE source_id = v_source_id;
    END IF;

    FOR v_item IN SELECT jsonb_array_elements(p_chunks) LOOP
        v_chunk_text := btrim(COALESCE(v_item->>'content', ''));
        IF v_chunk_text = '' THEN
            CONTINUE;
        END IF;

        v_path := ARRAY(SELECT jsonb_array_elements_text(v_item->'heading_path'));
        v_lines := ARRAY(SELECT jsonb_array_elements_text(v_item->'heading_lines')::int);
        v_depth := cardinality(v_path);
        IF v_depth > 64 OR cardinality(v_lines) NOT IN (0, v_depth) THEN
            RAISE EXCEPTION 'Invalid chunk heading path or heading lines';
        END IF;
        -- Nonnegative indices are reserved for passages.
        -- Store each section once at a negative index and reuse its ID while
        -- the ordered input stays in that section.
        v_common := 0;
        WHILE v_common < LEAST(v_depth, cardinality(v_previous_path))
          AND v_path[v_common + 1] = v_previous_path[v_common + 1]
          AND v_lines[v_common + 1] IS NOT DISTINCT FROM v_previous_lines[v_common + 1]
        LOOP
            v_common := v_common + 1;
        END LOOP;
        FOR i IN v_common + 1 .. v_depth LOOP
            v_section_idx := v_section_idx - 1;
            INSERT INTO mind.source_chunks (
                source_id, chunk_index, parent_chunk_id, depth, heading_path,
                content, content_hash, line_start, line_end, embedding_status
            ) VALUES (
                v_source_id, v_section_idx, v_parents[i-1], i-1, v_path[1:i],
                v_path[i], mind._sha256_hex(v_path[i]), v_lines[i], v_lines[i], 'skipped'
            ) RETURNING id INTO v_chunk_id;
            v_parents[i] := v_chunk_id;
        END LOOP;
        v_previous_path := v_path;
        v_previous_lines := v_lines;

        v_vec := mind._parse_embedding(v_item->>'embedding');
        v_embed_stat := CASE WHEN v_vec IS NOT NULL THEN 'embedded'
                             WHEN btrim(v_item->>'modality') = 'image' THEN 'skipped'
                             ELSE 'pending' END;

        INSERT INTO mind.source_chunks (
            source_id, chunk_index, content, content_hash,
            parent_chunk_id, depth, heading_path,
            line_start, line_end, language, symbol_name, symbol_kind, modality,
            embedding, embedding_model, embedding_status, embedded_at, metadata
        ) VALUES (
            v_source_id, v_idx, v_chunk_text,
            mind._sha256_hex(v_chunk_text),
            v_parents[v_depth], v_depth, v_path,
            (v_item->>'line_start')::int,
            (v_item->>'line_end')::int,
            NULLIF(btrim(COALESCE(v_item->>'language', '')), ''),
            NULLIF(btrim(COALESCE(v_item->>'symbol_name', '')), ''),
            NULLIF(btrim(COALESCE(v_item->>'symbol_kind', '')), ''),
            COALESCE(NULLIF(btrim(v_item->>'modality'), ''), 'text'),
            v_vec,
            CASE WHEN v_vec IS NOT NULL THEN COALESCE(v_item->>'embedding_model', 'external') ELSE NULL END,
            v_embed_stat,
            CASE WHEN v_vec IS NOT NULL THEN now() ELSE NULL END,
            COALESCE(v_item->'metadata', '{}'::jsonb)
        ) RETURNING id INTO v_chunk_id;

        IF v_vec IS NULL AND COALESCE(NULLIF(btrim(v_item->>'modality'), ''), 'text') = 'text' THEN
            INSERT INTO mind.embedding_queue (target_kind, target_id, content, title)
            VALUES ('source_chunk', v_chunk_id, v_chunk_text,
                concat_ws(' > ', NULLIF(p_title, ''), NULLIF(array_to_string(
                    CASE WHEN v_path[1] = p_title THEN v_path[2:] ELSE v_path END, ' > '), '')))
            ON CONFLICT (tenant_id, target_kind, target_id) DO UPDATE SET
                content = EXCLUDED.content, title = EXCLUDED.title, status = 'pending', attempts = 0, last_error = NULL;
        END IF;

        v_idx := v_idx + 1;
        v_chunks_count := v_chunks_count + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'source_id', v_source_id,
        'uri', p_uri,
        'source_kind', v_kind,
        'content_hash', v_content_hash,
        'unchanged', FALSE,
        'chunks_created', v_chunks_count
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. mind.remember — store a typed cognitive memory with provenance & audit
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.remember(
    p_content     TEXT,
    p_type        mind.memory_type DEFAULT 'semantic',
    p_title       TEXT DEFAULT NULL,
    p_confidence  FLOAT DEFAULT 0.60,
    p_importance  FLOAT DEFAULT 0.50,
    p_trust       mind.trust_tier DEFAULT 'user_direct',
    p_source_refs JSONB DEFAULT '[]'::jsonb,
    p_aliases     TEXT[] DEFAULT '{}',
    p_namespace   TEXT DEFAULT 'default',
    p_valid_from  TIMESTAMPTZ DEFAULT now(),
    p_embedding   vector DEFAULT NULL,
    p_metadata    JSONB DEFAULT '{}'::jsonb,
    p_actor       TEXT DEFAULT 'user'
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_id         UUID;
    v_conf       FLOAT := LEAST(1.0, GREATEST(0.0, COALESCE(p_confidence, 0.60)));
    v_imp        FLOAT := LEAST(1.0, GREATEST(0.0, COALESCE(p_importance, 0.50)));
    v_embed_stat TEXT  := CASE WHEN p_embedding IS NOT NULL THEN 'embedded' ELSE 'pending' END;
    v_event_id   BIGINT;
BEGIN
    IF btrim(COALESCE(p_content, '')) = '' THEN
        RAISE EXCEPTION 'memory content cannot be empty';
    END IF;
    PERFORM mind.require_write_access(COALESCE(p_namespace, 'default'));

    IF mind.screen(concat_ws(' ',p_title,p_content,p_source_refs::text)) IS NOT NULL THEN
        p_trust := 'quarantined';
        p_metadata := coalesce(p_metadata,'{}') || jsonb_build_object('screen_reason',mind.screen(concat_ws(' ',p_title,p_content,p_source_refs::text)));
        p_embedding := NULL;
        v_embed_stat := 'skipped';
    END IF;
    INSERT INTO mind.memories (
        namespace, type, title, content, aliases,
        embedding, embedding_model, embedding_status, embedded_at,
        confidence, importance, trust, source_refs,
        valid_from, metadata
    ) VALUES (
        COALESCE(p_namespace, 'default'), p_type, p_title, p_content, COALESCE(p_aliases, '{}'),
        p_embedding, CASE WHEN p_embedding IS NOT NULL THEN NULLIF(current_setting('mind.embedding_model', true), '') END,
        v_embed_stat, CASE WHEN p_embedding IS NOT NULL THEN now() ELSE NULL END,
        v_conf, v_imp, p_trust, COALESCE(p_source_refs, '[]'::jsonb),
        COALESCE(p_valid_from, now()), COALESCE(p_metadata, '{}'::jsonb)
    ) RETURNING id INTO v_id;

    -- Enqueue for async embedding if caller did not supply a vector
    IF p_embedding IS NULL AND p_trust<>'quarantined' THEN
        INSERT INTO mind.embedding_queue (target_kind, target_id, content, title)
        VALUES ('memory', v_id, p_content, p_title)
        ON CONFLICT (tenant_id, target_kind, target_id) DO NOTHING;
    END IF;

    -- Initialize neighborhood slot as stale
    INSERT INTO mind.memory_neighborhoods (memory_id, is_stale)
    VALUES (v_id, TRUE)
    ON CONFLICT (tenant_id, memory_id) DO NOTHING;

    -- Record genesis belief event
    v_event_id := mind._record_belief_event(
        v_id, p_namespace, 'created', TRUE, 'initial_memory',
        NULL, v_conf, jsonb_build_object('sources', COALESCE(p_source_refs, '[]'::jsonb)),
        p_actor
    );

    RETURN jsonb_build_object(
        'memory_id', v_id,
        'owner_id', mind.current_owner(),
        'shared', mind.current_owner() IS NULL,
        'type', p_type,
        'confidence', v_conf,
        'trust', p_trust,
        'embedding_status', v_embed_stat,
        'belief_event_id', v_event_id
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. mind.add_evidence — calibrated residual_v1 belief revision + audit ledger
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.add_evidence(
    p_memory_id         UUID,
    p_stance            TEXT,           -- 'supports' | 'contradicts'
    p_source            JSONB,          -- e.g. {"ref": "doc:123", "trust": 0.9, "note": "..."}
    p_related_memory_id UUID DEFAULT NULL,
    p_actor             TEXT DEFAULT 'system'
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_mem            mind.memories%ROWTYPE;
    v_key            TEXT;
    v_independent    BOOLEAN;
    v_prior          FLOAT;
    v_posterior      FLOAT;
    v_evidence_trust FLOAT;
    v_support_rate   FLOAT := mind._cfg_float('belief.support_rate', 0.35);
    v_contra_rate    FLOAT := mind._cfg_float('belief.contradict_rate', 0.35);
    v_floor          FLOAT := mind._cfg_float('belief.confidence_floor', 0.05);
    v_ceiling        FLOAT := mind._cfg_float('belief.confidence_ceiling', 0.99);
    v_applied        BOOLEAN := FALSE;
    v_reason         TEXT;
    v_event_type     TEXT;
    v_event_id       BIGINT;
    v_updated_rows   INT := 0;
BEGIN
    IF p_stance NOT IN ('supports', 'contradicts') THEN
        RAISE EXCEPTION 'invalid stance: % (expected supports or contradicts)', p_stance;
    END IF;
    PERFORM mind.require_write_access();

    SELECT * INTO v_mem FROM mind.memories WHERE id = p_memory_id AND tenant_id=mind.current_tenant()
      AND (mind.current_owner() IS NULL OR owner_id IS NULL OR owner_id=mind.current_owner()) FOR UPDATE;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('memory_id', p_memory_id, 'applied', FALSE, 'reason', 'not_found');
    END IF;
    PERFORM mind.require_write_access(v_mem.namespace);

    -- Guard against owner_read seeing a shared memory that owner_update blocks
    IF mind.current_owner() IS NOT NULL AND v_mem.owner_id IS DISTINCT FROM mind.current_owner() THEN
        RETURN jsonb_build_object('memory_id', p_memory_id, 'applied', FALSE, 'reason', 'not_writable_by_owner');
    END IF;

    v_prior := v_mem.confidence;
    v_posterior := v_prior;
    v_key := mind._source_dedupe_key(p_source);
    v_evidence_trust := LEAST(1.0, GREATEST(0.0, COALESCE((p_source->>'trust')::float, 0.75)));
    v_event_type := CASE WHEN p_stance = 'supports' THEN 'evidence_supports' ELSE 'evidence_contradicts' END;

    -- Independence check: an already-known source never double-counts
    v_independent := NOT EXISTS (
        SELECT 1
        FROM jsonb_array_elements(v_mem.source_refs || v_mem.contradicting_refs) AS existing(src)
        WHERE mind._source_dedupe_key(existing.src) = v_key
    );

    IF NOT v_independent THEN
        v_reason := 'duplicate_non_independent_source';
    ELSE
        IF p_stance = 'supports' THEN
            v_posterior := LEAST(v_ceiling, v_prior + (1.0 - v_prior) * v_support_rate * v_evidence_trust);
            UPDATE mind.memories SET
                confidence  = v_posterior,
                source_refs = source_refs || jsonb_build_array(p_source),
                updated_at  = now()
            WHERE id = p_memory_id;
            GET DIAGNOSTICS v_updated_rows = ROW_COUNT;
        ELSE
            v_posterior := GREATEST(v_floor, v_prior - v_prior * v_contra_rate * v_evidence_trust);
            UPDATE mind.memories SET
                confidence         = v_posterior,
                contradicting_refs = contradicting_refs || jsonb_build_array(p_source),
                updated_at         = now()
            WHERE id = p_memory_id;
            GET DIAGNOSTICS v_updated_rows = ROW_COUNT;
        END IF;

        IF v_updated_rows = 0 THEN
            RETURN jsonb_build_object('memory_id', p_memory_id, 'applied', FALSE, 'reason', 'not_writable_by_owner');
        END IF;

        v_applied := TRUE;
        v_reason := 'residual_v1_independent_source';

        IF p_related_memory_id IS NOT NULL AND p_related_memory_id <> p_memory_id THEN
            PERFORM mind.link(
                'memory', p_related_memory_id::text,
                CASE WHEN p_stance = 'supports' THEN 'SUPPORTS' ELSE 'CONTRADICTS' END,
                'memory', p_memory_id::text,
                v_evidence_trust, p_source, v_mem.namespace
            );
        END IF;
    END IF;

    v_event_id := mind._record_belief_event(
        p_memory_id, v_mem.namespace, v_event_type, v_applied, v_reason,
        v_prior, v_posterior, p_source, p_actor
    );

    RETURN jsonb_build_object(
        'memory_id', p_memory_id,
        'stance', p_stance,
        'applied', v_applied,
        'reason', v_reason,
        'prior_confidence', round(v_prior::numeric, 4),
        'posterior_confidence', round(v_posterior::numeric, 4),
        'belief_event_id', v_event_id
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. mind.link — upsert a typed relational graph edge
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.link(
    p_src_type   TEXT,
    p_src_id     TEXT,
    p_rel_type   TEXT,
    p_dst_type   TEXT,
    p_dst_id     TEXT,
    p_weight     FLOAT DEFAULT 1.0,
    p_properties JSONB DEFAULT '{}'::jsonb,
    p_namespace  TEXT DEFAULT 'default'
) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE
    v_edge_id UUID;
BEGIN
    PERFORM mind.require_write_access(COALESCE(p_namespace, 'default'));
    INSERT INTO mind.edges (namespace, src_type, src_id, rel_type, dst_type, dst_id, weight, properties)
    VALUES (
        COALESCE(p_namespace, 'default'),
        p_src_type, p_src_id, upper(p_rel_type), p_dst_type, p_dst_id,
        GREATEST(0.0, COALESCE(p_weight, 1.0)), COALESCE(p_properties, '{}'::jsonb)
    )
    ON CONFLICT (tenant_id, owner_id, namespace, src_type, src_id, rel_type, dst_type, dst_id) DO UPDATE SET
        weight     = EXCLUDED.weight,
        properties = (CASE WHEN mind.edges.properties->>'origin' = 'file_import'
                           THEN mind.edges.properties - 'origin'
                           ELSE mind.edges.properties END) || EXCLUDED.properties,
        updated_at = now()
    RETURNING id INTO v_edge_id;

    -- Mark memory endpoints stale for neighborhood recompute
    IF p_src_type = 'memory' THEN
        UPDATE mind.memory_neighborhoods SET is_stale = TRUE WHERE memory_id = p_src_id::uuid;
    END IF;
    IF p_dst_type = 'memory' THEN
        UPDATE mind.memory_neighborhoods SET is_stale = TRUE WHERE memory_id = p_dst_id::uuid;
    END IF;

    RETURN v_edge_id;
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. mind.supersede — replace an outdated memory with full lineage
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.supersede(
    p_old_id  UUID,
    p_new_id  UUID,
    p_reason  TEXT,
    p_actor   TEXT DEFAULT 'user'
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_old mind.memories%ROWTYPE;
    v_sup_id UUID;
BEGIN
    PERFORM mind.require_write_access();
    SELECT * INTO v_old FROM mind.memories WHERE id = p_old_id AND tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'memory % not found', p_old_id;
    END IF;

    UPDATE mind.memories SET
        status        = 'superseded',
        valid_until   = now(),
        superseded_by = p_new_id,
        updated_at    = now()
    WHERE id = p_old_id;

    INSERT INTO mind.memory_supersessions (superseded_memory_id, replacement_memory_id, reason, actor)
    VALUES (p_old_id, p_new_id, p_reason, p_actor)
    RETURNING id INTO v_sup_id;

    PERFORM mind.require_write_access(v_old.namespace);
    IF p_new_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT FROM mind.memories WHERE id=p_new_id AND namespace=v_old.namespace
            AND tenant_id=v_old.tenant_id AND owner_id IS NOT DISTINCT FROM v_old.owner_id)
            THEN RAISE EXCEPTION 'invalid replacement'; END IF;
        INSERT INTO mind.origins VALUES(v_old.tenant_id,v_old.owner_id,v_old.namespace,p_new_id,'memory_id',p_old_id::text,NULL)
        ON CONFLICT DO NOTHING;
        PERFORM mind.link(
            'memory', p_new_id::text, 'SUPERSEDES', 'memory', p_old_id::text,
            1.0, jsonb_build_object('reason', p_reason), v_old.namespace
        );
    END IF;

    PERFORM mind._record_belief_event(
        p_old_id, v_old.namespace, 'superseded', TRUE, p_reason,
        v_old.confidence, v_old.confidence,
        jsonb_build_object('replacement_memory_id', p_new_id), p_actor
    );

    RETURN jsonb_build_object(
        'supersession_id', v_sup_id,
        'superseded_memory_id', p_old_id,
        'replacement_memory_id', p_new_id,
        'reason', p_reason
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. mind.compress_memories — deliberate forgetting with fidelity receipt
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.compress_memories(
    p_memory_ids      UUID[],
    p_summary_content TEXT,
    p_fidelity        FLOAT DEFAULT 0.75,
    p_namespace       TEXT DEFAULT 'default',
    p_actor           TEXT DEFAULT 'consolidation',
    p_notes           TEXT DEFAULT ''
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_summary_res JSONB;
    v_summary_id  UUID;
    v_receipt_id  UUID;
    v_mid         UUID;
BEGIN
    PERFORM mind.require_write_access(p_namespace);
    IF coalesce(cardinality(p_memory_ids),0)=0 OR EXISTS (SELECT FROM unnest(p_memory_ids) mid WHERE NOT EXISTS (
        SELECT FROM mind.memories WHERE id=mid AND namespace=p_namespace AND tenant_id=mind.current_tenant()
            AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND deleted_at IS NULL))
        THEN RAISE EXCEPTION 'invalid compression input'; END IF;
    v_summary_res := mind.remember(
        p_source_refs := (SELECT jsonb_agg(jsonb_build_object('memory_id',mid)) FROM unnest(p_memory_ids) mid),
        p_content   := p_summary_content,
        p_type      := 'episodic',
        p_trust     := 'agent_inferred',
        p_namespace := p_namespace,
        p_metadata  := jsonb_build_object('compressed_count', array_length(p_memory_ids, 1), 'review_only',p_actor='quiximind-mcp', 'project_id',
            (SELECT DISTINCT metadata->>'project_id' FROM mind.memories WHERE id=ANY(p_memory_ids))),
        p_actor     := p_actor
    );
    v_summary_id := (v_summary_res->>'memory_id')::uuid;

    UPDATE mind.memories
    SET fidelity = LEAST(1.0, GREATEST(0.0, p_fidelity))
    WHERE id = v_summary_id;

    -- Archive originals (recoverable by default; never silently destroyed)
    UPDATE mind.memories
    SET status = 'archived', updated_at = now()
    WHERE id = ANY(p_memory_ids);

    FOREACH v_mid IN ARRAY p_memory_ids LOOP
        PERFORM mind.link('memory', v_summary_id::text, 'DERIVED_FROM', 'memory', v_mid::text, p_fidelity, '{}'::jsonb, p_namespace);
        PERFORM mind._record_belief_event(
            v_mid, p_namespace, 'compressed', TRUE, p_notes,
            NULL, NULL, jsonb_build_object('summary_memory_id', v_summary_id, 'fidelity', p_fidelity), p_actor
        );
    END LOOP;

    INSERT INTO mind.compression_receipts (summary_memory_id, archived_memory_ids, fidelity, actor, notes)
    VALUES (v_summary_id, p_memory_ids, p_fidelity, p_actor, COALESCE(p_notes, ''))
    RETURNING id INTO v_receipt_id;

    RETURN jsonb_build_object(
        'receipt_id', v_receipt_id,
        'summary_memory_id', v_summary_id,
        'archived_count', array_length(p_memory_ids, 1),
        'fidelity', p_fidelity
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. mind.forget / mind.restore / mind.purge (72h soft-delete + explicit gate)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.forget(p_memory_id UUID, p_reason TEXT DEFAULT 'user_requested', p_actor TEXT DEFAULT 'user')
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_mem mind.memories%ROWTYPE;
BEGIN
    PERFORM mind.require_write_access();
    UPDATE mind.memories
    SET deleted_at = now(), updated_at = now()
    WHERE id = p_memory_id AND deleted_at IS NULL
    RETURNING * INTO v_mem;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('memory_id', p_memory_id, 'forgotten', FALSE, 'reason', 'not_found_or_already_deleted');
    END IF;

    PERFORM mind._record_belief_event(
        p_memory_id, v_mem.namespace, 'forgotten', TRUE, p_reason,
        v_mem.confidence, NULL, '{}'::jsonb, p_actor
    );

    RETURN jsonb_build_object('memory_id', p_memory_id, 'forgotten', TRUE, 'recoverable_until', v_mem.deleted_at + interval '72 hours');
END;
$$;

CREATE OR REPLACE FUNCTION mind.restore(p_memory_id UUID, p_actor TEXT DEFAULT 'user')
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_mem mind.memories%ROWTYPE;
BEGIN
    PERFORM mind.require_write_access();
    UPDATE mind.memories
    SET deleted_at = NULL, updated_at = now()
    WHERE id = p_memory_id AND deleted_at IS NOT NULL
    RETURNING * INTO v_mem;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('memory_id', p_memory_id, 'restored', FALSE);
    END IF;

    PERFORM mind._record_belief_event(
        p_memory_id, v_mem.namespace, 'restored', TRUE, 'user_restored',
        v_mem.confidence, v_mem.confidence, '{}'::jsonb, p_actor
    );

    RETURN jsonb_build_object('memory_id', p_memory_id, 'restored', TRUE);
END;
$$;

CREATE OR REPLACE FUNCTION mind.purge(p_memory_id UUID, p_confirm_id TEXT, p_actor TEXT DEFAULT 'user')
RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_ns TEXT;
BEGIN
    PERFORM mind.require_write_access();
    IF p_confirm_id IS DISTINCT FROM p_memory_id::text THEN
        RAISE EXCEPTION 'purge requires p_confirm_id to exactly match memory_id (%)', p_memory_id;
    END IF;

    SELECT namespace INTO v_ns FROM mind.memories WHERE id = p_memory_id;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('memory_id', p_memory_id, 'purged', FALSE, 'reason', 'not_found');
    END IF;

    DELETE FROM mind.embedding_queue WHERE target_kind = 'memory' AND target_id = p_memory_id;
    DELETE FROM mind.edges WHERE (src_type = 'memory' AND src_id = p_memory_id::text) OR (dst_type = 'memory' AND dst_id = p_memory_id::text);
    DELETE FROM mind.memories WHERE id = p_memory_id;

    -- Audit row intentionally survives deletion
    PERFORM mind._record_belief_event(
        p_memory_id, v_ns, 'purged', TRUE, 'explicit_confirmed_purge',
        NULL, NULL, '{}'::jsonb, p_actor
    );

    RETURN jsonb_build_object('memory_id', p_memory_id, 'purged', TRUE);
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. mind.reinforce — reset decay clock on recall/use
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.reinforce(p_memory_ids UUID[])
RETURNS INT LANGUAGE plpgsql AS $$
DECLARE
    v_count INT;
BEGIN
    UPDATE mind.memories
    SET reinforcement_count = reinforcement_count + 1,
        last_reinforced_at  = now()
    WHERE id = ANY(p_memory_ids) AND deleted_at IS NULL AND tenant_id=mind.current_tenant()
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND mind.eligible(id)
      AND (mind.current_principal() IS NULL OR EXISTS (SELECT FROM mind.principals
        WHERE id=mind.current_principal() AND active AND role<>'reader' AND tenant_id=mind.current_tenant()));

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;
