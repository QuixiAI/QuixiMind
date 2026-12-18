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
CREATE OR REPLACE FUNCTION mind._excluded_prefixes()
RETURNS TEXT[] LANGUAGE sql STABLE AS $$
    SELECT ARRAY(
        SELECT prefix FROM jsonb_array_elements_text(COALESCE((
            SELECT value FROM mind.config
            WHERE tenant_id = mind.current_tenant() AND key = 'search.exclude_prefixes'
              AND jsonb_typeof(value) = 'array'
        ), '[".raw/", "attachments/", "tmp/"]'::jsonb)) AS p(prefix)
        WHERE prefix <> ''
    );
$$;

CREATE OR REPLACE FUNCTION mind.is_source_excluded(p_uri TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    SELECT COALESCE(p_uri, '') ^@ ANY(mind._excluded_prefixes());
$$;

-- A one-word alias should not match the first half of a different
-- full name. Never use user text as a regular expression.
CREATE OR REPLACE FUNCTION mind._mentions(p_query TEXT, p_title TEXT, p_aliases TEXT[])
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
    WITH q AS (
        SELECT ' ' || regexp_replace(p_query, '[^[:alnum:]_]+', ' ', 'g') || ' ' AS body
    ), names AS (
        SELECT btrim(regexp_replace(lower(name), '[^[:alnum:]_]+', ' ', 'g')) AS term
        FROM unnest(ARRAY[p_title] || p_aliases) a(name)
    )
    SELECT EXISTS (
        SELECT FROM q CROSS JOIN names
        WHERE length(term) >= 3 AND to_tsvector('english', term) <> ''::tsvector
          AND strpos(lower(body), ' ' || term || ' ') > 0
          AND (term = lower(p_title) OR strpos(term, ' ') > 0 OR
               substr(body, strpos(lower(body), ' ' || term || ' ') + length(term) + 2, 1) !~ '[[:upper:]]')
    );
$$;

-- For compound questions the evidence may live in different documents.
-- Preserve quotes, exclusions and other explicit web-search syntax.
CREATE OR REPLACE FUNCTION mind._query_parts(p_query TEXT)
RETURNS tsquery[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    parts tsquery[];
BEGIN
    IF p_query !~* '\y(and|versus|vs)\y' OR p_query ~ '("|(^|\s)-)' THEN RETURN NULL; END IF;
    SELECT array_agg(q ORDER BY i) INTO parts FROM (
        SELECT plainto_tsquery('english', part) AS q, i
        FROM regexp_split_to_table(regexp_replace(left(lower(p_query),2000),
            '^(compare|contrast|tell me about|show me|find)\s+', ''), '\s+(and|versus|vs\.?)\s+')
            WITH ORDINALITY t(part,i) WHERE i <= 3
    ) parsed WHERE numnode(q) > 0;
    IF cardinality(parts) >= 2 THEN RETURN parts; END IF;
    RETURN NULL;
END;
$$;

-- Second pass over a bounded pool. Keep the RRF prior (including trust and
-- source boosts), but use actual cosine margins and inverse document frequency
-- across candidates to distinguish close ranks. Only returned rows are reinforced.
CREATE OR REPLACE FUNCTION mind._rank_hits(p_query TEXT, p_pool JSONB, p_opts JSONB, p_limit INT)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_context BOOLEAN := COALESCE((p_opts->>'context')::boolean, false);
    v_local BOOLEAN := COALESCE((p_opts->>'local_rerank')::boolean, true);
    v_diverse boolean := v_context OR coalesce((p_opts->>'mmr')::boolean,false) OR coalesce((p_opts->>'dedup')::boolean,false);
    v_results JSONB;
    v_parts tsquery[] := CASE WHEN v_local THEN mind._query_parts(p_query) END;
BEGIN
    IF NOT v_diverse AND NOT v_local THEN
        RETURN (SELECT COALESCE(jsonb_agg(hit ORDER BY i), '[]'::jsonb)
                FROM jsonb_array_elements(p_pool) WITH ORDINALITY t(hit,i) WHERE i <= p_limit);
    END IF;
    WITH docs AS MATERIALIZED (
        SELECT hit, pos, hit->>'evidence_kind' AS kind,
               COALESCE((hit->>'cosine')::float, 0) AS cosine,
               -- Context names have already been disambiguated. A shared
               -- first name in the title is not independent lexical evidence.
               to_tsvector('english', CASE WHEN v_context THEN '' ELSE COALESCE(hit->>'title','') END || ' ' ||
                 left(COALESCE(hit->>'snippet',hit->>'content',''), 12000)) AS lexemes
        FROM jsonb_array_elements(p_pool) WITH ORDINALITY d(hit, pos)
    ), tokens AS MATERIALIZED (
        SELECT *, tsvector_to_array(lexemes) AS words FROM docs
    ), terms AS (
        SELECT word, 1 + ln((1.0 + count(*)) / (1.0 + count(*) FILTER (WHERE word = ANY(words)))) AS idf
        FROM unnest((tsvector_to_array(to_tsvector('english', left(p_query, 2000))))[1:32]) t(word)
        CROSS JOIN tokens GROUP BY word
    ), features AS (
        SELECT d.*, f.matches, COALESCE(f.coverage, 0) AS coverage
        FROM tokens d CROSS JOIN LATERAL (
            SELECT count(*) FILTER (WHERE word = ANY(d.words)) AS matches,
                   sum(idf) FILTER (WHERE word = ANY(d.words)) / NULLIF(sum(idf),0) AS coverage
            FROM terms
        ) f
    ), coverage_leaders AS (
        SELECT min(pos) AS pos FROM docs CROSS JOIN unnest(v_parts) t(part)
        WHERE lexemes @@ part GROUP BY part::text
    ), ranked AS (
        SELECT hit, pos,
            CASE WHEN v_local THEN
                (hit->>'score')::float + 0.012 * cosine + 0.002 * coverage
                + CASE WHEN pos IN (SELECT pos FROM coverage_leaders) THEN 0.0015 ELSE 0 END
                + CASE WHEN kind IN ('alias_hit','exact_title_match','entity_mention') THEN 0.02 ELSE 0 END
            END AS local_score,
            CASE WHEN kind = 'graph_relation' THEN 2
                 WHEN kind IN ('code_definition','code_call','code_dependency','code_reference') THEN 1
                 ELSE 0 END AS priority
        FROM features
        WHERE NOT v_context OR (
            length(btrim(p_query)) > 1 AND (
                kind IN ('graph_relation','alias_hit','exact_title_match','entity_mention',
                         'code_definition','code_call','code_dependency','code_reference')
                OR (coverage >= 0.5 AND cosine >= 0.75 AND (matches >= 2 OR coverage = 1))
                OR (matches >= 2 AND coverage >= 0.6 AND (cosine >= 0.55 OR kind = 'keyword_exact'))
            )
        )
        ORDER BY priority DESC, local_score DESC, pos LIMIT CASE WHEN v_diverse THEN 100 ELSE p_limit END
    )
    SELECT COALESCE(jsonb_agg(
        CASE WHEN v_local THEN hit || jsonb_build_object('rerank_score', round(local_score::numeric, 6))
             ELSE hit END ORDER BY priority DESC, local_score DESC, pos
    ), '[]'::jsonb) INTO v_results FROM ranked;
    IF v_diverse THEN
        RETURN mind.diversify(v_results,p_limit,coalesce((p_opts->>'mmr')::boolean,v_context),coalesce((p_opts->>'lambda')::float,0.7));
    END IF;
    RETURN v_results;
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
    v_model TEXT := COALESCE(NULLIF(current_setting('mind.embedding_model', true), ''), NULLIF(p_opts->>'embedding_model', ''));
    v_scope              TEXT    := COALESCE(NULLIF(p_opts->>'scope', ''), 'all'); -- 'all' | 'private' | 'shared'
    v_limit              INT     := LEAST(100, GREATEST(1, COALESCE((p_opts->>'limit')::int, 10)));
    v_context BOOLEAN := COALESCE((p_opts->>'context')::boolean, false);
    v_local BOOLEAN := COALESCE((p_opts->>'local_rerank')::boolean, true);
    v_pool INT := CASE WHEN v_local OR v_context THEN LEAST(100, v_limit * 3) ELSE v_limit END;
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
        WHERE m.tenant_id = mind.current_tenant() AND m.namespace = v_namespace
          AND (mind.current_owner() IS NULL OR m.owner_id IS NULL OR m.owner_id = mind.current_owner())
          AND m.deleted_at IS NULL
          AND (NOT v_context OR (NOT coalesce(p_opts->'seen_ids','[]') ? m.id::text AND NOT m.metadata ? 'evidence_only' AND mind.eligible(m.id)))
          AND ((NOT v_context AND NOT p_opts ? 'project_id') OR m.metadata->>'project_id' IS NOT DISTINCT FROM p_opts->>'project_id')
          AND m.valid_from <= now()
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
          AND (v_model IS NULL OR e.embedding_model = v_model)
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
              OR (v_context AND mind._mentions(p_query_text, e.title, e.aliases))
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
                WHEN v_context AND n.id IS NOT NULL AND mind._mentions(p_query_text, e.title, e.aliases) THEN 'entity_mention'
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
                      AND dst_type = 'memory' AND valid_from <= now() AND (valid_until IS NULL OR valid_until > now())
                    UNION ALL
                    SELECT src_id AS other_id, rel_type FROM mind.edges
                    WHERE namespace = v_namespace AND dst_type = 'memory' AND dst_id = fu.id::text AND rel_type = 'CONTRADICTS'
                      AND src_type = 'memory' AND valid_from <= now() AND (valid_until IS NULL OR valid_until > now())
                ) ed
                WHERE EXISTS (SELECT 1 FROM eligible other WHERE other.id::text = ed.other_id)
            ), '[]'::jsonb) AS contradictions
        FROM fused fu
        ORDER BY fu.final_score DESC, fu.created_at DESC, fu.id
        LIMIT v_pool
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
        ) ORDER BY r.final_score DESC, r.created_at DESC, r.id), '[]'::jsonb)
    INTO v_results FROM ranked r;
    v_results := mind._rank_hits(p_query_text, v_results, p_opts, v_limit);
    v_top_evidence := v_results->0->>'evidence_kind';
    SELECT array_agg((hit->>'memory_id')::uuid) INTO v_returned_ids FROM jsonb_array_elements(v_results) hit;

    -- Auto-reinforce writable memories surfaced by recall (never fails for readers or shared memories)
    IF v_reinforce AND v_returned_ids IS NOT NULL AND array_length(v_returned_ids, 1) > 0 THEN
        PERFORM mind.reinforce(v_returned_ids);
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
        'local_rerank', v_local, 'context', v_context,
        'count', jsonb_array_length(v_results),
        'results', v_results
    );
END;
$$;

-- Parse directed source relationships and shared-neighbor questions. Unknown
-- phrases leave the normal lexical and vector search unchanged.
CREATE OR REPLACE FUNCTION mind._source_relation_query(
    p_query TEXT, OUT anchors TEXT[], OUT relations TEXT[], OUT direction TEXT
) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    q TEXT := regexp_replace(lower(rtrim(btrim(p_query), ' ?!.')), '[[:space:]]+', ' ', 'g');
    m TEXT[];
BEGIN
    m := regexp_match(q, '^(?:what|who) (?:connects|links) (.+) (?:and|to|with) (.+)$');
    IF m IS NOT NULL THEN
        anchors := m;
        direction := 'either';
        RETURN;
    END IF;
    m := regexp_match(q, '^(?:who|what|which (?:people|companies|organizations)) (invested in|led the round for|works? (?:at|for|on)|founded|advises?|owns?|manages?|links? to|depends? on) (.+)$');
    IF m IS NOT NULL THEN
        direction := 'incoming';
    ELSE
        m := regexp_match(q, '^(?:who|what|where|which (?:companies|organizations|projects)) (?:did|does|do) (.+) (invest in|work(?: at| for| on)?|found|advise|own|manage|link to|depend on)$');
        IF m IS NULL THEN RETURN; END IF;
        m := ARRAY[m[2], m[1]];
        direction := 'outgoing';
    END IF;
    anchors := ARRAY[m[2]];
    relations := CASE
        WHEN m[1] LIKE 'invest%' THEN ARRAY['INVESTED_IN', 'LED_ROUND']
        WHEN m[1] LIKE 'led %'   THEN ARRAY['LED_ROUND']
        WHEN m[1] LIKE 'work% on' THEN ARRAY['WORKS_ON']
        WHEN m[1] LIKE 'work%'   THEN ARRAY['WORKS_AT', 'WORKS_FOR']
        WHEN m[1] LIKE 'found%'  THEN ARRAY['FOUNDED']
        WHEN m[1] LIKE 'advise%' THEN ARRAY['ADVISES']
        WHEN m[1] LIKE 'own%'    THEN ARRAY['OWNS']
        WHEN m[1] LIKE 'manage%' THEN ARRAY['MANAGES']
        WHEN m[1] LIKE 'link%'   THEN ARRAY['LINKS_TO']
        WHEN m[1] LIKE 'depend%' THEN ARRAY['DEPENDS_ON']
    END;
END;
$$;

-- Strip comment lines and common inline comments before detecting calls.
-- Qualified names are still resolved heuristically, without a compiler.
CREATE OR REPLACE FUNCTION mind._code_body(p_text TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT regexp_replace(p_text, '(?n)^[[:blank:]]*(//|/\*|\*|#|--).*|[[:blank:]]+(//|#|--).*', '', 'g');
$$;

-- Only interpolate identifiers from this restricted alphabet into the call
-- matcher. All other input remains ordinary text search.
CREATE OR REPLACE FUNCTION mind._code_query(
    p_query TEXT, OUT symbol TEXT, OUT action TEXT, OUT qualifier TEXT
) LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    q TEXT := btrim(replace(p_query, chr(96), ''), ' ?!.');
    m TEXT[];
BEGIN
    m := regexp_match(q, '^(?:where is|find|show) ([a-z_][a-z0-9_]{0,127})(?:\.|::| )([a-z_][a-z0-9_]{0,127})(?: method| defined| declared|\(\))$', 'i');
    IF m IS NOT NULL AND lower(m[2]) NOT IN ('method','function','class','interface','symbol') THEN
        qualifier := m[1]; symbol := m[2]; action := 'definition'; RETURN;
    END IF;
    m := regexp_match(q, '^(?:what|which (?:files|functions|methods)|who) (calls?|invokes?|imports?|uses?|references?) ([a-z_][a-z0-9_]{1,127})\y', 'i');
    IF m IS NOT NULL THEN
        symbol := m[2];
        action := CASE WHEN m[1] ~* '^import' THEN 'import'
                       WHEN m[1] ~* '^(call|invoke)' THEN 'caller' ELSE 'reference' END;
        RETURN;
    END IF;
    m := regexp_match(q, '^what does ([a-z_][a-z0-9_]{1,127}) (?:call|invoke|depend on)\y', 'i');
    IF m IS NOT NULL THEN symbol := m[1]; action := 'callee'; RETURN; END IF;
    m := regexp_match(q, '^(?:where (?:is|are)|find|show|definition of|define) (?:the )?(?:(?:function|class|interface|method|symbol) )?([a-z_][a-z0-9_]{1,127})(?:\(\))?(?: (?:class|method|function|interface|symbol))?(?: (defined|declared|used|called|referenced|implemented))?$', 'i');
    IF m IS NOT NULL THEN
        symbol := m[1];
        action := CASE WHEN m[2] ~* '^(used|called|referenced)$' THEN 'reference' ELSE 'definition' END;
        RETURN;
    END IF;
    m := regexp_match(q, '^(?:what breaks if I (?:rename|change)(?: the signature of)?|(?:find )?(?:usages|references|callers) (?:of|to)|which functions cluster with) ([a-z_][a-z0-9_]{1,127})\y', 'i');
    IF m IS NOT NULL THEN symbol := m[1]; action := 'reference'; RETURN; END IF;
    IF q ~ '^[a-zA-Z_][a-zA-Z_0-9]{1,127}(\(\))?$' AND q ~ '([a-z][A-Z]|_|\(\))' THEN
        symbol := rtrim(q, '()'); action := 'definition';
    END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1b. mind.search_sources — Layer 1 Hybrid + Intent + Source Boosts + Code/Multimodal + ACL
-- ----------------------------------------------------------------------------
-- Remove the prior overload so calls with default arguments stay unambiguous.
DROP FUNCTION IF EXISTS mind.search_sources(TEXT, vector, JSONB, vector);
CREATE OR REPLACE FUNCTION mind.search_sources(
    p_query_text           TEXT,
    p_query_embedding      vector DEFAULT NULL,
    p_opts                 JSONB DEFAULT '{}'::jsonb
) RETURNS JSONB LANGUAGE plpgsql
-- Plan for the current search so inactive graph, code and vector branches
-- can be removed even after repeated calls on a pooled connection.
SET jit = off
SET plan_cache_mode = force_custom_plan AS $$
DECLARE
    v_namespace   TEXT  := COALESCE(NULLIF(p_opts->>'namespace', ''), 'default');
    v_model TEXT := COALESCE(NULLIF(current_setting('mind.embedding_model', true), ''), NULLIF(p_opts->>'embedding_model', ''));
    v_scope       TEXT  := COALESCE(NULLIF(p_opts->>'scope', ''), 'all'); -- 'all' | 'private' | 'shared'
    v_limit       INT   := LEAST(100, GREATEST(1, COALESCE((p_opts->>'limit')::int, 10)));
    v_pattern TEXT := CASE WHEN length(btrim(p_query_text)) >= 3 THEN '%' || btrim(p_query_text) || '%' END;
    v_lookup TEXT;
    -- With RLS the text operators cannot use GIN before the policy check.
    -- Use byte folding for ASCII code only, preserving locale-aware matching
    -- for multilingual text and the indexed path on embedded databases.
    v_tenant text := mind.current_tenant();
    v_owner text := mind.current_owner();
    v_local_access boolean := mind.current_principal() IS NULL;
    v_ascii_scan boolean := row_security_active('mind.source_chunks'::regclass)
        AND length(p_query_text)=octet_length(p_query_text) AND lower('I')='i';
    v_terms tsquery;
    v_excluded_prefixes TEXT[] := mind._excluded_prefixes();
    v_context_tokens INT := LEAST(4096, GREATEST(0, COALESCE((p_opts->>'context_tokens')::int, 1024)));
    v_context BOOLEAN := COALESCE((p_opts->>'context')::boolean, false);
    v_local BOOLEAN := COALESCE((p_opts->>'local_rerank')::boolean, true);
    v_pool INT := CASE WHEN v_local OR v_context THEN LEAST(100, v_limit * 3) ELSE v_limit END;
    v_language    TEXT  := NULLIF(btrim(COALESCE(p_opts->>'language', '')), '');
    v_source_kind TEXT  := NULLIF(btrim(COALESCE(p_opts->>'source_kind', '')), '');
    v_modality    TEXT  := NULLIF(btrim(COALESCE(p_opts->>'modality', '')), '');
    v_parts       tsquery[];
    v_symbol      TEXT;
    v_qualifier   TEXT;
    v_action      TEXT;
    v_anchors     TEXT[];
    v_relations   TEXT[];
    v_direction   TEXT;
    v_via         TEXT[] := '{}';
    v_step        TEXT;
    v_nested      TEXT[];
    v_intent      TEXT  := COALESCE(NULLIF(p_opts->>'intent', ''), mind.classify_intent(p_query_text));
    v_rrf_k       FLOAT := mind._cfg_float('recall.rrf_k', 60.0);
    v_results     JSONB;
BEGIN
    IF NOT mind.can_access_namespace(v_namespace) THEN
        RETURN jsonb_build_object(
            'query', p_query_text, 'intent', v_intent, 'mode', 'acl_denied', 'count', 0, 'results', '[]'::jsonb
        );
    END IF;

    SELECT anchors, relations, direction INTO v_anchors, v_relations, v_direction
    FROM mind._source_relation_query(p_query_text);
    -- The prefix of a path can be explicit or come from a nested question
    -- such as "Who manages the founder of North Star?".
    IF p_opts ? 'relation_path' THEN
        IF jsonb_typeof(p_opts->'relation_path') <> 'array' THEN
            RAISE EXCEPTION 'relation_path must be an array';
        END IF;
        SELECT array_agg(upper(step) ORDER BY i) INTO v_via
        FROM jsonb_array_elements_text(p_opts->'relation_path') WITH ORDINALITY a(step,i);
        IF COALESCE(cardinality(v_via),0) NOT BETWEEN 1 AND 3 OR EXISTS (
            SELECT FROM unnest(v_via) t(x) WHERE x IS NULL OR x !~ '^[+-][A-Z][A-Z0-9_]{0,63}$'
        ) THEN RAISE EXCEPTION 'Expected 1 to 3 directed steps such as -FOUNDED or +WORKS_AT'; END IF;
        v_anchors := ARRAY[lower(btrim(p_query_text))];
        v_step := v_via[cardinality(v_via)];
        v_via := v_via[1:cardinality(v_via)-1];
        v_direction := CASE left(v_step,1) WHEN '+' THEN 'outgoing' ELSE 'incoming' END;
        v_relations := ARRAY[substr(v_step,2)];
    ELSIF cardinality(v_anchors) = 1 THEN
        v_nested := regexp_match(v_anchors[1], '^(?:the )?(founder|owner|manager|employer|advisor) of (.+)$');
        IF v_nested IS NOT NULL THEN
            v_anchors := ARRAY[v_nested[2]];
            v_via := ARRAY[CASE v_nested[1] WHEN 'founder' THEN '-FOUNDED'
                WHEN 'owner' THEN '-OWNS' WHEN 'manager' THEN '-MANAGES'
                WHEN 'employer' THEN '+WORKS_AT' ELSE '-ADVISES' END];
        END IF;
    END IF;
    SELECT symbol, action, qualifier INTO v_symbol, v_action, v_qualifier FROM mind._code_query(p_query_text);
    IF p_opts ? 'relation_path' THEN
        v_symbol := NULL;
        v_action := NULL;
    END IF;
    IF v_symbol IS NOT NULL THEN v_intent := 'code'; END IF;

    -- For code references, a literal match for the entire question must
    -- contain the symbol. Scan once for the broader pattern and recheck both
    -- exact predicates below. Escaped queries can have different semantics.
    IF v_action IN ('caller','reference','import') AND strpos(p_query_text, v_symbol) > 0
       AND strpos(p_query_text, chr(92)) = 0 THEN
        v_lookup := '%' || v_symbol || '%';
    END IF;
    IF btrim(p_query_text) <> '' THEN
        v_terms := websearch_to_tsquery('english', p_query_text);
    END IF;
    IF v_local AND NOT v_context AND v_anchors IS NULL AND v_symbol IS NULL
       AND p_query_embedding IS NULL THEN
        v_parts := mind._query_parts(p_query_text);
    END IF;

    IF p_query_embedding IS NOT NULL THEN
        BEGIN
            PERFORM set_config('hnsw.iterative_scan', 'relaxed_order', true);
        EXCEPTION WHEN undefined_object THEN
            NULL;
        END;
    END IF;

    WITH RECURSIVE
    live_sources AS (
        SELECT s.id, s.owner_id, s.uri, s.source_kind, s.mime_type, s.title, s.trust, s.aliases, s.updated_at
        FROM mind.sources s
        WHERE s.tenant_id = v_tenant AND s.namespace = v_namespace
          AND (v_owner IS NULL OR s.owner_id IS NULL OR s.owner_id = v_owner)
          AND s.deleted_at IS NULL
          AND (NOT v_context OR mind.source_eligible(s))
          AND ((NOT v_context AND NOT p_opts ? 'project_id') OR s.metadata->>'project_id' IS NOT DISTINCT FROM p_opts->>'project_id')
          AND (v_source_kind IS NULL OR s.source_kind = v_source_kind)
          AND NOT (s.uri ^@ ANY(v_excluded_prefixes))
          AND (v_local_access OR mind.can_access_uri(s.uri))
          AND (
              v_scope = 'all'
              OR (v_scope = 'shared'  AND s.owner_id IS NULL)
              OR (v_scope = 'private' AND s.owner_id IS NOT NULL AND s.owner_id = v_owner)
          )
    ),
    -- Resolve both ends through the same visible source set. A source edge
    -- identifies a URI in its owner scope, not every private copy of the URI.
    anchors AS (
        SELECT DISTINCT s.uri, s.owner_id, a.name
        FROM unnest(v_anchors) a(name)
        JOIN live_sources s ON a.name IN (
            lower(s.uri), lower(s.title), lower(regexp_replace(s.uri, '^.*/', ''))
        ) OR a.name = ANY(SELECT lower(alias) FROM unnest(s.aliases) alias)
    ),
    -- Every bridge must pass the same visibility checks as the endpoints.
    -- Limit fan-out per bridge and forbid cycles, including back to the seed.
    walk AS (
        SELECT a.name, a.uri AS origin, a.uri, a.owner_id, ARRAY[a.uri] AS visited,
               '[]'::jsonb AS links, 0 AS depth, 'Infinity'::float AS weight
        FROM anchors a
        UNION ALL
        SELECT w.name, w.origin, step.uri, w.owner_id, w.visited || step.uri,
               w.links || jsonb_build_object('anchor', w.uri, 'relation', step.rel_type, 'target', step.uri),
               w.depth + 1, LEAST(w.weight, step.weight)
        FROM walk w
        CROSS JOIN LATERAL (
            SELECT s.uri, e.rel_type, e.weight
            FROM mind.edges e JOIN live_sources s
              ON s.uri = CASE WHEN e.src_id = w.uri THEN e.dst_id ELSE e.src_id END
             AND s.owner_id IS NOT DISTINCT FROM w.owner_id
            WHERE e.tenant_id = v_tenant AND e.namespace = v_namespace
              AND e.owner_id IS NOT DISTINCT FROM w.owner_id
              AND e.src_type = 'source' AND e.dst_type = 'source'
              AND e.rel_type = substr(v_via[w.depth + 1],2)
              AND CASE left(v_via[w.depth + 1],1) WHEN '+' THEN e.src_id ELSE e.dst_id END = w.uri
              AND e.valid_from <= now() AND (e.valid_until IS NULL OR e.valid_until > now())
              AND NOT s.uri = ANY(w.visited)
            ORDER BY e.weight DESC, s.uri LIMIT 32
        ) step
        WHERE w.depth < cardinality(v_via)
    ),
    neighbors AS (
        SELECT a.name, a.origin AS anchor_uri, a.uri AS last_uri, a.links, a.visited, e.owner_id, e.rel_type, LEAST(e.weight, a.weight) AS weight,
               CASE WHEN e.src_id = a.uri THEN e.dst_id ELSE e.src_id END AS uri
        FROM walk a
        JOIN mind.edges e ON e.tenant_id = v_tenant AND e.namespace = v_namespace
          AND e.owner_id IS NOT DISTINCT FROM a.owner_id
          AND e.src_type = 'source' AND e.dst_type = 'source'
          AND a.depth = cardinality(v_via) AND e.src_id <> e.dst_id
          AND ((v_direction <> 'outgoing' AND e.dst_id = a.uri)
            OR (v_direction <> 'incoming' AND e.src_id = a.uri))
          AND (v_relations IS NULL OR e.rel_type = ANY(v_relations))
          AND e.valid_from <= now() AND (e.valid_until IS NULL OR e.valid_until > now())
    ),
    graph_arm AS (
        SELECT s.id AS source_id, min(n.weight) AS weight,
               jsonb_agg(link ORDER BY n.anchor_uri, n.last_uri, n.rel_type, ord) AS links
        FROM neighbors n
        JOIN live_sources s ON s.uri = n.uri AND s.owner_id IS NOT DISTINCT FROM n.owner_id
        CROSS JOIN LATERAL jsonb_array_elements(n.links || jsonb_build_object(
            'anchor', n.last_uri, 'relation', n.rel_type, 'target', n.uri
        )) WITH ORDINALITY AS path(link,ord)
        WHERE v_anchors IS NOT NULL AND NOT s.uri = ANY(n.visited)
        GROUP BY s.id
        HAVING count(DISTINCT n.name) = cardinality(v_anchors)
           AND count(DISTINCT n.anchor_uri) >= cardinality(v_anchors)
    ),
    -- Find function bodies once via the tenant/symbol index, then resolve
    -- outgoing calls only from bodies in visible sources.
    callee_bodies AS MATERIALIZED (
        SELECT c.source_id, c.language, c.content
        FROM mind.source_chunks c
        WHERE v_action = 'callee' AND c.tenant_id = v_tenant
          AND lower(c.symbol_name) = lower(v_symbol)
          AND (v_language IS NULL OR c.language = v_language)
          AND (v_modality IS NULL OR c.modality = v_modality)
    ),
    callees AS MATERIALIZED (
        SELECT DISTINCT (m.names)[1] AS name, s.owner_id, c.language
        FROM live_sources s
        JOIN callee_bodies c ON c.source_id = s.id
        CROSS JOIN LATERAL regexp_matches(mind._code_body(c.content), '\m([a-zA-Z_][a-zA-Z_0-9]{1,127})\s*\(', 'g') AS m(names)
        WHERE s.source_kind = 'code'
          AND lower((m.names)[1]) <> lower(v_symbol)
          AND (m.names)[1] NOT IN ('if','for','while','switch','catch','return','function','match')
        ORDER BY 1, 2, 3 LIMIT 128
    ),
    -- Keep the text predicates together so the GIN indexes can be combined
    -- before the join to live_sources. The symbol index leads with tenant_id.
    text_candidates AS MATERIALIZED (
        SELECT sc.tenant_id, sc.id, sc.source_id, sc.chunk_index, sc.content, sc.line_start, sc.line_end,
               sc.language, sc.symbol_name, sc.symbol_kind, sc.modality, sc.search_vector
        FROM mind.source_chunks sc
        WHERE sc.chunk_index >= 0 AND v_terms IS NOT NULL
          AND (v_language IS NULL OR sc.language = v_language)
          AND (v_modality IS NULL OR sc.modality = v_modality)
          AND (
              sc.search_vector @@ v_terms
              OR (v_parts IS NOT NULL AND sc.search_vector @@ ANY(v_parts))
              OR CASE WHEN v_ascii_scan AND sc.language IS NOT NULL AND length(sc.content)=octet_length(sc.content)
                 THEN sc.content COLLATE "C" ILIKE COALESCE(v_lookup,v_pattern)
                 ELSE sc.content ILIKE COALESCE(v_lookup, v_pattern) END
              OR (v_lookup IS NULL AND v_action IN ('caller','reference','import')
                  AND sc.content ILIKE '%' || v_symbol || '%')
              OR (sc.tenant_id = v_tenant AND sc.symbol_name IS NOT NULL
                  AND lower(sc.symbol_name) = lower(btrim(p_query_text)))
          )
    ),
    code_candidates AS MATERIALIZED (
        SELECT c.id, c.source_id, c.chunk_index, c.symbol_name, c.language, c.modality, c.content
        FROM mind.source_chunks c
        WHERE v_action = 'definition' AND c.tenant_id = v_tenant
          AND lower(c.symbol_name) = lower(v_symbol)
        UNION ALL
        SELECT c.id, c.source_id, c.chunk_index, c.symbol_name, c.language, c.modality, c.content
        FROM text_candidates c
        WHERE v_action IN ('caller','reference','import') AND c.tenant_id = v_tenant
          -- The final identifier regexp already checks literal underscores.
          AND (v_action<>'import' OR c.content ILIKE '%' || replace(v_symbol, '_', '\_') || '%')
          AND lower(c.symbol_name) IS DISTINCT FROM lower(v_symbol)
        UNION ALL
        SELECT c.id, c.source_id, c.chunk_index, c.symbol_name, c.language, c.modality, c.content
        FROM callees d JOIN mind.source_chunks c
          ON lower(c.symbol_name) = lower(d.name) AND c.symbol_name = d.name
          AND c.language IS NOT DISTINCT FROM d.language
          AND c.owner_id IS NOT DISTINCT FROM d.owner_id
        WHERE v_action = 'callee' AND c.tenant_id = v_tenant
    ),
    qualifiers AS MATERIALIZED (
        SELECT source_id, language, min(chunk_index) AS first_chunk
        FROM mind.source_chunks
        WHERE v_qualifier IS NOT NULL AND tenant_id = v_tenant
          AND lower(symbol_name) = lower(v_qualifier)
        GROUP BY source_id, language
    ),
    -- Strip comments once per surviving candidate, including references
    -- that need both the call and the bare-identifier matcher.
    bodies AS MATERIALIZED (
        SELECT c.id, c.source_id, c.chunk_index, c.symbol_name,
          CASE WHEN v_action IN ('import','caller','reference') THEN mind._code_body(c.content) END AS body
        FROM code_candidates c
        LEFT JOIN qualifiers q ON q.source_id = c.source_id AND q.language = c.language
        WHERE (v_language IS NULL OR c.language = v_language)
          AND (v_modality IS NULL OR c.modality = v_modality)
          AND (v_qualifier IS NULL OR q.first_chunk <= c.chunk_index)
          -- Reject substring-only hits before stripping comments. A comment
          -- can separate an identifier and parenthesis across lines.
          AND (v_action NOT IN ('caller','reference') OR
            (c.content ~* ('\m' || v_symbol || '\M') AND
             (v_action='reference' OR c.content ~* ('\m' || v_symbol || '\s*\(')
               OR c.content ~ '(//|#|--|/\*)')))
    ),
    code_matches AS MATERIALIZED (
        SELECT c.id, c.source_id, c.chunk_index,
            CASE
                WHEN v_action = 'callee' THEN 'code_dependency'
                WHEN v_action = 'definition' AND lower(c.symbol_name) = lower(v_symbol) THEN 'code_definition'
                WHEN v_action = 'import' AND c.body ~* ('\m(import|from|require|use)\M[^\n]*\m' || v_symbol || '\M') THEN 'code_dependency'
                WHEN v_action IN ('caller','reference') AND c.body ~* ('\m' || v_symbol || '\s*\(') THEN 'code_call'
                WHEN v_action = 'reference' AND c.body ~* ('\m' || v_symbol || '\M') THEN 'code_reference'
            END AS kind
        FROM bodies c
    ),
    -- Reduce to one match per source before joining the visible code sources
    -- in fused. No global limit is applied until visibility has been checked.
    code_arm AS (
        SELECT DISTINCT ON (source_id) source_id, id, kind
        FROM code_matches WHERE kind IS NOT NULL
        ORDER BY source_id, (kind = 'code_call') DESC, chunk_index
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
          AND (v_model IS NULL OR sc.embedding_model = v_model)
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
    fts_best AS (
        SELECT DISTINCT ON (sc.source_id)
            sc.source_id, sc.id AS chunk_id, sc.chunk_index, sc.content AS chunk_text,
            sc.line_start, sc.line_end, sc.language, sc.symbol_name, sc.symbol_kind, sc.modality,
            ls.uri, ls.owner_id,
            strpos(lower(ls.title), lower(btrim(p_query_text))) > 0 AS title_match,
            GREATEST(
                CASE WHEN sc.search_vector @@ v_terms
                     THEN ts_rank_cd(sc.search_vector, v_terms)
                     ELSE 0.0 END,
                CASE WHEN sc.content ILIKE v_pattern
                     THEN 0.05 + word_similarity(btrim(p_query_text), sc.content) * 0.1
                     ELSE 0.0 END,
                CASE WHEN sc.symbol_name IS NOT NULL AND lower(sc.symbol_name) = lower(btrim(p_query_text))
                     THEN 2.0 ELSE 0.0 END
            ) AS fts_score
        FROM text_candidates sc
        JOIN live_sources ls ON ls.id = sc.source_id
        WHERE sc.tenant_id = v_tenant
          AND (v_action IS NULL OR v_action NOT IN ('caller','reference','import')
               OR sc.search_vector @@ v_terms
               OR sc.content ILIKE v_pattern
               OR lower(sc.symbol_name) = lower(btrim(p_query_text)))
        ORDER BY sc.source_id, fts_score DESC, sc.chunk_index
    ),
    fts_arm AS (
        -- A random source UUID must not decide which tied page wins RRF.
        SELECT *, row_number() OVER (
            ORDER BY fts_score DESC, title_match DESC NULLS LAST, uri, owner_id
        ) AS rnk
        FROM fts_best
        ORDER BY rnk
        LIMIT v_limit * 4
    ),
    -- Only unambiguous short names can trigger automatic context.
    context_aliases AS (
        SELECT lower(a.name) AS name, min(s.id::text)::uuid AS source_id
        FROM live_sources s
        CROSS JOIN LATERAL unnest(s.aliases || CASE
            WHEN s.title ~ '^[[:upper:]][[:alpha:]-]+ [[:upper:]][[:alpha:]-]{4,}$'
            THEN ARRAY[split_part(s.title,' ',2)] ELSE ARRAY[]::text[] END) a(name)
        WHERE v_context AND strpos(lower(p_query_text), lower(a.name)) > 0
        GROUP BY lower(a.name) HAVING count(DISTINCT s.id) = 1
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
                    ls.updated_at DESC, ls.uri, ls.owner_id
            ) AS rnk
        FROM live_sources ls
        WHERE btrim(COALESCE(p_query_text, '')) <> ''
          AND (
              (NOT v_context AND cardinality(ls.aliases) > 0 AND lower(p_query_text) = ANY(SELECT lower(a) FROM unnest(ls.aliases) a))
              OR lower(ls.title) = lower(p_query_text)
              OR lower(ls.uri) = lower(p_query_text)
              OR (v_context AND mind._mentions(p_query_text, ls.title,
                  ARRAY(SELECT ca.name FROM context_aliases ca WHERE ca.source_id = ls.id)))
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
            COALESCE(cc.id, v.chunk_id, f.chunk_id, first_c.id) AS chunk_id,
            COALESCE(cc.chunk_index, v.chunk_index, f.chunk_index, first_c.chunk_index) AS chunk_index,
            COALESCE(cc.content, v.chunk_text, f.chunk_text, first_c.content) AS snippet,
            COALESCE(cc.line_start, v.line_start, f.line_start, first_c.line_start) AS line_start,
            COALESCE(cc.line_end, v.line_end, f.line_end, first_c.line_end) AS line_end,
            COALESCE(cc.language, v.language, f.language, first_c.language) AS language,
            CASE WHEN cc.id IS NOT NULL THEN cc.symbol_name ELSE COALESCE(v.symbol_name, f.symbol_name, first_c.symbol_name) END AS symbol_name,
            CASE WHEN cc.id IS NOT NULL THEN cc.symbol_kind ELSE COALESCE(v.symbol_kind, f.symbol_kind, first_c.symbol_kind) END AS symbol_kind,
            COALESCE(cc.modality, v.modality, f.modality, first_c.modality, 'text') AS modality,
            v.cosine,
            mind.source_boost_factor(ls.uri, v_intent) AS source_boost,
            g.links AS graph_links,
            (
                COALESCE(1.0 / (v_rrf_k + v.rnk), 0.0)
                + COALESCE(1.0 / (v_rrf_k + f.rnk), 0.0)
                + COALESCE(1.2 / (v_rrf_k + n.rnk), 0.0)
                + CASE WHEN ca.kind = 'code_reference' THEN 0.035
                       WHEN ca.kind IS NOT NULL THEN 0.06 ELSE 0 END
                + COALESCE((1.0 + g.weight) / (v_rrf_k + 1), 0.0)
            )
            * (0.70 + 0.30 * mind._trust_weight(ls.trust))
            * mind.source_boost_factor(ls.uri, v_intent)
            * (CASE WHEN v_intent = 'code' AND ls.source_kind = 'code' THEN 1.25 ELSE 1.0 END) AS final_score,
            CASE
                WHEN g.source_id IS NOT NULL           THEN 'graph_relation'
                WHEN ca.kind IS NOT NULL THEN ca.kind
                WHEN COALESCE(n.is_alias_hit, FALSE)   THEN 'alias_hit'
                WHEN COALESCE(n.is_exact_title, FALSE) THEN 'exact_title_match'
                WHEN v_context AND n.source_id IS NOT NULL THEN 'entity_mention'
                WHEN COALESCE(v.cosine, 0.0) >= 0.80 THEN 'high_vector_match'
                WHEN f.fts_score = 0 THEN 'clause_match'
                WHEN f.fts_score IS NOT NULL           THEN 'keyword_exact'
                ELSE 'weak_semantic'
            END AS evidence_kind
        FROM live_sources ls
        LEFT JOIN vec_arm  v  ON v.source_id  = ls.id
        LEFT JOIN fts_arm  f  ON f.source_id  = ls.id
        LEFT JOIN name_arm n  ON n.source_id  = ls.id
        LEFT JOIN code_arm ca ON ca.source_id = ls.id AND ls.source_kind = 'code'
        LEFT JOIN mind.source_chunks cc ON cc.id = ca.id
        LEFT JOIN graph_arm g ON g.source_id = ls.id
        LEFT JOIN LATERAL (
            SELECT id, chunk_index, content, line_start, line_end, language, symbol_name, symbol_kind, modality
            FROM mind.source_chunks
            WHERE source_id = ls.id AND chunk_index >= 0
              AND v.chunk_id IS NULL AND f.chunk_id IS NULL AND (n.source_id IS NOT NULL OR g.source_id IS NOT NULL)
              AND (v_language IS NULL OR language = v_language)
              AND (v_modality IS NULL OR modality = v_modality)
            ORDER BY chunk_index ASC
            LIMIT 1
        ) first_c ON true
        WHERE (NOT v_context OR mind.screen(coalesce(cc.content,v.chunk_text,f.chunk_text,first_c.content)) IS NULL)
          AND (ca.id IS NOT NULL OR v.source_id IS NOT NULL OR f.source_id IS NOT NULL
               OR n.source_id IS NOT NULL OR g.source_id IS NOT NULL)
          AND (NOT COALESCE(p_opts ? 'relation_path',false) OR g.source_id IS NOT NULL)
          AND (NOT v_context OR NOT (COALESCE((p_opts->'seen_uris') ? ls.uri, false)
               OR coalesce(p_opts->'seen_ids','[]') ? ls.id::text
               OR coalesce(coalesce(p_opts->'seen_ids','[]') ? coalesce(cc.id,v.chunk_id,f.chunk_id,first_c.id)::text,false)))
          AND (ca.id IS NOT NULL OR v.source_id IS NOT NULL OR f.source_id IS NOT NULL
               OR first_c.id IS NOT NULL
               OR (n.source_id IS NOT NULL AND v_language IS NULL AND v_modality IS NULL))
        ORDER BY (g.source_id IS NOT NULL) DESC, final_score DESC, ls.uri, ls.owner_id
        LIMIT v_pool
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
        'evidence_kind', evidence_kind,
        'graph_links', COALESCE(graph_links, '[]'::jsonb)
    ) ORDER BY (graph_links IS NOT NULL) DESC, final_score DESC, uri, owner_id), '[]'::jsonb)
    INTO v_results
    FROM fused;
    v_results := mind._rank_hits(p_query_text, v_results, p_opts, v_limit);
    -- Expand only final hits. Preserve the winning passage, ordering and citations.
    -- Budget just the two adjacent passages, estimated at three characters/token.
    SELECT COALESCE(jsonb_agg(hit || jsonb_build_object(
        'heading_path', CASE WHEN v_context AND mind.screen(array_to_string(c.heading_path,' ')) IS NOT NULL THEN '{}' ELSE COALESCE(c.heading_path, '{}') END,
        'depth', COALESCE(c.depth, 0),
        'parent_chunk_id', c.parent_chunk_id,
        'context_chunks', COALESCE(neighbors.items, '[]'::jsonb)
    ) ORDER BY ord), '[]'::jsonb)
    INTO v_results
    FROM jsonb_array_elements(v_results) WITH ORDINALITY AS h(hit, ord)
    LEFT JOIN mind.source_chunks c ON c.id = (hit->>'chunk_id')::uuid
    LEFT JOIN LATERAL (
        SELECT jsonb_agg(jsonb_build_object(
            'chunk_id', n.id, 'chunk_index', n.chunk_index,
            'line_start', n.line_start, 'line_end', n.line_end, 'snippet', n.content
        ) ORDER BY n.chunk_index) AS items
        FROM (
            SELECT sc.id, sc.chunk_index, sc.line_start, sc.line_end, sc.content,
                   sum((length(sc.content) + 2) / 3) OVER (
                ORDER BY length(sc.content), sc.chunk_index
            ) AS tokens
            FROM mind.source_chunks sc
            WHERE (NOT v_context OR mind.screen(sc.content) IS NULL) AND v_context_tokens > 0 AND c.modality = 'text'
              AND hit->>'source_kind' <> 'conversation'
              AND sc.source_id = c.source_id AND sc.modality = 'text'
              AND sc.parent_chunk_id IS NOT DISTINCT FROM c.parent_chunk_id
              AND sc.chunk_index >= 0 AND sc.chunk_index IN (c.chunk_index - 1, c.chunk_index + 1)
        ) n WHERE n.tokens <= v_context_tokens
    ) neighbors ON true;

    RETURN jsonb_build_object(
        'query', p_query_text,
        'intent', v_intent,
        'mode', CASE
            WHEN p_query_embedding IS NOT NULL THEN 'hybrid'
            ELSE 'keyless_lexical'
        END,
        'local_rerank', v_local, 'context', v_context,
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
        'heading_path', sc.heading_path,
        'parent_chunk_id', sc.parent_chunk_id,
        'depth', sc.depth,
        'snippet', sc.content
    ) ORDER BY (lower(sc.symbol_name) = lower(p_symbol)) DESC, s.uri ASC, sc.line_start ASC), '[]'::jsonb)
    FROM (
        SELECT sc.*, s.uri
        FROM mind.source_chunks sc
        JOIN mind.sources s ON s.id = sc.source_id
        WHERE s.namespace = COALESCE(NULLIF(btrim(p_namespace), ''), 'default')
          AND s.tenant_id = mind.current_tenant()
          AND (mind.current_owner() IS NULL OR s.owner_id IS NULL OR s.owner_id = mind.current_owner())
          AND s.deleted_at IS NULL
          AND NOT mind.is_source_excluded(s.uri)
          AND mind.can_access_namespace(s.namespace)
          AND mind.can_access_uri(s.uri)
          AND sc.symbol_name IS NOT NULL
          AND starts_with(lower(sc.symbol_name), lower(btrim(p_symbol)))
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
          AND valid_from <= now()
          AND (valid_until IS NULL OR valid_until > now())
    ),
    edges_live AS (
        SELECT e.src_type, e.src_id, e.dst_type, e.dst_id, e.rel_type, e.weight
        FROM mind.edges e
        WHERE e.namespace = p_namespace
          AND e.valid_from <= now()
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
    ) ORDER BY m.valid_from DESC, m.id), '[]'::jsonb)
    FROM (
        SELECT mem.id, mem.type, mem.title, mem.content, mem.valid_from, mem.valid_until,
               history.posterior_confidence AS confidence
        FROM mind.memories mem
        -- A backdated claim is only known once it has a recorded confidence.
        JOIN LATERAL (
            SELECT ev.posterior_confidence
            FROM mind.belief_events ev
            WHERE ev.tenant_id = mem.tenant_id AND ev.memory_id = mem.id
              AND ev.namespace = mem.namespace AND ev.recorded_at <= p_at
              AND ev.applied AND ev.posterior_confidence IS NOT NULL
            ORDER BY ev.recorded_at DESC, ev.id DESC
            LIMIT 1
        ) history ON TRUE
        WHERE mem.namespace = p_namespace
          AND mind.can_access_namespace(mem.namespace)
          AND mem.deleted_at IS NULL
          AND mem.valid_from <= p_at
          AND (mem.valid_until IS NULL OR mem.valid_until > p_at)
        ORDER BY mem.valid_from DESC, mem.id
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
      AND e.valid_from <= now() AND (e.valid_until IS NULL OR e.valid_until > now())
      AND ma.valid_from <= now() AND (ma.valid_until IS NULL OR ma.valid_until > now())
      AND mb.valid_from <= now() AND (mb.valid_until IS NULL OR mb.valid_until > now())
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
        'source_chunks', (SELECT count(*) FROM mind.source_chunks sc JOIN mind.sources s ON s.id = sc.source_id WHERE s.namespace = p_namespace AND s.deleted_at IS NULL AND sc.chunk_index >= 0),
        'active_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'active'
                            AND deleted_at IS NULL AND valid_from <= now() AND (valid_until IS NULL OR valid_until > now())),
        'superseded_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'superseded' AND deleted_at IS NULL),
        'archived_memories', (SELECT count(*) FROM mind.memories WHERE namespace = p_namespace AND status = 'archived' AND deleted_at IS NULL),
        'edges', (SELECT count(*) FROM mind.edges WHERE namespace = p_namespace),
        'belief_events', (SELECT count(*) FROM mind.belief_events WHERE namespace = p_namespace),
        'pending_embeddings', (SELECT count(*) FROM mind.embedding_queue WHERE status = 'pending')
    );
$$;
