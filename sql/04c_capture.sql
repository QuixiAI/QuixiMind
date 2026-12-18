CREATE TABLE IF NOT EXISTS mind.operations (
    tenant_id text NOT NULL DEFAULT mind.current_tenant(), owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL, key text NOT NULL, ids uuid[] NOT NULL DEFAULT '{}',
    UNIQUE NULLS NOT DISTINCT(tenant_id,owner_id,namespace,key)
);
CREATE TABLE IF NOT EXISTS mind.intents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id text NOT NULL DEFAULT mind.current_tenant(), owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL, project_id text, session_id text, channel text,
    memory_id uuid NOT NULL REFERENCES mind.memories(id) ON DELETE CASCADE,
    message text NOT NULL CHECK(length(trim(message)) BETWEEN 1 AND 1000),
    keywords text[] NOT NULL, embedding vector(768),
    status text DEFAULT 'armed' CHECK(status IN ('armed','fired','completed','cancelled','expired')),
    expires_at timestamptz NOT NULL DEFAULT now()+interval '90 days',
    last_fired timestamptz, remaining int NOT NULL DEFAULT 3 CHECK(remaining BETWEEN 0 AND 3),
    UNIQUE NULLS NOT DISTINCT(tenant_id,owner_id,namespace,project_id,session_id,channel,memory_id,message)
);

CREATE OR REPLACE FUNCTION mind.intent(action text, opts jsonb, vec vector DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ns text := coalesce(opts->>'namespace','default');
    proj text := opts->>'project_id';
    mid uuid := (opts->>'memory_id')::uuid;
    result jsonb;
    delivered uuid[] := '{}';
    op text;
    item record;
    triggers text[];
    chars_left int := 3*least(16000,greatest(0,coalesce((opts->>'token_budget')::int,16000)));
BEGIN
    IF NOT mind.can_access_namespace(ns) THEN RAISE EXCEPTION 'namespace denied'; END IF;
    IF action<>'list' THEN PERFORM mind.require_write_access(ns); END IF;
    IF action='create' THEN
        IF mind.screen(concat_ws(' ',opts->>'message',opts->>'keywords')) IS NOT NULL THEN RAISE EXCEPTION 'unsafe reminder'; END IF;
        IF mind.suppressed(ns,'session',opts->>'session_id') THEN RAISE EXCEPTION 'suppressed origin'; END IF;
        SELECT array_agg(DISTINCT lower(trim(k))) INTO triggers FROM jsonb_array_elements_text(opts->'keywords') k
            WHERE length(trim(k)) BETWEEN 2 AND 100;
        IF triggers IS NULL OR cardinality(triggers)>20 OR NOT EXISTS (SELECT FROM mind.memories m WHERE m.id=mid
          AND m.tenant_id=mind.current_tenant() AND m.owner_id IS NOT DISTINCT FROM mind.current_owner()
          AND m.namespace=ns AND m.metadata->>'project_id' IS NOT DISTINCT FROM proj AND mind.eligible(mid))
          THEN RAISE EXCEPTION 'keywords and a trusted memory in this project required'; END IF;
        INSERT INTO mind.intents(namespace,project_id,session_id,channel,memory_id,message,keywords,embedding,expires_at)
        VALUES(ns,proj,opts->>'session_id',opts->>'channel',mid,opts->>'message',triggers,vec,
          coalesce((opts->>'expires_at')::timestamptz,now()+interval '90 days'))
        ON CONFLICT(tenant_id,owner_id,namespace,project_id,session_id,channel,memory_id,message)
          DO UPDATE SET message=excluded.message RETURNING jsonb_build_object('id',id,'status',status) INTO result;
        RETURN result;
    ELSIF action='match' THEN
        IF nullif(trim(opts->>'turn_id'),'') IS NULL OR nullif(trim(opts->>'query'),'') IS NULL THEN
          RAISE EXCEPTION 'turn_id and query required'; END IF;
        op := 'turn/'||mind._sha256_hex(jsonb_build_array(proj,opts->>'session_id',opts->>'channel',opts->>'turn_id')::text);
        INSERT INTO mind.operations(namespace,key) VALUES(ns,op) ON CONFLICT DO NOTHING;
        IF FOUND THEN
            FOR item IN SELECT i.id,length(to_jsonb(i.message)::text)+190 AS cost, greatest(
                CASE WHEN EXISTS (SELECT FROM unnest(i.keywords) k WHERE strpos(lower(opts->>'query'),k)>0)
                     THEN 1 ELSE 0 END, 1-(i.embedding <=> vec)) AS score
              FROM mind.intents i WHERE i.tenant_id=mind.current_tenant() AND i.namespace=ns
              AND i.owner_id IS NOT DISTINCT FROM mind.current_owner() AND i.project_id IS NOT DISTINCT FROM proj
              AND (i.session_id IS NULL OR i.session_id=opts->>'session_id') AND (i.channel IS NULL OR i.channel=opts->>'channel')
              AND i.status IN ('armed','fired') AND i.remaining>0 AND i.expires_at>now()
              AND (i.last_fired IS NULL OR i.last_fired<=now()-interval '24 hours') AND mind.eligible(i.memory_id) AND mind.screen(i.message) IS NULL
              ORDER BY score DESC,i.id LIMIT 20 FOR UPDATE LOOP
                EXIT WHEN cardinality(delivered)>=least(3,coalesce((opts->>'delivery_limit')::int,3));
                CONTINUE WHEN item.cost>chars_left;
                EXIT WHEN item.score<0.65;
                UPDATE mind.intents SET remaining=remaining-1,status='fired',last_fired=now() WHERE id=item.id;
                chars_left := chars_left-item.cost;
                delivered := delivered || item.id;
            END LOOP;
            UPDATE mind.operations SET ids=delivered WHERE tenant_id=mind.current_tenant() AND namespace=ns
              AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND key=op;
        ELSE
            SELECT ids INTO delivered FROM mind.operations WHERE tenant_id=mind.current_tenant() AND namespace=ns
              AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND key=op;
        END IF;
    ELSIF action IN ('complete','cancel') THEN
        UPDATE mind.intents SET status=CASE WHEN action='complete' THEN 'completed' ELSE 'cancelled' END
          WHERE id=(opts->>'id')::uuid AND tenant_id=mind.current_tenant() AND namespace=ns
            AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND project_id IS NOT DISTINCT FROM proj
            AND status IN ('armed','fired') AND expires_at>now()
          RETURNING jsonb_build_object('id',id,'status',status) INTO result;
        RETURN coalesce(result,'{}');
    ELSIF action<>'list' THEN RAISE EXCEPTION 'invalid intent action'; END IF;
    SELECT coalesce(jsonb_agg((to_jsonb(i)-'embedding'-'tenant_id'-'owner_id') ||
        jsonb_build_object('status',CASE WHEN i.expires_at<=now() AND i.status IN ('fired','armed') THEN 'expired' ELSE i.status END)
        ORDER BY i.id),'[]') INTO result
      FROM mind.intents i WHERE i.tenant_id=mind.current_tenant() AND i.namespace=ns
        AND i.owner_id IS NOT DISTINCT FROM mind.current_owner() AND i.project_id IS NOT DISTINCT FROM proj
        AND (i.session_id IS NULL OR i.session_id=opts->>'session_id') AND (i.channel IS NULL OR i.channel=opts->>'channel')
        AND (action='list' OR (i.id=ANY(delivered) AND i.expires_at>now() AND i.status='fired' AND mind.eligible(i.memory_id) AND mind.screen(i.message) IS NULL));
    RETURN result;
END $$;

-- Host-only capture. The host supplies exact, verified owner excerpts separately
-- from model output. An unattributed model claim remains review-only.
CREATE OR REPLACE FUNCTION mind.flush(opts jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    ns text := coalesce(opts->>'namespace','default');
    sess text := nullif(trim(opts->>'session_id'),'');
    project text := opts->>'project_id';
    op text := 'flush/'||mind._sha256_hex(jsonb_build_array(project,sess,opts->>'participant_id',opts->>'flush_id')::text);
    fact jsonb;
    evidence jsonb;
    refs jsonb;
    claim text;
    kind text;
    mid uuid;
    saved uuid[] := '{}';
    meta jsonb := jsonb_strip_nulls(jsonb_build_object('project_id',project,'session_id',sess,'participant_id',opts->>'participant_id'));
BEGIN
    PERFORM mind.require_write_access(ns);
    PERFORM mind.require_admin();
    IF mind.suppressed(ns,'session',sess) OR mind.suppressed(ns,'participant',opts->>'participant_id')
      THEN RAISE EXCEPTION 'suppressed origin'; END IF;
    IF opts->>'policy'='manual' THEN RETURN '{"ids":[],"skipped":true}'::jsonb; END IF;
    IF sess IS NULL OR nullif(trim(opts->>'flush_id'),'') IS NULL OR jsonb_array_length(opts->'facts') NOT BETWEEN 1 AND 24
       OR opts->'facts' IS NULL THEN RAISE EXCEPTION 'invalid flush'; END IF;
    INSERT INTO mind.operations(namespace,key) VALUES(ns,op) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        SELECT ids INTO saved FROM mind.operations WHERE tenant_id=mind.current_tenant() AND namespace=ns
          AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND key=op;
        RETURN jsonb_build_object('ids',saved,'replayed',true);
    END IF;
    FOR fact IN SELECT value FROM jsonb_array_elements(opts->'facts') LOOP
        kind := fact->>'kind';
        claim := trim(fact->>'content');
        IF kind IS NULL OR kind NOT IN ('fact','decision','preference','commitment','correction','intent','procedural')
          OR claim IS NULL OR length(claim) NOT BETWEEN 1 AND 2000 THEN RAISE EXCEPTION 'invalid fact'; END IF;
        refs := '[]';
        FOR evidence IN SELECT value FROM jsonb_array_elements(coalesce(fact->'evidence','[]')) LOOP
            IF evidence ? 'owner_quote' THEN
                IF NOT (coalesce(opts->'verified_quotes','[]') ? (evidence->>'owner_quote')) OR
                   length(trim(evidence->>'owner_quote')) NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'unverified owner quote'; END IF;
                mid := (mind.remember(evidence->>'owner_quote',p_trust:='user_direct',p_namespace:=ns,
                  p_metadata:=meta||'{"evidence_only":true}',p_actor:='verified-host')->>'memory_id')::uuid;
                evidence := jsonb_build_object('memory_id',mid);
            ELSIF evidence ? 'memory_id' THEN
                IF NOT EXISTS(SELECT FROM mind.memories m WHERE m.id=(evidence->>'memory_id')::uuid
                  AND m.namespace=ns AND m.owner_id IS NOT DISTINCT FROM mind.current_owner()
                  AND m.metadata->>'project_id' IS NOT DISTINCT FROM project AND mind.eligible(m.id))
                  THEN RAISE EXCEPTION 'invalid memory evidence'; END IF;
                evidence := jsonb_build_object('memory_id',evidence->>'memory_id');
            ELSIF evidence ? 'chunk_id' THEN
                IF NOT EXISTS(SELECT FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
                  WHERE c.id=(evidence->>'chunk_id')::uuid AND s.namespace=ns
                  AND s.metadata->>'project_id' IS NOT DISTINCT FROM project AND mind.source_eligible(s) AND mind.screen(c.content) IS NULL)
                  THEN RAISE EXCEPTION 'invalid source evidence'; END IF;
                evidence := jsonb_build_object('chunk_id',evidence->>'chunk_id');
            ELSE RAISE EXCEPTION 'invalid evidence'; END IF;
            refs := refs || evidence;
        END LOOP;
        IF refs='[]' OR kind='correction' OR opts->>'policy'='always' OR mind.screen(claim) IS NOT NULL THEN
            saved := saved || (mind.memory_action(meta||jsonb_build_object('action','propose','namespace',ns,
              'changes',jsonb_build_array(jsonb_build_object('op',CASE WHEN kind='correction' AND fact ? 'corrects'
              THEN 'replace' ELSE 'add' END,'id',CASE WHEN kind='correction' THEN fact->>'corrects' END,
              'content',claim,'evidence',refs,'capture_kind',kind,
              'keywords',CASE WHEN kind='intent' THEN fact->'keywords' END,
              'channel',CASE WHEN kind='intent' THEN opts->>'channel' END,
              'type',CASE WHEN kind IN ('procedural','preference') THEN kind
                          WHEN kind IN ('intent','commitment') THEN 'goal' END))))->>'id')::uuid;
            CONTINUE;
        END IF;
        -- Serialize identical claims across sessions and attach new evidence.
        PERFORM pg_advisory_xact_lock(hashtext(claim));
        SELECT id INTO mid FROM mind.memories WHERE tenant_id=mind.current_tenant() AND namespace=ns
          AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND metadata->>'project_id' IS NOT DISTINCT FROM project
          AND metadata->>'capture_kind'=kind AND content=claim AND mind.eligible(id) AND refs<>'[]' LIMIT 1 FOR UPDATE;
        IF FOUND THEN
            FOR evidence IN SELECT value FROM jsonb_array_elements(refs) LOOP
                PERFORM mind.add_evidence(mid,'supports',evidence);
            END LOOP;
            INSERT INTO mind.origins VALUES(mind.current_tenant(),mind.current_owner(),ns,mid,'session_id',sess,NULL)
                ON CONFLICT DO NOTHING;
        ELSE
            mid := (mind.remember(claim,CASE WHEN kind IN ('procedural','preference') THEN kind WHEN kind IN ('intent','commitment')
              THEN 'goal' ELSE 'semantic' END::mind.memory_type,p_trust:='agent_inferred',p_source_refs:=refs,p_namespace:=ns,
              p_embedding:=(fact->>'embedding')::vector,p_metadata:=meta||jsonb_build_object('capture_kind',kind),
              p_actor:='host-flush')->>'memory_id')::uuid;
        END IF;
        IF nullif(opts->>'participant_id','') IS NOT NULL THEN
          INSERT INTO mind.origins VALUES(mind.current_tenant(),mind.current_owner(),ns,mid,'participant_id',opts->>'participant_id',NULL)
            ON CONFLICT DO NOTHING;
        END IF;
        IF kind='intent' AND mind.eligible(mid) THEN
            PERFORM mind.intent('create',jsonb_build_object('namespace',ns,'project_id',project,'memory_id',mid,
              'message',claim,'keywords',fact->'keywords','channel',opts->>'channel'),(fact->>'embedding')::vector);
        END IF;
        saved := saved || mid;
    END LOOP;
    UPDATE mind.operations SET ids=saved WHERE tenant_id=mind.current_tenant() AND namespace=ns
        AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND key=op;
    RETURN jsonb_build_object('ids',saved,'replayed',false);
END $$;

CREATE OR REPLACE FUNCTION mind.maintain(ns text DEFAULT 'default') RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    candidate jsonb;
    chunks uuid[];
    total int := 0;
BEGIN
    PERFORM mind.require_write_access(ns);
    UPDATE mind.intents SET status='expired' WHERE tenant_id=mind.current_tenant() AND namespace=ns
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND expires_at<=now() AND status IN ('armed','fired');
    FOR candidate IN SELECT value FROM jsonb_array_elements(mind.find_recurring_turns(0.92,2,ns,20)) LOOP
        -- Only promote exact repetitions without a host to resolve differences.
        SELECT array_agg(c.id) INTO chunks FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
          WHERE c.id::text IN (SELECT jsonb_array_elements_text(candidate->'chunk_ids'))
            AND c.content=candidate->>'sample_content' AND NOT c.metadata ? 'promoted_memory_id'
          HAVING count(DISTINCT s.id)>=2 AND count(DISTINCT coalesce(s.metadata->>'project_id',''))=1;
        IF chunks IS NOT NULL THEN
            PERFORM mind.promote_chunks(chunks,candidate->>'sample_content',p_namespace:=ns);
            total := total+1;
        END IF;
    END LOOP;
    RETURN total;
END $$;
