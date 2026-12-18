CREATE TABLE IF NOT EXISTS mind.suppression (
    tenant_id text NOT NULL DEFAULT mind.current_tenant(), owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL, digest text NOT NULL, receipt text NOT NULL, removed_at timestamptz DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT(tenant_id,owner_id,namespace,digest)
);

CREATE OR REPLACE FUNCTION mind.suppressed(ns text, kind text, val text) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT val IS NOT NULL AND EXISTS (SELECT FROM mind.suppression WHERE tenant_id=mind.current_tenant()
      AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace=ns
      AND digest=mind._sha256_hex(jsonb_build_array(kind,val)::text))
$$;

CREATE OR REPLACE FUNCTION mind.guard_origin() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE ns text;
BEGIN
    IF TG_TABLE_NAME='source_chunks' THEN
        IF NOT NEW.metadata ?| ARRAY['session_id','participant_id','speaker'] THEN RETURN NEW; END IF;
        SELECT namespace INTO ns FROM mind.sources WHERE id=NEW.source_id;
    ELSE ns := NEW.namespace;
    END IF;
    IF TG_TABLE_NAME='sources' THEN
        IF mind.suppressed(ns,'source',NEW.uri) OR mind.suppressed(ns,'root',NEW.metadata->>'ingest_root')
          THEN RAISE EXCEPTION 'suppressed source'; END IF;
    END IF;
    IF mind.suppressed(ns,'session',NEW.metadata->>'session_id') OR
       mind.suppressed(ns,'participant',NEW.metadata->>'participant_id') OR
       mind.suppressed(ns,'participant',NEW.metadata->>'speaker') THEN RAISE EXCEPTION 'suppressed origin'; END IF;
    RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER guard_source BEFORE INSERT OR UPDATE OF metadata ON mind.sources
FOR EACH ROW EXECUTE FUNCTION mind.guard_origin();
CREATE OR REPLACE TRIGGER guard_chunk BEFORE INSERT ON mind.source_chunks
FOR EACH ROW EXECUTE FUNCTION mind.guard_origin();
CREATE OR REPLACE TRIGGER guard_memory BEFORE INSERT ON mind.memories
FOR EACH ROW EXECUTE FUNCTION mind.guard_origin();

-- Source IDs remain stable on replacement. Include legacy links and structured
-- evidence for databases created before the dependency table existed.
CREATE OR REPLACE FUNCTION mind.forget_origin(kind_arg text, val text, ns text DEFAULT 'default', confirmation text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    tenant text := mind.current_tenant();
    own text := mind.current_owner();
    targets uuid[];
    locations text[];
    proposals uuid[];
    reminders uuid[];
    jobs bigint[];
    desk uuid[];
    links uuid[];
    versions text;
    signature text;
    preview jsonb;
    selector text;
BEGIN
    PERFORM mind.require_admin();
    PERFORM mind.require_write_access(ns);
    IF kind_arg NOT IN ('source','session','participant','root') OR nullif(trim(val),'') IS NULL
      THEN RAISE EXCEPTION 'invalid origin'; END IF;
    selector := CASE kind_arg WHEN 'root' THEN 'ingest_root' WHEN 'session' THEN 'session_id'
                  WHEN 'participant' THEN 'participant_id' ELSE 'uri' END;
    IF confirmation IS NOT NULL THEN
        LOCK TABLE mind.memory_proposals,mind.sources,mind.source_chunks,mind.memories,mind.origins,mind.intents,
          mind.operations,mind.memory_sources,mind.edges,mind.desk_items,mind.embedding_queue,mind.belief_events IN SHARE ROW EXCLUSIVE MODE;
    END IF;
    WITH RECURSIVE
    src AS (SELECT * FROM mind.sources WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own),
    mem AS (SELECT * FROM mind.memories WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own),
    chunks AS (SELECT c.* FROM mind.source_chunks c JOIN src ON src.id=c.source_id),
    nodes AS (
        SELECT id,metadata,uri,updated_at::text||content_hash version FROM src
        UNION ALL SELECT id,metadata,NULL,updated_at::text||mind._sha256_hex(content) FROM mem
        UNION ALL SELECT id,metadata,NULL,content_hash FROM chunks
    ),
    refs AS (
        SELECT child_id,kind,ref FROM mind.origins WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own
        UNION ALL SELECT m.id,k,v FROM mem m CROSS JOIN LATERAL jsonb_array_elements(m.source_refs||m.contradicting_refs) r
          CROSS JOIN LATERAL jsonb_each_text(r) e(k,v)
    ),
    deps AS (
        SELECT source_id parent,id child FROM chunks
        UNION ALL SELECT n.id,r.child_id FROM refs r JOIN nodes n ON n.id::text=r.ref WHERE r.kind IN ('memory_id','source_id','chunk_id')
        UNION ALL SELECT s.id,r.child_id FROM refs r JOIN src s ON s.uri=split_part(r.ref,'#chunk=',1) WHERE r.kind IN ('uri','ref')
        UNION ALL SELECT source_id,memory_id FROM mind.memory_sources WHERE tenant_id=tenant
        UNION ALL SELECT superseded_memory_id,replacement_memory_id FROM mind.memory_supersessions WHERE tenant_id=tenant
        UNION ALL SELECT unnest(archived_memory_ids),summary_memory_id FROM mind.compression_receipts WHERE tenant_id=tenant
    ),
    closure(id) AS (
        SELECT id FROM nodes WHERE metadata->>selector=val OR (kind_arg='participant' AND metadata->>'speaker'=val)
          OR (kind_arg='source' AND (uri=val OR (uri IS NOT NULL AND id::text=val)))
          OR id IN (SELECT child_id FROM refs WHERE ref=val AND (kind=selector OR (kind_arg='source' AND kind='ref')))
        UNION SELECT d.child FROM deps d JOIN closure c ON d.parent=c.id JOIN nodes n ON n.id=d.child
    )
    SELECT coalesce(array_agg(id ORDER BY id),'{}'),coalesce(array_agg(uri) FILTER(WHERE uri IS NOT NULL),'{}'),
      string_agg(id::text||version,',' ORDER BY id) INTO targets,locations,versions FROM nodes JOIN closure USING(id);
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO proposals FROM mind.memory_proposals
      WHERE tenant_id=tenant AND owner_id IS NOT DISTINCT FROM own AND namespace=ns AND
        (dependencies && targets OR result_ids && targets OR (kind_arg='session' AND session_id=val)
         OR (kind_arg='participant' AND participant_id=val));
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO reminders FROM mind.intents
      WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own
       AND (memory_id=ANY(targets) OR (kind_arg='session' AND session_id=val));
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO jobs FROM mind.embedding_queue
      WHERE target_id=ANY(targets) AND tenant_id=tenant;
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO links FROM mind.edges
      WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own
        AND (origin_id=ANY(targets) OR src_id=ANY(locations) OR dst_id=ANY(locations)
          OR src_id=ANY(targets::text[]) OR dst_id=ANY(targets::text[]));
    SELECT coalesce(array_agg(id ORDER BY id),'{}') INTO desk FROM mind.desk_items
      WHERE tenant_id=tenant AND owner_id IS NOT DISTINCT FROM own
        AND (memory_id=ANY(targets) OR source_chunk_id=ANY(targets) OR (kind_arg='session' AND session_id=val AND
          (memory_id IN (SELECT id FROM mind.memories WHERE namespace=ns)
          OR source_chunk_id IN (SELECT c.id FROM mind.source_chunks c JOIN mind.sources s ON c.source_id=s.id WHERE s.namespace=ns))));
    signature := mind._sha256_hex(jsonb_build_array(tenant,own,ns,kind_arg,val,versions,jobs,
      (SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM mind.memory_proposals p WHERE id=ANY(proposals)),
      (SELECT jsonb_agg(to_jsonb(i)-'embedding' ORDER BY id) FROM mind.intents i WHERE id=ANY(reminders)),
      (SELECT jsonb_agg(to_jsonb(d)-'last_accessed_at' ORDER BY id) FROM mind.desk_items d WHERE id=ANY(desk)),
      (SELECT jsonb_agg(to_jsonb(e) ORDER BY id) FROM mind.edges e WHERE id=ANY(links)),
      (SELECT jsonb_agg(id ORDER BY id) FROM mind.belief_events WHERE memory_id=ANY(targets)))::text);
    preview := jsonb_build_object('count',cardinality(targets),'ids',targets,'fingerprint',signature,
      'proposal_ids',proposals,'sources',cardinality(locations),'intents',cardinality(reminders),'intent_ids',reminders,
      'jobs',cardinality(jobs),'job_ids',jobs,'desk_ids',desk,'edge_ids',links);
    IF confirmation IS NULL THEN RETURN preview; END IF;
    IF confirmation<>signature OR cardinality(targets)+cardinality(desk)+cardinality(reminders)+cardinality(proposals)=0 THEN RAISE EXCEPTION 'empty or stale preview'; END IF;
    INSERT INTO mind.suppression(namespace,digest,receipt)
      VALUES(ns,mind._sha256_hex(jsonb_build_array(kind_arg,val)::text),signature) ON CONFLICT DO NOTHING;
    IF kind_arg='source' THEN
      INSERT INTO mind.suppression(namespace,digest,receipt)
        SELECT ns,mind._sha256_hex(jsonb_build_array('source',uri)::text),signature FROM unnest(locations) uri ON CONFLICT DO NOTHING;
    END IF;
    DELETE FROM mind.embedding_queue WHERE tenant_id=tenant AND target_id=ANY(targets);
    DELETE FROM mind.belief_events WHERE tenant_id=tenant AND memory_id=ANY(targets);
    DELETE FROM mind.edges WHERE id=ANY(links);
    DELETE FROM mind.memory_neighborhoods WHERE tenant_id=tenant AND memory_id IN
      (SELECT id FROM mind.memories WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own);
    DELETE FROM mind.desk_items WHERE id=ANY(desk);
    DELETE FROM mind.operations WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own
      AND (ids && targets OR ids && reminders OR ids && proposals);
    DELETE FROM mind.memory_proposals WHERE id=ANY(proposals);
    DELETE FROM mind.intents WHERE id=ANY(reminders);
    DELETE FROM mind.origins WHERE tenant_id=tenant AND child_id=ANY(targets);
    UPDATE mind.source_chunks SET metadata=metadata-'promoted_memory_id'
      WHERE tenant_id=tenant AND owner_id IS NOT DISTINCT FROM own AND metadata->>'promoted_memory_id'=ANY(targets::text[]);
    DELETE FROM mind.memories WHERE tenant_id=tenant AND id=ANY(targets);
    DELETE FROM mind.source_chunks WHERE tenant_id=tenant AND id=ANY(targets);
    DELETE FROM mind.sources WHERE tenant_id=tenant AND id=ANY(targets);
    IF kind_arg='root' THEN
      DELETE FROM mind.roots WHERE tenant_id=tenant AND namespace=ns AND owner_id IS NOT DISTINCT FROM own AND root=val;
    END IF;
    RETURN jsonb_build_object('removed',cardinality(targets),'receipt',signature);
END $$;
