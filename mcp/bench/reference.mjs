// Reference side of the fixture and source benchmarks. Requires GBrain's dependencies.
import { join, resolve } from "node:path";
import { homedir } from "node:os";

const root = resolve(process.env.GBRAIN_ROOT || join(homedir(), "gbrain"));
// The code harness records the commit of the process working directory.
process.chdir(root);
const load = path => import(join(root, path + ".ts"));
const { PGLiteEngine } = await load("src/core/pglite-engine");
const { hybridSearch } = await load("src/core/search/hybrid");
const { __setEmbedTransportForTests } = await load("src/core/ai/gateway");
__setEmbedTransportForTests(() => { throw Error("Keyless benchmark"); });
const engine = new PGLiteEngine();

async function code() {
  const { importCodeFile } = await load("src/core/import-file");
  const { loadQuestions, runCodeRetrievalEval } = await load("src/eval/code-retrieval/harness");
  const { questions } = loadQuestions(join(root, "src/eval/code-retrieval/questions.json"));
  const files = new Map();
  const skipped = [];
  const paths = [...new Bun.Glob("src/**/*.{ts,tsx,js,jsx,py,rs,go,sql}").scanSync({ cwd: root })].sort();
  for (const path of paths) {
    const source = await Bun.file(join(root, path)).text();
    const page = await importCodeFile(engine, path, source, { noEmbed: true });
    if (page.status !== "imported") skipped.push({ path, reason: page.error });
    else files.set(page.slug, path);
    if (files.size % 250 === 0) console.error(files.size, "/", paths.length);
  }
  // Current importCodeFile flattens paths. Use the returned slug to map back to
  // the original file instead of assuming the legacy "code/" slug prefix.
  const report = await runCodeRetrievalEval(questions, {
    mode: "baseline",
    async retrieve(q, k) {
      const start = performance.now();
      const hits = await hybridSearch(engine, q.query, { limit: Math.max(3*k, 10), expansion: false });
      const ranked = [...new Set(hits.map(h => files.get(h.slug)).filter(Boolean))];
      return { files: ranked.slice(0, k), latency_ms: performance.now() - start };
    },
  }, { k: 5, corpus: "gbrain/src" });
  return { files: files.size, skipped, ...report };
}

async function quality(suite) {
  const { runRetrievalQuality } = await load("src/eval/retrieval-quality/harness");
  const corpus = await load("test/fixtures/retrieval-quality/" + suite + "/corpus");
  if (suite === "relational") await corpus.seedRelationalCorpus(engine);
  else await corpus.seedNamedThingCorpus(engine);
  const questions = corpus.RELATIONAL_QUESTIONS ?? corpus.loadNamedThingQuestions();
  return runRetrievalQuality(questions, async q => {
    const opts = suite === "relational" ? { relationalRetrieval: true, expansion: false } : { sourceId: "default" };
    return (await hybridSearch(engine, q, { limit: 10, ...opts })).map(r => r.slug);
  });
}

const suite = process.argv[2];
await engine.connect({});
try {
  await engine.initSchema();
  console.log(JSON.stringify(suite === "code" ? await code() : await quality(suite), null, 2));
} finally {
  await engine.disconnect();
}
