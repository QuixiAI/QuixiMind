-- Snapshot handles contain only IDs. Check live eligibility on every render.
CREATE TABLE IF NOT EXISTS mind.profile_state(
 tenant_id text NOT NULL DEFAULT mind.current_tenant(),owner_id text DEFAULT mind.current_owner(),
 namespace text NOT NULL,revision uuid DEFAULT gen_random_uuid(),
 UNIQUE NULLS NOT DISTINCT (tenant_id,owner_id,namespace)
);
CREATE OR REPLACE FUNCTION mind.profile_pin(mid uuid, pinned boolean DEFAULT true, ns text DEFAULT 'default')
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM mind.require_admin();
 PERFORM mind.require_write_access(ns);
 IF mid IS NOT NULL THEN
   UPDATE mind.memories SET metadata=metadata||jsonb_build_object('profile_pin',pinned),updated_at=now()
   WHERE id=mid AND tenant_id=mind.current_tenant() AND namespace=ns AND owner_id IS NOT DISTINCT FROM mind.current_owner()
    AND (NOT pinned OR (mind.eligible(mid) AND NOT metadata ? 'evidence_only'));
   IF NOT FOUND THEN RAISE EXCEPTION 'missing or ineligible memory'; END IF;
 END IF;
 INSERT INTO mind.profile_state(namespace) VALUES(ns)
 ON CONFLICT(tenant_id,owner_id,namespace) DO UPDATE SET revision=excluded.revision;
END $$;

CREATE OR REPLACE FUNCTION mind.profile(opts jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
 ns text:=coalesce(opts->>'namespace','default');
 rev text;
 frozen jsonb;
 r record;
 section text;
 limits jsonb:=jsonb_build_object('user',least(16000,greatest(0,mind._cfg_float('profile.user_chars',1375)::int)),
                                  'agent',least(16000,greatest(0,mind._cfg_float('profile.agent_chars',2200)::int)));
 used jsonb:='{"user":0,"agent":0}';
 items jsonb:='[]';
 cost int;
 excluded int:=0;
BEGIN
 IF NOT mind.can_access_namespace(ns) THEN RAISE EXCEPTION 'namespace denied'; END IF;
 SELECT revision::text INTO rev FROM mind.profile_state WHERE tenant_id=mind.current_tenant() AND namespace=ns
 AND owner_id IS NOT DISTINCT FROM mind.current_owner();
 rev:=coalesce(rev,'initial');
 IF opts->>'revision'=rev THEN frozen:=opts->'ids'; END IF;
 FOR r IN SELECT m.*,metadata->>'profile_pin'='true' pinned FROM mind.memories m
 WHERE tenant_id=mind.current_tenant() AND namespace=ns AND (owner_id IS NULL OR owner_id=mind.current_owner())
 AND (type='preference' OR metadata->>'profile_pin'='true') AND NOT metadata ? 'evidence_only'
 AND (metadata->>'project_id' IS NULL OR metadata->>'project_id'=opts->>'project_id')
 AND (frozen IS NULL OR frozen ? id::text) AND mind.eligible(id)
 ORDER BY (SELECT min(i) FROM jsonb_array_elements_text(frozen) WITH ORDINALITY x(v,i) WHERE v=m.id::text),
   pinned DESC NULLS LAST, importance DESC,confidence DESC,updated_at DESC,id LOOP
   section:=CASE WHEN r.type='preference' THEN 'user' ELSE 'agent' END;
   cost:=(used->>section)::int+length(r.content)+CASE WHEN (used->>section)::int>0 THEN 1 ELSE 0 END;
   IF cost>(limits->>section)::int THEN excluded:=excluded+1; CONTINUE; END IF;
   used:=jsonb_set(used,ARRAY[section],to_jsonb(cost));
   items:=items||jsonb_build_object('memory_id',r.id,'section',section,'content',r.content);
 END LOOP;
 RETURN jsonb_build_object('items',items,'revision',rev,'limits',limits,'used',used,'excluded',excluded);
END $$;
CREATE OR REPLACE FUNCTION mind.profile_action(opts jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
 IF opts->>'action' IN ('pin','unpin','refresh') THEN
   IF opts->>'action'<>'refresh' AND NOT EXISTS(SELECT FROM mind.memories
     WHERE id=(opts->>'id')::uuid AND tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
       AND namespace=coalesce(opts->>'namespace','default')
       AND metadata->>'project_id' IS NOT DISTINCT FROM opts->>'project_id')
     THEN RAISE EXCEPTION 'memory id in this project required'; END IF;
   PERFORM mind.profile_pin(CASE WHEN opts->>'action'<>'refresh' THEN (opts->>'id')::uuid END,
     opts->>'action'='pin',coalesce(opts->>'namespace','default'));
 END IF;
 RETURN mind.profile(opts);
END $$;
