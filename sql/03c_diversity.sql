-- Candidate sets are already ranked. Deduplicate before truncating so identical
-- passages can't occupy the entire budget. Preserve all contributing locations.
CREATE OR REPLACE FUNCTION mind.diversify(pool jsonb, n int, mmr boolean DEFAULT true, weight float DEFAULT 0.7)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    candidates jsonb;
    chosen jsonb := '[]';
    winner record;
BEGIN
    WITH docs AS (
        SELECT h,i, lower(regexp_replace(trim(coalesce(h->>'content',h->>'snippet',h->>'uri')), '\s+', ' ', 'g')) AS body,
            coalesce((h->>'rerank_score')::float,(h->>'score')::float,0) AS relevance
        FROM jsonb_array_elements(pool) WITH ORDINALITY x(h,i) WHERE i<=100
    ), unique_hits AS (
        SELECT min(i) pos, (jsonb_agg(h ORDER BY i)->0) || jsonb_build_object('citations',
            jsonb_agg(DISTINCT loc)) hit, body, max(relevance) r
        FROM docs CROSS JOIN LATERAL jsonb_array_elements(coalesce(h->'citations',jsonb_build_array(jsonb_strip_nulls(jsonb_build_object('uri',h->>'uri','memory_id',h->>'memory_id',
              'source_id',h->>'source_id','chunk_id',h->>'chunk_id','line_start',h->'line_start','line_end',h->'line_end',
              'source_refs',h->'source_refs'))))) loc GROUP BY body
    )
    SELECT jsonb_agg(jsonb_build_object('hit',hit,'rank',pos,
        'r',r/coalesce(nullif(peak,0),1),'penalty',0,
        'tokens',CASE WHEN mmr THEN ARRAY(SELECT DISTINCT w FROM regexp_split_to_table(left(body,4000),'\W+') w WHERE w<>'') END)
        ORDER BY pos) INTO candidates FROM (SELECT *,max(r) OVER () peak FROM unique_hits) d;
    IF NOT mmr THEN RETURN coalesce((SELECT jsonb_agg(h->'hit' ORDER BY i) FROM
        jsonb_array_elements(candidates) WITH ORDINALITY x(h,i) WHERE i<=n),'[]'); END IF;
    weight := greatest(0,least(1,weight));
    WHILE jsonb_array_length(chosen)<n AND jsonb_array_length(candidates)>0 LOOP
        SELECT h, i INTO winner FROM jsonb_array_elements(candidates) WITH ORDINALITY x(h,i)
        ORDER BY CASE WHEN h#>>'{hit,evidence_kind}'='graph_relation' THEN 2
            WHEN h#>>'{hit,evidence_kind}' LIKE 'code_%' THEN 1 ELSE 0 END DESC,
            weight*(h->>'r')::float-(1-weight)*(h->>'penalty')::float DESC, i LIMIT 1;
        chosen := chosen || (winner.h->'hit');
        EXIT WHEN jsonb_array_length(chosen)=n;
        SELECT jsonb_agg(jsonb_set(h,'{penalty}',to_jsonb(greatest((h->>'penalty')::float,
            common::float/greatest(1,jsonb_array_length(h->'tokens')+jsonb_array_length(winner.h->'tokens')-common)))) ORDER BY i)
        INTO candidates FROM jsonb_array_elements(candidates) WITH ORDINALITY x(h,i)
        CROSS JOIN LATERAL (SELECT count(*) common FROM jsonb_array_elements_text(h->'tokens') t WHERE (winner.h->'tokens') ? t) j
        WHERE i<>winner.i;
    END LOOP;
    RETURN chosen;
END $$;
