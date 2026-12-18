# QuixiMind MCP Server & `embeddinggemma.c` Worker

First-party thin MCP adapter for QuixiMind.

**Design invariant:** Zero cognitive logic lives here. Every memory operation, hybrid RRF ranker, belief revision, relational subgraph traversal, and RLS policy lives in [`../sql/`](../sql/). This package handles only:
1. MCP stdio transport & Zod input validation
2. Per-request tenant binding (`SELECT mind.set_tenant($1, true)`) as `quiximind_app`
3. Optional local embeddings via **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)** (`http://127.0.0.1:42666/api/embed`, 768-dim, `search_query:` / `search_document:` task prefixes) — gracefully falling back to keyless lexical + alias + graph recall when offline.

## Setup

```bash
bun install
```

### Run the MCP server (stdio)

```bash
export DATABASE_URL="postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
export QUIXIMIND_TENANT_ID="default"
# Optional: points to local QuixiAI/embeddinggemma.c by default; set "off" for keyless mode
export QUIXIMIND_EMBEDDING_URL="http://127.0.0.1:42666/api/embed"

bun run start
```

### Claude Code / Cursor MCP config

```json
{
  "mcpServers": {
    "quiximind": {
      "command": "bun",
      "args": ["run", "/path/to/QuixiMind/mcp/src/index.ts"],
      "env": {
        "DATABASE_URL": "postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind",
        "QUIXIMIND_TENANT_ID": "default",
        "QUIXIMIND_EMBEDDING_URL": "http://127.0.0.1:42666/api/embed"
      }
    }
  }
}
```

### Ingest a Markdown / code folder (zero LLM calls)

Walks files, parses YAML frontmatter (`title`, `aliases`, `tags`), chunks by Markdown headings with exact `line_start`/`line_end`, extracts `[[wikilinks]]` and relative Markdown links into `mind.edges`, and skips unchanged files by `content_hash`:

```bash
bun run ingest /path/to/notes --tenant default --namespace wiki
bun run ingest /path/to/notes --tenant default --namespace wiki --embed  # embed inline via embeddinggemma.c
```

### Run the background `embeddinggemma.c` queue worker (optional)

Drains `mind.embedding_queue` across all tenants using the narrow `quiximind_worker` role:

```bash
export WORKER_DATABASE_URL="postgres://quiximind_worker:quiximind_worker@127.0.0.1:5439/quiximind"
bun run worker          # continuous polling
bun run worker -- --once # drain once and exit
```
