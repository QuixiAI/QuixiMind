# QuixiMind

**A pure-SQL cognitive memory kernel for AI. The interface is the PostgreSQL port.**

QuixiMind is not an SDK, an agent framework, or a language-locked service. **The database schema (`sql/`) *is* the entire project.** Every client—whether a TypeScript MCP server, a Rust CLI, a Python FastAPI service, a Go daemon, or `psql`—connects directly to PostgreSQL and gets the exact same ACID semantics, hybrid retrieval, relational graph traversal, calibrated belief revision, and audit trail.

---

## Design Philosophy

1. **The PostgreSQL port is the API.** All cognitive state and pure deterministic logic live in the `mind.*` SQL schema. Build whatever software you want around it in any programming language.
2. **Stock PostgreSQL portability.** Requires only standard extensions (`vector`, `pg_trgm`, `pgcrypto`)—**no Apache AGE** and **no `pg_http` inside SQL**. Runs unchanged on Docker (`pgvector/pgvector:pg16`), Supabase, Neon, AWS RDS, local Postgres, or embedded PGLite.
3. **Keyless by default, hybrid when embedded.** `mind.recall(query_text, query_embedding)` works out of the box with `query_embedding = NULL` (full-text BM25 + exact alias/title + trigram + cognitive priors) and automatically fuses `pgvector` HNSW cosine similarity via Reciprocal Rank Fusion (RRF) when vectors are supplied.
4. **Two-layer cognitive substrate.**
   - **Layer 1 (Verbatim Sources):** `mind.sources` & `mind.source_chunks` preserve raw documents with source trust tiers (`user_direct`, `verified_doc`, `agent_inferred`, `external_raw`, `quarantined`).
   - **Layer 2 (Typed Memories):** `mind.memories` stores bitemporal (`valid_from` / `valid_until`) `episodic`, `semantic`, `procedural`, `preference`, and `goal` claims with computed-on-read decay strength and compression fidelity.
5. **Calibrated, audited beliefs.** `mind.add_evidence()` updates confidence via `residual_v1`, deduplicates non-independent sources, links `SUPPORTS`/`CONTRADICTS` edges, and appends to a SHA-256 hash-chained `mind.belief_events` ledger.
6. **Relational graph (`WITH RECURSIVE`).** `mind.edges` + `mind.subgraph()` provide multi-hop graph expansion over B-tree indexes with cycle guards and active-memory filtering—no external graph extension needed.
7. **Zero-broker async queues.** External embedding workers in any language can poll `mind.claim_embedding_batch()` (`FOR UPDATE SKIP LOCKED`) and write vectors back with `mind.store_embeddings()`.

---

## Quickstart

### Option A: One-Liner Install + Prebuilt Docker DB (Zero Source Clone)

**macOS & Linux** (installs native `quiximind` Rust CLI + starts `ghcr.io/quixiai/quiximind:latest` on port `5439`):
```bash
curl -fsSL https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.sh | sh -s -- --docker --port 5439
quiximind doctor
```

**Windows (PowerShell):**
```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.ps1))) -Docker -Port 5439
```

**Or run the prebuilt container directly:**
```bash
docker run -d --name quiximind --restart unless-stopped \
  -p 127.0.0.1:5439:5432 \
  -v quiximind_data:/var/lib/postgresql/data \
  ghcr.io/quixiai/quiximind:latest
```

### Option B: Bring Your Own Postgres (Supabase / Neon / RDS / Local)

The `quiximind` Rust binary embeds all `sql/*.sql` files — initialize any PostgreSQL database in one command with no `psql` or repo clone:
```bash
export DATABASE_URL="postgres://user:pass@host:5432/dbname"
quiximind init-db                   # or: quiximind init-db --skip-rls-roles (managed DBs without CREATEROLE)
quiximind doctor
```

### Option C: Zero-Docker Local (Embedded PGLite WASM, Zero API Keys)

```bash
cd mcp && bun install
bun run ingest ../README.md          # creates ~/.quiximind/brain.pglite automatically
bun run start                        # stdio MCP server on embedded PGLite
```

### Option D: From Source (Docker Compose)

```bash
# 1. Start PostgreSQL + pgvector with the mind.* schema auto-loaded
docker compose up -d

# 2. Run the pure-SQL + RLS + ACL + code/intent + RecMem/Desk + doctor smoke test
docker exec -i quiximind_db psql -U quiximind -d quiximind -v ON_ERROR_STOP=1 < tests/smoke_test.sql

# 3. Talk directly to the brain over psql as the RLS-enforced app role
docker exec -it quiximind_db psql -U quiximind_app -d quiximind \
  -c "SELECT mind.set_tenant('acme'); SELECT mind.stats();"

# 4. Optional: start the OAuth Bearer-token HTTP API gateway
export DATABASE_URL="postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
cd mcp && bun run start:http
```

Connection string (RLS-enforced non-superuser role):
```text
postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind
```

---

## Multi-Tenant Row-Level Security (RLS)

Every table in `mind.*` carries a `tenant_id TEXT NOT NULL DEFAULT mind.current_tenant()` column with **`ENABLE ROW LEVEL SECURITY`**, **`FORCE ROW LEVEL SECURITY`**, and a fail-closed policy (`tenant_id = mind.current_tenant()`). All views use `WITH (security_invoker = true)`.

- **Unscoped sessions fail closed:** If `mind.tenant_id` is not set, `SELECT` returns `0` rows and `INSERT`/`UPDATE`/`DELETE` are rejected.
- **Session binding (CLI / single-tenant):** `SELECT mind.set_tenant('acme');` (or `SET mind.tenant_id = 'acme';`)
- **Transaction binding (connection pools / web APIs):** `SELECT mind.set_tenant('acme', true);` (or `SET LOCAL mind.tenant_id = 'acme';`) inside `BEGIN ... COMMIT`.
- **Use `quiximind_app` (not superuser `quiximind`)** for all application traffic so PostgreSQL enforces RLS on every query and function call.
- **Composite `(tenant_id, id)` foreign keys** make cross-tenant UUID references structurally impossible even on raw inserts.
- **`pgvector` HNSW iterative scan:** `mind.recall()` automatically sets `hnsw.iterative_scan = relaxed_order` (on `pgvector >= 0.8`) so RLS filtering never starves small tenants in a shared HNSW index.
- **Background embedding workers:** Connect as the narrow `quiximind_worker` role, which has zero direct table access and can only call `mind.worker_claim_embeddings(limit)` and `mind.worker_store_embeddings(items)`.

---

## SQL ABI Reference (`mind.*`)

### Write Contract (`sql/03_functions_write.sql`)
| Function | Purpose |
|---|---|
| `mind.ingest_source(uri, content, title, trust, namespace, aliases, metadata)` | Store verbatim document, split into chunks, enqueue embeddings |
| `mind.remember(content, type, title, confidence, importance, trust, source_refs, aliases, namespace, valid_from, embedding, metadata, actor)` | Store a typed cognitive memory + genesis belief event |
| `mind.add_evidence(memory_id, stance, source, related_memory_id, actor)` | Calibrated `residual_v1` confidence revision + independence dedupe + audit ledger + edge |
| `mind.link(src_type, src_id, rel_type, dst_type, dst_id, weight, properties, namespace)` | Upsert a typed relational graph edge |
| `mind.supersede(old_id, new_id, reason, actor)` | Close `valid_until` on an outdated memory, link `SUPERSEDES`, record lineage |
| `mind.compress_memories(memory_ids, summary_content, fidelity, namespace, actor, notes)` | Deliberate forgetting: archive originals, create summary with fidelity receipt |
| `mind.forget(memory_id)` / `mind.restore(memory_id)` / `mind.purge(memory_id, confirm_id)` | 72h soft-delete window + explicit confirmation gate for permanent purge |
| `mind.reinforce(memory_ids)` | Reset decay clock on recalled/used memories |

### Read Contract (`sql/04_functions_read.sql`)
| Function | Purpose |
|---|---|
| `mind.recall(query_text, query_embedding DEFAULT NULL, opts JSONB)` | Hybrid `pgvector` HNSW + FTS + alias/title + trigram + RRF + cognitive priors + `create_safety` + `contradictions` |
| `mind.subgraph(seed_ids, depth, rel_types, budget, namespace)` | `WITH RECURSIVE` multi-hop relational subgraph expansion |
| `mind.belief_history(memory_id)` | Full hash-chained belief revision audit trail |
| `mind.as_of(timestamp, namespace, limit)` | Bitemporal point-in-time memory snapshot |
| `mind.find_conflicts(namespace)` | Surface active `CONTRADICTS` pairs |
| `mind.stats(namespace)` | Namespace health & counts |

### Async Worker Queues (`sql/05_functions_queues.sql`)
| Function | Purpose |
|---|---|
| `mind.claim_embedding_batch(limit)` | Claim pending memories/chunks with `FOR UPDATE SKIP LOCKED` |
| `mind.store_embeddings(items_jsonb)` | Write vectors back and mark queue items complete |
| `mind.recompute_neighborhoods(limit)` | Refresh stale 1-hop associative neighborhoods |

---

## First-Party MCP Server (`mcp/`)

QuixiMind includes a thin, first-party MCP server and background embedding worker in [`mcp/`](mcp/) powered by **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)** (`http://127.0.0.1:42666/api/embed`, 768-dim):

- **Zero cognitive logic in TypeScript:** `mcp/` only handles MCP stdio transport, `mind.set_context(...)` transaction binding, optional `embeddinggemma.c` calls, optional cross-encoder reranking (`QUIXIMIND_RERANK_API_KEY` / `VOYAGE_API_KEY`), and zero-Docker PGLite bootstrapping.
- **Graceful keyless fallback:** If `embeddinggemma.c` isn't running (or `QUIXIMIND_EMBEDDING_URL=off`), `recall` runs keyless lexical + alias + graph retrieval automatically and `remember` queues rows for `bun run worker`.
- **OAuth Bearer HTTP gateway (`bun run start:http`):** Authenticates `Authorization: Bearer qm_...` tokens via `mind.authenticate_token()` and enforces per-member namespace & URI-prefix ACLs inside SQL.

## First-Party Native Rust CLI (`cli/`)

A single-binary Rust CLI ([`cli/`](cli/)) speaking directly to PostgreSQL as `quiximind_app` (zero Bun/Node/Python required):

```bash
cd cli && cargo build --release
./target/release/quiximind doctor
./target/release/quiximind stats
```

## Examples (Other Languages over the Postgres Port)

See [`examples/`](examples/) for additional thin clients talking straight to PostgreSQL:

- **[`examples/python-api/`](examples/python-api/)** — Multi-tenant Python `FastAPI` + `asyncpg` REST API

---

## Project Layout

```text
QuixiMind/
├── docker-compose.yml
├── sql/                   # Standalone pure-SQL cognitive kernel (the ABI)
│   ├── 00_extensions_and_schema.sql
│   ├── 01_tables.sql
│   ├── 01b_acl_oauth.sql
│   ├── 02_indexes.sql
│   ├── 03_functions_write.sql
│   ├── 03b_functions_recmem_desk.sql
│   ├── 04_functions_read.sql
│   ├── 05_functions_queues.sql
│   ├── 05b_functions_doctor.sql
│   ├── 06_views.sql
│   └── 07_rls.sql
├── mcp/                   # First-party thin MCP server + PGLite + ingestor + embeddinggemma.c worker
├── cli/                   # First-party native Rust CLI over the Postgres port
├── tests/
│   └── smoke_test.sql     # Pure-SQL ABI, RLS, ACL, RecMem/Desk, Doctor & worker tests
└── examples/
    └── python-api/
```

## License

[MIT](LICENSE)
