-- ============================================================================
-- QuixiMind Pure-SQL Smoke & Multi-Tenant RLS Isolation Test
-- ============================================================================
-- Run inside a rolled-back transaction against any initialized QuixiMind DB:
--   docker exec -i quiximind_db psql -U quiximind -d quiximind -v ON_ERROR_STOP=1 < tests/smoke_test.sql
-- ============================================================================

BEGIN;

-- Drop down to the non-superuser application role so Postgres enforces RLS
SET LOCAL ROLE quiximind_app;

DO $$
DECLARE
    v_src      JSONB;
    v_m1       JSONB;
    v_m2       JSONB;
    v_m3       JSONB;
    v_mb       JSONB;
    v_ev1      JSONB;
    v_ev_dup   JSONB;
    v_ev_con   JSONB;
    v_ev_cross JSONB;
    v_recall   JSONB;
    v_graph    JSONB;
    v_hist     JSONB;
    v_sup      JSONB;
    v_comp     JSONB;
    v_fgt      JSONB;
    v_rst      JSONB;
    v_id1      UUID;
    v_id2      UUID;
    v_id3      UUID;
    v_cnt      INT;
    v_blocked  BOOLEAN := FALSE;
BEGIN
    -- ========================================================================
    -- 0. Fail-closed check: with NO mind.tenant_id set, reads see 0 and writes fail
    -- ========================================================================
    SELECT count(*) INTO v_cnt FROM mind.memories;
    ASSERT v_cnt = 0, 'Unscoped session must see 0 memories';

    BEGIN
        PERFORM mind.remember('Should fail without tenant_id');
    EXCEPTION WHEN OTHERS THEN
        v_blocked := TRUE;
    END;
    ASSERT v_blocked, 'Unscoped session must be blocked from inserting memories';

    -- ========================================================================
    -- 1. Bind to tenant_alpha and run full cognitive lifecycle
    -- ========================================================================
    PERFORM mind.set_tenant('tenant_alpha', true);

    v_src := mind.ingest_source(
        p_uri     := 'docs/architecture.md',
        p_title   := 'Architecture Notes',
        p_content := E'Project Helios uses PostgreSQL as its cognitive kernel.\n\nAll graph traversal runs via WITH RECURSIVE over B-tree indexes.',
        p_trust   := 'verified_doc',
        p_aliases := ARRAY['Helios Spec']
    );
    ASSERT (v_src->>'chunks_created')::int = 2, 'Expected 2 chunks created';
    ASSERT (v_src->>'unchanged')::boolean = FALSE, 'First ingest should not be unchanged';

    -- Re-ingesting identical content must be an O(1) no-op
    v_src := mind.ingest_source(
        p_uri     := 'docs/architecture.md',
        p_title   := 'Architecture Notes',
        p_content := E'Project Helios uses PostgreSQL as its cognitive kernel.\n\nAll graph traversal runs via WITH RECURSIVE over B-tree indexes.',
        p_trust   := 'verified_doc',
        p_aliases := ARRAY['Helios Spec']
    );
    ASSERT (v_src->>'unchanged')::boolean = TRUE, 'Unchanged source must skip re-chunking';

    -- Client-chunked ingestion with exact line numbers + Layer 1 search_sources
    v_src := mind.ingest_source_chunks(
        p_uri     := 'docs/retrieval.md',
        p_title   := 'Retrieval Spec',
        p_content := E'# Retrieval\nPer-source max-pooling prevents one long doc from crowding out others.',
        p_chunks  := '[{"content": "Per-source max-pooling prevents one long doc from crowding out others.", "line_start": 2, "line_end": 2}]'::jsonb,
        p_aliases := ARRAY['MaxPool Spec']
    );
    ASSERT (v_src->>'chunks_created')::int = 1, 'Expected 1 client-supplied chunk';

    v_recall := mind.search_sources('max-pooling');
    ASSERT (v_recall->>'count')::int = 1, 'search_sources should find retrieval.md';
    ASSERT (v_recall->'results'->0->>'line_start')::int = 2, 'Expected exact line_start citation';

    -- Equal lexical scores must not fall back to the generated source IDs.
    PERFORM mind.ingest_source('docs/b.md', 'Lunar telemetry', 'Overview');
    PERFORM mind.ingest_source('docs/a.md', 'Lunar telemetry', 'Overview');
    PERFORM mind.ingest_source('docs/z.md', 'Lunar telemetry', 'Guide to lunar telemetry');
    v_recall := mind.search_sources('lunar telemetry');
    ASSERT v_recall->'results'->0->>'uri' = 'docs/z.md', 'Title phrase wins a lexical tie';
    ASSERT v_recall->'results'->1->>'uri' = 'docs/a.md', 'Remaining tied pages sort by URI';

    v_m1 := mind.remember(
        p_content     := 'Project Helios launches on October 12.',
        p_type        := 'semantic',
        p_title       := 'Helios Launch',
        p_confidence  := 0.60,
        p_aliases     := ARRAY['Sun Room'],
        p_source_refs := '[{"ref": "meeting:2026-09-01", "trust": 0.8}]'::jsonb
    );
    v_id1 := (v_m1->>'memory_id')::uuid;

    v_m2 := mind.remember(
        p_content    := 'Alice leads the Project Helios retrieval team.',
        p_type       := 'semantic',
        p_title      := 'Alice Role',
        p_confidence := 0.80
    );
    v_id2 := (v_m2->>'memory_id')::uuid;

    -- Calibrated belief revision: independent support raises confidence
    v_ev1 := mind.add_evidence(
        v_id1, 'supports',
        '{"ref": "email:2026-09-05", "trust": 1.0}'::jsonb,
        v_id2, 'tester'
    );
    ASSERT (v_ev1->>'applied')::boolean = TRUE, 'Independent support should apply';
    ASSERT (v_ev1->>'posterior_confidence')::float > 0.60, 'Confidence should rise';

    -- Duplicate non-independent source is rejected
    v_ev_dup := mind.add_evidence(
        v_id1, 'supports',
        '{"ref": "email:2026-09-05", "trust": 1.0}'::jsonb
    );
    ASSERT (v_ev_dup->>'applied')::boolean = FALSE, 'Duplicate source must not double-count';

    -- Independent contradiction lowers confidence
    v_ev_con := mind.add_evidence(
        v_id1, 'contradicts',
        '{"ref": "slack:2026-09-10", "trust": 0.9}'::jsonb
    );
    ASSERT (v_ev_con->>'applied')::boolean = TRUE, 'Independent contradiction should apply';
    ASSERT (v_ev_con->>'posterior_confidence')::float < (v_ev1->>'posterior_confidence')::float, 'Confidence should drop';

    -- Keyless recall by alias ("Sun Room" -> Helios Launch)
    v_recall := mind.recall('Sun Room');
    ASSERT (v_recall->>'count')::int >= 1, 'Alias recall should find Helios Launch';
    ASSERT v_recall->'results'->0->>'evidence_kind' = 'alias_hit', 'Expected alias_hit evidence';
    ASSERT v_recall->>'create_safety' = 'exists', 'Expected create_safety=exists';

    -- Multi-hop relational subgraph via WITH RECURSIVE
    PERFORM mind.link('memory', v_id2::text, 'WORKS_ON', 'memory', v_id1::text, 0.95);
    v_graph := mind.subgraph(ARRAY[v_id2], 2);
    ASSERT jsonb_array_length(v_graph->'nodes') = 2, 'Subgraph should include both linked nodes';
    ASSERT jsonb_array_length(v_graph->'edges') >= 1, 'Subgraph should include WORKS_ON edge';

    -- Belief history audit trail
    v_hist := mind.belief_history(v_id1);
    ASSERT jsonb_array_length(v_hist->'events') = 4, 'Expected 4 belief events (created + 3 evidence)';

    -- ========================================================================
    -- 2. Cross-tenant RLS isolation check as tenant_beta
    -- ========================================================================
    PERFORM mind.set_tenant('tenant_beta', true);

    SELECT count(*) INTO v_cnt FROM mind.memories;
    ASSERT v_cnt = 0, 'tenant_beta must see 0 of tenant_alpha memories';

    SELECT count(*) INTO v_cnt FROM mind.sources;
    ASSERT v_cnt = 0, 'tenant_beta must see 0 of tenant_alpha sources';

    SELECT count(*) INTO v_cnt FROM mind.edges;
    ASSERT v_cnt = 0, 'tenant_beta must see 0 of tenant_alpha edges';

    SELECT count(*) INTO v_cnt FROM mind.belief_events;
    ASSERT v_cnt = 0, 'tenant_beta must see 0 of tenant_alpha belief_events';

    SELECT count(*) INTO v_cnt FROM mind.embedding_queue;
    ASSERT v_cnt = 0, 'tenant_beta must see 0 of tenant_alpha embedding_queue rows';

    -- Recall & subgraph cannot leak tenant_alpha data
    v_recall := mind.recall('Sun Room');
    ASSERT (v_recall->>'count')::int = 0, 'tenant_beta recall must not see tenant_alpha alias';

    v_graph := mind.subgraph(ARRAY[v_id2], 2);
    ASSERT jsonb_array_length(v_graph->'nodes') = 0, 'tenant_beta subgraph must not traverse tenant_alpha nodes';

    -- Cross-tenant mutations are denied / invisible
    v_ev_cross := mind.add_evidence(v_id1, 'contradicts', '{"ref": "attacker:1", "trust": 1.0}'::jsonb);
    ASSERT (v_ev_cross->>'applied')::boolean = FALSE AND v_ev_cross->>'reason' = 'not_found',
        'tenant_beta must not be able to revise tenant_alpha memory';

    v_fgt := mind.forget(v_id1);
    ASSERT (v_fgt->>'forgotten')::boolean = FALSE, 'tenant_beta must not be able to forget tenant_alpha memory';

    -- tenant_beta can write & recall its own isolated memory
    v_mb := mind.remember('Tenant Beta private roadmap for Q1.', 'semantic', 'Beta Roadmap', 0.85);
    v_recall := mind.recall('Beta Roadmap');
    ASSERT (v_recall->>'count')::int = 1, 'tenant_beta should recall its own memory';

    -- ========================================================================
    -- 3. Switch back to tenant_alpha and verify tenant_beta data is invisible
    -- ========================================================================
    PERFORM mind.set_tenant('tenant_alpha', true);

    v_recall := mind.recall('Beta Roadmap');
    ASSERT (v_recall->>'count')::int = 0, 'tenant_alpha must not see tenant_beta memory';

    -- Finish lifecycle checks: supersede, compress, forget & restore
    v_m3 := mind.remember('Project Helios launch moved to November 3.', 'semantic', 'Helios Launch Updated', 0.90);
    v_id3 := (v_m3->>'memory_id')::uuid;
    v_sup := mind.supersede(v_id1, v_id3, 'Q4 schedule slip');
    ASSERT (v_sup->>'replacement_memory_id')::uuid = v_id3, 'Supersession replacement mismatch';

    v_comp := mind.compress_memories(ARRAY[v_id2], 'Alice worked on Helios.', 0.70);
    ASSERT (v_comp->>'archived_count')::int = 1, 'Expected 1 archived memory';

    v_fgt := mind.forget(v_id3);
    ASSERT (v_fgt->>'forgotten')::boolean = TRUE, 'Expected forget=true';
    v_rst := mind.restore(v_id3);
    ASSERT (v_rst->>'restored')::boolean = TRUE, 'Expected restore=true';

    -- Verify active_memories view respects security_invoker RLS
    SELECT count(*) INTO v_cnt FROM mind.active_memories;
    ASSERT v_cnt = 2, 'Expected 2 active memories in tenant_alpha (v_id3 + compressed summary)';

    -- Verify quiximind_app CANNOT call worker_claim_embeddings
    v_blocked := FALSE;
    BEGIN
        PERFORM * FROM mind.worker_claim_embeddings(5);
    EXCEPTION WHEN insufficient_privilege THEN
        v_blocked := TRUE;
    END;
    ASSERT v_blocked, 'quiximind_app must not have EXECUTE on worker_claim_embeddings';

    -- Verify composite FK rejects cross-tenant UUID reference even on direct insert
    PERFORM mind.set_tenant('tenant_beta', true);
    v_blocked := FALSE;
    BEGIN
        INSERT INTO mind.memory_supersessions (superseded_memory_id, reason)
        VALUES (v_id1, 'cross-tenant FK probe');
    EXCEPTION WHEN foreign_key_violation THEN
        v_blocked := TRUE;
    END;
    ASSERT v_blocked, 'Composite (tenant_id, id) FK must reject cross-tenant UUIDs';

    -- Verify hybrid recall with a vector (exercises hnsw.iterative_scan = relaxed_order)
    v_recall := mind.recall(
        'Beta Roadmap',
        array_fill(0.1::float4, ARRAY[768])::vector,
        '{"limit": 5}'::jsonb
    );
    ASSERT v_recall->>'mode' = 'hybrid', 'Expected hybrid mode when vector is passed';

    -- Verify intent classification, code symbol lookup, source boosts, and OAuth/team ACLs
    ASSERT mind.classify_intent('what happened yesterday') = 'temporal', 'Expected temporal intent';
    ASSERT mind.classify_intent('function compute_rank()') = 'code', 'Expected code intent';
    ASSERT mind.classify_intent('who is Alice') = 'entity', 'Expected entity intent';

    PERFORM mind.set_tenant('tenant_alpha', true);
    PERFORM mind.ingest_source_chunks(
        p_uri         := 'src/ranker.ts',
        p_content     := 'export function computeScore(x: number) { return x * 2; }',
        p_chunks      := '[{"content": "export function computeScore(x: number) { return x * 2; }", "line_start": 1, "line_end": 1, "language": "typescript", "symbol_name": "computeScore", "symbol_kind": "function"}]'::jsonb,
        p_title       := 'ranker.ts',
        p_source_kind := 'code'
    );
    ASSERT jsonb_array_length(mind.find_symbol('computeScore', 'typescript')) = 1, 'find_symbol should locate computeScore';

    -- Ingest a restricted doc + mint a reader token denied `secret/` prefix
    PERFORM mind.ingest_source('secret/payroll.md', 'Confidential executive payroll numbers.', 'Payroll');
    DECLARE
        v_tok  JSONB;
        v_auth JSONB;
        v_sec  JSONB;
    BEGIN
        v_tok := mind.mint_token('alice@acme.com', 'reader', ARRAY['default'], ARRAY['secret/']);
        v_auth := mind.authenticate_token(v_tok->>'token');
        ASSERT (v_auth->>'authenticated')::boolean = TRUE, 'Minted token must authenticate';
        ASSERT v_auth->>'tenant_id' = 'tenant_alpha', 'Token must resolve to tenant_alpha';

        PERFORM mind.set_context(v_auth->>'tenant_id', (v_auth->>'principal_id')::uuid, true);
        v_sec := mind.search_sources('payroll');
        ASSERT (v_sec->>'count')::int = 0, 'Principal with denied secret/ prefix must not see secret/payroll.md';

        -- Same principal CAN still see non-denied docs
        v_sec := mind.search_sources('computeScore');
        ASSERT (v_sec->>'count')::int = 1, 'Principal should still see non-denied src/ranker.ts';

        -- Revoking token must reject future auth
        PERFORM mind.set_context('tenant_alpha', NULL, true);
        ASSERT mind.revoke_token((v_tok->>'token_id')::uuid) = TRUE, 'Token revoke should succeed';
        v_auth := mind.authenticate_token(v_tok->>'token');
        ASSERT (v_auth->>'authenticated')::boolean = FALSE AND v_auth->>'reason' = 'revoked', 'Revoked token must be rejected';
    END;

    -- Verify consolidated RecMem (conversation turns on Layer 1) + Zero-Copy Desk
    DECLARE
        v_t1   JSONB;
        v_t2   JSONB;
        v_desk JSONB;
        v_rec  JSONB;
        v_prom JSONB;
    BEGIN
        v_t1 := mind.record_turn('sess_1', 'We should standardize on PostgreSQL 16 for all memory stores.', 'eric', 'default', NULL, TRUE);
        v_t2 := mind.record_turn('sess_2', 'We should standardize on PostgreSQL 16 for our memory stores.', 'eric');
        ASSERT (v_t1->>'deduplicated')::boolean = FALSE, 'First turn should be stored';

        v_desk := mind.desk_list('sess_1');
        ASSERT (v_desk->>'count')::int = 1, 'Pinned turn should appear on sess_1 desk';
        ASSERT mind.desk_clear('sess_1', FALSE) = 0, 'Unpinned clear must preserve pinned desk item';

        ASSERT jsonb_array_length(mind.find_recurring_turns(0.40, 2))=0, 'Raw transcripts require review';
        UPDATE mind.sources SET trust='user_direct' WHERE tenant_id=mind.current_tenant() AND uri IN ('session:sess_1','session:sess_2');
        v_rec := mind.find_recurring_turns(0.40, 2);
        ASSERT jsonb_array_length(v_rec) >= 1, 'find_recurring_turns should detect repeated Postgres theme';

        v_prom := mind.promote_chunks(
            ARRAY[(v_t1->>'chunk_id')::uuid, (v_t2->>'chunk_id')::uuid],
            'Standardize on PostgreSQL 16 for memory stores.',
            'preference', 'DB Standard', 0.85
        );
        ASSERT (v_prom->>'promoted_chunks')::int = 2 AND (v_prom->>'already_promoted')::boolean = FALSE,
            'Expected 2 promoted chunks on first promotion';

        -- Concurrent/repeat promote_chunks on same chunks must be an idempotent no-op
        v_prom := mind.promote_chunks(
            ARRAY[(v_t1->>'chunk_id')::uuid, (v_t2->>'chunk_id')::uuid],
            'Duplicate promotion attempt',
            'preference', 'DB Standard', 0.85
        );
        ASSERT (v_prom->>'already_promoted')::boolean = TRUE AND (v_prom->>'promoted_chunks')::int = 0,
            'Second promote_chunks on same chunks must return already_promoted=true';

        -- Cross-tenant isolation on desk_items
        PERFORM mind.set_tenant('tenant_beta', true);
        v_desk := mind.desk_list('sess_1');
        ASSERT (v_desk->>'count')::int = 0, 'tenant_beta must not see tenant_alpha desk items';
    END;

    -- Verify mind.doctor() and mind.repair() (dry-run + apply)
    DECLARE
        v_doc JSONB;
        v_rep JSONB;
    BEGIN
        PERFORM mind.set_tenant('tenant_alpha', true);
        -- Plant a dangling edge so doctor detects it and repair cleans it
        PERFORM mind.link('memory', gen_random_uuid()::text, 'RELATED', 'memory', v_id3::text, 0.5);
        v_doc := mind.doctor();
        ASSERT (v_doc->>'healthy')::boolean = FALSE, 'doctor should flag dangling edge';

        v_rep := mind.repair(FALSE);
        ASSERT v_rep->>'mode' = 'dry_run' AND (v_rep->>'would_prune_dangling_edges')::int >= 1,
            'repair(false) should report dangling edge in dry_run';

        v_rep := mind.repair(TRUE);
        ASSERT v_rep->>'mode' = 'applied' AND (v_rep->>'pruned_dangling_edges')::int >= 1,
            'repair(true) should prune dangling edge';

        v_doc := mind.doctor();
        ASSERT (v_doc->>'healthy')::boolean = TRUE, 'doctor should report healthy after repair';
    END;

    -- Verify owner_id isolation (NULL = shared org memory; non-NULL = private to owner)
    DECLARE
        v_shared  JSONB;
        v_priv1   JSONB;
        v_r       JSONB;
        v_f       JSONB;
    BEGIN
        PERFORM mind.set_context('tenant_alpha', NULL, true, NULL);
        v_shared := mind.remember('Org-wide holiday schedule: office closed Dec 25.', 'semantic', 'Holiday Policy', 0.95);
        ASSERT (v_shared->>'shared')::boolean = TRUE, 'NULL owner_id must create shared memory';

        -- agent:1 writes a private memory and sees BOTH shared + own private
        PERFORM mind.set_owner('agent:1', true);
        v_priv1 := mind.remember('Agent 1 private scratchpad: holiday gift list.', 'semantic', 'Agent 1 Notes', 0.80);
        ASSERT v_priv1->>'owner_id' = 'agent:1' AND (v_priv1->>'shared')::boolean = FALSE,
            'agent:1 memory must be private';

        v_r := mind.recall('holiday');
        ASSERT (v_r->>'count')::int = 2, 'agent:1 should see both shared org memory and its own private memory';

        v_r := mind.recall('holiday', NULL, '{"scope": "shared"}'::jsonb);
        ASSERT (v_r->>'count')::int = 1, 'scope=shared should return only the shared org memory';

        v_r := mind.recall('holiday', NULL, '{"scope": "private"}'::jsonb);
        ASSERT (v_r->>'count')::int = 1, 'scope=private should return only agent:1 private memory';

        -- agent:2 sees shared org memory, sees ZERO of agent:1 private memory, and CANNOT forget shared memory
        PERFORM mind.set_owner('agent:2', true);
        v_r := mind.recall('holiday');
        ASSERT (v_r->>'count')::int = 1, 'agent:2 must see shared org memory but NOT agent:1 private memory';
        ASSERT (v_r->'results'->0->>'shared')::boolean = TRUE, 'Only shared memory should be visible to agent:2';

        v_f := mind.forget((v_shared->>'memory_id')::uuid);
        ASSERT (v_f->>'forgotten')::boolean = FALSE, 'agent:2 must NOT be able to forget shared org memory';

        v_f := mind.forget((v_priv1->>'memory_id')::uuid);
        ASSERT (v_f->>'forgotten')::boolean = FALSE, 'agent:2 must NOT be able to forget agent:1 private memory';

        -- Regression test for Bug #1: agent:2 calling add_evidence on shared memory must return applied=false
        v_r := mind.add_evidence((v_shared->>'memory_id')::uuid, 'contradicts', '{"ref": "agent2:sneak", "trust": 1.0}'::jsonb);
        ASSERT (v_r->>'applied')::boolean = FALSE AND (v_r->>'reason') IN ('not_found', 'not_writable_by_owner'),
            'agent:2 must NOT be able to revise shared org memory via add_evidence';

        -- Regression test for Bug #2 & #3: reader principal cannot write or mint_token
        PERFORM mind.set_context('tenant_alpha', NULL, true, NULL);
        DECLARE
            v_rtok   JSONB;
            v_rauth  JSONB;
            v_denied BOOLEAN := FALSE;
        BEGIN
            v_rtok := mind.mint_token('reader@acme.com', 'reader', ARRAY['default'], '{}', ARRAY['read'], 24, '', 'agent:reader');
            v_rauth := mind.authenticate_token(v_rtok->>'token');
            ASSERT v_rauth->>'owner_id' = 'agent:reader', 'authenticate_token must return pinned owner_id';

            PERFORM mind.set_context(v_rauth->>'tenant_id', (v_rauth->>'principal_id')::uuid, true, v_rauth->>'owner_id');
            BEGIN
                PERFORM mind.remember('Reader trying to write');
            EXCEPTION WHEN insufficient_privilege THEN
                v_denied := TRUE;
            END;
            ASSERT v_denied, 'reader principal must be blocked from mind.remember';

            v_denied := FALSE;
            BEGIN
                PERFORM mind.mint_token('escalated@acme.com', 'admin');
            EXCEPTION WHEN insufficient_privilege THEN
                v_denied := TRUE;
            END;
            ASSERT v_denied, 'non-admin principal must be blocked from mind.mint_token';
        END;

        PERFORM mind.set_context('tenant_alpha', NULL, true, NULL);

        -- Verify mind.owners registry & RLS isolation
        PERFORM mind.upsert_owner('role:sales', 'Sales Agents', 'role', 'Shared memory for outbound sales agents');
        ASSERT jsonb_array_length(mind.list_owners('role')) = 1, 'tenant_alpha should see registered role:sales owner';
        PERFORM mind.set_tenant('tenant_beta', true);
        ASSERT jsonb_array_length(mind.list_owners()) = 0, 'tenant_beta must not see tenant_alpha owners';
        PERFORM mind.set_tenant('tenant_alpha', true);
    END;

    RAISE NOTICE 'QuixiMind pure-SQL + multi-tenant RLS + owner_id + ACL + Code/Intent + RecMem/Desk + Doctor smoke test PASSED!';
END;
$$;

-- The bodies deliberately omit the relationships. Only visible, current
-- source edges should supply answers, even when lexical search has no hits.
DO $$
DECLARE
    result JSONB;
    reader JSONB;
BEGIN
    PERFORM mind.set_context('graph_test', NULL, true, NULL);
    PERFORM mind.ingest_source('org/red', 'Organization', 'Red Kites', p_aliases := ARRAY['RK']);
    PERFORM mind.ingest_source('org/blue', 'Organization', 'Blue Robins');
    PERFORM mind.ingest_source('people/kim', 'Person', 'Kim');
    PERFORM mind.ingest_source('people/pat', 'Person', 'Pat');
    PERFORM mind.link('source', 'people/kim', 'works_at', 'source', 'org/red');
    PERFORM mind.link('source', 'people/kim', 'advises', 'source', 'org/blue');
    PERFORM mind.link('source', 'people/pat', 'founded', 'source', 'org/red');
    PERFORM mind.link('source', 'people/kim', 'manages', 'source', 'people/pat');
    PERFORM mind.link('source', 'people/pat', 'works_at', 'source', 'org/blue');
    UPDATE mind.edges SET valid_until = now() WHERE src_id = 'people/pat' AND dst_id = 'org/blue';
    PERFORM mind.link('source', 'people/pat', 'works_at', 'source', 'org/red');
    UPDATE mind.edges SET valid_from = now() + interval '1 day'
        WHERE src_id = 'people/pat' AND dst_id = 'org/red' AND rel_type = 'WORKS_AT';

    result := mind.search_sources('Who works for RK?');
    ASSERT (result->>'count')::int = 1 AND result->'results'->0->>'uri' = 'people/kim',
        'Alias resolution must honor relation type and time';
    ASSERT result->'results'->0->>'evidence_kind' = 'graph_relation'
        AND result->'results'->0->'graph_links'->0->>'relation' = 'WORKS_AT',
        'Graph answers must expose the matching edge';
    ASSERT mind.search_sources('Where does Kim work?')->'results'->0->>'uri' = 'org/red',
        'Outgoing traversal must find the employer';
    result := mind.search_sources('Who links Red Kites with Blue Robins?');
    ASSERT (result->>'count')::int = 1 AND result->'results'->0->>'uri' = 'people/kim'
        AND jsonb_array_length(result->'results'->0->'graph_links') = 2,
        'Common neighbors require two live edges';
    ASSERT (mind.search_sources('Who founded Red Kites?', NULL, '{"language":"rust"}')->>'count')::int = 0,
        'Graph hits must honor chunk filters';
    ASSERT (mind.search_sources('Who works at RK?', NULL, '{"namespace":"other"}')->>'count')::int = 0,
        'Graph hits must honor namespaces';
    reader := mind.mint_token('graph-reader@example.com', 'reader', ARRAY['default'], ARRAY['org/blue', 'people/pat']);
    PERFORM mind.set_context('graph_test', (reader->>'principal_id')::uuid, true, NULL);
    ASSERT (mind.search_sources('Who advises Blue Robins?')->>'count')::int = 0,
        'An inaccessible anchor must not reveal its neighbors';
    ASSERT (mind.search_sources('Who founded Red Kites?')->>'count')::int = 0,
        'An inaccessible neighbor must not appear in graph results';
    ASSERT (mind.search_sources('Who manages the founder of Red Kites?')->>'count')::int = 0,
        'A hidden bridge must not connect two visible endpoints';
    RAISE NOTICE 'QuixiMind source relationship search PASSED!';
END;
$$;

-- A later revision must not change a historical answer. Use event timestamps,
-- since now() is fixed at the start of the surrounding transaction.
DO $$
DECLARE
    present_id UUID;
    future_id UUID;
    created TIMESTAMPTZ;
    revised TIMESTAMPTZ;
    result JSONB;
BEGIN
    PERFORM mind.set_context('temporal_test', NULL, true, NULL);
    present_id := (mind.remember('Deploy to Dublin', p_title := 'Dublin',
        p_confidence := 0.6, p_valid_from := now() - interval '1 day')->>'memory_id')::uuid;
    SELECT recorded_at INTO STRICT created FROM mind.belief_events
    WHERE memory_id = present_id AND event_type = 'created';
    PERFORM pg_sleep(0.002);
    result := mind.add_evidence(present_id, 'contradicts', '{"ref":"ops:1","trust":1}');
    SELECT recorded_at INTO STRICT revised FROM mind.belief_events
    WHERE id = (result->>'belief_event_id')::bigint;
    PERFORM mind.add_evidence(present_id, 'contradicts', '{"ref":"ops:1","trust":1}');

    ASSERT mind.as_of(created - interval '1 microsecond') = '[]'::jsonb,
        'A backdated memory was not known before its first belief event';
    ASSERT (mind.as_of(created)->0->>'confidence')::float = 0.6,
        'Later evidence must not rewrite the initial snapshot';
    ASSERT (mind.as_of(revised)->0->>'confidence')::float = 0.39,
        'The revision must be included at its exact timestamp';

    future_id := (mind.remember('Move to Oslo', p_title := 'Oslo',
        p_valid_from := now() + interval '1 day')->>'memory_id')::uuid;
    PERFORM mind.link('memory', present_id::text, 'CONTRADICTS', 'memory', future_id::text);
    ASSERT (mind.recall('Oslo')->>'count')::int = 0, 'Future memories must not be recalled';
    ASSERT (mind.recall('Oslo', NULL, '{"include_superseded":true}')->>'count')::int = 0,
        'Historical recall must not include future memories';
    ASSERT mind.recall('Dublin')->'results'->0->'contradictions' = '[]'::jsonb,
        'A future contradiction must not appear in recall metadata';
    ASSERT (SELECT reinforcement_count FROM mind.memories WHERE id = future_id) = 0,
        'Recalling a future memory must not reinforce it';
    ASSERT jsonb_array_length(mind.subgraph(ARRAY[present_id])->'nodes') = 1,
        'Graph expansion must respect validity';
    ASSERT mind.find_conflicts() = '[]'::jsonb AND NOT EXISTS (SELECT FROM mind.open_conflicts),
        'Future conflicts must remain hidden';
    ASSERT (SELECT count(*) FROM mind.active_memories) = 1
        AND (mind.stats()->>'active_memories')::int = 1, 'Active counts must agree';
    ASSERT jsonb_array_length(mind.as_of(now() + interval '1 day')) = 2,
        'A scheduled memory becomes visible exactly at valid_from';
    RAISE NOTICE 'QuixiMind temporal recall and confidence snapshots PASSED!';
END;
$$;

-- Verify quiximind_worker can drain embeddings across tenants without direct table access
RESET ROLE;
SET LOCAL ROLE quiximind_worker;

DO $$
DECLARE
    v_claimed INT;
    v_denied  BOOLEAN := FALSE;
BEGIN
    SELECT count(*) INTO v_claimed FROM mind.worker_claim_embeddings(10);
    ASSERT v_claimed >= 1, 'quiximind_worker should claim pending cross-tenant embeddings';

    BEGIN
        PERFORM count(*) FROM mind.memories;
    EXCEPTION WHEN insufficient_privilege THEN
        v_denied := TRUE;
    END;
    ASSERT v_denied, 'quiximind_worker must have no direct SELECT on mind.memories';

    RAISE NOTICE 'QuixiMind worker role isolation test PASSED!';
END;
$$;

ROLLBACK;
