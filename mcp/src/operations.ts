import { projectId, roots } from "./projects";
import { parseArgs } from "node:util";
import { z } from "zod";
import { openMindDb, type MindDb } from "./db.js";
import { loadEmbedConfig, tryEmbedOne, type EmbedConfig } from "./embed.js";

const scope = { namespace: z.string().min(1).default("default"), project_id: z.string().min(1).optional(),
  session_id: z.string().min(1).optional() };
export const operations = {
  context: z.object({ ...scope, query: z.string().min(1), limit: z.number().int().min(1).max(32).optional(),
    token_budget: z.number().int().min(0).max(16000).optional(), mmr: z.boolean().optional(),
    seen_ids: z.array(z.string()).max(500).optional(), seen_uris: z.array(z.string()).max(500).optional() }),
};

export async function operate(db: MindDb, cfg: EmbedConfig, tenant: string, principal: string | null,
  owner: string | null, action: keyof typeof operations, input: unknown) {
  const args = operations[action].parse(input);
  const vec = await tryEmbedOne(args.query, "search_query", cfg);
  return db.withContext(tenant, principal, async tx => {
    const [row] = await tx.query("SELECT mind.context($1,$2::vector,$3::text::jsonb) result",
      [args.query, vec, JSON.stringify(args)]);
    return row.result;
  }, owner);
}

export async function cli(action: keyof typeof operations | "roots") {
  const { values: v, positionals } = parseArgs({ args: process.argv.slice(2), allowPositionals: true, options: {
    namespace: { type: "string" }, tenant: { type: "string" }, owner: { type: "string" },
    project: { type: "string" }, session: { type: "string" }, limit: { type: "string" },
    "token-budget": { type: "string" }, "seen-id": { type: "string", multiple: true },
    "seen-uri": { type: "string", multiple: true }, "no-mmr": { type: "boolean" },
  }});
  const args = { namespace: v.namespace, project_id: projectId(process.cwd(), v.project), session_id: v.session,
    query: positionals.join(" "), limit: v.limit && Number(v.limit), mmr: !v["no-mmr"],
    token_budget: v["token-budget"] && Number(v["token-budget"]), seen_ids: v["seen-id"], seen_uris: v["seen-uri"] };
  const cfg = loadEmbedConfig();
  const db = await openMindDb(cfg.model);
  try {
    if (action === "roots") {
      const rows = await db.withContext(v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
        process.env.QUIXIMIND_PRINCIPAL_ID || null, tx => roots(tx,v.namespace ?? "default",positionals[0],positionals[1]),
        v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null);
      console.log(JSON.stringify(rows, null, 2));
      return;
    }
    console.log(JSON.stringify(await operate(db, cfg, v.tenant ?? process.env.QUIXIMIND_TENANT_ID ?? "default",
      process.env.QUIXIMIND_PRINCIPAL_ID || null, v.owner ?? process.env.QUIXIMIND_OWNER_ID ?? null, action, args), null, 2));
  } finally { await db.close(); }
}
