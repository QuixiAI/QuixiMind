import { startWatch } from "./ingest";
import { operate, operations } from "./operations.js";
import { prepareImage, storeImage, decodeImage, imageQuery, InvalidImage } from "./images.js";
import { openMindDb } from "./db.js";
import { documentText, loadServiceEmbeddings, tryEmbedOne } from "./embed.js";
import { loadRerankConfig, rankResponse } from "./rerank.js";

/**
 * Thin OAuth Bearer-token HTTP API gateway for QuixiMind.
 * Every request authenticates `Authorization: Bearer qm_...` via
 * `mind.authenticate_token(token)`, binds `mind.set_context(tenant_id, principal_id, true)`
 * inside a transaction, and delegates 100% of logic to `mind.*` SQL functions.
 */

const PORT = Number(process.env.QUIXIMIND_HTTP_PORT ?? "4389");
const HOST = process.env.QUIXIMIND_HTTP_HOST ?? "127.0.0.1";

const embedCfg = await loadServiceEmbeddings();
const db = await openMindDb(embedCfg.model);
const watcher = startWatch(db);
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

    const isWrite = req.method === "POST" && !["/search-sources", "/context", "/intent", "/profile", "/sessions", "/memory_stats"].includes(url.pathname);
    if (isWrite && auth.role === "reader") {
      return jsonResponse({ error: "forbidden", reason: "reader_role_cannot_write" }, 403);
    }

    try {
      const action = url.pathname.slice(1) as keyof typeof operations;
      if (req.method === "POST" && Object.hasOwn(operations, action)) {
        if ((action === "prefetch" || action === "memory" || action === "flush" || action === "provider") && auth.role !== "admin") return jsonResponse({error:"host_only"},403);
        const body = await req.json() as Record<string,unknown>;
        if (auth.role === "reader" && (body?.turn_id || (action==="intent" && body?.action!=="list"))) return jsonResponse({ error:"reader_role_cannot_write" },403);
        if(action==="profile" && body?.action && body.action!=="show" && auth.role!=="admin") return jsonResponse({error:"admin_only"},403);
        const parsed = operations[action].safeParse(body);
        if (!parsed.success) return jsonResponse({ error: "invalid_request", issues: parsed.error.issues }, 400);
        return jsonResponse(await operate(db, embedCfg, auth.tenant_id, auth.principal_id, auth.owner_id ?? null, action, parsed.data));
      }
      if (url.pathname === "/recall" && req.method === "GET") {
        const q = url.searchParams.get("q") ?? "";
        const limit = Number(url.searchParams.get("limit") ?? "10");
        if (!Number.isInteger(limit) || limit < 1 || limit > 100) return jsonResponse({ error: "invalid_limit" }, 400);
        const context = url.searchParams.get("context") === "true";
        const local_rerank = url.searchParams.get("local_rerank") !== "false";
        const namespace = url.searchParams.get("namespace") ?? "default";
        const vec = await tryEmbedOne(q, "search_query", embedCfg);
        const fetchLimit = rerankCfg.url ? Math.min(100, limit * 3) : limit;

        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: Record<string, unknown> }>(
            "SELECT mind.recall($1, $2::vector, $3::text::jsonb) AS result",
            [q, vec, JSON.stringify({ limit: fetchLimit, project_id: url.searchParams.get("project") ?? undefined, namespace, context, local_rerank, reinforce: false })]
          );
          return rows[0].result;
        }, auth.owner_id ?? null);

        const ranked = await rankResponse(res, q, limit, rerankCfg);
        if (ranked.count && auth.role !== "reader") await db.withContext(auth.tenant_id, auth.principal_id,
          tx => tx.query("SELECT mind.reinforce($1::uuid[])", [ranked.results.map(r => r.memory_id)]), auth.owner_id ?? null);
        return jsonResponse(ranked);
      }

      if (url.pathname === "/ingest-image" && req.method === "POST") {
        const body = await req.json() as Record<string, unknown>;
        if (typeof body?.uri !== "string" || !body.uri.trim() ||
            (body.caption !== undefined && typeof body.caption !== "string")) {
          return jsonResponse({ error: "invalid_image_metadata" }, 400);
        }
        const image = await prepareImage(body.uri.trim(), decodeImage(body.image_base64), embedCfg, body.caption);
        const namespace = String(body.namespace ?? "default");
        const result = await db.withContext(auth.tenant_id, auth.principal_id,
          tx => storeImage(tx, image, namespace), auth.owner_id ?? null);
        return jsonResponse(result, result.unchanged ? 200 : 201);
      }

      if (url.pathname === "/search-sources" && ["GET", "POST"].includes(req.method)) {
        const body = req.method === "POST" ? await req.json() as Record<string, unknown> : {};
        const q = String(body?.query ?? url.searchParams.get("q") ?? "");
        const data = body?.image_base64;
        if (!q.trim() && data === undefined) return jsonResponse({ error: "missing_query" }, 400);
        const modality = url.searchParams.get("modality") ?? undefined;
        if (modality && !["image", "text"].includes(modality)) return jsonResponse({ error: "invalid_modality" }, 400);
        const limit = Number(url.searchParams.get("limit") ?? "10");
        if (!Number.isInteger(limit) || limit < 1 || limit > 100) return jsonResponse({ error: "invalid_limit" }, 400);
        const context = url.searchParams.get("context") === "true";
        const local_rerank = url.searchParams.get("local_rerank") !== "false";
        const namespace = url.searchParams.get("namespace") ?? "default";
        const context_tokens = Number(url.searchParams.get("context_tokens") ?? "1024");
        if (!Number.isInteger(context_tokens) || context_tokens < 0 || context_tokens > 4096) {
          return jsonResponse({ error: "invalid_context_tokens" }, 400);
        }
        const language = url.searchParams.get("language") ?? undefined;
        const seen_uris = url.searchParams.getAll("seen_uri");
        const path = url.searchParams.getAll("step");
        if (path.length > 3 || path.some(step => !/^[+-][a-zA-Z][a-zA-Z0-9_]{0,63}$/.test(step))) {
          return jsonResponse({ error: "invalid_relation_path" }, 400);
        }
        if (seen_uris.length > 200) return jsonResponse({ error: "too_many_seen_uris" }, 400);
        const source_kind = url.searchParams.get("source_kind") ?? undefined;
        const vec = data !== undefined ? await imageQuery(data, embedCfg, q)
          : await tryEmbedOne(q, source_kind === "code" || language ? "code_query" : "search_query", embedCfg);
        const fetchLimit = data === undefined && rerankCfg.url ? Math.min(100, limit * 3) : limit;

        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: Record<string, unknown> }>(
            "SELECT mind.search_sources($1, $2::vector, $3::text::jsonb) AS result",
            [q, vec, JSON.stringify({ limit: fetchLimit, project_id: url.searchParams.get("project") ?? undefined, namespace, language, source_kind, modality, context, context_tokens, local_rerank,
              seen_uris, relation_path: path.length ? path : undefined })]
          );
          return rows[0].result;
        }, auth.owner_id ?? null);

        return jsonResponse(await rankResponse(res, q, limit, data !== undefined ? { ...rerankCfg, url: null } : rerankCfg));
      }

      if (url.pathname === "/remember" && req.method === "POST") {
        const body = (await req.json()) as Record<string, unknown>;
        const content = String(body.content ?? "");
        const title = body.title ? String(body.title) : null;
        const vec = await tryEmbedOne(documentText(title, content, embedCfg), "search_document", embedCfg);
        const res = await db.withContext(auth.tenant_id, auth.principal_id, async (tx) => {
          const rows = await tx.query<{ result: unknown }>(
            `SELECT mind.remember(
               p_content    := $1,
               p_type       := $2::mind.memory_type,
               p_title      := $3,
               p_confidence := $4,
               p_namespace  := $5,
               p_embedding  := $6::vector,
               p_actor      := $7, p_trust := 'agent_inferred'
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
      if (err instanceof InvalidImage || err instanceof SyntaxError) {
        return jsonResponse({ error: "invalid_request", message: err.message }, 400);
      }
      return jsonResponse({ error: "internal_error", message: String(err) }, 500);
    }
  },
});

console.log(`quiximind-http listening on http://${HOST}:${PORT} (engine=${db.kind})`);
