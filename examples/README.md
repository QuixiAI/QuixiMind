# QuixiMind Examples

QuixiMind's product is the **PostgreSQL schema (`sql/`)**, paired with first-party thin clients in [`../mcp/`](../mcp/) (TypeScript MCP + PGLite + ingestor) and [`../cli/`](../cli/) (native Rust CLI). The examples here show how easy it is to wire any other language directly to the PostgreSQL port (`5439` by default via `docker-compose.yml`).

| Example | Language | Protocol | What it demonstrates |
|---|---|---|---|
| [python-api](python-api/) | Python (`FastAPI` + `asyncpg`) | HTTP / JSON REST | Multi-tenant web API binding `X-Tenant-Id` per transaction via `SET LOCAL` |

Default connection string (RLS-enforced application role):
```bash
export DATABASE_URL="postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind"
```
