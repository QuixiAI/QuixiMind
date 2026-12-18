// Matched, keyless component comparison. Loads the checkout read-only. No OpenClaw gateway or agent.
import { Database } from "bun:sqlite";
import { join } from "node:path";
import { mkdtemp, rm } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
const root = process.env.OPENCLAW_ROOT ?? join(homedir(), "hexis/.reference/openclaw");
const gbrain = process.env.GBRAIN_ROOT ?? join(homedir(), "gbrain");
const plugin = {
  name: "checkout",
  setup(build) {
    build.onResolve({ filter: /^@openclaw\/normalization-core\// }, ({ path }) => ({
      path: join(root, "packages/normalization-core/src", path.split("/").pop() + ".ts"),
    }));
    build.onResolve(
      { filter: /^openclaw\/plugin-sdk\/(string-coerce-runtime|memory-core-host-engine-knn)$/ },
      ({ path }) => ({
        path: path.endsWith("knn")
          ? join(root, "packages/memory-host-sdk/src/host/query-expansion.ts")
          : join(root, "src/plugin-sdk/string-coerce-runtime.ts"),
      }),
    );
  },
};
async function load(file) {
  const bundle = await Bun.build({
    entrypoints: [join(root, file)],
    target: "bun",
    plugins: [plugin],
    write: false,
  });
  if (!bundle.success) throw new Error(bundle.logs.map((l) => l.message).join("\n"));
  const dir = await mkdtemp(join(tmpdir(), "oc-bench-"));
  try {
    const path = join(dir, "module.mjs");
    await Bun.write(path, bundle.outputs[0]);
    return await import(path);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}
const { chunkMarkdown } = await load("packages/memory-host-sdk/src/host/markdown-chunks.ts");
const { applyMMRToHybridResults } = await load("extensions/memory-core/src/memory/mmr.ts");
const { planKeywordSearch, bm25RankToScore } = await load(
  "extensions/memory-core/src/memory/keyword-query.ts",
);
const { haystackToPages } = await import(join(gbrain, "src/eval/longmemeval/adapter.ts"));
const metrics = await import(join(gbrain, "src/eval/longmemeval/metrics.ts"));
const suite = process.argv[2] ?? "mini";
if (!["mini", "nightly"].includes(suite)) throw Error("Expected mini or nightly");
const lines = await Bun.file(join(gbrain, `test/fixtures/longmemeval-${suite}.jsonl`)).text();
const overall = metrics.newBucket();
for (const line of lines.trim().split("\n")) {
  const q = JSON.parse(line);
  const db = new Database(":memory:");
  db.exec("CREATE VIRTUAL TABLE docs USING fts5(slug UNINDEXED, snippet)");
  const add = db.prepare("INSERT INTO docs VALUES(?,?)");
  for (const page of haystackToPages(q)) {
    for (const chunk of chunkMarkdown(page.content, { tokens: 400, overlap: 80 }))
      add.run(page.slug, chunk.text);
  }
  const { tokens } = planKeywordSearch({ query: q.question, matchAny: true });
  const rows = db
    .query("SELECT slug,snippet,rank FROM docs WHERE docs MATCH ? ORDER BY rank LIMIT 50")
    .all(tokens.map((t) => `"${t}"`).join(" OR "))
    .map((row) => ({ ...row, score: bm25RankToScore(row.rank) }));
  const hits = applyMMRToHybridResults(rows, 0.7);
  const ids = metrics.distinctRetrievedSessions(hits, metrics.buildSlugToRawMap(q)).map((s) => s.session_id);
  metrics.addRowToBucket(overall, metrics.scoreRecall(ids, q.answer_session_ids, 5));
  db.close();
}
console.log(
  JSON.stringify({ suite, overall, mode: "OpenClaw chunking, keyword plan and MMR with SQLite FTS5" }),
);
