-- Explicit archive lookup, independent of trust for automatic recall.
CREATE OR REPLACE FUNCTION mind.session_search(opts jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $$
WITH input AS (
    SELECT nullif(trim(opts->>'query'),'') q,coalesce(opts->>'action','browse') act,
      least(100,greatest(1,coalesce((opts->>'limit')::int,10))) n,
      (opts->>'embedding')::vector vec
), params AS (
    -- Natural questions often contain words absent from a relevant turn.
    -- Keep exact phrases strict and use partial term coverage for free text.
    SELECT *,websearch_to_tsquery('english',q) exact_query,
      CASE WHEN q LIKE '%"%' THEN websearch_to_tsquery('english',q) ELSE
        (SELECT string_agg(quote_literal(term),' | ')::tsquery
         FROM (SELECT unnest(tsvector_to_array(to_tsvector('english',q))) term LIMIT 64) terms)
      END terms_query
    FROM input
), hits AS (
    SELECT s.metadata->>'session_id' session_id,s.metadata->>'parent_session_id' parent_session_id,
      coalesce(s.metadata->>'root_session_id',s.metadata->>'session_id') root_session_id,
      c.id chunk_id,c.chunk_index,c.metadata->>'speaker' speaker,c.metadata->>'participant_id' participant_id,
      (c.metadata->>'turn_at')::timestamptz turn_at,left(mind.safe_excerpt(c.content),2000) excerpt,
      s.uri||'#chunk='||c.chunk_index citation,
      CASE WHEN q IS NULL THEN 0 ELSE
        coalesce(ts_rank_cd(c.search_vector,exact_query),0)
        + coalesce(ts_rank(c.search_vector,terms_query),0)
        + CASE WHEN strpos(lower(c.content),lower(q))>0 THEN 1 ELSE 0 END
        + coalesce(1-(c.embedding <=> vec),0) END score
    FROM mind.sources s JOIN mind.source_chunks c ON c.source_id=s.id CROSS JOIN params
    WHERE s.tenant_id=mind.current_tenant() AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
      AND s.namespace=coalesce(opts->>'namespace','default') AND s.source_kind='conversation'
      AND s.deleted_at IS NULL AND mind.can_access_namespace(s.namespace) AND mind.can_access_uri(s.uri)
      AND s.metadata->>'project_id' IS NOT DISTINCT FROM opts->>'project_id'
      AND (opts->>'session_id' IS NULL OR s.metadata->>'session_id'=opts->>'session_id')
      AND NOT coalesce((opts->'exclude_session_ids') ? (s.metadata->>'session_id'),false)
      AND (opts->>'root_session_id' IS NULL OR coalesce(s.metadata->>'root_session_id',s.metadata->>'session_id')=opts->>'root_session_id')
      AND c.metadata->>'speaker' IN ('user','assistant')
      AND (opts->>'speaker' IS NULL OR c.metadata->>'speaker'=opts->>'speaker')
      AND (opts->>'participant_id' IS NULL OR c.metadata->>'participant_id'=opts->>'participant_id')
      AND (opts->>'after' IS NULL OR (c.metadata->>'turn_at')::timestamptz>=(opts->>'after')::timestamptz)
      AND (opts->>'before' IS NULL OR (c.metadata->>'turn_at')::timestamptz<(opts->>'before')::timestamptz)
      AND (q IS NULL OR c.search_vector @@ terms_query
           OR strpos(lower(c.content),lower(q))>0 OR (vec IS NOT NULL AND c.embedding <=> vec < 0.55))
      AND (act<>'scroll' OR abs(c.chunk_index-(opts->>'anchor')::int)<=((n-1)/2))
), ranked AS (
    SELECT *, row_number() OVER(PARTITION BY session_id ORDER BY score DESC,turn_at DESC,chunk_index DESC) pos
    FROM hits
), page AS (
    SELECT r.* FROM ranked r CROSS JOIN params
    WHERE act NOT IN ('browse','discover') OR pos=1
    ORDER BY CASE WHEN act IN ('scroll','read') THEN chunk_index END,
             score DESC,turn_at DESC,session_id,chunk_index DESC
    LIMIT (SELECT n FROM params) OFFSET greatest(0,coalesce((opts->>'offset')::int,0))
)
SELECT jsonb_build_object('items',coalesce(jsonb_agg(to_jsonb(page)-'pos'),'[]'),'count',count(*)) FROM page
$$;
