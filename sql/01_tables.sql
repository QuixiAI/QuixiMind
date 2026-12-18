-- ============================================================================
-- QuixiMind — 01: Core Tables (Every table carries tenant_id for strict RLS)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Configuration (per-tenant tunable parameters; falls back to function defaults)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.config (
    tenant_id   TEXT NOT NULL DEFAULT mind.current_tenant(),
    key         TEXT NOT NULL,
    value       JSONB NOT NULL,
    description TEXT,
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, key)
);

-- Seed baseline defaults for the 'default' tenant
INSERT INTO mind.config (tenant_id, key, value, description) VALUES
    ('default', 'schema.version',            '"0.3.0"'::jsonb,  'QuixiMind SQL ABI version (RLS + PGLite + Code/Multimodal + Intent + ACL)'),
    ('default', 'embedding.dimension',       '768'::jsonb,      'Vector dimension for source_chunks and memories'),
    ('default', 'belief.support_rate',       '0.35'::jsonb,     'Fraction of remaining doubt closed by independent supporting evidence'),
    ('default', 'belief.contradict_rate',    '0.35'::jsonb,     'Fraction of current confidence removed by independent contradicting evidence'),
    ('default', 'belief.confidence_floor',   '0.05'::jsonb,     'Minimum confidence floor (eroded, never silently zeroed)'),
    ('default', 'belief.confidence_ceiling', '0.99'::jsonb,     'Maximum confidence ceiling (never absolute certainty)'),
    ('default', 'recall.rrf_k',              '60'::jsonb,       'Reciprocal Rank Fusion constant k'),
    ('default', 'recall.soft_delete_hours',  '72'::jsonb,       'Default retention window before soft-deleted rows become purge-eligible'),
    ('default', 'search.source_boosts',      '{"docs/": 1.25, "wiki/": 1.25, "concepts/": 1.20, "src/": 1.10, "daily/": 0.85, "archive/": 0.50}'::jsonb, 'URI-prefix multipliers applied during source search (bypassed for temporal queries)'),
    ('default', 'search.exclude_prefixes',   '[".raw/", "attachments/", "tmp/"]'::jsonb, 'URI prefixes hard-excluded from default source search')
ON CONFLICT (tenant_id, key) DO NOTHING;

-- ----------------------------------------------------------------------------
-- Owner Directory (non-blocking lookup table for agents, users, roles, teams)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.owners (
    tenant_id   TEXT NOT NULL DEFAULT mind.current_tenant(),
    id          TEXT NOT NULL CHECK (btrim(id) <> ''),
    kind        TEXT NOT NULL DEFAULT 'agent'
                CHECK (kind IN ('agent', 'user', 'role', 'team', 'service')),
    name        TEXT NOT NULL DEFAULT '',
    description TEXT NOT NULL DEFAULT '',
    active      BOOLEAN NOT NULL DEFAULT TRUE,
    metadata    JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, id)
);

-- ----------------------------------------------------------------------------
-- Layer 1: Verbatim Sources & Chunks (The Filing Cabinet)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.sources (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id      TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id       TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    namespace      TEXT NOT NULL DEFAULT 'default',
    uri            TEXT NOT NULL,
    source_kind    TEXT NOT NULL DEFAULT 'markdown'
                   CHECK (source_kind IN ('markdown', 'code', 'image', 'text', 'conversation')),
    mime_type      TEXT,
    title          TEXT NOT NULL DEFAULT '',
    content        TEXT NOT NULL,
    content_hash   TEXT NOT NULL,
    trust          mind.trust_tier NOT NULL DEFAULT 'verified_doc',
    aliases        TEXT[] NOT NULL DEFAULT '{}',
    media_metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
    metadata       JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at     TIMESTAMPTZ,
    UNIQUE (tenant_id, id),
    UNIQUE NULLS NOT DISTINCT (tenant_id, owner_id, namespace, uri)
);

CREATE TABLE IF NOT EXISTS mind.source_chunks (
    id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id             TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id              TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    source_id             UUID NOT NULL,
    chunk_index           INT NOT NULL,
    content               TEXT NOT NULL,
    content_hash          TEXT NOT NULL,
    line_start            INT,
    line_end              INT,
    -- Code & multimodal metadata (nullable for plain markdown chunks)
    language              TEXT,
    symbol_name           TEXT,
    symbol_kind           TEXT,
    modality              TEXT NOT NULL DEFAULT 'text'
                          CHECK (modality IN ('text', 'image')),
    search_vector         TSVECTOR GENERATED ALWAYS AS (
                              to_tsvector('english', COALESCE(symbol_name, '') || ' ' || content)
                          ) STORED,
    embedding             vector(768) CHECK (embedding IS NULL OR vector_norm(embedding) > 0),
    embedding_model       TEXT,
    embedding_status      TEXT NOT NULL DEFAULT 'pending'
                          CHECK (embedding_status IN ('pending', 'in_progress', 'embedded', 'failed', 'skipped')),
    embedded_at           TIMESTAMPTZ,
    metadata              JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (tenant_id, id),
    UNIQUE (source_id, chunk_index),
    FOREIGN KEY (tenant_id, source_id) REFERENCES mind.sources(tenant_id, id) ON DELETE CASCADE
);

-- Existing installations have only leaves (chunk_index >= 0).
ALTER TABLE mind.source_chunks
    ADD COLUMN IF NOT EXISTS parent_chunk_id UUID,
    ADD COLUMN IF NOT EXISTS depth INT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS heading_path TEXT[] NOT NULL DEFAULT '{}';

-- A parent must belong to the same source, including for direct SQL writers.
CREATE UNIQUE INDEX IF NOT EXISTS idx_source_chunks_source_id_id ON mind.source_chunks (source_id, id);
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_constraint WHERE conrelid = 'mind.source_chunks'::regclass
                   AND conname = 'source_chunks_parent_fk') THEN
        ALTER TABLE mind.source_chunks ADD CONSTRAINT source_chunks_parent_fk
            FOREIGN KEY (source_id, parent_chunk_id) REFERENCES mind.source_chunks (source_id, id);
    END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- Layer 2: Typed Cognitive Memories (Bitemporal, Calibrated, Compression-Native)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.memories (
    id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id             TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id              TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    namespace             TEXT NOT NULL DEFAULT 'default',
    type                  mind.memory_type NOT NULL DEFAULT 'semantic',
    status                mind.memory_status NOT NULL DEFAULT 'active',
    title                 TEXT,
    content               TEXT NOT NULL,
    aliases               TEXT[] NOT NULL DEFAULT '{}',
    search_vector         TSVECTOR GENERATED ALWAYS AS (
                              to_tsvector('english', COALESCE(title, '') || ' ' || content)
                          ) STORED,

    -- Optional pgvector embedding (NULL = keyless lexical+graph mode works cleanly)
    embedding             vector(768) CHECK (embedding IS NULL OR vector_norm(embedding) > 0),
    embedding_model       TEXT,
    embedding_status      TEXT NOT NULL DEFAULT 'pending'
                          CHECK (embedding_status IN ('pending', 'in_progress', 'embedded', 'failed', 'skipped')),
    embedded_at           TIMESTAMPTZ,

    -- Epistemic & provenance fields
    confidence            FLOAT NOT NULL DEFAULT 0.60
                          CHECK (confidence >= 0.0 AND confidence <= 1.0),
    importance            FLOAT NOT NULL DEFAULT 0.50
                          CHECK (importance >= 0.0 AND importance <= 1.0),
    trust                 mind.trust_tier NOT NULL DEFAULT 'user_direct',
    source_refs           JSONB NOT NULL DEFAULT '[]'::jsonb,
    contradicting_refs    JSONB NOT NULL DEFAULT '[]'::jsonb,

    -- Bitemporal validity & supersession
    valid_from            TIMESTAMPTZ NOT NULL DEFAULT now(),
    valid_until           TIMESTAMPTZ,
    superseded_by         UUID,

    -- Compression-native retention (strength is computed on read, never mass-written)
    decay_rate            FLOAT NOT NULL DEFAULT 0.01 CHECK (decay_rate >= 0.0),
    reinforcement_count   INT NOT NULL DEFAULT 0,
    last_reinforced_at    TIMESTAMPTZ,
    fidelity              FLOAT NOT NULL DEFAULT 1.0
                          CHECK (fidelity >= 0.0 AND fidelity <= 1.0),

    -- Lifecycle & soft delete
    metadata              JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    deleted_at            TIMESTAMPTZ,

    UNIQUE (tenant_id, id),
    FOREIGN KEY (tenant_id, superseded_by) REFERENCES mind.memories(tenant_id, id) ON DELETE SET NULL (superseded_by),
    CONSTRAINT memories_valid_time_order CHECK (valid_until IS NULL OR valid_until >= valid_from),
    CONSTRAINT memories_no_self_supersede CHECK (superseded_by IS NULL OR superseded_by <> id)
);

-- Link memories back to verbatim Layer 1 source chunks
CREATE TABLE IF NOT EXISTS mind.memory_sources (
    tenant_id   TEXT NOT NULL DEFAULT mind.current_tenant(),
    memory_id   UUID NOT NULL,
    source_id   UUID NOT NULL,
    chunk_id    UUID,
    role        TEXT NOT NULL DEFAULT 'evidence'
                CHECK (role IN ('evidence', 'origin', 'corroboration', 'contradiction')),
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, memory_id, source_id, role),
    FOREIGN KEY (tenant_id, memory_id) REFERENCES mind.memories(tenant_id, id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id, source_id) REFERENCES mind.sources(tenant_id, id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id, chunk_id)  REFERENCES mind.source_chunks(tenant_id, id) ON DELETE SET NULL (chunk_id)
);

-- ----------------------------------------------------------------------------
-- Layer 3: Relational Knowledge Graph (No Apache AGE required)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.edges (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id   TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id    TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    namespace   TEXT NOT NULL DEFAULT 'default',
    src_type    TEXT NOT NULL DEFAULT 'memory',
    src_id      TEXT NOT NULL,
    rel_type    TEXT NOT NULL,
    dst_type    TEXT NOT NULL DEFAULT 'memory',
    dst_id      TEXT NOT NULL,
    weight      FLOAT NOT NULL DEFAULT 1.0 CHECK (weight >= 0.0),
    valid_from  TIMESTAMPTZ NOT NULL DEFAULT now(),
    valid_until TIMESTAMPTZ,
    origin_id   UUID,
    properties  JSONB NOT NULL DEFAULT '{}'::jsonb,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (tenant_id, owner_id, namespace, src_type, src_id, rel_type, dst_type, dst_id)
);

-- Precomputed 1-hop associative neighborhoods for fast warm recall
CREATE TABLE IF NOT EXISTS mind.memory_neighborhoods (
    tenant_id    TEXT NOT NULL DEFAULT mind.current_tenant(),
    memory_id    UUID NOT NULL,
    neighbors    JSONB NOT NULL DEFAULT '[]'::jsonb,
    is_stale     BOOLEAN NOT NULL DEFAULT TRUE,
    computed_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, memory_id),
    FOREIGN KEY (tenant_id, memory_id) REFERENCES mind.memories(tenant_id, id) ON DELETE CASCADE
);

-- ----------------------------------------------------------------------------
-- Layer 3b: Append-Only Audited Belief Ledger & Supersessions
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.belief_events (
    id                   BIGSERIAL PRIMARY KEY,
    tenant_id            TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id             TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    memory_id            UUID NOT NULL,  -- intentionally no FK: audit outlives purges
    namespace            TEXT NOT NULL DEFAULT 'default',
    event_type           TEXT NOT NULL CHECK (event_type IN (
                             'created', 'evidence_supports', 'evidence_contradicts',
                             'superseded', 'compressed', 'forgotten', 'restored', 'purged'
                         )),
    applied              BOOLEAN NOT NULL DEFAULT TRUE,
    reason               TEXT NOT NULL DEFAULT '',
    prior_confidence     FLOAT,
    posterior_confidence FLOAT,
    evidence             JSONB NOT NULL DEFAULT '{}'::jsonb,
    actor                TEXT NOT NULL DEFAULT 'system',
    prior_hash           TEXT,
    state_hash           TEXT NOT NULL CHECK (state_hash ~ '^[0-9a-f]{64}$'),
    recorded_at          TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS mind.memory_supersessions (
    id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id             TEXT NOT NULL DEFAULT mind.current_tenant(),
    superseded_memory_id  UUID NOT NULL,
    replacement_memory_id UUID,
    reason                TEXT NOT NULL CHECK (btrim(reason) <> ''),
    actor                 TEXT NOT NULL DEFAULT 'system',
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (tenant_id, superseded_memory_id)  REFERENCES mind.memories(tenant_id, id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id, replacement_memory_id) REFERENCES mind.memories(tenant_id, id) ON DELETE SET NULL (replacement_memory_id),
    CONSTRAINT supersessions_no_self CHECK (
        replacement_memory_id IS NULL OR replacement_memory_id <> superseded_memory_id
    )
);

-- Deliberate forgetting / compression fidelity receipts
CREATE TABLE IF NOT EXISTS mind.compression_receipts (
    id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id           TEXT NOT NULL DEFAULT mind.current_tenant(),
    summary_memory_id   UUID NOT NULL,
    archived_memory_ids UUID[] NOT NULL,
    fidelity            FLOAT NOT NULL CHECK (fidelity >= 0.0 AND fidelity <= 1.0),
    actor               TEXT NOT NULL DEFAULT 'system',
    notes               TEXT NOT NULL DEFAULT '',
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (tenant_id, summary_memory_id) REFERENCES mind.memories(tenant_id, id) ON DELETE CASCADE
);

-- ----------------------------------------------------------------------------
-- Layer 4: Zero-Copy Working Desk (Session Pointers + Pins, Zero Duplicated Data)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.desk_items (
    id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id        TEXT NOT NULL DEFAULT mind.current_tenant(),
    owner_id         TEXT DEFAULT mind.current_owner(), -- NULL = shared across tenant
    session_id       TEXT NOT NULL,
    target_kind      TEXT NOT NULL CHECK (target_kind IN ('source_chunk', 'memory')),
    source_chunk_id  UUID,
    memory_id        UUID,
    pinned           BOOLEAN NOT NULL DEFAULT FALSE,
    note             TEXT NOT NULL DEFAULT '',
    last_accessed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at       TIMESTAMPTZ DEFAULT now() + interval '24 hours',
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (tenant_id, source_chunk_id) REFERENCES mind.source_chunks(tenant_id, id) ON DELETE CASCADE,
    FOREIGN KEY (tenant_id, memory_id)       REFERENCES mind.memories(tenant_id, id) ON DELETE CASCADE,
    CONSTRAINT desk_items_target_xor CHECK (
        (target_kind = 'source_chunk' AND source_chunk_id IS NOT NULL AND memory_id IS NULL)
        OR (target_kind = 'memory' AND memory_id IS NOT NULL AND source_chunk_id IS NULL)
    )
);

-- ----------------------------------------------------------------------------
-- Layer 5: Language-Agnostic Async Worker Queue (SKIP LOCKED, no RabbitMQ)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS mind.embedding_queue (
    id           BIGSERIAL PRIMARY KEY,
    tenant_id    TEXT NOT NULL DEFAULT mind.current_tenant(),
    target_kind  TEXT NOT NULL CHECK (target_kind IN ('memory', 'source_chunk')),
    target_id    UUID NOT NULL,
    content      TEXT NOT NULL,
    status       TEXT NOT NULL DEFAULT 'pending'
                 CHECK (status IN ('pending', 'in_progress', 'completed', 'failed')),
    attempts     INT NOT NULL DEFAULT 0,
    claimed_at   TIMESTAMPTZ,
    last_error   TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (tenant_id, target_kind, target_id)
);

-- Store the document title separately so workers can apply model-specific prompts.
ALTER TABLE mind.embedding_queue ADD COLUMN IF NOT EXISTS title TEXT;
