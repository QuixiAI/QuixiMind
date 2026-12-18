-- Proposals are never searched or embedded. Only a human admin can publish a batch.
CREATE TABLE IF NOT EXISTS mind.memory_proposals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    tenant_id text NOT NULL DEFAULT mind.current_tenant(), owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL, project_id text, session_id text, participant_id text,
    changes jsonb NOT NULL, dependencies uuid[] NOT NULL, result_ids uuid[] DEFAULT '{}',
    created_at timestamptz DEFAULT now(), expires_at timestamptz DEFAULT now()+interval '30 days',
    reviewed_at timestamptz, status text NOT NULL DEFAULT 'pending'
      CHECK(status IN ('pending','approved','rejected','expired','quarantined'))
);
CREATE INDEX IF NOT EXISTS proposal_scope ON mind.memory_proposals(tenant_id,owner_id,namespace,project_id,status,created_at);

CREATE OR REPLACE FUNCTION mind.memory_action(opts jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    act text := opts->>'action';
    ns text := coalesce(opts->>'namespace','default');
    proj text := opts->>'project_id';
    p mind.memory_proposals;
    m mind.memories;
    change jsonb;
    batch jsonb := '[]';
    preview jsonb;
    mid uuid;
    target uuid;
    deps uuid[] := '{}';
    ids uuid[] := '{}';
    op text;
    needle text;
    body text;
    typ mind.memory_type;
    fingerprint text;
    ref jsonb;
    state text := 'pending';
BEGIN
    PERFORM mind.require_write_access(ns);
    IF act IS DISTINCT FROM 'propose' THEN PERFORM mind.require_admin(); END IF;
    IF act IN ('pending','review') THEN
        SELECT coalesce(jsonb_agg(t),'[]') INTO preview FROM (
          SELECT id,status,created_at,expires_at,session_id,
            CASE WHEN status='quarantined' OR mind.screen(changes::text) IS NOT NULL
              THEN '"[redacted]"'::jsonb ELSE changes END AS changes
          FROM mind.memory_proposals
          WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
            AND namespace=ns AND project_id IS NOT DISTINCT FROM proj
            AND ((act='pending' AND status='pending' AND expires_at>now()) OR id=(opts->>'id')::uuid)
          ORDER BY created_at,id LIMIT 100) t;
        RETURN preview;
    ELSIF act='propose' THEN
        p.session_id := opts->>'session_id';
        p.participant_id := opts->>'participant_id';
        p.changes := opts->'changes';
        IF coalesce(jsonb_array_length(p.changes),0) NOT BETWEEN 1 AND 24 THEN RAISE EXCEPTION 'invalid batch'; END IF;
    ELSIF act IN ('approve','reject') THEN
        SELECT * INTO STRICT p FROM mind.memory_proposals WHERE id=(opts->>'id')::uuid
          AND tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
          AND namespace=ns AND project_id IS NOT DISTINCT FROM proj FOR UPDATE;
        IF p.status<>'pending' OR p.expires_at<=now() OR act='reject' THEN
            IF p.status='pending' THEN
              UPDATE mind.memory_proposals SET status=CASE WHEN expires_at<=now() THEN 'expired' ELSE 'rejected' END,
                reviewed_at=now() WHERE id=p.id RETURNING * INTO p;
            END IF;
            RETURN jsonb_build_object('id',p.id,'status',p.status,'ids',p.result_ids);
        END IF;
        PERFORM id FROM mind.memories WHERE id=ANY(p.dependencies) ORDER BY id FOR UPDATE;
    ELSE RAISE EXCEPTION 'invalid review action'; END IF;
    IF mind.suppressed(ns,'session',p.session_id) OR mind.suppressed(ns,'participant',p.participant_id)
      THEN RAISE EXCEPTION 'suppressed origin'; END IF;
    FOR change IN SELECT value FROM jsonb_array_elements(p.changes) LOOP
        op := change->>'op';
        target := (change->>'id')::uuid;
        body := nullif(trim(change->>'content'),'');
        IF op IS NULL OR op NOT IN ('add','replace','remove','patch','publish') OR (op='add')<>(target IS NULL)
          OR (op NOT IN ('remove','publish') AND (body IS NULL OR length(body)>2000)) THEN RAISE EXCEPTION 'invalid change'; END IF;
        m := NULL;
        fingerprint := NULL;
        IF target IS NOT NULL THEN
            SELECT * INTO m FROM mind.memories WHERE id=target AND tenant_id=mind.current_tenant()
              AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace=ns AND status='active'
              AND metadata->>'project_id' IS NOT DISTINCT FROM proj AND deleted_at IS NULL
              AND ((op='publish' AND metadata->>'review_only'='true' AND trust='agent_inferred'
                    AND NOT metadata ? 'hermes_target' AND mind.screen(content) IS NULL)
                OR (op<>'publish' AND mind.eligible(id))) FOR UPDATE;
            IF NOT FOUND OR target=ANY(deps) THEN RAISE EXCEPTION 'stale or inaccessible target'; END IF;
            fingerprint := mind._sha256_hex(jsonb_build_array(m.content,m.type,m.trust,m.title,m.metadata,m.source_refs,m.valid_until)::text);
            IF act='approve' AND fingerprint IS DISTINCT FROM change->>'version' THEN RAISE EXCEPTION 'stale edit'; END IF;
            IF op='publish' THEN body := m.content; END IF;
            IF op='patch' THEN
                needle := nullif(change->>'find','');
                IF needle IS NULL OR strpos(m.content,needle)=0 OR
                   strpos(substr(m.content,strpos(m.content,needle)+1),needle)>0 THEN RAISE EXCEPTION 'ambiguous patch'; END IF;
                body := replace(m.content,needle,body);
                IF length(body)>2000 THEN RAISE EXCEPTION 'patch too large'; END IF;
                op := 'replace';
            END IF;
            deps := deps || target;
        END IF;
        FOR ref IN SELECT value FROM jsonb_array_elements(coalesce(change->'evidence','[]')) LOOP
            IF ref ? 'memory_id' AND EXISTS(SELECT FROM mind.memories WHERE id=(ref->>'memory_id')::uuid
                AND tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
                AND namespace=ns AND metadata->>'project_id' IS NOT DISTINCT FROM proj AND mind.eligible(id)) THEN
                deps := deps || (ref->>'memory_id')::uuid;
            ELSIF ref ? 'chunk_id' AND EXISTS(SELECT FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
                WHERE c.id=(ref->>'chunk_id')::uuid AND s.namespace=ns AND mind.source_eligible(s)
                AND s.metadata->>'project_id' IS NOT DISTINCT FROM proj AND mind.screen(c.content) IS NULL) THEN
                deps := deps || (ref->>'chunk_id')::uuid;
            ELSE RAISE EXCEPTION 'invalid proposal evidence'; END IF;
        END LOOP;
        typ := coalesce((change->>'type')::mind.memory_type,m.type,'semantic');
        IF mind.screen(change::text) IS NOT NULL OR mind.screen(body) IS NOT NULL THEN
            IF act='approve' THEN RAISE EXCEPTION 'unsafe proposal'; END IF;
            state := 'quarantined';
        END IF;
        IF act='propose' THEN
            batch := batch || jsonb_strip_nulls(jsonb_build_object('op',op,'id',target,'version',fingerprint,
              'before',m.content,'content',body,'type',typ,'evidence',change->'evidence',
              'capture_kind',change->'capture_kind','keywords',change->'keywords','channel',change->'channel'));
        ELSIF op='publish' THEN
            UPDATE mind.memories SET trust='user_direct',metadata=metadata-'review_only'||
              jsonb_build_object('proposal_id',p.id),updated_at=now() WHERE id=target;
            ids := ids || target;
        ELSIF op='remove' THEN
            PERFORM mind.forget(target,'approved proposal');
        ELSE
            mid := (mind.remember(body,typ,p_namespace:=ns,p_source_refs:=coalesce(change->'evidence','[]'),
              p_metadata:=jsonb_strip_nulls(jsonb_build_object('session_id',p.session_id,'participant_id',p.participant_id,
              'project_id',proj,'proposal_id',p.id,'capture_kind',change->>'capture_kind')),
              p_actor:='human-review')->>'memory_id')::uuid;
            IF change->>'capture_kind'='intent' THEN
                PERFORM mind.intent('create',jsonb_build_object('namespace',ns,'project_id',proj,'memory_id',mid,
                    'message',body,'keywords',change->'keywords','channel',change->>'channel'));
            END IF;
            IF target IS NOT NULL THEN PERFORM mind.supersede(target,mid,'approved proposal'); END IF;
            ids := ids || mid;
        END IF;
    END LOOP;
    IF act='propose' THEN
        INSERT INTO mind.memory_proposals(namespace,project_id,session_id,participant_id,changes,dependencies,status)
          VALUES(ns,proj,p.session_id,p.participant_id,batch,deps,state) RETURNING * INTO p;
    ELSE
        UPDATE mind.memory_proposals SET status='approved',reviewed_at=now(),result_ids=ids WHERE id=p.id RETURNING * INTO p;
    END IF;
    RETURN jsonb_build_object('id',p.id,'status',p.status,'ids',p.result_ids);
END $$;
