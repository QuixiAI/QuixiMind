import { decodeImage, prepareImage, imageQuery, storeImage } from "../src/images.js";
import { expect, test } from "bun:test";
import { parseTextSource } from "../src/ingest.js";
import { openMindDb, type QueryRunner } from "../src/db.js";
import { documentText, embedTexts, loadEmbedConfig, toPgVectorLiteral } from "../src/embed.js";
import { tryRerank } from "../src/rerank.js";

async function withTestDb(run: (tx: QueryRunner) => Promise<void>, model = "") {
  const env = { ...process.env };
  process.env.QUIXIMIND_ENGINE = process.env.QM_TEST_URL ? "postgres" : "pglite";
  process.env.DATABASE_URL = process.env.QM_TEST_URL ?? "";
  process.env.QUIXIMIND_DATA_DIR = "memory://";
  const db = await openMindDb(model).finally(() => {
    for (const k of ["QUIXIMIND_ENGINE", "DATABASE_URL", "QUIXIMIND_DATA_DIR"]) {
      if (env[k] === undefined) delete process.env[k];
      else process.env[k] = env[k];
    }
  });
  try {
    await db.withContext("test-" + crypto.randomUUID(), null, async tx => {
      await tx.query("SAVEPOINT test_data");
      await run(tx);
      await tx.query("ROLLBACK TO test_data");
    }, null);
  } finally {
    await db.close();
  }
}

test("realistic vector sizes survive ingestion, queue updates and hybrid search", async () => {
  const vector = Array.from({ length: 768 }, (_, i) => Math.sin(i) / 20);
  const literal = toPgVectorLiteral(vector);
  const image = Array.from({ length: 768 }, (_, i) => Math.cos(i) / 22);
  await withTestDb(async tx => {
    const chunks = [
      { content: "First passage", embedding: literal },
      { content: "Second passage", embedding: vector.map(x => -x) },
      { content: "Image", embedding: image, modality: "image" },
      { content: "Pending passage" },
    ];
    await tx.query("SELECT mind.ingest_source_chunks('guide', 'Guide', $1::text::jsonb)", [JSON.stringify(chunks)]);
    const [row] = await tx.query<{ result: { mode: string, results: { snippet: string, cosine: number }[] } }>(
      "SELECT mind.search_sources('unrelated', $1::vector) AS result", [literal]);
    expect(row.result.mode).toBe("hybrid");
    expect(row.result.results[0].snippet).toBe("First passage");
    expect(row.result.results[0].cosine).toBeCloseTo(1);
    const [counts] = await tx.query<{ images: number, embedded: number }>(
      "SELECT count(embedding) FILTER (WHERE modality = 'image')::int AS images, count(embedding)::int AS embedded FROM mind.source_chunks");
    expect(counts).toEqual({ images: 1, embedded: 3 });

    const jobs = await tx.query("SELECT queue_id::text, target_kind, target_id FROM mind.claim_embedding_batch(10)");
    expect(jobs).toHaveLength(1);
    const [stored] = await tx.query<{ n: number }>("SELECT mind.store_embeddings($1::text::jsonb) AS n",
      [JSON.stringify([{ ...jobs[0], embedding: literal }])]);
    expect(stored.n).toBe(1);
    const [dims] = await tx.query<{ d: number }>(
      "SELECT vector_dims(embedding) AS d FROM mind.source_chunks WHERE content = 'Pending passage'");
    expect(dims.d).toBe(768);
  });
}, 30000);

test("an inline embedding pass backfills matching queued chunks without replacing them", async () => {
  await withTestDb(async tx => {
    const ingest = (chunks: object[]) => tx.query<{ count: number }>(
      `SELECT (mind.ingest_source_chunks('example', 'A B', $1::text::jsonb)
        ->>'embeddings_backfilled')::int AS count`, [JSON.stringify(chunks)]);
    await ingest([{ content: "A" }, { content: "B" }]);
    const read = () => tx.query<{ id: string; status: string; model: string | null }>(
      `SELECT c.id, q.status, c.embedding_model AS model FROM mind.source_chunks c
       JOIN mind.embedding_queue q ON q.target_id = c.id ORDER BY c.chunk_index`);
    const before = await read();
    const vec = { embedding: toPgVectorLiteral(Array(768).fill(0.25)), embedding_model: "local" };
    expect(await ingest([{ content: "other", ...vec }, { content: " B ", ...vec }])).toEqual([{ count: 1 }]);
    expect(await read()).toEqual([before[0], { ...before[1], status: "completed", model: "local" }]);
    const jobs = await tx.query("SELECT * FROM mind.claim_embedding_batch(10)");
    expect(jobs).toHaveLength(1);
    expect(await ingest([{ content: "A", ...vec }, { content: "B", ...vec }])).toEqual([{ count: 0 }]);
    expect((await read())[0].status).toBe("in_progress");
  });
}, 30000);

test("replacing a source retires only its own queued passages", async () => {
  await withTestDb(async tx => {
    await tx.query("SELECT mind.ingest_source('keep', 'Unchanged')");
    await tx.query("SELECT mind.ingest_source('replace', 'Original')");
    const replace = (body: string) => tx.query(
      "SELECT mind.ingest_source_chunks('replace', $1, $2::text::jsonb)",
      [body, JSON.stringify([{ content: body, heading_path: ["Notes"] }])]);
    await replace("Second");
    await replace("Third");
    const jobs = () => tx.query("SELECT content FROM mind.embedding_queue ORDER BY content");
    expect(await jobs()).toEqual([{ content: "Third" }, { content: "Unchanged" }]);
    await tx.query("SELECT mind.ingest_source('replace', 'Fourth')");
    expect(await jobs()).toEqual([{ content: "Fourth" }, { content: "Unchanged" }]);
  });
});

test("typed links outrank vector distractors and stay within the owner's graph", async () => {
  await withTestDb(async tx => {
    const vec = toPgVectorLiteral(Array(768).fill(0.01));
    await tx.query("SELECT mind.ingest_source('org/one', 'Organization', 'North Wind')");
    await tx.query("SELECT mind.ingest_source('person/a', 'Member', 'Ravi')");
    await tx.query("SELECT mind.link('source', 'person/a', 'FOUNDED', 'source', 'org/one')");
    await tx.query("SELECT mind.ingest_source_chunks('other', 'Note', $1::text::jsonb)",
      [JSON.stringify([{ content: "unrelated", embedding: vec }])]);
    await tx.query("SELECT mind.set_owner('agent-a', true)");
    await tx.query("SELECT mind.ingest_source('org/one', 'Organization', 'North Wind')");
    await tx.query("SELECT mind.ingest_source('person/a', 'Private note', 'Other Ravi')");
    await tx.query("SELECT mind.link('source', 'person/a', 'FOUNDED', 'source', 'org/one')");
    await tx.query("SELECT mind.set_owner('agent-b', true)");
    const [row] = await tx.query<{ results: { uri: string, evidence_kind: string }[] }>(
      "SELECT mind.search_sources('Who founded North Wind?', $1::vector)->'results' AS results", [vec]);
    expect(row.results.map(r => r.uri)).toEqual(["person/a", "other"]);
    expect(row.results[0].evidence_kind).toBe("graph_relation");
    let called = false;
    const ranked = await tryRerank("Who founded North Wind?", row.results, r => {
      called = true;
      return r.uri;
    }, 1, { url: "http://127.0.0.1:1", apiKey: null, model: "test", timeoutMs: 10 });
    expect(called).toBe(false);
    expect(ranked.items).toEqual([row.results[0]]);
  });
}, 30000);

test("an oversized embedding input preserves its neighbors and pools both halves", async () => {
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: string[] };
      const texts = input.map(t => t.replace(/^search_document: /, ""));
      if (texts.some(t => t.length > 4)) {
        return Response.json({ error: "input token count must be 1..4" }, { status: 400 });
      }
      return Response.json({ embeddings: texts.map(t => t.startsWith("a") ? [1, 0] : [0, 1]) });
    },
  });
  try {
    const cfg = { ...loadEmbedConfig(), model: "legacy", apiKey: undefined, url: server.url + "api/embed", dimension: 2 };
    const values = await embedTexts(["a", "aaaabbbb", "b"], "search_document", cfg);
    expect(values?.[0]).toEqual([1, 0]);
    expect(values?.[1][0]).toBeCloseTo(Math.SQRT1_2);
    expect(values?.[1][1]).toBeCloseTo(Math.SQRT1_2);
    expect(values?.[2]).toEqual([0, 1]);
  } finally {
    server.stop(true);
  }
});

test("native profiles use the server's search, code and document prompts", async () => {
  const requests: { input: string[]; dimensions: number }[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (req.method === "GET") return Response.json({ models: [{ name: "embeddinggemma-2" }, { name: "embeddinggemma-300m" }] });
      const body = await req.json() as typeof requests[number];
      requests.push(body);
      return Response.json({ embeddings: body.input.map(() => [1, 0]) });
    },
  });
  try {
    for (const model of ["embeddinggemma-2", "embeddinggemma-300m"]) {
      const cfg = { ...loadEmbedConfig(), model, apiKey: undefined, url: server.url + "api/embed", dimension: 2 };
      await embedTexts(["when?"], "search_query", cfg);
      await embedTexts(["where?"], "code_query", cfg);
      await embedTexts([documentText("Rates", "net", cfg), "gross"], "search_document", cfg);
      expect(requests.every(r => r.dimensions === 2)).toBe(true);
      expect(requests.splice(0).flatMap(r => r.input)).toEqual([
        "task: search result | query: when?", "task: code retrieval | query: where?",
        "title: Rates | text: net", "title: none | text: gross",
      ]);
    }
  } finally {
    server.stop(true);
  }
});

interface SearchHit {
  uri: string;
  evidence_kind: string;
  graph_links: { anchor: string; relation: string; target: string }[];
  snippet: string;
  line_start: number;
  rerank_score?: number;
}

async function search(tx: QueryRunner, query: string, opts: object = {}, vector: string | null = null) {
  const [row] = await tx.query<{ hits: SearchHit[] }>(
    "SELECT mind.search_sources($1, $2::vector, $3::text::jsonb)->'results' AS hits",
    [query, vector, JSON.stringify(opts)]);
  return row.hits;
}

test("context skips weak hits, ambiguous aliases and previously seen sources without reinforcing rejects", async () => {
  await withTestDb(async tx => {
    const vec = toPgVectorLiteral(Array(768).fill(0.01));
    for (const name of ["Rae Patel", "Rae Nguyen"]) {
      await tx.query("SELECT mind.ingest_source_chunks($1, 'Notes', $2::text::jsonb, $1, p_aliases := ARRAY['Rae'])",
        [name, JSON.stringify([{ content: "Notes", embedding: vec }])]);
    }
    expect(await search(tx, "Thanks!", {}, vec)).toHaveLength(2);
    for (const query of ["Thanks!", "Contact Rae", "Contact Rae Patels"]) {
      expect(await search(tx, query, { context: true }, vec)).toHaveLength(0);
    }
    const hits = await search(tx, "Send a note to Rae Patel", { context: true }, vec);
    expect(hits.map(h => h.uri)).toEqual(["Rae Patel"]);
    expect(await search(tx, "Contact Rae Patel", { context: true, seen_uris: ["Rae Patel"] }, vec)).toHaveLength(0);
    await tx.query("SELECT mind.remember('Rae leads support', p_title := 'Rae Patel', p_embedding := $1::vector)", [vec]);
    const [row] = await tx.query<{ n: number }>(
      "SELECT (mind.recall('Thanks!', $1::vector, '{\"context\":true}')->>'count')::int AS n", [vec]);
    expect(row.n).toBe(0);
    const [memory] = await tx.query<{ n: number }>("SELECT reinforcement_count AS n FROM mind.memories");
    expect(memory.n).toBe(0);
  });
}, 30000);

test("local reranking covers complementary clauses and respects the requested limit", async () => {
  await withTestDb(async tx => {
    await tx.query("SELECT mind.ingest_source('a', 'Cedar prices in April')");
    await tx.query("SELECT mind.ingest_source('b', 'Cedar prices last year')");
    await tx.query("SELECT mind.ingest_source('z', 'Walnut costs more')");
    const hits = await search(tx, "Compare cedar and walnut", { limit: 2 });
    expect(hits).toHaveLength(2);
    expect(hits.map(h => h.uri)).toContain("z");
    expect(hits[0].rerank_score).toBeGreaterThan(0);
    expect((await search(tx, "Cedar", { local_rerank: false, limit: 1 }))[0].rerank_score).toBeUndefined();
    const pool = [
      { score: 0.016, cosine: 0.51, snippet: "The ticket was filed." },
      { score: 0.0159, cosine: 0.50, snippet: "Downtown garage permits issued." },
    ];
    const [ranked] = await tx.query<{ first: string }>(
      "SELECT mind._rank_hits('garage permits', $1::text::jsonb, '{}', 1)->0->>'snippet' AS first",
      [JSON.stringify(pool)]);
    expect(ranked.first).toBe(pool[1].snippet);
  });
}, 30000);

test("directed paths require every bridge and reject cycles and expired links", async () => {
  await withTestDb(async tx => {
    for (const title of ["River", "Tess", "Casey", "Meridian"]) {
      await tx.query("SELECT mind.ingest_source($1, 'Directory', $1)", [title]);
    }
    await tx.query("SELECT mind.link('source','Tess','FOUNDED','source','River')");
    await tx.query("SELECT mind.link('source','Casey','MANAGES','source','Tess')");
    await tx.query("SELECT mind.link('source','Casey','WORKS_AT','source','Meridian')");
    const hits = await search(tx, "Who manages the founder of River?");
    expect(hits[0].uri).toBe("Casey");
    expect(hits[0].graph_links.map(l => l.target)).toEqual(["Tess", "Casey"]);
    const path = { relation_path: ["-FOUNDED", "-MANAGES", "+WORKS_AT"] };
    expect((await search(tx, "River", path))[0].uri).toBe("Meridian");
    const cycle = await search(tx, "River", { relation_path: ["-FOUNDED", "+FOUNDED"] });
    expect(cycle.some(h => h.evidence_kind === "graph_relation")).toBe(false);
    await tx.query("UPDATE mind.edges SET valid_until = now() WHERE rel_type = 'MANAGES'");
    expect((await search(tx, "River", path)).some(h => h.uri === "Meridian")).toBe(false);
  });
}, 30000);

test("code search distinguishes a definition, a caller, its dependencies and comments", async () => {
  await withTestDb(async tx => {
    for (const [uri, text] of [
      ["lib.ts", "export const nextRate = (n: number) => n + 1;"],
      ["driver.ts", "import { nextRate } from './lib';\nexport function updateRate() {\n  return nextRate(5);\n}"],
      ["other.ts", "// nextRate(7) is an example\nexport function other() { return 1; }"],
      ["class.ts", "export class Ledger {\n  settle() { return 42; }\n}"],
      ["else.ts", "export function settle() { return false; }"],
    ]) {
      const page = parseTextSource(uri, text);
      await tx.query("SELECT mind.ingest_source_chunks($1,$2,$3::text::jsonb,p_source_kind := 'code')",
        [uri, text, JSON.stringify(page.chunks)]);
    }
    expect((await search(tx, "Where is nextRate defined?"))[0].uri).toBe("lib.ts");
    const calls = await search(tx, "What calls nextRate?");
    expect(calls.filter(x => x.evidence_kind === "code_call").map(x => x.uri)).toEqual(["driver.ts"]);
    expect(calls[0].snippet).toContain("return nextRate");
    expect(calls[0].line_start).toBe(2);
    expect((await search(tx, "What does updateRate call?"))[0].uri).toBe("lib.ts");
    expect((await search(tx, "Who imports nextRate?"))[0].line_start).toBe(1);
    expect((await search(tx, "Where is Ledger.settle defined?"))[0].uri).toBe("class.ts");
    expect(await search(tx, "Who calls nextRate?", { language: "rust" })).toHaveLength(0);
  });
}, 30000);

test("shared keyword and symbol search keeps visibility, exact calls and lexical fallback", async () => {
  await withTestDb(async tx => {
    async function add(uri: string, content: string) {
      const page = parseTextSource(uri, content);
      await tx.query("SELECT mind.ingest_source_chunks($1,$2,$3::text::jsonb,p_source_kind := $4)",
        [uri, content, JSON.stringify(page.chunks), page.kind]);
    }
    await add("lib.ts", "function send_mail() {}");
    await add("driver.ts", "function notify() { send_mail(); }");
    await add("other.ts", "function wrong() { sendXmail(); }");
    await add("notes.md", "send_mail() is a library function.");
    await add("faq.md", "Who calls send_mail?");
    await add("tmp/hidden.ts", "function hidden() { send_mail(); }");
    await tx.query("SELECT mind.set_owner('agent-a', true)");
    await add("private.ts", "function privateNotify() { send_mail(); }");
    await tx.query("SELECT mind.set_owner('agent-b', true)");

    const hits = await search(tx, "Who calls send_mail?");
    expect(hits.map(h => h.uri)).toEqual(["driver.ts", "faq.md"]);
    expect(hits[0].evidence_kind).toBe("code_call");
    expect((await search(tx, "Who calls `send_mail`?"))[0].uri).toBe("driver.ts");
    expect(await search(tx, "What does hidden call?")).toEqual([]);
    await tx.query(`SELECT mind.set_config('search.exclude_prefixes', '["driver", "", null]')`);
    const visible = await search(tx, "Who calls send_mail?");
    expect(visible.map(h => h.uri)).toEqual(["tmp/hidden.ts", "faq.md"]);
    expect((await search(tx, "What does hidden call?"))[0].uri).toBe("lib.ts");
  });
}, 30000);

test("images share text vectors, preserve captions and reject the wrong startup profile", async () => {
  const bytes = Buffer.from("P6\n1 1\n255\nabc");
  const data = bytes.toString("base64");
  const requests: unknown[] = [];
  let profile = "embeddinggemma-300m";
  const vector = Array(768).fill(0.01);
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (new URL(req.url).pathname === "/api/tags") return Response.json({ models: [{ name: profile }] });
      requests.push(await req.json());
      return Response.json({ embeddings: [vector] });
    },
  });
  const cfg = { ...loadEmbedConfig(), model: "embeddinggemma-2", apiKey: undefined,
    url: server.url + "api/embed", dimension: 768 };
  try {
    expect(() => decodeImage("bad")).toThrow();
    expect(() => imageQuery(Buffer.from("not an image").toString("base64"), cfg, "")).toThrow();
    await expect(imageQuery(data, cfg, "")).rejects.toThrow("profile");
    expect(requests).toHaveLength(0);
    profile = cfg.model;
    const image = await prepareImage("a.ppm", bytes, cfg, "Sunrise");
    const literal = await imageQuery(data, cfg, "similar");
    const part = { type: "image", data };
    const request = (...content: unknown[]) => ({ model: cfg.model, input: [{ content }], dimensions: 768 });
    expect(requests).toEqual([request(part), request({ type: "text", text: "task: search result | query: similar" }, part)]);
    expect(JSON.stringify(image)).not.toContain(data);
    await withTestDb(async tx => {
      const meta = await prepareImage("a.ppm", bytes, null, "Sunrise");
      await storeImage(tx, meta, "default");
      expect(await search(tx, "", {}, literal)).toHaveLength(0);
      const before = await tx.query("SELECT id FROM mind.source_chunks");
      expect((await storeImage(tx, image, "default")).embeddings_backfilled).toBe(1);
      expect((await storeImage(tx, image, "default")).embeddings_backfilled).toBe(0);
      expect(await tx.query("SELECT id FROM mind.source_chunks")).toEqual(before);
      expect((await search(tx, "", { modality: "image" }, literal))[0].uri).toBe("a.ppm");
      expect(await search(tx, "", { modality: "text" }, literal)).toHaveLength(0);
      expect((await search(tx, "sunrise"))[0].snippet).toBe("Sunrise");
      const old = { ...image, chunk: { ...image.chunk, embedding_model: "embeddinggemma-300m" } };
      expect((await storeImage(tx, old, "default")).embeddings_backfilled).toBe(1);
      expect(await search(tx, "", {}, literal)).toHaveLength(0);
      expect((await search(tx, "sunrise", {}, literal))[0].uri).toBe("a.ppm");
      await tx.query("SELECT mind.record_turn('demo', 'Blue sky', p_embedding := $1::vector)", [literal]);
      expect((await search(tx, "", { modality: "text" }, literal))[0].snippet).toBe("Blue sky");
      await tx.query("SELECT mind.remember('Sky', p_embedding := $1::vector)", [literal]);
      const [recall] = await tx.query("SELECT mind.recall('sky', $1::vector)->'results'->0->>'cosine' AS cosine", [literal]);
      expect(Number(recall.cosine)).toBeCloseTo(1);
      await tx.query("SELECT mind.remember('Net income', p_title := 'Ledger')");
      await tx.query("SELECT mind.ingest_source('memo', 'Net costs', 'Memo')");
      expect(await tx.query("SELECT title, content FROM mind.claim_embedding_batch(8) ORDER BY title"))
        .toEqual([{ title: "Ledger", content: "Net income" }, { title: "Memo", content: "Net costs" }]);
    }, cfg.model);
  } finally {
    server.stop(true);
  }
}, 30000);

test("section paths survive fences, repeated headings, code scopes and long Unicode lines", () => {
  const page = parseTextSource("guide.md", [
    "---", "title: Reference", "---", "# Settings", "### Account", "~~~", "# Example", "~~~",
    "### Account", "😀".repeat(1600), "## Other", "Done",
  ].join("\n"));
  expect(page.chunks[0]).toMatchObject({ heading_path: ["Settings", "Account"], heading_lines: [4, 5],
    line_start: 4, line_end: 8 });
  expect(page.chunks[1].heading_lines).toEqual([4, 9]);
  expect(page.chunks.at(-1)?.heading_path).toEqual(["Settings", "Other"]);
  expect(page.chunks.every(c => c.content.length <= 1500)).toBe(true);
  expect(page.chunks.map(c => c.content).join("")).toContain("😀".repeat(1600));
  const code = parseTextSource("auth.ts", "class Auth {\n  login() {\n    return 1;\n  }\n}\nfunction logout() {}");
  expect(code.chunks.map(c => c.heading_path)).toEqual([["Auth"], ["Auth", "login"], ["logout"]]);
});

test("only leaves enter search and the queue, with bounded context inside the matching section", async () => {
  await withTestDb(async tx => {
    const page = parseTextSource("auth.md", [
      "# Guide", "## Login", "Intro " + "a".repeat(820), "", "needle " + "b".repeat(820),
      "", "The next passage.", "## Login", "Unrelated duplicate section.",
    ].join("\n"));
    await tx.query("SELECT mind.ingest_source_chunks($1,$2,$3::text::jsonb,$4)",
      [page.uri, page.content, JSON.stringify(page.chunks), page.title]);
    const jobs = await tx.query(
      `SELECT q.title, c.depth FROM mind.embedding_queue q JOIN mind.source_chunks c ON c.id=q.target_id`);
    expect(jobs).toEqual(Array(4).fill({ title: "Guide > Login", depth: 2 }));
    const sections = await tx.query(
      `SELECT c.line_start, p.content, c.embedding_status FROM mind.source_chunks c
       JOIN mind.source_chunks p ON p.id=c.parent_chunk_id WHERE c.chunk_index < 0 ORDER BY c.line_start`);
    expect(sections).toEqual([2, 8].map(line_start => ({ line_start, content: "Guide", embedding_status: "skipped" })));
    const hit = async (query: string, tokens: number) => {
      const [row] = await tx.query<{ result: any }>(
        `SELECT mind.search_sources($1,NULL,jsonb_build_object('context_tokens',$2::int))->'results'->0 AS result`,
        [query, tokens]);
      return row.result;
    };
    const result = await hit("needle", 1024);
    expect(result).toMatchObject({ depth: 2, heading_path: ["Guide", "Login"], chunk_index: 1,
      line_start: 5, line_end: 5, snippet: page.chunks[1].content });
    expect(result.context_chunks.map((c: { line_start: number }) => c.line_start)).toEqual([1, 7]);
    expect((await hit("needle", 6)).context_chunks).toHaveLength(1);
    expect((await hit("needle", 0)).context_chunks).toEqual([]);
    expect((await hit("duplicate", 1024)).context_chunks).toEqual([]);
    expect((await hit("Login", 1024)).chunk_index).toBeGreaterThanOrEqual(0);
  });
});

test("automatic memory requires complete, current evidence", () => withTestDb(async tx => {
  const [source] = await tx.query("SELECT mind.ingest_source('doc','Flux capacitor') AS r");
  const ref = JSON.stringify([{ source_id: (source.r as any).source_id }]);
  const [m] = await tx.query<{id:string}>(`SELECT mind.remember('Flux capacitor',p_trust:='agent_inferred',
    p_source_refs:=$1::text::jsonb)->>'memory_id' AS id`,[ref]);
  const eligible = async () => (await tx.query("SELECT mind.eligible($1) ok",[m.id]))[0].ok;
  expect(await eligible()).toBe(true);
  await tx.query("SELECT mind.ingest_source('doc','Flux reactor')");
  expect(await eligible()).toBe(false);
  await tx.query("SELECT mind.recall('Flux capacitor')");
  expect((await tx.query("SELECT reinforcement_count n FROM mind.memories WHERE id=$1",[m.id]))[0].n).toBe(0);
  await tx.query("SELECT mind.remember('Flux capacitor',p_trust:='quarantined')");
  expect((await tx.query(`SELECT mind.recall('Flux capacitor',null,'{"context":true}')->>'count' n`))[0].n).toBe("0");
}));

test("context merges citations, honors seen IDs and a hard budget", () => withTestDb(async tx => {
  await tx.query("SELECT mind.remember('Use tabs', 'preference'), mind.remember('Use   tabs', 'preference')");
  const context = async (opts={}) => (await tx.query<{r:any}>("SELECT mind.context('hello',null,$1::text::jsonb) r",[JSON.stringify(opts)]))[0].r;
  const result = await context();
  expect(result.count).toBe(1);
  expect(result.items[0].citations.length).toBe(2);
  expect((await context({token_budget:1})).count).toBe(0);
  expect((await context({seen_ids:result.items[0].citations.map((c:any)=>c.memory_id)})).count).toBe(0);
}));

test("flush retries and reminder deliveries are atomic and scoped", () => withTestDb(async tx => {
  const call = async (sql:string,opts:object) => (await tx.query<{r:any}>(`SELECT mind.${sql}$1::text::jsonb) r`,[JSON.stringify(opts)]))[0].r;
  const input = {session_id:"s",flush_id:"f",verified_quotes:["Check the gate"],
    facts:[{kind:"intent",content:"Inspect gate",evidence:[{owner_quote:"Check the gate"}],keywords:["gate"]},
      {kind:"fact",content:"unverified"}]};
  const saved = await call("flush(",input);
  expect((await call("flush(",input)).ids).toEqual(saved.ids);
  expect((await tx.query("SELECT mind.eligible($1) ok",[saved.ids[1]]))[0].ok).toBe(false);
  const match = (turn_id:string) => call("intent('match',",{query:"gate",turn_id});
  const items = await match("a");
  expect(items.length).toBe(1);
  expect(await match("a")).toEqual(items);
  expect(await match("b")).toEqual([]);
  expect((await call("intent('complete',",{id:items[0].id})).status).toBe("completed");
  expect(await match("a")).toEqual([]);
}));

test("confirmed forgetting follows derived evidence and preserves unrelated originals", () => withTestDb(async tx => {
  const [row] = await tx.query<{a:string,b:string}>(`SELECT mind.remember('erase me',p_metadata:='{"session_id":"s"}')->>'memory_id' a,
    mind.remember('keep me')->>'memory_id' b`);
  await tx.query("SELECT mind.compress_memories($1::uuid[], 'mixed')",[[row.a,row.b]]);
  const purge = async (confirm:string|null) => (await tx.query<{r:any}>("SELECT mind.forget_origin('session','s','default',$1) r",[confirm]))[0].r;
  const plan = await purge(null);
  expect(plan.count).toBe(2);
  expect((await purge(plan.fingerprint)).removed).toBe(2);
  expect(await tx.query("SELECT content FROM mind.memories WHERE tenant_id=mind.current_tenant()")).toEqual([{content:"keep me"}]);
  expect((await tx.query("SELECT mind.suppressed('default','session','s') ok"))[0].ok).toBe(true);
}));

test("automatic retrieval respects project, owner and revocation before ranking", () => withTestDb(async tx => {
  await tx.query(`INSERT INTO mind.roots(namespace,root,path,project_id) VALUES('default','r','/notes','p')`);
  const [doc] = await tx.query<{id:string}>(`SELECT mind.ingest_source('guide','Atlas launch',p_title:='Atlas',
    p_metadata:='{"project_id":"p","ingest_root":"r"}')->>'source_id' id`);
  const ctx = async (project:string) => (await tx.query<{r:any}>(
    "SELECT mind.context('Atlas',null,jsonb_build_object('project_id',$1::text)) r",[project]))[0].r;
  expect((await ctx("p")).count).toBe(0);
  await tx.query("UPDATE mind.roots SET trusted=true WHERE tenant_id=mind.current_tenant()");
  expect((await ctx("p")).count).toBe(1);
  expect((await ctx("other")).count).toBe(0);
  const [m] = await tx.query<{id:string}>(`SELECT mind.remember('Atlas launch',p_trust:='agent_inferred',
    p_source_refs:=jsonb_build_array(jsonb_build_object('source_id',$1::text)),p_metadata:='{"project_id":"p"}')->>'memory_id' id`,[doc.id]);
  const eligible=async ()=>(await tx.query("SELECT mind.eligible($1) ok",[m.id]))[0].ok;
  expect(await eligible()).toBe(true);
  await tx.query("UPDATE mind.roots SET trusted=false WHERE tenant_id=mind.current_tenant()");
  expect(await eligible()).toBe(false);
  await tx.query("UPDATE mind.roots SET trusted=true WHERE tenant_id=mind.current_tenant()");
  await tx.query("INSERT INTO mind.origins(namespace,child_id,kind,ref) VALUES('default',$1::uuid,'memory_id',$1::uuid::text)",[m.id]);
  expect(await eligible()).toBe(false);
  await tx.query("SELECT mind.set_owner('first',true)");
  await tx.query("SELECT mind.remember('private','preference')");
  await tx.query("SELECT mind.set_owner('second',true)");
  expect((await ctx("other")).count).toBe(0);
}));

test("intent context enforces budgets, session boundaries and retry semantics", () => withTestDb(async tx => {
  const [m]=await tx.query<{id:string}>("SELECT mind.remember('original')->>'memory_id' id");
  await tx.query(`SELECT mind.intent('create',$1::text::jsonb)`,[JSON.stringify({
    memory_id:m.id,session_id:"a",message:"Confirm departure",keywords:["gate"]})]);
  const run=async (session_id:string, turn_id:string,token_budget=1500) => (await tx.query<{r:any}>(
    "SELECT mind.context('gate',null,$1::text::jsonb) r",[JSON.stringify({session_id,turn_id,token_budget})]))[0].r;
  expect((await run("b","1")).count).toBe(0);
  expect((await run("a","tiny",1)).count).toBe(0);
  const first=await run("a","1");
  expect(first.items[0].reason).toBe("reminder");
  expect(await run("a","1")).toEqual(first);
  expect((await run("a","2")).count).toBe(0);
}));

test("stale confirmations fail and participant purge keeps other turns", () => withTestDb(async tx => {
  const turn=async (text:string,speaker:string)=>tx.query("SELECT mind.record_turn('s',$1,$2)",[text,speaker]);
  await turn("one","a");
  await turn("other","b");
  const plan=async ()=>(await tx.query<{r:any}>("SELECT mind.forget_origin('participant','a') r"))[0].r;
  const confirm=(fp:string)=>tx.query("SELECT mind.forget_origin('participant','a','default',$1)",[fp]);
  const first=await plan();
  await turn("two","a");
  await tx.query("SELECT set_config('mind.test_fingerprint',$1,true)",[first.fingerprint]);
  await tx.query(`DO $$ BEGIN
    PERFORM mind.forget_origin('participant','a','default',current_setting('mind.test_fingerprint'));
    RAISE EXCEPTION 'accepted changed data';
  EXCEPTION WHEN raise_exception THEN IF sqlerrm <> 'empty or stale preview' THEN RAISE; END IF;
  END $$`);
  const latest=await plan();
  expect(latest.count).toBe(2);
  await confirm(latest.fingerprint);
  expect(await tx.query("SELECT content FROM mind.source_chunks WHERE tenant_id=mind.current_tenant()")).toEqual([{content:"other"}]);
  await tx.query(`DO $$ BEGIN
    PERFORM mind.record_turn('s','new','a');
    RAISE EXCEPTION 'accepted re-import';
  EXCEPTION WHEN raise_exception THEN IF sqlerrm <> 'suppressed origin' THEN RAISE; END IF;
  END $$`);
}));

test("diversity keeps code priority, collapses exact duplicates and favors new evidence", () => withTestDb(async tx => {
  const rows=[
    {snippet:"alpha beta gamma",uri:"a",score:1,evidence_kind:"code_definition"},
    {snippet:"Alpha   beta gamma",uri:"b",score:0.99},
    {snippet:"alpha beta gamma delta",uri:"c",score:0.98},
    {snippet:"epsilon zeta",uri:"d",score:0.94},
  ];
  const [result]=await tx.query<{hits:{uri:string,citations:unknown[]}[]}>(
    "SELECT mind.diversify($1::text::jsonb,2) hits",[JSON.stringify(rows)]);
  expect(result.hits.map(h=>h.uri)).toEqual(["a","d"]);
  expect(result.hits[0].citations.length).toBe(2);
}));

test("a new participant cannot inherit approval from a reviewed transcript", () => withTestDb(async tx => {
  await tx.query("SELECT mind.record_turn('shared','same words','first')");
  await tx.query("UPDATE mind.sources SET trust='user_direct' WHERE tenant_id=mind.current_tenant()");
  const [next]=await tx.query<{r:any}>("SELECT mind.record_turn('shared','same words','second') r");
  expect(next.r.deduplicated).toBe(false);
  expect((await tx.query("SELECT mind.source_eligible(s) ok FROM mind.sources s WHERE id=$1",[next.r.source_id]))[0].ok).toBe(false);
}));
