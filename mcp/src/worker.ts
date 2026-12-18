import postgres from "postgres";
import { documentText, embedTexts, loadEmbedConfig, resolveEndpoint, toPgVectorLiteral } from "./embed.js";

/**
 * Standalone cross-tenant embedding worker for QuixiMind.
 * Connects as the narrow `quiximind_worker` role (no direct table access),
 * drains `mind.worker_claim_embeddings(32)`, embeds via QuixiAI/embeddinggemma.c,
 * and writes vectors back via `mind.worker_store_embeddings(...)`.
 */

const WORKER_DB_URL =
  process.env.WORKER_DATABASE_URL ??
  "postgres://quiximind_worker:quiximind_worker@127.0.0.1:5439/quiximind";
const POLL_MS = Number(process.env.QUIXIMIND_WORKER_POLL_MS ?? "2000");
const embedCfg = loadEmbedConfig();

if (!embedCfg.url) {
  console.error("QUIXIMIND_EMBEDDING_URL is disabled; nothing for embedding worker to do.");
  process.exit(1);
}

const sql = postgres(WORKER_DB_URL, { max: 2 });

interface QueueRow {
  tenant_id: string;
  queue_id: string;
  target_kind: string;
  target_id: string;
  content: string;
  title: string | null;
}

async function drainOnce(): Promise<number> {
  // Do not claim jobs while a missing or restarting sidecar is unavailable.
  await resolveEndpoint(embedCfg);
  const rows = await sql<QueueRow[]>`
    SELECT tenant_id, queue_id, target_kind, target_id, content, title
    FROM mind.worker_claim_embeddings(${embedCfg.maxBatchSize})
  `;
  if (rows.length === 0) return 0;

  let vectors: number[][] | null = null;
  try {
    vectors = await embedTexts(
      rows.map((r) => documentText(r.title, r.content, embedCfg)),
      "search_document",
      embedCfg
    );
    if (!vectors || vectors.length !== rows.length) {
      throw new Error(`embedding count mismatch: expected ${rows.length}, got ${vectors?.length ?? 0}`);
    }
  } catch (err) {
    for (const row of rows) {
      await sql`
        SELECT mind.worker_fail_embedding(${row.tenant_id}, ${Number(row.queue_id)}, ${String(err)}, 5)
      `;
    }
    throw err;
  }

  const payload = rows.map((row, idx) => ({
    tenant_id: row.tenant_id,
    queue_id: Number(row.queue_id),
    target_kind: row.target_kind,
    target_id: row.target_id,
    embedding: toPgVectorLiteral(vectors[idx]),
    model: embedCfg.model,
  }));

  const [stored] = await sql`
    SELECT mind.worker_store_embeddings(${sql.json(payload)}) AS count
  `;
  return Number(stored.count);
}

console.log(
  `quiximind-worker started (endpoint=${embedCfg.url}, model=${embedCfg.model}, dim=${embedCfg.dimension})`
);

const runOnce = process.argv.includes("--once");

while (true) {
  try {
    const count = await drainOnce();
    if (count > 0) {
      console.log(`embedded ${count} item(s)`);
      if (runOnce) break;
      continue; // immediately drain next batch if queue is non-empty
    }
    if (runOnce) break;
  } catch (err) {
    console.error("embedding worker error:", err);
    if (runOnce) process.exit(1);
  }
  await Bun.sleep(POLL_MS);
}

await sql.end();
