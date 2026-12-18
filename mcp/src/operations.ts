import { prepareQuery } from "./prefetch";
import { provider, providerRequest } from "./provider";
import { realpathSync } from "node:fs";
import { digest, projectId, roots } from "./projects";
import { parseArgs } from "node:util";
import { z } from "zod";
import { openMindDb, type MindDb } from "./db.js";
import { loadEmbedConfig, tryEmbedOne, type EmbedConfig } from "./embed.js";

const scope = {
  namespace: z.string().min(1).default("default"),
  project_id: z.string().min(1).optional(),
  session_id: z.string().min(1).optional(),
};
const fact = z.object({
  kind: z.enum(["fact", "decision", "preference", "commitment", "correction", "intent", "procedural"]),
  content: z.string().trim().min(1).max(2000),
  corrects: z.string().uuid().optional(),
  keywords: z.array(z.string().min(2).max(100)).max(20).optional(),
  evidence: z
    .array(
      z.union([
        z.object({ memory_id: z.string().uuid() }),
        z.object({ chunk_id: z.string().uuid() }),
        z.object({ owner_quote: z.string().trim().min(1).max(500) }),
      ]),
    )
    .max(12)
    .default([]),
});
const sqlActions = {
  memory_stats: "memory_stats",
  prefetch: "prefetch",
  sessions: "session_search",
  profile: "profile_action",
  memory: "memory_action",
} as const;
export const operations = {
  memory_stats: z.object(scope),
  prefetch: z.object({ ...scope, query: z.string().min(1).max(8000) }),
  sessions: z.object({
    ...scope,
    action: z.enum(["browse", "discover", "search", "read", "scroll"]).default("browse"),
    speaker: z.enum(["user", "assistant"]).optional(),
    participant_id: z.string().optional(),
    root_session_id: z.string().optional(),
    exclude_session_ids: z.array(z.string()).optional(),
    after: z.string().datetime({ offset: true }).optional(),
    before: z.string().datetime({ offset: true }).optional(),
    query: z.string().max(8000).optional(),
    limit: z.number().int().min(1).max(100).optional(),
    anchor: z.number().int().nonnegative().optional(),
    offset: z.number().int().nonnegative().optional(),
  }),
  memory: z.object({
    ...scope,
    action: z.enum(["propose", "pending", "review", "approve", "reject", "stats", "status"]),
    id: z.string().uuid().optional(),
    changes: z
      .array(
        z.object({
          op: z.enum(["add", "replace", "patch", "remove"]),
          find: z.string().min(1).max(2000).optional(),
          id: z.string().uuid().optional(),
          content: z.string().max(2000).optional(),
          type: z.enum(["semantic", "procedural", "preference", "goal"]).optional(),
          evidence: z
            .array(
              z.union([
                z.object({ memory_id: z.string().uuid() }),
                z.object({ chunk_id: z.string().uuid() }),
              ]),
            )
            .max(12)
            .optional(),
        }),
      )
      .min(1)
      .max(24)
      .optional(),
  }),
  profile: z.object({
    ...scope,
    action: z.enum(["show", "pin", "unpin", "refresh"]).default("show"),
    id: z.string().uuid().optional(),
    revision: z.string().optional(),
    ids: z.array(z.string().uuid()).optional(),
  }),
  provider,
  flush: z.object({
    ...scope,
    session_id: z.string().min(1),
    policy: z.enum(["trusted", "always", "manual"]).default("trusted"),
    flush_id: z.string().min(1),
    channel: z.string().optional(),
    participant_id: z.string().optional(),
    facts: z.array(fact).min(1).max(24),
    verified_quotes: z.array(z.string().max(500)).max(100).default([]),
  }),
  intent: z.object({
    ...scope,
    action: z.enum(["create", "list", "match", "complete", "cancel"]),
    channel: z.string().optional(),
    turn_id: z.string().optional(),
    query: z.string().optional(),
    id: z.string().uuid().optional(),
    memory_id: z.string().uuid().optional(),
    message: z.string().min(1).max(1000).optional(),
    keywords: z.array(z.string().min(2).max(100)).max(20).optional(),
    expires_at: z.string().datetime().optional(),
  }),
  context: z.object({
    ...scope,
    channel: z.string().optional(),
    turn_id: z.string().min(1).optional(),
    query: z.string().min(1),
    limit: z.number().int().min(1).max(32).optional(),
    token_budget: z.number().int().min(0).max(16000).optional(),
    mmr: z.boolean().optional(),
    rewrite: z.string().trim().max(512).optional(),
    preferences: z.boolean().optional(),
    seen_ids: z.array(z.string()).max(500).optional(),
    seen_uris: z.array(z.string()).max(500).optional(),
  }),
};

export async function operate(
  db: MindDb,
  cfg: EmbedConfig,
  tenant: string,
  principal: string | null,
  owner: string | null,
  action: keyof typeof operations,
  input: unknown,
) {
  const cacheScope = (a: { namespace: string; project_id?: string; session_id?: string }) => [
    tenant,
    principal,
    owner,
    a.namespace,
    a.project_id,
    a.session_id,
  ];
  if (action === "prefetch") {
    const a = operations.prefetch.parse(input);
    const { vector, hit } = await prepareQuery(cacheScope(a), a.query, cfg, true);
    return { prepared: !!vector, hit };
  }
  if (Object.hasOwn(sqlActions, action)) {
    const data = operations[action].parse(input);
    if (action === "sessions") {
      const session = operations.sessions.parse(data);
      if (["read", "scroll"].includes(session.action) && !("session_id" in data && session.session_id))
        throw Error("Session required");
      if (session.action === "scroll" && session.anchor === undefined) throw Error("Anchor required");
      if ("query" in data && session.query)
        Object.assign(data, { embedding: await tryEmbedOne(session.query, "search_query", cfg) });
    }
    const fn =
      action === "memory" && "action" in data && ["stats", "status"].includes(String(data.action))
        ? "memory_stats"
        : sqlActions[action as keyof typeof sqlActions];
    return db.withContext(
      tenant,
      principal,
      async (tx) => {
        const [row] = await tx.query(`SELECT mind.${fn}($1::text::jsonb) result`, [JSON.stringify(data)]);
        return row.result;
      },
      owner,
    );
  }
  const args = operations[action as Exclude<typeof action, keyof typeof sqlActions>].parse(input);
  if (action === "provider")
    return db.withContext(tenant, principal, (tx) => providerRequest(tx, cfg, provider.parse(args)), owner);
  if ("facts" in args) {
    if (args.policy === "manual") return { skipped: true, ids: [] };
    const allow = await db.withContext(
      tenant,
      principal,
      async (tx) => {
        await tx.query("SELECT mind.require_admin(),mind.require_write_access($1)", [args.namespace]);
        return (await tx.query("SELECT mind.screen($1) IS NULL ok", [JSON.stringify(args.facts)]))[0].ok;
      },
      owner,
    );
    const facts: Array<z.infer<typeof fact> & { embedding: string | null }> = [];
    for (const f of args.facts)
      facts.push({
        ...f,
        embedding:
          allow && args.policy === "trusted" && f.evidence.length && f.kind !== "correction"
            ? await tryEmbedOne(f.content, "search_document", cfg)
            : null,
      });
    return db.withContext(
      tenant,
      principal,
      async (tx) => {
        const [row] = await tx.query("SELECT mind.flush($1::text::jsonb) result", [
          JSON.stringify({ ...args, facts }),
        ]);
        return row.result;
      },
      owner,
    );
  }
  const text = "action" in args && args.action === "create" ? args.message : args.query;
  const start = performance.now();
  const preparation = action === "context" && text ? await prepareQuery(cacheScope(args), text, cfg) : null;
  const vec = preparation
    ? preparation.vector
    : text
      ? await tryEmbedOne(
          text,
          "action" in args && args.action === "create" ? "search_document" : "search_query",
          cfg,
        )
      : null;
  const rewrite = "rewrite" in args && args.rewrite && args.rewrite !== text ? args.rewrite : null;
  const rewrite_vector = rewrite ? await tryEmbedOne(rewrite, "search_query", cfg) : null;
  return db.withContext(
    tenant,
    principal,
    async (tx) => {
      if ("action" in args) {
        const [row] = await tx.query("SELECT mind.intent($1,$2::text::jsonb,$3::vector) result", [
          args.action,
          JSON.stringify(args),
          vec,
        ]);
        return row.result;
      }
      const [row] = await tx.query("SELECT mind.context($1,$2::vector,$3::text::jsonb) result", [
        args.query,
        vec,
        JSON.stringify({ ...args, rewrite, rewrite_vector }),
      ]);
      const diagnostics = {
        latency_ms: Math.round(performance.now() - start),
        prefetch_hit: preparation?.hit ?? false,
        rewritten: !!rewrite,
        lexical_fallback: !vec,
      };
      if (args.turn_id)
        await tx.query(
          `INSERT INTO mind.memory_metrics AS m
        (namespace,project_id,requests,latency_ms,cache_hits,rewrites,lexical_fallbacks)
        VALUES($1,$2,1,$3,$4,$5,$6) ON CONFLICT(tenant_id,owner_id,namespace,project_id)
        DO UPDATE SET requests=m.requests+1, latency_ms=m.latency_ms+excluded.latency_ms,
          cache_hits=m.cache_hits+excluded.cache_hits,rewrites=m.rewrites+excluded.rewrites,
          lexical_fallbacks=m.lexical_fallbacks+excluded.lexical_fallbacks`,
          [
            args.namespace,
            args.project_id ?? null,
            diagnostics.latency_ms,
            +diagnostics.prefetch_hit,
            +diagnostics.rewritten,
            +diagnostics.lexical_fallback,
          ],
        );
      return { ...(row.result as object), diagnostics };
    },
    owner,
  );
}

export async function cli(action: keyof typeof operations | "roots" | "forget-origin") {
  const { values: v, positionals } = parseArgs({
    args: process.argv.slice(2),
    allowPositionals: true,
    options: {
      global: { type: "boolean" },
      speaker: { type: "string" },
      anchor: { type: "string" },
      offset: { type: "string" },
      before: { type: "string" },
      after: { type: "string" },
      exclude: { type: "string", multiple: true },
      lineage: { type: "string" },
      participant: { type: "string" },
      source: { type: "string" },
      root: { type: "string" },
      "dry-run": { type: "boolean" },
      confirm: { type: "string" },
      channel: { type: "string" },
      "turn-id": { type: "string" },
      "memory-id": { type: "string" },
      keyword: { type: "string", multiple: true },
      "expires-at": { type: "string" },
      namespace: { type: "string" },
      tenant: { type: "string" },
      owner: { type: "string" },
      project: { type: "string" },
      session: { type: "string" },
      limit: { type: "string" },
      "token-budget": { type: "string" },
      "seen-id": { type: "string", multiple: true },
      "seen-uri": { type: "string", multiple: true },
      "no-mmr": { type: "boolean" },
    },
  });
  const verb = action === "intent" || Object.hasOwn(sqlActions, action) ? positionals.shift() : undefined;
  const args = {
    action: verb,
    changes: verb === "propose" ? JSON.parse(positionals.join(" ")) : undefined,
    speaker: v.speaker,
    participant_id: v.participant,
    root_session_id: v.lineage,
    exclude_session_ids: v.exclude,
    anchor: v.anchor && Number(v.anchor),
    offset: v.offset && Number(v.offset),
    before: v.before,
    after: v.after,
    id:
      ["pin", "unpin", "approve", "reject", "review"].includes(verb ?? "") ||
      verb === "cancel" ||
      verb === "complete"
        ? positionals[0]
        : undefined,
    message: verb === "create" ? positionals.join(" ") : undefined,
    channel: v.channel,
    turn_id: v["turn-id"],
    memory_id: v["memory-id"],
    keywords: v.keyword,
    expires_at: v["expires-at"],
    namespace: v.namespace,
    project_id: v.global ? undefined : projectId(process.cwd(), v.project),
    session_id: v.session,
    query: positionals.join(" "),
    limit: v.limit && Number(v.limit),
    mmr: !v["no-mmr"],
    token_budget: v["token-budget"] && Number(v["token-budget"]),
    seen_ids: v["seen-id"],
    seen_uris: v["seen-uri"],
  };
  const cfg = loadEmbedConfig();
  const db = await openMindDb(cfg.model);
  try {
    if (action === "sessions" && verb === "import") {
      if (!positionals[0] || !!v["dry-run"] === !!v.confirm)
        throw Error("Pass JSONL file and --dry-run or --confirm DIGEST");
      const file = Bun.file(positionals[0]);
      if (file.size > 16_000_000) throw Error("Split imports into files under 16 MB");
      const rows = (await file.text())
        .trim()
        .split(/\r?\n/)
        .map((line) =>
          z
            .object({
              session_id: z.string().min(1),
              message_id: z.string().min(1),
              speaker: z.enum(["user", "assistant"]),
              text: z.string().min(1),
              turn_at: z.string().datetime({ offset: true }).optional(),
              participant_id: z.string().optional(),
            })
            .parse(JSON.parse(line)),
        );
      const tenant = v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
        owner = v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null;
      const fingerprint = digest(JSON.stringify([tenant, owner, args.namespace, args.project_id, rows]));
      if (v.confirm && v.confirm !== fingerprint) throw Error("Stale import preview");
      const result = await db.withContext(
        tenant,
        process.env.QUIXIMIND_PRINCIPAL_ID || null,
        async (tx) => {
          await tx.query("SELECT mind.require_admin()");
          await tx.query("SAVEPOINT import_preview");
          let inserted = 0,
            skipped = 0;
          for (const row of rows) {
            const r: any = await providerRequest(
              tx,
              cfg,
              provider.parse({
                ...row,
                action: "record",
                namespace: args.namespace ?? "default",
                project_id: args.project_id,
              }),
            );
            if (r.skipped || r.deduplicated) skipped++;
            else inserted++;
          }
          if (!v.confirm) await tx.query("ROLLBACK TO import_preview");
          return { inserted, skipped, fingerprint, dry_run: !v.confirm };
        },
        owner,
      );
      console.log(JSON.stringify(result));
      return;
    }
    if (action === "forget-origin") {
      const keys = (["session", "participant", "root", "source"] as const).filter((k) => v[k]);
      if (keys.length !== 1 || !!v["dry-run"] === !!v.confirm)
        throw new Error("Choose one origin and either --dry-run or --confirm FINGERPRINT");
      const key = keys[0],
        value = v[key]!;
      const target = key === "root" && !/^[a-f0-9]{64}$/.test(value) ? digest(realpathSync(value)) : value;
      const rows = await db.withContext(
        v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
        process.env.QUIXIMIND_PRINCIPAL_ID || null,
        (tx) =>
          tx.query("SELECT mind.forget_origin($1,$2,$3,$4) result", [
            key,
            target,
            v.namespace ?? "default",
            v.confirm ?? null,
          ]),
        v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null,
      );
      console.log(JSON.stringify(rows[0].result, null, 2));
      return;
    }
    if (action === "roots") {
      const rows = await db.withContext(
        v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
        process.env.QUIXIMIND_PRINCIPAL_ID || null,
        (tx) => roots(tx, v.namespace ?? "default", positionals[0], positionals[1]),
        v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null,
      );
      console.log(JSON.stringify(rows, null, 2));
      return;
    }
    console.log(
      JSON.stringify(
        await operate(
          db,
          cfg,
          v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
          process.env.QUIXIMIND_PRINCIPAL_ID || null,
          v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null,
          action,
          args,
        ),
        null,
        2,
      ),
    );
  } finally {
    await db.close();
  }
}
