import { openMindDb } from "./db.js";
import { loadEmbedConfig, tryEmbedOne } from "./embed.js";
import { loadRerankConfig, tryRerank } from "./rerank.js";

/**
 * Thin OAuth Bearer-token HTTP API gateway for QuixiMind.
 * Every request authenticates `Authorization: Bearer qm_...` via
 * `mind.authenticate_token(token)`, binds `mind.set_context(tenant_id, principal_id, true)`
 * inside a transaction, and delegates 100% of logic to `mind.*` SQL functions.
 */

const PORT = Number(process.env.QUIXIMIND_HTTP_PORT ?? "4389");
const HOST = process.env.QUIXIMIND_HTTP_HOST ?? "127.0.0.1";

const db = await openMindDb();
const embedCfg = loadEmbedConfig();
const rerankCfg = loadRerankConfig();

interface AuthResult {
  authenticated: boolean;
  reason?: string;
  tenant_id?: string;
  principal_id?: string;
  owner_id?: string | null;
  role?: string;
  scopes?: string[];
}

function jsonResponse(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data, null, 2), {
    status,
    headers: { "content-type": "application/json" },
  });
}

async function authenticate(req: Request): Promise<AuthResult> {
  const header = req.headers.get("authorization") ?? "";
  const match = header.match(/^Bearer\s+(.+)$/i);
  if (!match) return { authenticated: false, reason: "missing_bearer_token" };

  const rows = await db.query<{ auth: AuthResult }>(
    "SELECT mind.authenticate_token($1) AS auth",
    [match[1].trim()]
  );
  return rows[0]?.auth ?? { authenticated: false, reason: "invalid_token" };
}

Bun.serve({
  hostname: HOST,
  port: PORT,
  async fetch(req) {
    const url = new URL(req.url);

    if (url.pathname === "/health") {
      return jsonResponse({ ok: true, engine: db.kind });
    }

    const auth = await authenticate(req);
    if (!auth.authenticated || !auth.tenant_id || !auth.principal_id) {
      return jsonResponse({ error: "unauthorized", reason: auth.reason }, 401);
    }

    const isWrite = req.method === "POST";
    if (isWrite && auth.role === "reader") {
      return jsonResponse({ error: "forbidden", reason: "reader_role_cannot_write" }, 403);
    }

    try {
      if (url.pathname === "/recall" && req.method === "GET") {
        const q = url.searchParams.get("q") ?? "";
        const limit = Number(url.searchParams.get("limit") ?? "10");
        const namespace = url.searchParams.get("namespace") ?? "default";
        const vec = await tryEmbedOne(q, "search_query", embedCfg);
        const fetchLimit = rerankCfg.url ? Math.min(50, limit * 3) : limit;

        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: Record<string, unknown> }>(
            "SELECT mind.recall($1, $2::vector, $3::jsonb) AS result",
            [q, vec, JSON.stringify({ limit: fetchLimit, namespace })]
          );
          return rows[0].result;
        }, auth.owner_id ?? null);

        const rawItems = (res.results as Array<Record<string, unknown>>) ?? [];
        const reranked = await tryRerank(q, rawItems, (r) => String(r.content ?? ""), limit, rerankCfg);
        return jsonResponse({ ...res, reranked: reranked.reranked, count: reranked.items.length, results: reranked.items });
      }

      if (url.pathname === "/search-sources" && req.method === "GET") {
        const q = url.searchParams.get("q") ?? "";
        const limit = Number(url.searchParams.get("limit") ?? "10");
        const namespace = url.searchParams.get("namespace") ?? "default";
        const language = url.searchParams.get("language") ?? undefined;
        const vec = await tryEmbedOne(q, "search_query", embedCfg);
        const fetchLimit = rerankCfg.url ? Math.min(50, limit * 3) : limit;

        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: Record<string, unknown> }>(
            "SELECT mind.search_sources($1, $2::vector, $3::jsonb) AS result",
            [q, vec, JSON.stringify({ limit: fetchLimit, namespace, language })]
          );
          return rows[0].result;
        }, auth.owner_id ?? null);

        const rawItems = (res.results as Array<Record<string, unknown>>) ?? [];
        const reranked = await tryRerank(q, rawItems, (r) => String(r.snippet ?? ""), limit, rerankCfg);
        return jsonResponse({ ...res, reranked: reranked.reranked, count: reranked.items.length, results: reranked.items });
      }

      if (url.pathname === "/remember" && req.method === "POST") {
        const body = (await req.json()) as Record<string, unknown>;
        const content = String(body.content ?? "");
        const title = body.title ? String(body.title) : null;
        const vec = await tryEmbedOne(title ? `${title}: ${content}` : content, "search_document", embedCfg);
        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: unknown }>(
            `SELECT mind.remember(
               p_content    := $1,
               p_type       := $2::mind.memory_type,
               p_title      := $3,
               p_confidence := $4,
               p_namespace  := $5,
               p_embedding  := $6::vector,
               p_actor      := $7
             ) AS result`,
            [
              content,
              String(body.type ?? "semantic"),
              title,
              Number(body.confidence ?? 0.6),
              String(body.namespace ?? "default"),
              vec,
              `http:${auth.principal_id}`,
            ]
          );
          return rows[0].result;
        }, auth.owner_id ?? null);
        return jsonResponse(res, 201);
      }

      if (url.pathname === "/stats" && req.method === "GET") {
        const namespace = url.searchParams.get("namespace") ?? "default";
        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: unknown }>("SELECT mind.stats($1) AS result", [namespace]);
          return rows[0].result;
        }, auth.owner_id ?? null);
        return jsonResponse(res);
      }

      return jsonResponse({ error: "not_found" }, 404);
    } catch (err) {
      return jsonResponse({ error: "internal_error", message: String(err) }, 500);
    }
  },
});

console.log(`quiximind-http listening on http://${HOST}:${PORT} (engine=${db.kind})`);
