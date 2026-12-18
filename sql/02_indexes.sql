-- ============================================================================
-- QuixiMind — 02: Indexes (Tenant-Leading B-trees + HNSW + GIN)
-- ============================================================================

-- Sources & Chunks
CREATE INDEX IF NOT EXISTS idx_sources_tenant_ns_uri
    ON mind.sources (tenant_id, namespace, uri) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_sources_tenant_owner
    ON mind.sources (tenant_id, owner_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_sources_aliases
    ON mind.sources USING GIN (aliases);
CREATE INDEX IF NOT EXISTS idx_source_chunks_tenant_source
    ON mind.source_chunks (tenant_id, source_id, chunk_index);
CREATE INDEX IF NOT EXISTS idx_source_chunks_fts
    ON mind.source_chunks USING GIN (search_vector);
CREATE INDEX IF NOT EXISTS idx_source_chunks_content_trgm
    ON mind.source_chunks USING GIN (content gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_source_chunks_embedding
    ON mind.source_chunks USING hnsw (embedding vector_cosine_ops)
    WHERE embedding IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_source_chunks_embedding_multimodal
    ON mind.source_chunks USING hnsw (embedding_multimodal vector_cosine_ops)
    WHERE embedding_multimodal IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_source_chunks_symbol
    ON mind.source_chunks (tenant_id, lower(symbol_name))
    WHERE symbol_name IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_source_chunks_language
    ON mind.source_chunks (tenant_id, language)
    WHERE language IS NOT NULL;

-- Memories (Vector, FTS, Trigram, Alias, Bitemporal, Lifecycle)
CREATE INDEX IF NOT EXISTS idx_memories_tenant_ns_status_type
    ON mind.memories (tenant_id, namespace, status, type) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_memories_tenant_owner
    ON mind.memories (tenant_id, owner_id) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_memories_embedding
    ON mind.memories USING hnsw (embedding vector_cosine_ops)
    WHERE embedding IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_memories_fts
    ON mind.memories USING GIN (search_vector);
CREATE INDEX IF NOT EXISTS idx_memories_content_trgm
    ON mind.memories USING GIN (content gin_trgm_ops);
CREATE INDEX IF NOT EXISTS idx_memories_title_trgm
    ON mind.memories USING GIN (title gin_trgm_ops) WHERE title IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_memories_aliases
    ON mind.memories USING GIN (aliases);
CREATE INDEX IF NOT EXISTS idx_memories_valid_time
    ON mind.memories (tenant_id, namespace, valid_from, valid_until) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_memories_deleted_at
    ON mind.memories (tenant_id, deleted_at) WHERE deleted_at IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_memories_created_desc
    ON mind.memories (tenant_id, created_at DESC);

-- Relational Graph Edges (bidirectional tenant-scoped B-tree adjacency)
CREATE INDEX IF NOT EXISTS idx_edges_src
    ON mind.edges (tenant_id, namespace, src_type, src_id, rel_type);
CREATE INDEX IF NOT EXISTS idx_edges_dst
    ON mind.edges (tenant_id, namespace, dst_type, dst_id, rel_type);
CREATE INDEX IF NOT EXISTS idx_edges_rel_type
    ON mind.edges (tenant_id, namespace, rel_type);

-- Precomputed Neighborhoods
CREATE INDEX IF NOT EXISTS idx_neighborhoods_stale
    ON mind.memory_neighborhoods (tenant_id, computed_at ASC) WHERE is_stale = TRUE;

-- Belief Ledger & Supersessions
CREATE INDEX IF NOT EXISTS idx_belief_events_memory
    ON mind.belief_events (tenant_id, memory_id, id DESC);
CREATE INDEX IF NOT EXISTS idx_belief_events_recorded
    ON mind.belief_events (tenant_id, recorded_at DESC);
CREATE INDEX IF NOT EXISTS idx_supersessions_superseded
    ON mind.memory_supersessions (tenant_id, superseded_memory_id, created_at DESC);

-- Zero-Copy Working Desk
CREATE INDEX IF NOT EXISTS idx_desk_items_session
    ON mind.desk_items (tenant_id, session_id, pinned DESC, last_accessed_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS uq_desk_items_session_chunk
    ON mind.desk_items (tenant_id, owner_id, session_id, source_chunk_id) NULLS NOT DISTINCT
    WHERE source_chunk_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS uq_desk_items_session_memory
    ON mind.desk_items (tenant_id, owner_id, session_id, memory_id) NULLS NOT DISTINCT
    WHERE memory_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_desk_items_gc
    ON mind.desk_items (tenant_id, expires_at)
    WHERE pinned = FALSE AND expires_at IS NOT NULL;

-- Embedding Queue (SKIP LOCKED worker polling per tenant)
CREATE INDEX IF NOT EXISTS idx_embedding_queue_pending
    ON mind.embedding_queue (tenant_id, created_at ASC) WHERE status = 'pending';
