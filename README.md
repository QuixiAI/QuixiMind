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
3. **Local embeddings by default, keyless SQL support.** `mind.recall()` and `mind.search_sources()` work out of the box with `query_embedding = NULL` (FTS + `pg_trgm` + exact alias/title + 1-hop `memory_neighborhoods` + deterministic intent + source-prefix boosts) and automatically fuse `pgvector` HNSW cosine similarity via RRF when vectors are supplied (e.g., via local **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)**).
4. **Two content layers + Zero-Copy Working Desk.**
   - **Layer 1 (Verbatim Evidence):** `mind.sources` & `mind.source_chunks` store `markdown`, `code` (with symbol definitions), `image` (shared text and image `vector(768)`), `text`, and **`conversation` turns** (`mind.record_turn`) with O(1) `content_hash` idempotency and exact line citations.
   - **Layer 2 (Distilled Beliefs):** `mind.memories` stores bitemporal (`valid_from` / `valid_until`) `episodic`, `semantic`, `procedural`, `preference`, and `goal` claims with computed-on-read decay, auto-reinforcement, and compression fidelity receipts.
   - **Working Desk (`mind.desk_items`):** Lightweight zero-copy pointers to hot chunks or memories for an active session, with pinning and idle GC.
5. **Calibrated, audited beliefs.** `mind.add_evidence()` updates confidence via `residual_v1`, deduplicates non-independent sources, links `SUPPORTS`/`CONTRADICTS` edges, and appends to a SHA-256 hash-chained `mind.belief_events` ledger.
6. **Relational graph (`WITH RECURSIVE`).** `mind.edges` + `mind.subgraph()` provide multi-hop graph expansion over B-tree indexes with cycle guards and per-hop ACL filtering—no external graph extension needed.
7. **Zero-broker async queues.** External embedding workers in any language drain `mind.worker_claim_embeddings()` (`FOR UPDATE SKIP LOCKED`), write vectors back with `mind.worker_store_embeddings()`, and dead-letter errors via `mind.worker_fail_embedding()`.

---

## Quickstart

### Option A — Install the local runtime

From a checkout on macOS or Linux, run `sh install.sh`. Building from source needs Bun, Rust, Make, a C compiler, curl and tar. After a full release is published, the following commands install the prebuilt package without a compiler, Bun, Docker or a separate embedding server.

**macOS and Linux**

```sh
curl -fsSL https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.sh | sh
export PATH="$HOME/.local/bin:$PATH"
```

**Windows PowerShell**

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.ps1)))
```

Setup downloads the pinned EmbeddingGemma 2 model and vision projector once (about 825 MiB). It checks both SHA-256 digests and tests PGlite, text and image embeddings. The installer uses a temporary database. Your data lives in `~/.quiximind/brain.pglite` by default. Run `qm setup` to repeat the checks. Set `QUIXIMIND_EMBEDDING_URL=off` before installation and during use to skip the model entirely.

```sh
qm ingest ./notes
qm search "What did we decide?"
qm search --image ./photo.jpg --modality image
```

### Desktop demo

Run `qm ui` after installation. The Rust/Tauri desktop app opens a local chat, starts the embedding sidecar and remembers both sides of each conversation. Try these three steps.

1. Click **Try a sample doc**, then send the suggested question about Project Orchard. Open a citation to jump to the matching passage.
2. Send **Remember that I prefer concise answers.** Open **Core memory** to see the saved preference.
3. Start a **New chat**, ask what you remember about Orchard, then open **Memory** to inspect the retrieved evidence.

Use **Ingest** to import multiple Markdown, text, code, CSV, JSON, PDF, DOCX or image files. PDF files need a text layer. Original files stay in place. The limit is 12 MiB per file, 8 MB of extracted text and 11 MiB per image. Clear **Use these files in chat** to keep them in the library without automatic recall. Enable chat only for trusted files. Re-importing the same path updates the document. **Forget** permanently removes a chat or document and its linked records, and blocks that origin from future imports.

**Providers & models** detects the Apple on-device model on supported Macs, plus Ollama, LM Studio, llama.cpp, vLLM and QuixiGate. The default selects an available on-device or direct local model. Without one, **Memory search** quotes matching passages and works without a generative model or key. Select QuixiGate, OpenAI, OpenRouter or a custom OpenAI-compatible endpoint to use another provider. Click **Load models** or enter a model ID. Keys entered in the app last for this session. The respective providers also accept `QUIXIGATE_API_KEY`, `OPENAI_API_KEY` and `OPENROUTER_API_KEY`.

Chat history uses `mind.record_turn` in the default namespace and honors the CLI's tenant, owner and database settings. A selected chat provider receives your message, recent conversation and matching evidence. Previous user messages are searchable across chats. Assistant turns are preserved in history and never automatically promoted to trusted facts. Unpinning a preference keeps the original chat. Stop other writers on the same PGlite directory before opening the UI. Linux needs WebKitGTK 4.1 and GTK 3. For a source build on Ubuntu, install `libwebkit2gtk-4.1-dev libgtk-3-dev librsvg2-dev` first.

For an MCP client, use `qm` as the command and `["mcp"]` as its arguments. Use the absolute path printed by the installer if the client has a different PATH. Each active process manages its own loopback embedding server, and subsequent launches reuse the cached files.

`qm ui`, `qm mcp`, `qm http`, `qm search`, `qm ingest`, `qm roots`, `qm context`, `qm intent` and `qm forget-origin` use PGlite unless you set `DATABASE_URL`. The other native database commands, including `qm doctor` and `qm recall`, require PostgreSQL. Pass `--docker` to the Unix installer or `-Docker` to the Windows installer to start PostgreSQL too. Set the printed `DATABASE_URL` for all commands to use that database.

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

QuixiMind launches [EmbeddingGemma 2 as a local sidecar](mcp/README.md#text-and-image-embeddings) on a unique loopback port. Source runs reuse a local build in `~/embeddinggemma.c` if available. Otherwise QuixiMind downloads and builds the pinned engine on first use. Set `QUIXIMIND_EMBEDDING_URL=off` to disable it or supply a URL to use an external server.

To try [image search](mcp/README.md#image-search) from `mcp/`, run `bun run ingest /path/to/photos` followed by `bun run search "red bicycle" --modality image`. Use `bun run search --image /path/to/example.jpg` to find related images and text.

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
| `mind.search_sources(query_text, query_embedding, opts)` | Layer 1 search with typed source links, lexical and vector ranking, URI boosts/exclusions, code and multimodal filters, and line citations |
| `mind.find_symbol(symbol, language, namespace, limit)` | Exact/prefix lookup for indexed code symbol definitions |
| `mind.subgraph(seed_ids, depth, rel_types, budget, namespace)` | `WITH RECURSIVE` multi-hop relational subgraph expansion with per-hop ACLs |
| `mind.belief_history(memory_id)` / `mind.as_of(timestamp, ...)` / `mind.find_conflicts(...)` | Audited belief lineage, bitemporal snapshots, and active `CONTRADICTS` pairs |
| `mind.doctor(namespace)` / `mind.repair(apply DEFAULT FALSE)` | 9 read-only integrity/RLS/hash-chain/queue checks + dry-run-by-default safe self-healing |
| `mind.stats(namespace)` | Tenant/owner/namespace telemetry |

Current recall uses the interval `valid_from <= now() < valid_until`, with an open end when `valid_until` is null. Even `include_superseded` excludes future starts. For a historical snapshot, `mind.as_of(t)` uses the last applied confidence recorded by `t`. Backdated claims appear only once recorded. Deleted memories remain hidden.

Source search can follow explicit links in either direction. For example, given two existing sources in the same owner scope and namespace, with `North Star` as the organization's title, run the following within your tenant context.

```sql
SELECT mind.link('source', 'people/riley', 'FOUNDED', 'source', 'org/north-star');
SELECT mind.search_sources('Who founded North Star?');
```

The linked person ranks first with `evidence_kind = 'graph_relation'` and the supporting edge in `graph_links`. The parser recognizes common questions about founding, employment, projects, investments, advising, ownership, management, links, dependencies and shared neighbors such as “What connects A and B?” It resolves names against visible titles, aliases, URIs and URI basenames. It requires active, stored links. Other phrasing falls back to regular search.

### Ranking, automatic context and multi-hop search

`mind.search_sources` and `mind.recall` rerank up to three times the requested limit (100 candidates maximum) inside the database. This deterministic second pass combines the existing fusion score with cosine similarity, name matches, and query terms weighted by how rare they are in the candidate set. For compound questions it rewards evidence covering each clause. The original score remains in `score` and the new score appears in `rerank_score`. Set `local_rerank` to `false` to skip the second pass. An external cross-encoder is optional.

Use `context: true` when automatically adding evidence to a conversation. The filter requires a named match, a matching relationship or code symbol, or corroborating terms in the body. A high vector similarity alone is insufficient. Ordinary search keeps nearest neighbors available. In context mode, pass the source URIs already visible to the conversation in `seen_uris`. The caller maintains this list within the active namespace. Rejected memories receive no reinforcement.

```sql
SELECT mind.search_sources('Notes on North Star?', NULL,
    '{"context":true, "seen_uris":["org/north-star"]}');
SELECT mind.search_sources('Who manages the founder of North Star?');
SELECT mind.search_sources('North Star', NULL,
    '{"relation_path":["-FOUNDED","-MANAGES"]}');
SELECT mind.search_sources('What calls computeScore?');
SELECT mind.search_sources('What does computeScore call?');
```

For an explicit path, supply a source name or URI and one to three steps. A plus sign follows an outgoing edge and a minus sign follows an incoming edge. The search excludes cycles, checks access and edge validity at every step, and keeps up to 32 neighbors per intermediate expansion, ordered by weight. Only matching endpoints are returned. The parser also recognizes nested questions about a founder, owner, manager, employer or advisor. For unlinked documents, keyless search can retrieve evidence from separate clauses joined by “and” or “versus”.

### Trusted automatic context

```sh
qm ingest ./notes --project atlas
qm roots list
qm roots trust ./notes
qm context "Who owns deployment?" --project atlas --session work --token-budget 1500
qm roots untrust ./notes
```

Folder imports begin in manual search. Approval applies to the entire canonical directory, including future imports and images. Check its contents first. You can also use the hash from `qm roots list`, including for roots imported before this upgrade. Git origins are normalized to host and repository path, stripped of credentials and hashed. Without a remote, the canonical repository or directory path is hashed. Use `--project` or `QUIXIMIND_PROJECT_ID` for a stable override across unrelated directories. `qm search --project ID` filters manual search.

`qm ingest ./notes --watch` reconciles on startup, debounces changes for 1.5 seconds and retries failed scans. Add `--sync` to retire missing files. PGlite allows one writer per directory. To watch while serving requests, set `QUIXIMIND_WATCH=/absolute/path/to/notes` on `qm mcp` or `qm http`. Deletion sync on services requires `QUIXIMIND_WATCH_SYNC=1`. Stop that writer before using a separate local CLI process on the same database.

`mind.context(query, embedding, opts)` combines trusted preferences, working desk entries, project memories and cited source passages. The default budget is 1,500 estimated tokens and eight results. The response includes selection reasons, citations, neighbors, usage and a deep-recall recommendation. Use `seen_ids` and `seen_uris` to avoid repeats. Context deduplicates normalized passages and applies maximal marginal relevance with a default relevance weight of 0.7. Direct recall and source search accept `mmr` and `dedup` as opt-ins. Context reads do not reinforce candidates. Explicit recall reinforces only eligible, writable results after ranking.

Direct user memories and reviewed documents can contribute to automatic context. Inferred memories require complete trusted dependencies. Missing, changed, revoked or cyclic evidence fails closed. Agent writes and raw transcripts remain review-only. SQL administrators are trusted to assign provenance. The [optional OpenClaw plugin](extensions/openclaw/) provides verified pre-compaction saves, reminders, private storage and bounded host-model recall.

### Core memory and review

`qm profile show` reports separate usage for preferences and pinned agent notes. Defaults are 1,375 and 2,200 characters. Change `profile.user_chars` and `profile.agent_chars` in `mind.config` to set different capacities. OpenClaw saves the membership IDs and their revision for a session. Deleted, superseded or ineligible evidence drops out on the next request. Use `qm profile pin UUID`, `qm profile unpin UUID` or `qm profile refresh` to refresh the selection.

```sh
qm memory propose '[{"op":"add","type":"preference","content":"Use metric units"}]'
qm memory pending
qm memory review PROPOSAL_UUID
qm memory approve PROPOSAL_UUID
qm memory status
```

`qm memory reject PROPOSAL_UUID` closes a proposal without publishing it. One batch can contain up to 24 changes. Use `replace` with `id` and `content`, `patch` with `id`, a unique `find` string and replacement `content`, or `remove` with `id`. The database checks scope, versions and evidence again before publishing the entire batch. Pending changes expire after 30 days. The `propose_memory` MCP tool can stage changes. Approval requires an administrator through the CLI or `POST /memory`. `memory_stats` returns aggregate counts and profile capacity without note text. Usage counters cover turns with delivery IDs and model usage reported by the host.

Automatic context screens for common credential patterns, hidden control characters and instruction overrides. This is a heuristic. Keep secrets out of indexed data. Explicit source lookup can still return unsafe raw material. Treat all retrieved text as data.

### Conversation history

The [Hermes provider](extensions/hermes/) and [OpenClaw plugin](extensions/openclaw/) keep transcript capture and periodic learning off by default. Enable them independently. Each host uses its own owner, namespace and data directory. The CLI infers the current project. Use `--global` for records without a project or `--project NAME` for a configured project.

```sh
qm sessions browse
qm sessions discover "green tea" --exclude CURRENT_SESSION
qm sessions search "tea" --speaker user --session SESSION
qm sessions read --session SESSION --offset 10 --limit 10
qm sessions scroll --session SESSION --anchor 14 --limit 5
qm sessions import turns.jsonl --dry-run
qm sessions import turns.jsonl --confirm FINGERPRINT
```

The archive supports `--after` and `--before` ISO timestamps, `--participant` and `--lineage ROOT_SESSION`. Scroll anchors are zero-based chunk indexes. Search returns a citation and up to 2,000 characters per excerpt. For import, supply one JSON object per line with `session_id`, stable `message_id`, `speaker` (`user` or `assistant`) and `text`. Optional fields include `turn_at` and `participant_id`. The preview rolls back the import. Replaying the same IDs is safe and conflicting content aborts the batch.

### Reminders and forgetting

```sh
qm intent create "Check the gate" --keyword airport --memory-id UUID --project atlas
qm intent match "At the airport" --turn-id turn-1 --project atlas
qm intent list --project atlas
qm intent complete INTENT_UUID --project atlas
qm intent cancel INTENT_UUID --project atlas
```

Use a trusted memory in the same project. Optional `--session`, `--channel` and `--expires-at` restrict delivery. Matching uses keywords or vector similarity of at least 0.65. A turn can receive three reminders. Each reminder defaults to three deliveries, a 24-hour cooldown and a 90-day expiry. Reusing a turn ID replays the delivery without spending another use. Passing `turn_id` to context enables reminder delivery within the budget. Omit it for read-only retrieval. Reminders never execute actions. `mind.maintain(namespace)` expires old reminders and promotes exact repeated, reviewed turns across sessions.

Use `mind.forget` and `mind.restore` for reversible removal. Permanent removal requires an administrator and a fresh preview.

```sh
qm forget-origin --session SESSION_ID --dry-run
qm forget-origin --session SESSION_ID --confirm FINGERPRINT
```

Use exactly one of `--session`, `--participant`, `--source` (URI or ID) and `--root` (path or hash). Keep tenant, owner and namespace identical for both commands. Review every affected ID. Erasure follows recorded dependencies, including summaries with multiple inputs, and clears related graph data, desk entries, evidence, jobs and reminders. The database keeps a content-free receipt and a hashed suppression marker. Files, host transcripts, backups and untracked copies remain outside its scope. Permanent forgetting is a logical database deletion.

### Hierarchical ingestion and citations

```bash
qm ingest ./notes
qm search "How long is a session valid?" --context-tokens 512
qm ingest ./notes --sync
```

QuixiMind groups Markdown passages by nested headings and code passages by detected symbols. It embeds each passage with its document title and heading path. Search keeps the matching `snippet`, `chunk_id` and line range intact. The result also includes `heading_path`, `depth`, `parent_chunk_id` and up to two separately cited neighbors in `context_chunks`. Use `--context-tokens 0` to disable neighbors.

Repeat imports skip embedding unchanged files and reuse matching vectors within edited files. Directory scans respect nested `.gitignore` files. **Use `--sync` only for a complete directory scan.** It soft-deletes previously imported files missing from that root, including newly ignored and empty text files. Ordinary imports retain missing files. See the [importer guide](mcp/README.md#ingest-a-markdown-code-or-image-folder) for root identity and upgrades.

Code search recognizes definitions, references, callers, imports, and calls made by an indexed function. It cites the matched chunk and its line range. Matching relies on symbol names and source text. Dynamic dispatch, shadowed names, generated code and import aliases can produce ambiguous or incomplete results. Use the same root when reimporting a project.

The [retrieval benchmarks](mcp/bench/README.md) use GBrain's fixtures and scorers, with keyless runs for both engines and local EmbeddingGemma runs for QuixiMind.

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
│   ├── 01c_origins.sql
│   ├── 02_indexes.sql
│   ├── 03_functions_write.sql
│   ├── 03b_functions_recmem_desk.sql
│   ├── 03c_diversity.sql
│   ├── 04_functions_read.sql
│   ├── 04b_context.sql
│   ├── 04c_capture.sql
│   ├── 04d_forget.sql
│   ├── 05_functions_queues.sql
│   ├── 05b_functions_doctor.sql
│   ├── 06_views.sql
│   └── 07_rls.sql
├── ui/                     # Rust/Tauri chat and document demo
├── extensions/hermes/      # Optional Hermes memory provider
├── extensions/openclaw/    # Optional memory-slot provider
├── mcp/                   # First-party thin MCP server + PGLite + ingestor + embeddinggemma.c worker
├── cli/                   # First-party native Rust CLI (`qm`) with embedded SQL & TLS
├── tests/
│   └── smoke_test.sql     # Pure-SQL ABI, RLS, owner_id, ACL, RecMem/Desk, Doctor & worker tests
└── examples/
    └── python-api/
```

## License

[MIT](LICENSE)
