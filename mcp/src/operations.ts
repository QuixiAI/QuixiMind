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
const sqlActions = {profile:"profile_action",memory:"memory_action"} as const;
export const operations = {
  memory:z.object({...scope,action:z.enum(["propose","pending","review","approve","reject"]),id:z.string().uuid().optional(),
    changes:z.array(z.object({op:z.enum(["add","replace","remove"]),id:z.string().uuid().optional(),content:z.string().max(2000).optional(),
      type:z.enum(["semantic","procedural","preference","goal"]).optional(),
      evidence:z.array(z.union([z.object({memory_id:z.string().uuid()}),z.object({chunk_id:z.string().uuid()})])).max(12).optional()})).min(1).max(24).optional()}),
  profile:z.object({...scope,action:z.enum(["show","pin","unpin","refresh"]).default("show"),id:z.string().uuid().optional(),revision:z.string().optional(),ids:z.array(z.string().uuid()).optional()}),
  provider,
  flush: z.object({
    ...scope,
    session_id: z.string().min(1),
    policy:z.enum(["trusted","always","manual"]).default("trusted"),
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
    preferences:z.boolean().optional(),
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
  if(Object.hasOwn(sqlActions,action)){
    const fn=sqlActions[action as keyof typeof sqlActions];
    return db.withContext(tenant,principal,async tx=>{
      const [row]=await tx.query(`SELECT mind.${fn}($1::text::jsonb) result`,[JSON.stringify(operations[action].parse(input))]);
      return row.result;
    },owner);
  }
  const args = operations[action as Exclude<typeof action,keyof typeof sqlActions>].parse(input);
  if (action === "provider")
    return db.withContext(tenant, principal, (tx) => providerRequest(tx, cfg, provider.parse(args)), owner);
  if ("facts" in args) {
    const facts: Array<z.infer<typeof fact> & { embedding: string | null }> = [];
    for (const f of args.facts)
      facts.push({ ...f, embedding: await tryEmbedOne(f.content, "search_document", cfg) });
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
  const vec = text
    ? await tryEmbedOne(
        text,
        "action" in args && args.action === "create" ? "search_document" : "search_query",
        cfg,
      )
    : null;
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
        JSON.stringify(args),
      ]);
      return row.result;
    },
    owner,
  );
}

export async function cli(action: keyof typeof operations | "roots" | "forget-origin") {
  const { values: v, positionals } = parseArgs({
    args: process.argv.slice(2),
    allowPositionals: true,
    options: {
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
  const verb = action === "intent" || Object.hasOwn(sqlActions,action) ? positionals.shift() : undefined;
  const args = {
    action: verb,
    id: ["pin","unpin","approve","reject","review"].includes(verb ?? "") || verb === "cancel" || verb === "complete" ? positionals[0] : undefined,
    message: verb === "create" ? positionals.join(" ") : undefined,
    channel: v.channel,
    turn_id: v["turn-id"],
    memory_id: v["memory-id"],
    keywords: v.keyword,
    expires_at: v["expires-at"],
    namespace: v.namespace,
    project_id: projectId(process.cwd(), v.project),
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
