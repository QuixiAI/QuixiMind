// Bun adapter for the retrieval-only benchmarks in a local GBrain checkout.
import { homedir } from "node:os";
import { join } from "node:path";
import { createHash } from "node:crypto";
import { openMindDb } from "../src/db.ts";
import { passageTitle, chunkMarkdown, parseFrontmatter, parseTextSource } from "../src/ingest.ts";
import { documentText, embedTexts, loadEmbedConfig, toPgVectorLiteral } from "../src/embed.ts";

const root = process.env.GBRAIN_ROOT || join(homedir(), "gbrain");
const load = path => import(join(root, path + ".ts"));
const { haystackToPages } = await load("src/eval/longmemeval/adapter");
const metrics = await load("src/eval/longmemeval/metrics");
const { convertLocomo, LOCOMO_SEALED_CONVERSATIONS } = await load("src/eval/longmemeval/locomo");

process.env.DATABASE_URL = process.env.QM_BENCH_URL || "";
process.env.QUIXIMIND_ENGINE = process.env.DATABASE_URL ? "postgres" : "pglite";
process.env.QUIXIMIND_DATA_DIR = "memory://";
const tenant = "bench-" + crypto.randomUUID();
const [suite, path] = process.argv.slice(2).filter(arg => !arg.startsWith("--"));
const stride = Number(process.argv.find(a => a.startsWith("--stride="))?.split("=")[1] ?? 1);
if (!Number.isInteger(stride) || stride < 1) throw Error("Invalid sampling stride");
const embed = process.argv.includes("--embed") ? loadEmbedConfig() : null;
let db = await openMindDb(embed?.model);
const context = process.argv.includes("--context");
const local_rerank = !process.argv.includes("--no-local-rerank");
const contextLimit = Number(process.argv.find(a => a.startsWith("--context-limit="))?.split("=")[1] ?? 3);
if (!Number.isInteger(contextLimit) || contextLimit < 1 || contextLimit > 100) {
  throw Error("Expected --context-limit=1..100");
}
let embeddedChunks = 0;
let embeddedQueries = 0;

async function vectors(texts, task) {
  if (!texts.length) return [];
  if (!embed.url || embed.dimension !== 768) throw Error("--embed needs an enabled 768-dimensional embedding service");
  const batch = await embedTexts(texts, task, embed);
  if (!batch) throw Error("Missing embeddings");
  return batch.map(toPgVectorLiteral);
}

async function isolated(fn) {
  return db.withContext(tenant, null, async tx => {
    await tx.query("SAVEPOINT fixture");
    const result = await fn(tx);
    await tx.query("ROLLBACK TO fixture");
    return result;
  }, null);
}

async function seed(tx, pages) {
  if (embed) {
    const chunks = pages.flatMap(p => p.chunks);
    const docs = pages.flatMap(p => p.chunks.map(c => documentText(passageTitle(p.title, c), c.content, embed)));
    const values = await vectors(docs, "search_document");
    chunks.forEach((chunk, i) => {
      chunk.embedding = values[i];
      chunk.embedding_model = embed.model;
    });
    embeddedChunks += chunks.length;
  }
  await tx.query(`SELECT mind.ingest_source_chunks(
    uri, content, chunks, title, p_aliases := aliases, p_source_kind := kind,
    p_namespace := coalesce(namespace, 'default')
  ) FROM jsonb_to_recordset($1::text::jsonb)
    AS p(uri text, content text, chunks jsonb, title text, aliases text[], kind text, namespace text)`,
    [JSON.stringify(pages)]);
}

async function search(tx, query, limit, namespace = "default", seen_uris = []) {
  const vector = embed ? (await vectors([query], suite === "code" ? "code_query" : "search_query"))[0] : null;
  const [row] = await tx.query(
    "SELECT mind.search_sources($1, $2::vector, $3::text::jsonb) AS response",
    [query, vector, JSON.stringify({ limit, namespace, context, seen_uris, local_rerank })]);
  if (embed) {
    if (row.response.mode !== "hybrid") throw Error("Hybrid search unavailable");
    embeddedQueries++;
  }
  return row.response.results;
}

function markdown({ slug, content }) {
  const fm = parseFrontmatter(content.split(/\r?\n/));
  return { uri: slug, content, title: fm.title || slug, aliases: fm.aliases,
    kind: "markdown", chunks: chunkMarkdown(content, fm.bodyStartLine) };
}

async function memory(questions) {
  if (stride > 1) questions = questions.filter((_, i) => i % stride === 0);
  const overall = metrics.newBucket();
  const byType = {};
  const rows = [];
  const k = 5;
  for (const q of questions) {
    // Reclaim rolled-back chunks and indexes before they fill the WASM heap.
    if (db.kind === "pglite" && rows.length && rows.length % 40 === 0) {
      await db.close();
      db = await openMindDb(embed?.model);
    }
    const gold = q.answer_session_ids;
    const map = metrics.buildSlugToRawMap(q);
    if (metrics.collisionsTouchingGold(map, gold).length) throw Error("Ambiguous gold id " + q.question_id);
    const { hits, search_latency_ms } = await isolated(async tx => {
      await seed(tx, haystackToPages(q).map(markdown));
      const start = performance.now();
      const hits = await search(tx, q.question, k);
      return { hits, search_latency_ms: performance.now() - start };
    });
    const sessions = metrics.distinctRetrievedSessions(hits.map(r => ({ slug: r.uri, score: r.score })), map);
    const ids = sessions.map(s => s.session_id);
    const scored = !metrics.isAbstentionQuestion(q.question_id) && gold.length > 0;
    const score = scored ? metrics.scoreRecall(ids, gold, k) : {};
    metrics.addRowToBucket(overall, score);
    metrics.addRowToBucket(byType[q.question_type] ??= metrics.newBucket(), score);
    rows.push({ id: q.question_id, retrieved: ids, search_latency_ms, ...score });
    if (rows.length % 25 === 0) console.error(rows.length, "/", questions.length, overall);
  }
  return { k, questions: questions.length, overall, byType, rows };
}

async function code(tx) {
  const { runCodeRetrievalEval, loadQuestions } = await load("src/eval/code-retrieval/harness");
  const { questions } = loadQuestions(join(root, "src/eval/code-retrieval/questions.json"));
  const paths = [...new Bun.Glob("src/**/*.{ts,tsx,js,jsx,py,rs,go,sql}").scanSync({ cwd: root })].sort();
  let chunks = 0;
  for (let i = 0; i < paths.length; i += 25) {
    const pages = await Promise.all(paths.slice(i, i + 25).map(async uri =>
      parseTextSource(uri, await Bun.file(join(root, uri)).text())));
    await seed(tx, pages.filter(p => p.content.trim()));
    chunks += pages.reduce((n, p) => n + p.chunks.length, 0);
    if (i % 500 === 0) console.error(i, "/", paths.length);
  }
  const report = await runCodeRetrievalEval(questions, {
    mode: "baseline",
    async retrieve(q, k) {
      const start = performance.now();
      const results = await search(tx, q.query, Math.max(3 * k, 10));
      return { files: results.slice(0, k).map(r => r.uri), latency_ms: performance.now() - start };
    },
  }, { k: 5, corpus: "gbrain/src" });
  // The reference harness counts retrieval exceptions as misses.
  if (embed && embeddedQueries !== questions.length) throw Error("Incomplete hybrid code retrieval");
  return { files: paths.length, chunks, ...report };
}

async function quality(tx, suite) {
  // Route the fixture seeder's page projection writes into QuixiMind.
  // Do not load GBrain's own database or generated embedding transport.
  const { mock } = await import("bun:test");
  const pages = new Map();
  mock.module(join(root, "test/helpers/page-projection.ts"), () => ({
    installFixtureChunks(_, slug, chunks) {
      pages.get(slug).chunks = chunks.map(c => ({ content: c.chunk_text }));
    },
  }));
  const corpus = await load("test/fixtures/retrieval-quality/" + suite + "/corpus");
  const { runRetrievalQuality, evaluateGate } = await load("src/eval/retrieval-quality/harness");
  const fixture = {
    // Only used to size unused synthetic vectors in the relational seeder.
    db: { query: () => ({ rows: [{ atttypmod: 768 }] }) },
    putPage(uri, page) {
      pages.set(uri, { uri, title: page.title, content: page.compiled_truth, kind: "markdown", aliases: [] });
    },
    setPageAliases(uri, _, aliases) { pages.get(uri).aliases = aliases; },
    addLink(from, to, _, type) {
      return tx.query("SELECT mind.link('source', $1, $2, 'source', $3)", [from, type, to]);
    },
  };
  if (suite === "relational") await corpus.seedRelationalCorpus(fixture);
  else await corpus.seedNamedThingCorpus(fixture);
  await seed(tx, [...pages.values()]);
  const questions = corpus.RELATIONAL_QUESTIONS ?? corpus.loadNamedThingQuestions();
  const report = await runRetrievalQuality(questions, async query =>
    (await search(tx, query, 10)).map(r => r.uri));
  if (report.errored) throw Error("Search errors: " + report.errored);
  return { pages: pages.size, gate: evaluateGate(report), ...report };
}

async function brainbench() {
  const { scoreKnowToAsk } = await load("src/eval/brainbench/metrics/know-to-ask");
  const { scorePush } = await load("src/eval/brainbench/metrics/push");
  const folder = join(root, "evals/brainbench");
  const rows = [];
  for (const file of [...new Bun.Glob("fixtures/*.fixture.json").scanSync({ cwd: folder })].sort()) {
    const f = await Bun.file(join(folder, file)).json();
    const suites = f.suites.filter(s => s === "know-to-ask" || s === "push");
    if (f.holdout || !suites.length) continue;
    const observed = await isolated(async tx => {
      await seed(tx, (f.seed_pages || []).map(p => ({ ...markdown(p), namespace: p.source_id })));
      const turns = [];
      const seen = new Set();
      for (const t of f.turns.filter(t => t.role === "user")) {
        const hits = await search(tx, t.text, contextLimit, f.active_source, [...seen]);
        if (context) hits.forEach(r => seen.add(r.uri));
        turns.push({ fixture_id: f.fixture_id, turn_id: t.turn_id, injected_slugs: hits.map(r => r.uri) });
      }
      return turns;
    });
    const gold = await Bun.file(join(folder, "gold", f.fixture_id + ".gold.json")).json();
    for (const t of observed) rows.push({ ...t, suites, gold: gold.turns[t.turn_id] });
  }
  return {
    turns: rows.length, contextLimit,
    knowToAsk: scoreKnowToAsk(rows.filter(r => r.suites.includes("know-to-ask"))),
    push: scorePush(rows.filter(r => r.suites.includes("push"))),
  };
}

async function run(suite, path) {
  if (suite === "brainbench") return brainbench();
  if (suite === "namedthing" || suite === "relational") return isolated(tx => quality(tx, suite));
  if (suite === "code") return isolated(code);
  if (suite === "nightly" || suite === "mini") {
    path = join(root, "test/fixtures/longmemeval-" + suite + ".jsonl");
  } else if (!path || !["longmemeval", "locomo"].includes(suite)) {
    throw Error("Choose mini, nightly, namedthing, relational, brainbench, code, longmemeval <file> or locomo <file>");
  }
  const raw = await Bun.file(path).text();
  const sha256 = createHash("sha256").update(raw).digest("hex");
  if (suite === "locomo") {
    const data = JSON.parse(raw);
    const dev = data.map(d => d.sample_id).filter(id => !LOCOMO_SEALED_CONVERSATIONS.includes(id));
    const { questions, skipped } = convertLocomo(data, dev);
    return { sha256, dev, skipped, ...await memory(questions) };
  }
  const questions = raw.trimStart().startsWith("[") ? JSON.parse(raw) : raw.trim().split("\n").map(JSON.parse);
  return { sha256, ...await memory(questions) };
}

try {
  const result = await run(suite, path);
  const mode = embed ? { retrieval: "hybrid", model: embed.model, embeddedChunks, embeddedQueries }
    : { retrieval: "keyless_lexical" };
  console.log(JSON.stringify({ suite, engine: db.kind, ...mode, local_rerank, context, stride, ...result }, null, 2));
} finally {
  await db.close();
}
