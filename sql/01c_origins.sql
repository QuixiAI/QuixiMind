CREATE TABLE IF NOT EXISTS mind.roots (
    tenant_id text NOT NULL DEFAULT mind.current_tenant(),
    owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL,
    root text NOT NULL,
    path text NOT NULL,
    project_id text,
    trusted boolean NOT NULL DEFAULT false,
    UNIQUE NULLS NOT DISTINCT (tenant_id,owner_id,namespace,root)
);

-- Append-only dependencies. Chunk IDs can disappear on re-index, so retain
-- their source identity and the version used at derivation time as well.
CREATE TABLE IF NOT EXISTS mind.origins (
    tenant_id text NOT NULL DEFAULT mind.current_tenant(),
    owner_id text DEFAULT mind.current_owner(),
    namespace text NOT NULL,
    child_id uuid NOT NULL,
    kind text NOT NULL,
    ref text NOT NULL,
    version text,
    UNIQUE NULLS NOT DISTINCT (tenant_id,owner_id,namespace,child_id,kind,ref,version)
);
CREATE INDEX IF NOT EXISTS origins_reverse ON mind.origins(tenant_id,namespace,kind,ref);
CREATE INDEX IF NOT EXISTS origins_forward ON mind.origins(child_id);

-- A pre-registry import has only a path hash. Re-ingesting supplies the real path.
INSERT INTO mind.roots(tenant_id,owner_id,namespace,root,path,project_id)
SELECT DISTINCT tenant_id,owner_id,namespace,metadata->>'ingest_root',metadata->>'ingest_root',metadata->>'project_id'
FROM mind.sources WHERE metadata->>'ingest_root' IS NOT NULL ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION mind.track_origins() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    item jsonb;
    k text;
    src mind.sources;
    refs jsonb := '[]';
BEGIN
    IF TG_TABLE_NAME = 'memories' THEN
        refs := NEW.source_refs || NEW.contradicting_refs;
    ELSIF TG_TABLE_NAME = 'sources' THEN
        refs := jsonb_build_array(jsonb_build_object('uri',NEW.uri));
    END IF;
    FOR item IN SELECT value FROM jsonb_array_elements(refs || jsonb_build_array(NEW.metadata)) LOOP
        FOREACH k IN ARRAY ARRAY['session_id','participant_id','speaker','ingest_root','source_id','chunk_id','memory_id','uri','ref'] LOOP
            IF nullif(item->>k,'') IS NULL THEN CONTINUE; END IF;
            IF k IN ('source_id','chunk_id') THEN
                SELECT s.* INTO src FROM mind.sources s
                WHERE s.tenant_id=NEW.tenant_id AND s.namespace=NEW.namespace
                  AND (s.owner_id IS NULL OR s.owner_id=NEW.owner_id)
                  AND CASE WHEN k='source_id' THEN s.id::text=item->>k
                       ELSE s.id=(SELECT c.source_id FROM mind.source_chunks c WHERE c.id::text=item->>k) END;
                INSERT INTO mind.origins VALUES(NEW.tenant_id,NEW.owner_id,NEW.namespace,NEW.id,
                    'source_id',coalesce(src.id::text,item->>k),src.content_hash) ON CONFLICT DO NOTHING;
                IF k='source_id' THEN CONTINUE; END IF;
            END IF;
            INSERT INTO mind.origins VALUES(NEW.tenant_id,NEW.owner_id,NEW.namespace,NEW.id,
                k,item->>k,NULL) ON CONFLICT DO NOTHING;
        END LOOP;
    END LOOP;
    RETURN NEW;
END $$;

CREATE OR REPLACE TRIGGER track_source AFTER INSERT OR UPDATE OF metadata,uri ON mind.sources
FOR EACH ROW EXECUTE FUNCTION mind.track_origins();
CREATE OR REPLACE TRIGGER track_memory AFTER INSERT OR UPDATE OF metadata,source_refs,contradicting_refs ON mind.memories
FOR EACH ROW EXECUTE FUNCTION mind.track_origins();

CREATE OR REPLACE FUNCTION mind.source_eligible(s mind.sources) RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT s.tenant_id=mind.current_tenant() AND s.deleted_at IS NULL
      AND (s.owner_id IS NULL OR s.owner_id=mind.current_owner())
      AND mind.can_access_namespace(s.namespace) AND mind.can_access_uri(s.uri)
      AND mind.screen(concat_ws(' ',s.title,s.uri,array_to_string(s.aliases,' '))) IS NULL
      AND s.trust IN ('user_direct','verified_doc')
      AND (NOT s.metadata ? 'ingest_root' OR EXISTS (
        SELECT 1 FROM mind.roots r WHERE r.tenant_id=s.tenant_id AND r.namespace=s.namespace
          AND r.owner_id IS NOT DISTINCT FROM s.owner_id AND r.root=s.metadata->>'ingest_root' AND r.trusted))
$$;

CREATE OR REPLACE FUNCTION mind.eligible(mid uuid, visited uuid[] DEFAULT '{}')
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
DECLARE
    m mind.memories;
    dep mind.origins;
    anchored boolean;
BEGIN
    IF mid=ANY(visited) OR cardinality(visited)>=32 THEN RETURN false; END IF;
    SELECT * INTO m FROM mind.memories WHERE id=mid AND tenant_id=mind.current_tenant()
      AND (owner_id IS NULL OR owner_id=mind.current_owner())
      AND deleted_at IS NULL AND mind.can_access_namespace(namespace)
      AND (status='active' OR (cardinality(visited)>0 AND status IN ('archived','superseded')))
      AND valid_from<=now() AND (cardinality(visited)>0 OR valid_until IS NULL OR valid_until>now());
    IF NOT FOUND OR m.trust IN ('external_raw','quarantined') THEN RETURN false; END IF;
    IF m.trust='agent_inferred' AND m.metadata->>'review_only'='true' THEN RETURN false; END IF;
    IF mind.screen(concat_ws(' ',m.title,m.content,m.source_refs::text)) IS NOT NULL THEN RETURN false; END IF;
    anchored := m.trust IN ('user_direct','verified_doc');
    IF NOT anchored AND EXISTS (SELECT FROM jsonb_array_elements(m.source_refs) x
        WHERE coalesce(x->>'source_id',x->>'chunk_id',x->>'memory_id') IS NULL) THEN RETURN false; END IF;
    IF NOT anchored AND NOT EXISTS (SELECT FROM jsonb_array_elements(m.source_refs) x
        WHERE nullif(coalesce(x->>'source_id',x->>'chunk_id',x->>'memory_id'),'') IS NOT NULL) THEN RETURN false; END IF;
    FOR dep IN SELECT * FROM mind.origins WHERE child_id=mid AND tenant_id=m.tenant_id
        AND namespace=m.namespace AND owner_id IS NOT DISTINCT FROM m.owner_id LOOP
        IF dep.kind='memory_id' THEN
            IF NOT EXISTS (SELECT FROM mind.memories p WHERE p.id::text=dep.ref AND p.namespace=m.namespace
                AND (p.owner_id IS NULL OR p.owner_id=m.owner_id) AND p.metadata->>'project_id' IS NOT DISTINCT FROM m.metadata->>'project_id' AND mind.eligible(p.id,visited||mid))
                THEN RETURN false; END IF;
            anchored := true;
        ELSIF dep.kind='chunk_id' THEN
            IF NOT EXISTS (SELECT FROM mind.source_chunks c JOIN mind.sources s ON s.id=c.source_id
                WHERE c.id::text=dep.ref AND s.namespace=m.namespace AND mind.screen(c.content) IS NULL
                AND mind.source_eligible(s) AND s.metadata->>'project_id' IS NOT DISTINCT FROM m.metadata->>'project_id')
                THEN RETURN false; END IF;
        ELSIF dep.kind='source_id' THEN
            IF NOT EXISTS (SELECT FROM mind.sources s WHERE s.id::text=dep.ref AND s.namespace=m.namespace
                AND mind.screen(s.content) IS NULL AND s.content_hash=dep.version AND (s.owner_id IS NULL OR s.owner_id=m.owner_id)
                AND s.metadata->>'project_id' IS NOT DISTINCT FROM m.metadata->>'project_id'
                AND mind.source_eligible(s)) THEN RETURN false; END IF;
            anchored := true;
        END IF;
    END LOOP;
    RETURN anchored;
END $$;
