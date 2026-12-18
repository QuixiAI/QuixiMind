CREATE OR REPLACE FUNCTION mind.context(query text, embedding vector DEFAULT NULL, opts jsonb DEFAULT '{}')
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ns text := coalesce(opts->>'namespace','default');
    cap int := greatest(0,least(16000,coalesce((opts->>'token_budget')::int,1500)));
    n int := greatest(1,least(32,coalesce((opts->>'limit')::int,8)));
    params jsonb := opts || jsonb_build_object('context',true,'reinforce',false,'limit',n,
        'include_superseded',false,'context_tokens',least(cap/3,512));
    pool jsonb := '[]';
    items jsonb := '[]';
    h jsonb;
    neighbor jsonb;
    used int := 0;
    cost int;
    seen jsonb := coalesce(opts->'seen_ids','[]');
    deep boolean;
BEGIN
    IF NOT mind.can_access_namespace(ns) THEN RAISE EXCEPTION 'namespace denied'; END IF;
    -- Keep pinned desk entries and standing preferences independent of lexical recall.
    SELECT coalesce(jsonb_agg(hit ORDER BY priority,id),'[]') INTO pool FROM (
      SELECT m.id, CASE WHEN d.pinned THEN 1 WHEN d.id IS NOT NULL THEN 3 ELSE 4 END priority,
        jsonb_build_object('memory_id',m.id,'content',m.content,'source_refs',m.source_refs,
          'evidence_kind',CASE WHEN d.id IS NULL THEN 'preference' ELSE 'desk' END,'score',0.04) hit
      FROM mind.memories m LEFT JOIN mind.desk_items d ON d.memory_id=m.id AND d.session_id=opts->>'session_id'
        AND d.tenant_id=mind.current_tenant() AND d.owner_id IS NOT DISTINCT FROM mind.current_owner()
        AND (d.pinned OR d.expires_at IS NULL OR d.expires_at>now())
      WHERE ((m.type='preference' AND coalesce((opts->>'preferences')::boolean,true)) OR d.id IS NOT NULL)
        AND NOT (seen ? m.id::text) AND m.namespace=ns AND m.tenant_id=mind.current_tenant()
        AND (m.metadata->>'project_id' IS NOT DISTINCT FROM opts->>'project_id'
          OR (m.type='preference' AND m.metadata->>'project_id' IS NULL)) AND mind.eligible(m.id)
      UNION ALL
      SELECT c.id,CASE WHEN d.pinned THEN 1 ELSE 3 END,
        jsonb_build_object('chunk_id',c.id,'uri',s.uri,'source_id',s.id,'snippet',c.content,
          'line_start',c.line_start,'line_end',c.line_end,'evidence_kind','desk','score',0.04)
      FROM mind.desk_items d JOIN mind.source_chunks c ON c.id=d.source_chunk_id JOIN mind.sources s ON s.id=c.source_id
      WHERE NOT (seen ? c.id::text OR seen ? s.id::text OR coalesce(opts->'seen_uris','[]') ? s.uri)
        AND d.session_id=opts->>'session_id' AND d.tenant_id=mind.current_tenant()
        AND d.owner_id IS NOT DISTINCT FROM mind.current_owner() AND s.namespace=ns AND mind.source_eligible(s) AND mind.screen(c.content) IS NULL
        AND (d.pinned OR d.expires_at IS NULL OR d.expires_at>now())
        AND s.metadata->>'project_id' IS NOT DISTINCT FROM opts->>'project_id'
      ORDER BY priority,id LIMIT 64
    ) extra;
    -- Only a host-supplied turn ID enables delivery. Preview requests and
    -- ordinary search are side-effect free.
    IF nullif(opts->>'turn_id','') IS NOT NULL AND cap>0 THEN
        FOR h IN SELECT value FROM jsonb_array_elements(mind.intent('match',opts||
          jsonb_build_object('query',query,'delivery_limit',n,'token_budget',cap),embedding)) LOOP
            h := jsonb_build_object('reason','reminder','content',h->>'message','intent_id',h->'id',
                'citations',jsonb_build_array(jsonb_build_object('memory_id',h->'memory_id')));
            cost := (length(h::text)+2)/3;
            IF cost+used<=cap THEN
                items := items || h;
                used := used+cost;
                seen := seen || (h#>'{citations,0,memory_id}');
            END IF;
        END LOOP;
    END IF;
    pool := pool || (mind.recall(query,embedding,params)->'results') || (mind.search_sources(query,embedding,params)->'results');
    -- Rewrites supplement retrieval only. Never match reminders against generated text.
    IF nullif(trim(opts->>'rewrite'),'') IS NOT NULL AND opts->>'rewrite'<>query AND mind.screen(opts->>'rewrite') IS NULL THEN
        pool := pool || (mind.recall(opts->>'rewrite',(opts->>'rewrite_vector')::vector,params)->'results')
                     || (mind.search_sources(opts->>'rewrite',(opts->>'rewrite_vector')::vector,params)->'results');
    END IF;
    FOR h IN SELECT value FROM jsonb_array_elements(mind.diversify(pool,100,coalesce((opts->>'mmr')::boolean,true))) LOOP
        EXIT WHEN jsonb_array_length(items)>=n;
        CONTINUE WHEN EXISTS (SELECT FROM jsonb_array_elements(h->'citations') x
          WHERE seen ? coalesce(x->>'memory_id',x->>'chunk_id',x->>'source_id')
             OR seen ? (x->>'source_id') OR (opts->'seen_uris') ? (x->>'uri'));
        h := jsonb_strip_nulls(jsonb_build_object('reason',h->'evidence_kind','content',coalesce(h->>'content',h->>'snippet'),
           'citations',h->'citations','heading_path',h->'heading_path','neighbors',h->'context_chunks'));
        cost := (length((h-'neighbors')::text)+2)/3;
        CONTINUE WHEN cost+used>cap;
        used := used+cost;
        FOR neighbor IN SELECT value FROM jsonb_array_elements(h->'neighbors') LOOP
            CONTINUE WHEN seen ? (neighbor->>'chunk_id') OR used+(length(neighbor::text)+20)/3>cap;
            used := used+(length(neighbor::text)+20)/3;
            seen := seen || (neighbor->'chunk_id');
            h := h || jsonb_build_object('context_chunks',coalesce(h->'context_chunks','[]')||neighbor);
        END LOOP;
        items := items || (h-'neighbors');
        seen := seen || (SELECT coalesce(jsonb_agg(coalesce(x->'memory_id',x->'chunk_id',x->'source_id')),'[]')
                           FROM jsonb_array_elements(h->'citations') x);
    END LOOP;
    deep := jsonb_array_length(items)<2 OR query ~* '\m(before|after|previous|history|changed|relationship|between|why|contradict)\M';
    RETURN jsonb_build_object('items',items,'estimated_tokens',used,'token_budget',cap,
        'count',jsonb_array_length(items),'deep_recall_recommended',deep);
END $$;
