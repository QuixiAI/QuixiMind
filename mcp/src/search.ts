import { parseArgs } from "node:util";
import { openMindDb } from "./db.js";
import { embedTexts, loadEmbedConfig, toPgVectorLiteral } from "./embed.js";
import { imageQuery, maxImageBytes } from "./images.js";

const { values, positionals } = parseArgs({
  args: process.argv.slice(2), allowPositionals: true,
  options: {
    project: { type: "string" }, image: { type: "string" }, modality: { type: "string" },
    limit: { type: "string", default: "10" }, namespace: { type: "string", default: "default" },
    tenant: { type: "string", default: process.env.QUIXIMIND_TENANT_ID ?? "default" },
    owner: { type: "string" }, "context-tokens": { type: "string", default: "1024" },
  },
});
const query = positionals.join(" ").trim();
const limit = Number(values.limit);
const context_tokens = Number(values["context-tokens"]);
const { modality, namespace } = values;
if ((!query && !values.image) || !Number.isInteger(limit) || limit < 1 || limit > 100 ||
    !Number.isInteger(context_tokens) || context_tokens < 0 || context_tokens > 4096 ||
    (modality !== undefined && !["image", "text"].includes(modality))) {
  throw new Error("Usage: bun run search [query] [--image file] [--modality image|text] [--limit 1..100] [--context-tokens 0..4096] [--namespace name] [--tenant id] [--owner id]");
}
const cfg = loadEmbedConfig();
let vector: string | null = null;
if (values.image) {
  const file = Bun.file(values.image);
  if (file.size > maxImageBytes) throw new Error("Image exceeds 11 MiB");
  vector = await imageQuery(Buffer.from(await file.arrayBuffer()), cfg, query);
} else if (cfg.url) {
  const batch = await embedTexts([query], "search_query", cfg);
  if (batch) vector = toPgVectorLiteral(batch[0]);
}
const db = await openMindDb(cfg.model);
try {
  const result = await db.withContext(values.tenant, process.env.QUIXIMIND_PRINCIPAL_ID?.trim() || null, async tx => {
    const [row] = await tx.query("SELECT mind.search_sources($1, $2::vector, $3::text::jsonb) AS result",
      [query, vector, JSON.stringify({ limit, namespace, modality, context_tokens, project_id: values.project })]);
    return row.result;
  }, values.owner);
  console.log(JSON.stringify(result, null, 2));
} finally {
  await db.close();
}
