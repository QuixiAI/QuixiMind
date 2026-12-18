-- Aggregate counters only. No queries, prompts, model responses or identities in the payload.
CREATE TABLE IF NOT EXISTS mind.memory_metrics (
  tenant_id text NOT NULL DEFAULT mind.current_tenant(),owner_id text DEFAULT mind.current_owner(),
  namespace text NOT NULL,project_id text,
  requests bigint DEFAULT 0,latency_ms bigint DEFAULT 0,cache_hits bigint DEFAULT 0,
  rewrites bigint DEFAULT 0,lexical_fallbacks bigint DEFAULT 0,
  UNIQUE NULLS NOT DISTINCT(tenant_id,owner_id,namespace,project_id)
);
ALTER TABLE mind.memory_metrics ADD COLUMN IF NOT EXISTS model_calls bigint DEFAULT 0,
  ADD COLUMN IF NOT EXISTS model_tokens bigint DEFAULT 0,
  ADD COLUMN IF NOT EXISTS reported_cost_usd numeric DEFAULT NULL;

CREATE OR REPLACE FUNCTION mind.memory_stats(opts jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
  ns text := coalesce(opts->>'namespace','default');
  proj text := opts->>'project_id';
  result jsonb;
BEGIN
  IF NOT mind.can_access_namespace(ns) THEN RAISE EXCEPTION 'namespace denied'; END IF;
  WITH notes AS (
    SELECT id,trust,metadata FROM mind.memories WHERE tenant_id=mind.current_tenant() AND namespace=ns
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND deleted_at IS NULL
      AND metadata->>'project_id' IS NOT DISTINCT FROM proj
  ), proposals AS (
    SELECT CASE WHEN status='pending' AND expires_at<=now() THEN 'expired' ELSE status END state
    FROM mind.memory_proposals WHERE tenant_id=mind.current_tenant() AND namespace=ns
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND project_id IS NOT DISTINCT FROM proj
  ), docs AS (
    SELECT id,source_kind FROM mind.sources WHERE tenant_id=mind.current_tenant() AND namespace=ns
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND deleted_at IS NULL AND mind.can_access_uri(uri)
      AND metadata->>'project_id' IS NOT DISTINCT FROM proj
  )
  SELECT jsonb_build_object(
    'profile',mind.profile(opts-'ids'-'revision')-'items'-'revision',
    'pending',(SELECT count(*) FROM proposals WHERE state='pending'),
    'expired',(SELECT count(*) FROM proposals WHERE state='expired'),
    'quarantined',(SELECT count(*) FROM proposals WHERE state='quarantined')+(SELECT count(*) FROM notes WHERE trust='quarantined'),
    'review_only',(SELECT count(*) FROM notes WHERE metadata->>'review_only'='true'),
    'sessions',(SELECT count(*) FROM docs WHERE source_kind='conversation'),
    'namespace_suppressions',(SELECT count(*) FROM mind.suppression WHERE tenant_id=mind.current_tenant()
      AND namespace=ns AND owner_id IS NOT DISTINCT FROM mind.current_owner()),
    'embedding_backlog',(SELECT count(*) FROM mind.embedding_queue WHERE tenant_id=mind.current_tenant()
      AND status<>'completed' AND target_id IN (SELECT id FROM notes UNION ALL
        SELECT c.id FROM mind.source_chunks c JOIN docs d ON c.source_id=d.id)),
    'retrieval',coalesce((SELECT to_jsonb(m)-'tenant_id'-'namespace'-'owner_id'-'project_id' FROM mind.memory_metrics m
      WHERE tenant_id=mind.current_tenant() AND namespace=ns AND owner_id IS NOT DISTINCT FROM mind.current_owner()
        AND project_id IS NOT DISTINCT FROM proj),'{}')) INTO result;
  RETURN result;
END $$;
