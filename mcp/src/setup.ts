import { openMindDb } from "./db.js";
import { embedImage, embedTexts, loadEmbedConfig } from "./embed.js";

// Test the shipped SQL and WASM without opening or modifying the user's database.
process.env.QUIXIMIND_ENGINE = "pglite";
process.env.QUIXIMIND_DATA_DIR = "memory://";
const db = await openMindDb();
await db.close();
const cfg = loadEmbedConfig();
if (cfg.url === "auto") {
  if (cfg.dimension !== 768) throw new Error("QuixiMind requires 768-dimensional embeddings");
  await embedTexts(["QuixiMind setup"], "search_query", cfg);
  if (cfg.model === "embeddinggemma-2") {
    const sample = Buffer.concat([Buffer.from("P6\n32 32\n255\n"), Buffer.alloc(32 * 32 * 3, 128)]);
    await embedImage(sample, cfg);
  }
  console.log(`Verified PGlite and ${cfg.model} (${cfg.dimension} dimensions).`);
} else {
  console.log(`Verified PGlite. Local embeddings ${cfg.url ? "managed externally" : "disabled"}.`);
}
