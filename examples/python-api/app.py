"""Thin multi-tenant FastAPI wrapper around QuixiMind's pure PostgreSQL ABI.

Uses `quiximind_app` (NOBYPASSRLS) and binds `X-Tenant-Id` per request using
`SELECT mind.set_tenant($1, true)` inside a transaction so pooled connections
never leak tenant context across requests.
"""

from __future__ import annotations

import json
import os
from contextlib import asynccontextmanager
from typing import Any, Literal
from uuid import UUID

import asyncpg
from fastapi import Depends, FastAPI, Header, HTTPException, Query
from pydantic import BaseModel, Field

DATABASE_URL = os.getenv(
    "DATABASE_URL",
    "postgres://quiximind_app:quiximind_app@127.0.0.1:5439/quiximind",
)

pool: asyncpg.Pool | None = None


@asynccontextmanager
async def lifespan(_: FastAPI):
    global pool
    pool = await asyncpg.create_pool(DATABASE_URL, min_size=1, max_size=10)
    try:
        yield
    finally:
        await pool.close()


app = FastAPI(title="QuixiMind Python API Example", version="0.2.0", lifespan=lifespan)


def _pool() -> asyncpg.Pool:
    if pool is None:
        raise HTTPException(status_code=503, detail="Database pool not initialized")
    return pool


def require_tenant(x_tenant_id: str = Header(default="default")) -> str:
    tenant = x_tenant_id.strip()
    if not tenant:
        raise HTTPException(status_code=400, detail="X-Tenant-Id header cannot be empty")
    return tenant


async def fetch_json(tenant_id: str, query: str, *args: Any) -> dict[str, Any]:
    async with _pool().acquire() as conn:
        async with conn.transaction():
            await conn.execute("SELECT mind.set_tenant($1, true)", tenant_id)
            raw = await conn.fetchval(query, *args)
            return json.loads(raw)


class RememberRequest(BaseModel):
    content: str = Field(min_length=1)
    type: Literal["episodic", "semantic", "procedural", "preference", "goal"] = "semantic"
    title: str | None = None
    confidence: float = Field(default=0.6, ge=0.0, le=1.0)
    aliases: list[str] = Field(default_factory=list)
    namespace: str = "default"
    source_refs: list[dict[str, Any]] = Field(default_factory=list)


class EvidenceRequest(BaseModel):
    stance: Literal["supports", "contradicts"]
    source: dict[str, Any]
    related_memory_id: UUID | None = None


class SourceRequest(BaseModel):
    uri: str
    content: str
    title: str = ""
    trust: Literal["user_direct", "verified_doc", "agent_inferred", "external_raw", "quarantined"] = "verified_doc"
    namespace: str = "default"
    aliases: list[str] = Field(default_factory=list)


@app.post("/sources")
async def ingest_source(req: SourceRequest, tenant_id: str = Depends(require_tenant)) -> dict[str, Any]:
    return await fetch_json(
        tenant_id,
        """
        SELECT mind.ingest_source(
            p_uri := $1, p_content := $2, p_title := $3,
            p_trust := $4::mind.trust_tier, p_namespace := $5, p_aliases := $6
        )
        """,
        req.uri, req.content, req.title, req.trust, req.namespace, req.aliases,
    )


@app.post("/remember")
async def remember(req: RememberRequest, tenant_id: str = Depends(require_tenant)) -> dict[str, Any]:
    return await fetch_json(
        tenant_id,
        """
        SELECT mind.remember(
            p_content := $1, p_type := $2::mind.memory_type, p_title := $3,
            p_confidence := $4, p_source_refs := $5::jsonb,
            p_aliases := $6, p_namespace := $7, p_actor := 'python-api'
        )
        """,
        req.content, req.type, req.title, req.confidence,
        json.dumps(req.source_refs), req.aliases, req.namespace,
    )


@app.get("/recall")
async def recall(
    q: str = Query(..., min_length=1),
    limit: int = Query(10, ge=1, le=50),
    namespace: str = Query("default"),
    tenant_id: str = Depends(require_tenant),
) -> dict[str, Any]:
    return await fetch_json(
        tenant_id,
        "SELECT mind.recall($1, NULL, $2::jsonb)",
        q, json.dumps({"limit": limit, "namespace": namespace}),
    )


@app.post("/memories/{memory_id}/evidence")
async def add_evidence(
    memory_id: UUID,
    req: EvidenceRequest,
    tenant_id: str = Depends(require_tenant),
) -> dict[str, Any]:
    return await fetch_json(
        tenant_id,
        "SELECT mind.add_evidence($1, $2, $3::jsonb, $4, 'python-api')",
        memory_id, req.stance, json.dumps(req.source), req.related_memory_id,
    )


@app.get("/memories/{memory_id}/history")
async def belief_history(memory_id: UUID, tenant_id: str = Depends(require_tenant)) -> dict[str, Any]:
    return await fetch_json(tenant_id, "SELECT mind.belief_history($1)", memory_id)


@app.get("/memories/{memory_id}/subgraph")
async def subgraph(
    memory_id: UUID,
    depth: int = Query(2, ge=0, le=6),
    namespace: str = "default",
    tenant_id: str = Depends(require_tenant),
) -> dict[str, Any]:
    return await fetch_json(
        tenant_id,
        "SELECT mind.subgraph($1::uuid[], $2, NULL, 40, $3)",
        [memory_id], depth, namespace,
    )


@app.get("/stats")
async def stats(namespace: str = "default", tenant_id: str = Depends(require_tenant)) -> dict[str, Any]:
    return await fetch_json(tenant_id, "SELECT mind.stats($1)", namespace)
