# QuixiMind — Python FastAPI Example

A thin HTTP/JSON REST API (~115 lines) powered by `FastAPI` + `asyncpg` that delegates 100% of memory, belief revision, and graph traversal directly to QuixiMind's PostgreSQL functions.

## Run

```bash
pip install fastapi uvicorn asyncpg pydantic
export DATABASE_URL="postgres://quiximind:quiximind@127.0.0.1:5439/quiximind"
uvicorn app:app --reload --port 8088
```

## Try it

```bash
curl -s http://127.0.0.1:8088/stats | jq
curl -s -X POST http://127.0.0.1:8088/remember \
  -H 'content-type: application/json' \
  -d '{"content": "Project Helios launches October 12.", "title": "Helios Launch", "aliases": ["Sun Room"]}' | jq
curl -s "http://127.0.0.1:8088/recall?q=Sun+Room" | jq
```
