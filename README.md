# QuixiMind

**A pure-SQL cognitive memory kernel for AI. The interface is the PostgreSQL port.**

[![CI](https://github.com/QuixiAI/QuixiMind/actions/workflows/ci.yml/badge.svg)](https://github.com/QuixiAI/QuixiMind/actions/workflows/ci.yml)
[![Docker](https://github.com/QuixiAI/QuixiMind/actions/workflows/docker.yml/badge.svg)](https://github.com/orgs/QuixiAI/packages/container/package/quiximind)
[![MIT License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

QuixiMind is not an SDK, an agent framework, or a language-locked service. **The database schema (`sql/`) *is* the entire project.** Every client—whether a TypeScript MCP server, a native Rust CLI (`qm`), a Python FastAPI service, a Go daemon, or `psql`—connects directly to PostgreSQL and gets the exact same ACID semantics, hybrid retrieval, relational graph traversal, calibrated belief revision, RecMem + Working Desk, and fail-closed multi-tenant RLS.

---

## Design Philosophy

1. **The PostgreSQL port is the API.** All cognitive state and deterministic logic live in the `mind.*` SQL schema (~15 tables, ~55 functions). Build whatever software you want around it in any programming language.
2. **Stock PostgreSQL + PGLite portability.** Requires **only** `vector` (`pgvector`) and `pg_trgm`—**no `pgcrypto`, no Apache AGE, no `pg_http`**. Runs identically on zero-Docker embedded **PGLite WASM**, Docker (`pgvector/pgvector:pg16`), Supabase, Neon, AWS RDS, and local Postgres.
3. **Keyless by default, hybrid when embedded.** `mind.recall()` and `mind.search_sources()` work out of the box with `query_embedding = NULL` (FTS + `pg_trgm` + exact alias/title + 1-hop `memory_neighborhoods` + deterministic intent + source-prefix boosts) and automatically fuse `pgvector` HNSW cosine similarity via RRF when vectors are supplied (e.g., via local **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)**).
4. **Two content layers + Zero-Copy Working Desk.**
   - **Layer 1 (Verbatim Evidence):** `mind.sources` & `mind.source_chunks` store `markdown`, `code` (with symbol definitions), `image` (multimodal `vector(1024)`), `text`, and **`conversation` turns** (`mind.record_turn`) with O(1) `content_hash` idempotency and exact line citations.
   - **Layer 2 (Distilled Beliefs):** `mind.memories` stores bitemporal (`valid_from` / `valid_until`) `episodic`, `semantic`, `procedural`, `preference`, and `goal` claims with computed-on-read decay, auto-reinforcement, and compression fidelity receipts.
   - **Working Desk (`mind.desk_items`):** Lightweight zero-copy pointers to hot chunks or memories for an active session, with pinning and idle GC.
5. **Calibrated, audited beliefs.** `mind.add_evidence()` updates confidence via `residual_v1`, deduplicates non-independent sources, links `SUPPORTS`/`CONTRADICTS` edges, and appends to a SHA-256 hash-chained `mind.belief_events` ledger.
6. **Relational graph (`WITH RECURSIVE`).** `mind.edges` + `mind.subgraph()` provide multi-hop graph expansion over B-tree indexes with cycle guards and per-hop ACL filtering—no external graph extension needed.
7. **Zero-broker async queues.** External embedding workers in any language drain `mind.worker_claim_embeddings()` (`FOR UPDATE SKIP LOCKED`), write vectors back with `mind.worker_store_embeddings()`, and dead-letter errors via `mind.worker_fail_embedding()`.

---

## Quickstart

### Option A: One-Liner Install + Prebuilt Docker DB (Zero Source Clone)

**macOS & Linux** (installs native `qm` Rust CLI + starts `ghcr.io/quixiai/quiximind:latest` on port `5439`):
```bash
curl -fsSL https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.sh | sh -s -- --docker --port 5439
qm doctor
```

**Windows (PowerShell):**
```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.ps1))) -Docker -Port 5439
```

**Or run the prebuilt public GHCR container directly:**
```bash
docker run -d --name quiximind --restart unless-stopped \
  -e POSTGRES_PASSWORD=quiximind \
  -p 127.0.0.1:5439:5432 \
  -v quiximind_data:/var/lib/postgresql/data \
  ghcr.io/quixiai/quiximind:latest
```

### Option B: Bring Your Own Postgres (Supabase / Neon / RDS / Local)

The `qm` Rust binary embeds all `sql/*.sql` files and speaks native `rustls` TLS automatically for remote hosts—initialize any PostgreSQL database in one command with no `psql` or repo clone:
```bash
export DATABASE_URL="postgres://user:pass@host:5432/dbname?sslmode=require"
qm init-db                   # or: qm init-db --skip-rls-roles (managed DBs without CREATEROLE)
qm doctor
```

### Option C: Zero-Docker Local (Embedded PGLite WASM, Zero API Keys)

```bash
cd mcp && bun install
bun run ingest ../README.md          # creates & auto-migrates ~/.quiximind/brain.pglite
bun run start                        # stdio MCP server on embedded PGLite
```

### Option D: From Source (Docker Compose)

```bash
# 1. Start PostgreSQL + pgvector with the mind.* schema auto-loaded
docker compose up -d

# 2. Run the pure-SQL + RLS + owner_id + ACL + code/intent + RecMem/Desk + doctor smoke suite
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

## Multi-Tenancy, `owner_id` (Shared vs. Private) & Team ACLs

QuixiMind separates access along three orthogonal axes, all enforced by PostgreSQL RLS:

| Axis | Meaning | Example |
|---|---|---|
| **`tenant_id`** | Hard org / customer isolation (`ENABLE` + `FORCE ROW LEVEL SECURITY` + composite `(tenant_id, id)` FKs on every table) | `'acme'` |
| **`owner_id` (nullable)** | **Private vs. shared** within a tenant (`NULL` = shared org-wide; non-`NULL` = private to an agent, user, role, or service; directory in `mind.owners`) | `NULL` (shared) or `'role:sales'`, `'agent:coder-7'` |
| **`namespace`** | Logical topic / domain within a tenant | `'engineering'`, `'wiki'`, `'code'` |

- **Fail-closed default:** When `mind.tenant_id` is unset, `SELECT` returns `0` rows and writes are rejected.
- **Shared + private reads, isolated writes:** An agent bound to `owner_id = 'role:sales'` reads **both** shared (`owner_id IS NULL`) org memories and its own private memories (filterable via `opts.scope = 'all' | 'shared' | 'private'`), can only mutate its own `owner_id`, and cannot tamper with shared org memories or other owners' rows.
- **Per-member OAuth Bearer tokens:** `mind.mint_token()` (admin-only) creates `mind.principals` (pinned to `role`, `owner_id`, `allowed_namespaces`, `denied_uri_prefixes`) and SHA-256-hashed `mind.oauth_tokens`, authenticated via `mind.authenticate_token()`.
- **Connection pooling:** Always bind context per transaction using `SELECT mind.set_context(tenant, principal, true, owner)` (`SET LOCAL`) inside `BEGIN ... COMMIT`.
- **Roles:** Connect app traffic as `quiximind_app` (`NOBYPASSRLS`) and background embedding workers as `quiximind_worker` (zero direct table access; can only execute `worker_*_embeddings`).

---

## SQL ABI Reference (`mind.*`)

### Write & Owner Contract (`sql/03_functions_write.sql`, `sql/01b_acl_oauth.sql`)
| Function | Purpose |
|---|---|
| `mind.ingest_source(...)` / `mind.ingest_source_chunks(...)` | Idempotent (`content_hash`) verbatim document, code-symbol, or image ingestion |
| `mind.remember(...)` | Store a typed bitemporal cognitive memory + genesis belief event |
| `mind.add_evidence(memory_id, stance, source, related_memory_id, actor)` | Calibrated `residual_v1` confidence revision + independence dedupe + hash-chained ledger + edge |
| `mind.link(...)` | Upsert a typed relational graph edge |
| `mind.supersede(old_id, new_id, reason, actor)` | Close `valid_until`, link `SUPERSEDES`, record lineage |
| `mind.compress_memories(memory_ids, summary, fidelity, ...)` | Deliberate forgetting: archive originals, create summary with fidelity receipt |
| `mind.forget(id)` / `mind.restore(id)` / `mind.purge(id, confirm_id)` | 72h soft-delete window + explicit confirmation gate for permanent purge |
| `mind.upsert_owner(id, name, kind, description, ...)` / `mind.list_owners(...)` | Register & list agents, users, roles, teams, or services in `mind.owners` |
| `mind.mint_token(...)` / `mind.revoke_token(id)` / `mind.authenticate_token(raw)` | Admin-gated OAuth Bearer token lifecycle & cross-tenant auth |

### Read, Graph & Diagnostics Contract (`sql/04_functions_read.sql`, `sql/05b_functions_doctor.sql`)
| Function | Purpose |
|---|---|
| `mind.recall(query_text, query_embedding DEFAULT NULL, opts JSONB)` | Intent-aware hybrid `pgvector` HNSW (`relaxed_order`) + FTS + alias/title + 1-hop `memory_neighborhoods` + RRF + auto-reinforce + `scope` + `create_safety` |
| `mind.search_sources(query_text, query_embedding, opts, multimodal_embedding)` | Per-source max-pooled Layer 1 search with intent, URI-prefix boosts/exclusions, code & multimodal filters, exact line citations |
| `mind.find_symbol(symbol, language, namespace, limit)` | Exact/prefix lookup for indexed code symbol definitions |
| `mind.subgraph(seed_ids, depth, rel_types, budget, namespace)` | `WITH RECURSIVE` multi-hop relational subgraph expansion with per-hop ACLs |
| `mind.belief_history(memory_id)` / `mind.as_of(timestamp, ...)` / `mind.find_conflicts(...)` | Audited belief lineage, bitemporal snapshots, and active `CONTRADICTS` pairs |
| `mind.doctor(namespace)` / `mind.repair(apply DEFAULT FALSE)` | 9 read-only integrity/RLS/hash-chain/queue checks + dry-run-by-default safe self-healing |
| `mind.stats(namespace)` | Tenant/owner/namespace telemetry |

### Consolidated RecMem & Zero-Copy Desk (`sql/03b_functions_recmem_desk.sql`)
| Function | Purpose |
|---|---|
| `mind.record_turn(session_id, content, speaker, namespace, embedding, pin_to_desk)` | Concurrency-safe turn capture into Layer 1 (`source_kind = 'conversation'`) |
| `mind.desk_load(...)` / `mind.desk_pin(...)` / `mind.desk_list(...)` / `mind.desk_clear(...)` / `mind.desk_gc()` | Zero-copy session working desk with pinning and idle GC |
| `mind.find_recurring_turns(...)` / `mind.promote_chunks(...)` | Detect repeated themes across sessions and promote idempotently to Layer 2 with provenance |

### Async Worker Queues (`sql/05_functions_queues.sql`)
| Function | Purpose |
|---|---|
| `mind.worker_claim_embeddings(limit)` / `mind.worker_store_embeddings(items)` / `mind.worker_fail_embedding(...)` | Cross-tenant `FOR UPDATE SKIP LOCKED` embedding queue with retry & dead-lettering (granted only to `quiximind_worker`) |
| `mind.recompute_neighborhoods(limit)` | Refresh stale 1-hop associative neighborhoods |

---

## First-Party MCP Server (`mcp/`) & Native Rust CLI (`cli/` → `qm`)

- **[`mcp/`](mcp/) (TypeScript / Bun):** Thin stdio MCP server, zero-Docker auto-migrating PGLite driver, **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)** client & queue worker (`bun run worker`), optional cross-encoder reranker (`QUIXIMIND_RERANK_API_KEY` / `VOYAGE_API_KEY`), zero-LLM Markdown/code/image folder ingestor (`bun run ingest <path> [--owner <id>|--shared]`), and OAuth Bearer HTTP gateway (`bun run start:http`).
- **[`cli/`](cli/) (Rust → `qm`):** Single-binary native CLI with `rustls` TLS, embedded `sql/*.sql` (`qm init-db`), `--tenant` / `--owner` / `--principal` context flags, and full `mind.*` command coverage (`remember`, `recall`, `search-sources`, `find-symbol`, `evidence`, `history`, `link`, `supersede`, `subgraph`, `record-turn`, `desk-list`, `desk-clear`, `recurring`, `promote`, `forget`, `restore`, `purge`, `compress`, `as-of`, `conflicts`, `upsert-owner`, `list-owners`, `mint-token`, `doctor`, `repair`, `stats`).
- **[`examples/python-api/`](examples/python-api/):** Multi-tenant `FastAPI` + `asyncpg` REST example.

---

## Project Layout

```text
QuixiMind/
├── Dockerfile             # Prebuilt pgvector/pgvector:pg16 + sql/ (ghcr.io/quixiai/quiximind)
├── docker-compose.yml
├── install.sh             # macOS / Linux SHA-256 verified installer (+ --docker)
├── install.ps1            # Windows PowerShell SHA-256 verified installer (+ -Docker)
├── .github/workflows/     # CI (PG16 + PGLite + Rust), multi-arch GHCR Docker, Releases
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
├── cli/                   # First-party native Rust CLI (`qm`) with embedded SQL & TLS
├── tests/
│   └── smoke_test.sql     # Pure-SQL ABI, RLS, owner_id, ACL, RecMem/Desk, Doctor & worker tests
└── examples/
    └── python-api/
```

## License

[MIT](LICENSE)
