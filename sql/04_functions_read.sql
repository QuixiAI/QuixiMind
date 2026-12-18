-- ============================================================================
-- QuixiMind — 04: Read Contract Functions (Intent, Source Boosts, Hybrid Recall,
--                 Code Symbols, Multimodal, Relational Graph, Epistemics)
-- ============================================================================

-- Computed-on-read memory strength (never mass-written on a timer)
CREATE OR REPLACE FUNCTION mind.calculate_strength(
    p_importance          FLOAT,
    p_decay_rate          FLOAT,
    p_reinforcement_count INT,
    p_last_reinforced_at  TIMESTAMPTZ,
    p_created_at          TIMESTAMPTZ
) RETURNS FLOAT LANGUAGE sql STABLE AS $$
    SELECT LEAST(
        1.0,
        GREATEST(
            0.05,
            (0.4 + 0.6 * COALESCE(p_importance, 0.5))
            * exp(
                -GREATEST(0.0, COALESCE(p_decay_rate, 0.01))
                * GREATEST(0.0, EXTRACT(EPOCH FROM (now() - COALESCE(p_last_reinforced_at, p_created_at))) / 86400.0)
                / (1.0 + ln(1.0 + GREATEST(0, COALESCE(p_reinforcement_count, 0))))
            )
        )
    );
$$;

-- Deterministic, zero-LLM query intent classifier (PostgreSQL POSIX \y = word boundary)
CREATE OR REPLACE FUNCTION mind.classify_intent(p_query TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN COALESCE(p_query, '') ~* '\y(yesterday|today|last week|last month|recent|recently|latest|when did|timeline|history|since|202[0-9])\y'
            THEN 'temporal'
        WHEN COALESCE(p_query, '') ~ '(::|\(\)|_[a-zA-Z0-9]+|\.(ts|tsx|js|py|rs|go|sql)\y)'
          OR COALESCE(p_query, '') ~* '\y(function|class|struct|interface|method|symbol|impl|def|trait)\y'
            THEN 'code'
        WHEN COALESCE(p_query, '') ~* '^(who is|who works|who leads|where does|what is the role)\y'
            THEN 'entity'
        WHEN COALESCE(p_query, '') ~* '\y(how does|why does|explain|architecture|overview|design|pattern|compare)\y'
            THEN 'concept'
        ELSE 'general'
    END;
$$;

-- Source-prefix ranking multiplier (read from tenant config; bypassed on temporal intent)
CREATE OR REPLACE FUNCTION mind.source_boost_factor(p_uri TEXT, p_intent TEXT DEFAULT 'general')
RETURNS FLOAT LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_boosts JSONB;
    v_rec    RECORD;
    v_best_len INT := -1;
    v_factor   FLOAT := 1.0;
BEGIN
    IF p_intent = 'temporal' THEN
        RETURN 1.0;
    END IF;

    SELECT value INTO v_boosts
    FROM mind.config
    WHERE tenant_id = mind.current_tenant() AND key = 'search.source_boosts';

    IF v_boosts IS NULL OR jsonb_typeof(v_boosts) <> 'object' THEN
        v_boosts := '{"docs/": 1.25, "wiki/": 1.25, "concepts/": 1.20, "src/": 1.10, "daily/": 0.85, "archive/": 0.50}'::jsonb;
    END IF;

    FOR v_rec IN SELECT key, value FROM jsonb_each_text(v_boosts) LOOP
        IF length(v_rec.key) > v_best_len
           AND left(COALESCE(p_uri, ''), length(v_rec.key)) = v_rec.key THEN
            v_best_len := length(v_rec.key);
            v_factor := COALESCE(v_rec.value::float, 1.0);
        END IF;
    END LOOP;

    RETURN GREATEST(0.05, LEAST(5.0, v_factor));
END;
$$;

-- Hard-exclude URI prefix check
CREATE OR REPLACE FUNCTION mind.is_source_excluded(p_uri TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_excl   JSONB;
    v_prefix TEXT;
BEGIN
    SELECT value INTO v_excl
    FROM mind.config
    WHERE tenant_id = mind.current_tenant() AND key = 'search.exclude_prefixes';

    IF v_excl IS NULL OR jsonb_typeof(v_excl) <> 'array' THEN
        v_excl := '[".raw/", "attachments/", "tmp/"]'::jsonb;
    END IF;

    FOR v_prefix IN SELECT jsonb_array_elements_text(v_excl) LOOP
        IF v_prefix <> '' AND left(COALESCE(p_uri, ''), length(v_prefix)) = v_prefix THEN
            RETURN TRUE;
        END IF;
    END LOOP;

    RETURN FALSE;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. mind.recall — Intent-Aware Hybrid Recall + Team ACL Enforcement
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.recall(
    p_query_text      TEXT,
    p_query_embedding vector DEFAULT NULL,
    p_opts            JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_namespace          TEXT    := COALESCE(NULLIF(p_opts->>'namespace', ''), 'default');
    v_scope              TEXT    := COALESCE(NULLIF(p_opts->>'scope', ''), 'all'); -- 'all' | 'private' | 'shared'
    v_limit              INT     := LEAST(100, GREATEST(1, COALESCE((p_opts->>'limit')::int, 10)));
    v_reinforce          BOOLEAN := COALESCE((p_opts->>'reinforce')::boolean, TRUE);
    v_returned_ids       UUID[];
    v_include_superseded BOOLEAN := COALESCE((p_opts->>'include_superseded')::boolean, FALSE);
    v_types              TEXT[]  := CASE
                                      WHEN p_opts ? 'types' AND jsonb_typeof(p_opts->'types') = 'array'
                                      THEN ARRAY(SELECT jsonb_array_elements_text(p_opts->'types'))
                                      ELSE NULL
                                    END;
    v_intent             TEXT    := COALESCE(NULLIF(p_opts->>'intent', ''), mind.classify_intent(p_query_text));
    v_w_vec              FLOAT   := CASE v_intent WHEN 'concept' THEN 1.35 WHEN 'temporal' THEN 0.90 ELSE 1.00 END;
    v_w_fts              FLOAT   := CASE v_intent WHEN 'code' THEN 1.30 WHEN 'temporal' THEN 1.10 ELSE 1.00 END;
    v_w_name             FLOAT   := CASE v_intent WHEN 'entity' THEN 1.60 ELSE 1.20 END;
    v_rrf_k              FLOAT   := mind._cfg_float('recall.rrf_k', 60.0);
    v_results            JSONB;
    v_create_safety      TEXT    := 'unknown';
    v_top_evidence       TEXT;
BEGIN
    IF NOT mind.can_access_namespace(v_namespace) THEN
        RETURN jsonb_build_object(
            'query', p_query_text,
            'intent', v_intent,
            'mode', 'acl_denied',
            'create_safety', 'unknown',
            'count', 0,
            'results', '[]'::jsonb
        );
    END IF;

    IF p_query_embedding IS NOT NULL THEN
        BEGIN
            PERFORM set_config('hnsw.iterative_scan', 'relaxed_order', true);
        EXCEPTION WHEN undefined_object THEN
            NULL;
        END;
    END IF;

    WITH
    eligible AS (
        SELECT m.*
        FROM mind.memories m
        WHERE m.namespace = v_namespace
          AND m.deleted_at IS NULL
          AND (v_include_superseded OR (m.status = 'active' AND (m.valid_until IS NULL OR m.valid_until > now())))
          AND (v_types IS NULL OR m.type::text = ANY(v_types))
          AND (
              v_scope = 'all'
              OR (v_scope = 'shared'  AND m.owner_id IS NULL)
              OR (v_scope = 'private' AND m.owner_id IS NOT NULL AND m.owner_id = mind.current_owner())
          )
    ),
    vec_arm AS (
        SELECT
            e.id,
            1.0 - (e.embedding <=> p_query_embedding) AS cosine,
            row_number() OVER (ORDER BY e.embedding <=> p_query_embedding ASC) AS rnk
        FROM eligible e
        WHERE p_query_embedding IS NOT NULL
          AND e.embedding IS NOT NULL
        ORDER BY e.embedding <=> p_query_embedding ASC
        LIMIT v_limit * 4
    ),
    fts_arm AS (
        SELECT
            e.id,
            ts_rank_cd(e.search_vector, websearch_to_tsquery('english', p_query_text)) AS fts_score,
            row_number() OVER (ORDER BY ts_rank_cd(e.search_vector, websearch_to_tsquery('english', p_query_text)) DESC) AS rnk
        FROM eligible e
        WHERE btrim(COALESCE(p_query_text, '')) <> ''
          AND e.search_vector @@ websearch_to_tsquery('english', p_query_text)
        LIMIT v_limit * 4
    ),
    name_arm AS (
        SELECT
            e.id,
            CASE
                WHEN lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(e.aliases) a) THEN 1.0
                WHEN lower(COALESCE(e.title, '')) = lower(p_query_text) THEN 0.98
                ELSE GREATEST(similarity(COALESCE(e.title, ''), p_query_text), similarity(e.content, p_query_text))
            END AS name_sim,
            (lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(e.aliases) a)) AS is_alias_hit,
            (lower(COALESCE(e.title, '')) = lower(p_query_text)) AS is_exact_title,
            row_number() OVER (
                ORDER BY
                    (lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(e.aliases) a)) DESC,
                    (lower(COALESCE(e.title, '')) = lower(p_query_text)) DESC,
                    similarity(e.content, p_query_text) DESC
            ) AS rnk
        FROM eligible e
        WHERE btrim(COALESCE(p_query_text, '')) <> ''
          AND (
              lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(e.aliases) a)
              OR lower(COALESCE(e.title, '')) = lower(p_query_text)
              OR similarity(COALESCE(e.title, ''), p_query_text) > 0.25
              OR similarity(e.content, p_query_text) > 0.18
          )
        LIMIT v_limit * 4
    ),
    -- Arm 4: precomputed 1-hop associative neighborhood expansion from top seed hits
    seeds AS (
        SELECT id FROM vec_arm WHERE rnk <= 5
        UNION
        SELECT id FROM fts_arm WHERE rnk <= 5
        UNION
        SELECT id FROM name_arm WHERE rnk <= 5
    ),
    nbr_arm AS (
        SELECT
            (elem->>'neighbor_id')::uuid AS id,
            MAX(COALESCE((elem->>'weight')::float, 0.5)) AS nbr_weight,
            row_number() OVER (ORDER BY MAX(COALESCE((elem->>'weight')::float, 0.5)) DESC) AS rnk
        FROM mind.memory_neighborhoods mn
        JOIN seeds s ON s.id = mn.memory_id
        CROSS JOIN LATERAL jsonb_array_elements(mn.neighbors) AS elem
        WHERE (elem->>'neighbor_id') ~ '^[0-9a-f-]{36}$'
          AND (elem->>'neighbor_id')::uuid IN (SELECT id FROM eligible)
          AND (elem->>'neighbor_id')::uuid NOT IN (SELECT id FROM seeds)
        GROUP BY (elem->>'neighbor_id')::uuid
        LIMIT v_limit * 2
    ),
    fused AS (
        SELECT
            e.id,
            e.owner_id,
            e.type,
            e.status,
            e.title,
            e.content,
            e.confidence,
            e.importance,
            e.trust,
            e.fidelity,
            e.valid_from,
            e.valid_until,
            e.source_refs,
            e.contradicting_refs,
            e.created_at,
            v.cosine,
            f.fts_score,
            n.is_alias_hit,
            n.is_exact_title,
            mind.calculate_strength(e.importance, e.decay_rate, e.reinforcement_count, e.last_reinforced_at, e.created_at) AS strength,
            (
                COALESCE(v_w_vec / (v_rrf_k + v.rnk), 0.0)
                + COALESCE(v_w_fts / (v_rrf_k + f.rnk), 0.0)
                + COALESCE(v_w_name / (v_rrf_k + n.rnk), 0.0)
                + COALESCE((0.45 * nb.nbr_weight) / (v_rrf_k + nb.rnk), 0.0)
            )
            * (0.55 + 0.25 * e.confidence + 0.20 * mind._trust_weight(e.trust))
            * (0.75 + 0.25 * mind.calculate_strength(e.importance, e.decay_rate, e.reinforcement_count, e.last_reinforced_at, e.created_at))
            * (CASE WHEN v_intent = 'temporal'
                    THEN 1.0 + 0.30 * exp(-GREATEST(0.0, EXTRACT(EPOCH FROM (now() - e.created_at)) / 86400.0) / 30.0)
                    ELSE 1.0 END)
            * (CASE WHEN e.status = 'superseded' THEN 0.35 ELSE 1.0 END) AS final_score,
            CASE
                WHEN COALESCE(n.is_alias_hit, FALSE)     THEN 'alias_hit'
                WHEN COALESCE(n.is_exact_title, FALSE)   THEN 'exact_title_match'
                WHEN COALESCE(v.cosine, 0.0) >= 0.80     THEN 'high_vector_match'
                WHEN f.fts_score IS NOT NULL             THEN 'keyword_exact'
                WHEN v.cosine IS NOT NULL                THEN 'weak_semantic'
                WHEN nb.id IS NOT NULL                   THEN 'graph_neighbor'
                ELSE 'weak_lexical'
            END AS evidence_kind
        FROM eligible e
        LEFT JOIN vec_arm  v  ON v.id  = e.id
        LEFT JOIN fts_arm  f  ON f.id  = e.id
        LEFT JOIN name_arm n  ON n.id  = e.id
        LEFT JOIN nbr_arm  nb ON nb.id = e.id
        WHERE v.id IS NOT NULL OR f.id IS NOT NULL OR n.id IS NOT NULL OR nb.id IS NOT NULL
    ),
    ranked AS (
        SELECT
            fu.*,
            COALESCE((
                SELECT jsonb_agg(jsonb_build_object(
                    'memory_id', ed.other_id,
                    'rel_type', ed.rel_type
                ))
                FROM (
                    SELECT dst_id AS other_id, rel_type FROM mind.edges
                    WHERE namespace = v_namespace AND src_type = 'memory' AND src_id = fu.id::text AND rel_type = 'CONTRADICTS'
                    UNION ALL
                    SELECT src_id AS other_id, rel_type FROM mind.edges
                    WHERE namespace = v_namespace AND dst_type = 'memory' AND dst_id = fu.id::text AND rel_type = 'CONTRADICTS'
                ) ed
            ), '[]'::jsonb) AS contradictions
        FROM fused fu
        ORDER BY fu.final_score DESC, fu.created_at DESC
        LIMIT v_limit
    )
    SELECT
        COALESCE(jsonb_agg(jsonb_build_object(
            'memory_id', r.id,
            'owner_id', r.owner_id,
            'shared', r.owner_id IS NULL,
            'type', r.type,
            'status', r.status,
            'title', r.title,
            'content', r.content,
            'score', round(r.final_score::numeric, 6),
            'cosine', CASE WHEN r.cosine IS NOT NULL THEN round(r.cosine::numeric, 4) ELSE NULL END,
            'confidence', round(r.confidence::numeric, 4),
            'strength', round(r.strength::numeric, 4),
            'fidelity', r.fidelity,
            'trust', r.trust,
            'evidence_kind', r.evidence_kind,
            'valid_from', r.valid_from,
            'valid_until', r.valid_until,
            'source_refs', r.source_refs,
            'contradictions', r.contradictions
        ) ORDER BY r.final_score DESC), '[]'::jsonb),
        (SELECT r2.evidence_kind FROM ranked r2 ORDER BY r2.final_score DESC LIMIT 1),
        (SELECT array_agg(r3.id) FROM ranked r3)
    INTO v_results, v_top_evidence, v_returned_ids
    FROM ranked r;

    -- Auto-reinforce writable memories surfaced by recall (never fails for readers or shared memories)
    IF v_reinforce AND v_returned_ids IS NOT NULL AND array_length(v_returned_ids, 1) > 0 THEN
        BEGIN
            UPDATE mind.memories
            SET reinforcement_count = reinforcement_count + 1,
                last_reinforced_at  = now()
            WHERE id = ANY(v_returned_ids)
              AND deleted_at IS NULL
              AND (mind.current_owner() IS NULL OR owner_id = mind.current_owner());
        EXCEPTION WHEN OTHERS THEN
            NULL;
        END;
    END IF;

    v_create_safety := CASE
        WHEN v_top_evidence IN ('alias_hit', 'exact_title_match', 'high_vector_match') THEN 'exists'
        WHEN v_top_evidence = 'keyword_exact' THEN 'probable'
        ELSE 'unknown'
    END;

    RETURN jsonb_build_object(
        'query', p_query_text,
        'intent', v_intent,
        'mode', CASE WHEN p_query_embedding IS NOT NULL THEN 'hybrid' ELSE 'keyless_lexical' END,
        'create_safety', v_create_safety,
        'count', jsonb_array_length(v_results),
        'results', v_results
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 1b. mind.search_sources — Layer 1 Hybrid + Intent + Source Boosts + Code/Multimodal + ACL
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.search_sources(
    p_query_text           TEXT,
    p_query_embedding      vector DEFAULT NULL,
    p_opts                 JSONB DEFAULT '{}'::jsonb,
    p_multimodal_embedding vector DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE
    v_namespace   TEXT  := COALESCE(NULLIF(p_opts->>'namespace', ''), 'default');
    v_scope       TEXT  := COALESCE(NULLIF(p_opts->>'scope', ''), 'all'); -- 'all' | 'private' | 'shared'
    v_limit       INT   := LEAST(100, GREATEST(1, COALESCE((p_opts->>'limit')::int, 10)));
    v_language    TEXT  := NULLIF(btrim(COALESCE(p_opts->>'language', '')), '');
    v_source_kind TEXT  := NULLIF(btrim(COALESCE(p_opts->>'source_kind', '')), '');
    v_modality    TEXT  := NULLIF(btrim(COALESCE(p_opts->>'modality', '')), '');
    v_intent      TEXT  := COALESCE(NULLIF(p_opts->>'intent', ''), mind.classify_intent(p_query_text));
    v_rrf_k       FLOAT := mind._cfg_float('recall.rrf_k', 60.0);
    v_results     JSONB;
BEGIN
    IF NOT mind.can_access_namespace(v_namespace) THEN
        RETURN jsonb_build_object(
            'query', p_query_text, 'intent', v_intent, 'mode', 'acl_denied', 'count', 0, 'results', '[]'::jsonb
        );
    END IF;

    IF p_query_embedding IS NOT NULL OR p_multimodal_embedding IS NOT NULL THEN
        BEGIN
            PERFORM set_config('hnsw.iterative_scan', 'relaxed_order', true);
        EXCEPTION WHEN undefined_object THEN
            NULL;
        END;
    END IF;

    WITH
    live_sources AS (
        SELECT s.id, s.owner_id, s.uri, s.source_kind, s.mime_type, s.title, s.trust, s.aliases, s.updated_at
        FROM mind.sources s
        WHERE s.namespace = v_namespace
          AND s.deleted_at IS NULL
          AND (v_source_kind IS NULL OR s.source_kind = v_source_kind)
          AND NOT mind.is_source_excluded(s.uri)
          AND mind.can_access_uri(s.uri)
          AND (
              v_scope = 'all'
              OR (v_scope = 'shared'  AND s.owner_id IS NULL)
              OR (v_scope = 'private' AND s.owner_id IS NOT NULL AND s.owner_id = mind.current_owner())
          )
    ),
    vec_best AS (
        SELECT DISTINCT ON (sc.source_id)
            sc.source_id, sc.id AS chunk_id, sc.chunk_index, sc.content AS chunk_text,
            sc.line_start, sc.line_end, sc.language, sc.symbol_name, sc.symbol_kind, sc.modality,
            1.0 - (sc.embedding <=> p_query_embedding) AS cosine
        FROM mind.source_chunks sc
        JOIN live_sources ls ON ls.id = sc.source_id
        WHERE p_query_embedding IS NOT NULL
          AND sc.embedding IS NOT NULL
          AND (v_language IS NULL OR sc.language = v_language)
          AND (v_modality IS NULL OR sc.modality = v_modality)
        ORDER BY sc.source_id, sc.embedding <=> p_query_embedding ASC
    ),
    vec_arm AS (
        SELECT *, row_number() OVER (ORDER BY cosine DESC) AS rnk
        FROM vec_best
        ORDER BY cosine DESC
        LIMIT v_limit * 4
    ),
    mm_best AS (
        SELECT DISTINCT ON (sc.source_id)
            sc.source_id, sc.id AS chunk_id, sc.chunk_index, sc.content AS chunk_text,
            sc.line_start, sc.line_end, sc.language, sc.symbol_name, sc.symbol_kind, sc.modality,
            1.0 - (sc.embedding_multimodal <=> p_multimodal_embedding) AS mm_cosine
        FROM mind.source_chunks sc
        JOIN live_sources ls ON ls.id = sc.source_id
        WHERE p_multimodal_embedding IS NOT NULL
          AND sc.embedding_multimodal IS NOT NULL
          AND (v_modality IS NULL OR sc.modality = v_modality)
        ORDER BY sc.source_id, sc.embedding_multimodal <=> p_multimodal_embedding ASC
    ),
    mm_arm AS (
        SELECT *, row_number() OVER (ORDER BY mm_cosine DESC) AS rnk
        FROM mm_best
        ORDER BY mm_cosine DESC
        LIMIT v_limit * 4
    ),
    fts_best AS (
        SELECT DISTINCT ON (sc.source_id)
            sc.source_id, sc.id AS chunk_id, sc.chunk_index, sc.content AS chunk_text,
            sc.line_start, sc.line_end, sc.language, sc.symbol_name, sc.symbol_kind, sc.modality,
            GREATEST(
                CASE WHEN sc.search_vector @@ websearch_to_tsquery('english', p_query_text)
                     THEN ts_rank_cd(sc.search_vector, websearch_to_tsquery('english', p_query_text))
                     ELSE 0.0 END,
                CASE WHEN length(btrim(p_query_text)) >= 3 AND sc.content ILIKE '%' || btrim(p_query_text) || '%'
                     THEN 0.05 + word_similarity(btrim(p_query_text), sc.content) * 0.1
                     ELSE 0.0 END,
                CASE WHEN sc.symbol_name IS NOT NULL AND lower(sc.symbol_name) = lower(btrim(p_query_text))
                     THEN 2.0 ELSE 0.0 END
            ) AS fts_score
        FROM mind.source_chunks sc
        JOIN live_sources ls ON ls.id = sc.source_id
        WHERE btrim(COALESCE(p_query_text, '')) <> ''
          AND (v_language IS NULL OR sc.language = v_language)
          AND (v_modality IS NULL OR sc.modality = v_modality)
          AND (
              sc.search_vector @@ websearch_to_tsquery('english', p_query_text)
              OR (length(btrim(p_query_text)) >= 3 AND sc.content ILIKE '%' || btrim(p_query_text) || '%')
              OR (sc.symbol_name IS NOT NULL AND lower(sc.symbol_name) = lower(btrim(p_query_text)))
          )
        ORDER BY sc.source_id, GREATEST(
            CASE WHEN sc.search_vector @@ websearch_to_tsquery('english', p_query_text)
                 THEN ts_rank_cd(sc.search_vector, websearch_to_tsquery('english', p_query_text))
                 ELSE 0.0 END,
            CASE WHEN length(btrim(p_query_text)) >= 3 AND sc.content ILIKE '%' || btrim(p_query_text) || '%'
                 THEN 0.05 + word_similarity(btrim(p_query_text), sc.content) * 0.1
                 ELSE 0.0 END,
            CASE WHEN sc.symbol_name IS NOT NULL AND lower(sc.symbol_name) = lower(btrim(p_query_text))
                 THEN 2.0 ELSE 0.0 END
        ) DESC
    ),
    fts_arm AS (
        SELECT *, row_number() OVER (ORDER BY fts_score DESC) AS rnk
        FROM fts_best
        ORDER BY fts_score DESC
        LIMIT v_limit * 4
    ),
    name_arm AS (
        SELECT
            ls.id AS source_id,
            (lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(ls.aliases) a)) AS is_alias_hit,
            (lower(ls.title) = lower(p_query_text) OR lower(ls.uri) = lower(p_query_text)) AS is_exact_title,
            row_number() OVER (
                ORDER BY
                    (lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(ls.aliases) a)) DESC,
                    (lower(ls.title) = lower(p_query_text) OR lower(ls.uri) = lower(p_query_text)) DESC,
                    ls.updated_at DESC
            ) AS rnk
        FROM live_sources ls
        WHERE btrim(COALESCE(p_query_text, '')) <> ''
          AND (
              lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(ls.aliases) a)
              OR lower(ls.title) = lower(p_query_text)
              OR lower(ls.uri) = lower(p_query_text)
          )
        LIMIT v_limit * 4
    ),
    fused AS (
        SELECT
            ls.id AS source_id,
            ls.owner_id,
            ls.uri,
            ls.source_kind,
            ls.title,
            ls.trust,
            COALESCE(v.chunk_id, mm.chunk_id, f.chunk_id, first_c.id) AS chunk_id,
            COALESCE(v.chunk_index, mm.chunk_index, f.chunk_index, first_c.chunk_index) AS chunk_index,
            COALESCE(v.chunk_text, mm.chunk_text, f.chunk_text, first_c.content) AS snippet,
            COALESCE(v.line_start, mm.line_start, f.line_start, first_c.line_start) AS line_start,
            COALESCE(v.line_end, mm.line_end, f.line_end, first_c.line_end) AS line_end,
            COALESCE(v.language, f.language, first_c.language) AS language,
            COALESCE(v.symbol_name, f.symbol_name, first_c.symbol_name) AS symbol_name,
            COALESCE(v.symbol_kind, f.symbol_kind, first_c.symbol_kind) AS symbol_kind,
            COALESCE(mm.modality, v.modality, f.modality, first_c.modality, 'text') AS modality,
            COALESCE(v.cosine, mm.mm_cosine) AS cosine,
            mind.source_boost_factor(ls.uri, v_intent) AS source_boost,
            (
                COALESCE(1.0 / (v_rrf_k + v.rnk), 0.0)
                + COALESCE(1.0 / (v_rrf_k + mm.rnk), 0.0)
                + COALESCE(1.0 / (v_rrf_k + f.rnk), 0.0)
                + COALESCE(1.2 / (v_rrf_k + n.rnk), 0.0)
            )
            * (0.70 + 0.30 * mind._trust_weight(ls.trust))
            * mind.source_boost_factor(ls.uri, v_intent)
            * (CASE WHEN v_intent = 'code' AND ls.source_kind = 'code' THEN 1.25 ELSE 1.0 END) AS final_score,
            CASE
                WHEN COALESCE(n.is_alias_hit, FALSE)   THEN 'alias_hit'
                WHEN COALESCE(n.is_exact_title, FALSE) THEN 'exact_title_match'
                WHEN COALESCE(v.cosine, mm.mm_cosine, 0.0) >= 0.80 THEN 'high_vector_match'
                WHEN f.fts_score IS NOT NULL           THEN 'keyword_exact'
                ELSE 'weak_semantic'
            END AS evidence_kind
        FROM live_sources ls
        LEFT JOIN vec_arm  v  ON v.source_id  = ls.id
        LEFT JOIN mm_arm   mm ON mm.source_id = ls.id
        LEFT JOIN fts_arm  f  ON f.source_id  = ls.id
        LEFT JOIN name_arm n  ON n.source_id  = ls.id
        LEFT JOIN LATERAL (
            SELECT id, chunk_index, content, line_start, line_end, language, symbol_name, symbol_kind, modality
            FROM mind.source_chunks
            WHERE source_id = ls.id
            ORDER BY chunk_index ASC
            LIMIT 1
        ) first_c ON (v.chunk_id IS NULL AND mm.chunk_id IS NULL AND f.chunk_id IS NULL AND n.source_id IS NOT NULL)
        WHERE v.source_id IS NOT NULL OR mm.source_id IS NOT NULL OR f.source_id IS NOT NULL OR n.source_id IS NOT NULL
        ORDER BY final_score DESC
        LIMIT v_limit
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'source_id', source_id,
        'owner_id', owner_id,
        'shared', owner_id IS NULL,
        'uri', uri,
        'source_kind', source_kind,
        'title', title,
        'trust', trust,
        'chunk_id', chunk_id,
        'chunk_index', chunk_index,
        'line_start', line_start,
        'line_end', line_end,
        'language', language,
        'symbol_name', symbol_name,
        'symbol_kind', symbol_kind,
        'modality', modality,
        'source_boost', source_boost,
        'snippet', snippet,
        'score', round(final_score::numeric, 6),
        'cosine', CASE WHEN cosine IS NOT NULL THEN round(cosine::numeric, 4) ELSE NULL END,
        'evidence_kind', evidence_kind
    ) ORDER BY final_score DESC), '[]'::jsonb)
    INTO v_results
    FROM fused;

    RETURN jsonb_build_object(
        'query', p_query_text,
        'intent', v_intent,
        'mode', CASE
            WHEN p_multimodal_embedding IS NOT NULL THEN 'multimodal_hybrid'
            WHEN p_query_embedding IS NOT NULL THEN 'hybrid'
            ELSE 'keyless_lexical'
        END,
        'count', jsonb_array_length(v_results),
        'results', v_results
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 1c. mind.find_symbol — exact/prefix code symbol definition lookup
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.find_symbol(
    p_symbol    TEXT,
    p_language  TEXT DEFAULT NULL,
    p_namespace TEXT DEFAULT 'default',
    p_limit     INT DEFAULT 20
) RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'source_id', s.id,
        'uri', s.uri,
        'language', sc.language,
        'symbol_name', sc.symbol_name,
        'symbol_kind', sc.symbol_kind,
        'line_start', sc.line_start,
        'line_end', sc.line_end,
        'snippet', sc.content
    ) ORDER BY (lower(sc.symbol_name) = lower(p_symbol)) DESC, s.uri ASC, sc.line_start ASC), '[]'::jsonb)
    FROM (
        SELECT sc.*, s.uri
        FROM mind.source_chunks sc
        JOIN mind.sources s ON s.id = sc.source_id
        WHERE s.namespace = COALESCE(NULLIF(btrim(p_namespace), ''), 'default')
          AND s.deleted_at IS NULL
          AND mind.can_access_namespace(s.namespace)
          AND mind.can_access_uri(s.uri)
          AND sc.symbol_name IS NOT NULL
          AND lower(sc.symbol_name) LIKE lower(btrim(p_symbol)) || '%'
          AND (NULLIF(btrim(COALESCE(p_language, '')), '') IS NULL OR sc.language = p_language)
        ORDER BY (lower(sc.symbol_name) = lower(p_symbol)) DESC, s.uri ASC, sc.line_start ASC
        LIMIT LEAST(100, GREATEST(1, COALESCE(p_limit, 20)))
    ) sc
    JOIN mind.sources s ON s.id = sc.source_id;
$$;

-- ----------------------------------------------------------------------------
-- 2. mind.subgraph — WITH RECURSIVE multi-hop graph traversal over mind.edges
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.subgraph(
    p_seed_ids  UUID[],
    p_depth     INT DEFAULT 2,
    p_rel_types TEXT[] DEFAULT NULL,
    p_budget    INT DEFAULT 40,
    p_namespace TEXT DEFAULT 'default'
) RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_depth  INT := LEAST(6, GREATEST(0, COALESCE(p_depth, 2)));
    v_budget INT := LEAST(500, GREATEST(1, COALESCE(p_budget, 40)));
    v_result JSONB;
BEGIN
    IF NOT mind.can_access_namespace(p_namespace)
       OR p_seed_ids IS NULL OR array_length(p_seed_ids, 1) IS NULL THEN
        RETURN jsonb_build_object('nodes', '[]'::jsonb, 'edges', '[]'::jsonb);
    END IF;

    WITH RECURSIVE
    live_mem AS (
        SELECT id, type, title, content, confidence, trust, fidelity
        FROM mind.memories
        WHERE namespace = p_namespace
          AND deleted_at IS NULL
          AND status = 'active'
          AND (valid_until IS NULL OR valid_until > now())
    ),
    edges_live AS (
        SELECT e.src_type, e.src_id, e.dst_type, e.dst_id, e.rel_type, e.weight
        FROM mind.edges e
        WHERE e.namespace = p_namespace
          AND (e.valid_until IS NULL OR e.valid_until > now())
          AND (p_rel_types IS NULL OR e.rel_type = ANY(p_rel_types))
          AND (e.src_type <> 'memory' OR e.src_id IN (SELECT id::text FROM live_mem))
          AND (e.dst_type <> 'memory' OR e.dst_id IN (SELECT id::text FROM live_mem))
          AND (e.src_type <> 'source' OR mind.can_access_uri(e.src_id))
          AND (e.dst_type <> 'source' OR mind.can_access_uri(e.dst_id))
    ),
    adj AS (
        SELECT src_type AS from_type, src_id AS from_id, dst_type AS to_type, dst_id AS to_id, rel_type, weight FROM edges_live
        UNION ALL
        SELECT dst_type, dst_id, src_type, src_id, rel_type, weight FROM edges_live
    ),
    frontier AS (
        SELECT 'memory'::text AS node_type, s::text AS node_id, 0 AS depth,
               1.0::float AS path_weight, ARRAY['memory:' || s::text] AS visited
        FROM unnest(p_seed_ids) s
        WHERE s IN (SELECT id FROM live_mem)
        UNION ALL
        SELECT a.to_type, a.to_id, f.depth + 1, f.path_weight * a.weight,
               f.visited || (a.to_type || ':' || a.to_id)
        FROM frontier f
        JOIN adj a ON a.from_type = f.node_type AND a.from_id = f.node_id
        WHERE f.depth < v_depth
          AND NOT ((a.to_type || ':' || a.to_id) = ANY(f.visited))
    ),
    kept AS (
        SELECT node_type, node_id, MIN(depth) AS depth, MAX(path_weight) AS relevance
        FROM frontier
        GROUP BY node_type, node_id
        ORDER BY MIN(depth) ASC, MAX(path_weight) DESC
        LIMIT v_budget
    )
    SELECT jsonb_build_object(
        'nodes', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'node_type', k.node_type,
                'node_id', k.node_id,
                'depth', k.depth,
                'relevance', round(k.relevance::numeric, 4),
                'memory_type', lm.type,
                'title', lm.title,
                'content', lm.content,
                'confidence', lm.confidence
            ) ORDER BY k.depth ASC, k.relevance DESC)
            FROM kept k
            LEFT JOIN live_mem lm ON k.node_type = 'memory' AND lm.id::text = k.node_id
        ), '[]'::jsonb),
        'edges', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'src_type', e.src_type,
                'src_id', e.src_id,
                'rel_type', e.rel_type,
                'dst_type', e.dst_type,
                'dst_id', e.dst_id,
                'weight', e.weight
            ))
            FROM edges_live e
            WHERE (e.src_type, e.src_id) IN (SELECT node_type, node_id FROM kept)
              AND (e.dst_type, e.dst_id) IN (SELECT node_type, node_id FROM kept)
        ), '[]'::jsonb)
    ) INTO v_result;

    RETURN v_result;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. mind.belief_history — explain why a memory has its current confidence
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.belief_history(p_memory_id UUID)
RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'memory_id', p_memory_id,
        'current_confidence', (SELECT confidence FROM mind.memories WHERE id = p_memory_id AND mind.can_access_namespace(namespace)),
        'status', (SELECT status FROM mind.memories WHERE id = p_memory_id AND mind.can_access_namespace(namespace)),
        'events', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'id', id,
                'event_type', event_type,
                'applied', applied,
                'reason', reason,
                'prior_confidence', prior_confidence,
                'posterior_confidence', posterior_confidence,
                'evidence', evidence,
                'actor', actor,
                'state_hash', state_hash,
                'recorded_at', recorded_at
            ) ORDER BY id ASC)
            FROM mind.belief_events
            WHERE memory_id = p_memory_id
              AND mind.can_access_namespace(namespace)
        ), '[]'::jsonb)
    );
$$;

-- ----------------------------------------------------------------------------
-- 4. mind.as_of — bitemporal point-in-time memory snapshot
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.as_of(
    p_at        TIMESTAMPTZ,
    p_namespace TEXT DEFAULT 'default',
    p_limit     INT DEFAULT 50
) RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'memory_id', m.id,
        'type', m.type,
        'title', m.title,
        'content', m.content,
        'confidence', m.confidence,
        'valid_from', m.valid_from,
        'valid_until', m.valid_until
    ) ORDER BY m.valid_from DESC), '[]'::jsonb)
    FROM (
        SELECT *
        FROM mind.memories
        WHERE namespace = p_namespace
          AND mind.can_access_namespace(namespace)
          AND deleted_at IS NULL
          AND valid_from <= p_at
          AND (valid_until IS NULL OR valid_until > p_at)
        ORDER BY valid_from DESC
        LIMIT p_limit
    ) m;
$$;

-- ----------------------------------------------------------------------------
-- 5. mind.find_conflicts — surface active CONTRADICTS pairs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.find_conflicts(p_namespace TEXT DEFAULT 'default')
RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'memory_a', ma.id,
        'content_a', ma.content,
        'confidence_a', ma.confidence,
        'memory_b', mb.id,
        'content_b', mb.content,
        'confidence_b', mb.confidence,
        'weight', e.weight,
        'properties', e.properties
    )), '[]'::jsonb)
    FROM mind.edges e
    JOIN mind.memories ma ON e.src_type = 'memory' AND ma.id::text = e.src_id
    JOIN mind.memories mb ON e.dst_type = 'memory' AND mb.id::text = e.dst_id
    WHERE e.namespace = p_namespace
      AND mind.can_access_namespace(e.namespace)
      AND e.rel_type = 'CONTRADICTS'
      AND ma.status = 'active' AND ma.deleted_at IS NULL
      AND mb.status = 'active' AND mb.deleted_at IS NULL;
$$;

-- List registered owners (agents, users, roles, teams, services) for the current tenant
CREATE OR REPLACE FUNCTION mind.list_owners(
    p_kind        TEXT DEFAULT NULL,
    p_active_only BOOLEAN DEFAULT TRUE
) RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', id,
        'kind', kind,
        'name', name,
        'description', description,
        'active', active,
        'metadata', metadata,
        'created_at', created_at,
        'updated_at', updated_at
    ) ORDER BY kind ASC, id ASC), '[]'::jsonb)
    FROM mind.owners
    WHERE (NULLIF(btrim(COALESCE(p_kind, '')), '') IS NULL OR kind = p_kind)
      AND (NOT COALESCE(p_active_only, TRUE) OR active = TRUE);
$$;

-- ----------------------------------------------------------------------------
-- 6. mind.stats — quick brain telemetry
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION mind.stats(p_namespace TEXT DEFAULT 'default')
RETURNS JSONB LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'tenant_id', mind.current_tenant(),
        'owner_id', mind.current_owner(),
        'principal_id', mind.current_principal(),
        'namespace', p_namespace,
        'schema_version', COALESCE((SELECT value #>> '{}' FROM mind.config WHERE tenant_id = mind.current_tenant() AND key = 'schema.version'), '0.3.0'),
        'sources', (SELECT count(*) FROM mind.sources WHERE namespace = p_namespace AND deleted_at IS NULL),
        'source_chunks', (SELECT count(*) FROM mind.source_chunks sc JOIN mind.sources s ON s.id = sc.source_id WHERE s.namespace = p_namespace AND s.deleted_at IS NULL),
        'active_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'active' AND deleted_at IS NULL),
        'superseded_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'superseded' AND deleted_at IS NULL),
        'archived_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'archived' AND deleted_at IS NULL),
        'edges', (SELECT count(*) FROM mind.edges WHERE namespace = p_namespace),
        'belief_events', (SELECT count(*) FROM mind.belief_events WHERE namespace = p_namespace),
        'pending_embeddings', (SELECT count(*) FROM mind.embedding_queue WHERE status = 'pending')
    );
$$;
