-- ============================================================================
-- QuixiMind — 06: Convenience Views (security_invoker = true for RLS)
-- ============================================================================

CREATE OR REPLACE VIEW mind.active_memories
WITH (security_invoker = true) AS
SELECT
    id, tenant_id, owner_id, (owner_id IS NULL) AS shared,
    namespace, type, title, content, aliases,
    confidence, importance, trust, fidelity,
    mind.calculate_strength(importance, decay_rate, reinforcement_count, last_reinforced_at, created_at) AS strength,
    valid_from, valid_until, created_at, updated_at
FROM mind.memories
WHERE status = 'active'
  AND deleted_at IS NULL
  AND (valid_until IS NULL OR valid_until > now());

CREATE OR REPLACE VIEW mind.open_conflicts
WITH (security_invoker = true) AS
SELECT
    e.tenant_id,
    e.namespace,
    ma.id AS memory_a_id, ma.content AS content_a, ma.confidence AS confidence_a,
    mb.id AS memory_b_id, mb.content AS content_b, mb.confidence AS confidence_b,
    e.weight, e.created_at
FROM mind.edges e
JOIN mind.memories ma ON e.src_type = 'memory' AND ma.id::text = e.src_id
JOIN mind.memories mb ON e.dst_type = 'memory' AND mb.id::text = e.dst_id
WHERE e.rel_type = 'CONTRADICTS'
  AND ma.status = 'active' AND ma.deleted_at IS NULL
  AND mb.status = 'active' AND mb.deleted_at IS NULL;

CREATE OR REPLACE VIEW mind.health
WITH (security_invoker = true) AS
SELECT
    mind.current_tenant() AS tenant_id,
    mind.current_owner() AS owner_id,
    COALESCE((SELECT value #>> '{}' FROM mind.config WHERE tenant_id = mind.current_tenant() AND key = 'schema.version'), '0.3.0') AS schema_version,
    (SELECT count(*) FROM mind.sources WHERE deleted_at IS NULL) AS sources,
    (SELECT count(*) FROM mind.memories WHERE status = 'active' AND deleted_at IS NULL) AS active_memories,
    (SELECT count(*) FROM mind.edges) AS edges,
    (SELECT count(*) FROM mind.belief_events) AS belief_events,
    (SELECT count(*) FROM mind.embedding_queue WHERE status = 'pending') AS pending_embeddings,
    (SELECT count(*) FROM mind.memory_neighborhoods WHERE is_stale = TRUE) AS stale_neighborhoods;
