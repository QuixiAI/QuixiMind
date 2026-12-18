import { expect, test } from "bun:test";
import { mkdtemp, rm, unlink, writeFile, mkdir } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { openMindDb } from "../src/db.js";
import { ingestFiles } from "../src/ingest.js";

test("incremental folder imports isolate roots, reuse vectors, reconcile links and scope deletions", async () => {
  const temp = await mkdtemp(join(tmpdir(), "qm ingest "));
  const tenant = "test-" + crypto.randomUUID();
  const inputs: unknown[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (req.method === "GET") return Response.json({ models: [{ name: "embeddinggemma-2" }] });
      const { input } = await req.json() as { input: unknown[] };
      inputs.push(...input);
      return Response.json({ embeddings: input.map(() => Array(768).fill(0.01)) });
    },
  });
  const settings = {
    QUIXIMIND_ENGINE: process.env.QM_TEST_URL ? "postgres" : "pglite",
    DATABASE_URL: process.env.QM_TEST_URL ?? "",
    QUIXIMIND_DATA_DIR: join(temp, "db"),
    QUIXIMIND_EMBEDDING_URL: `http://127.0.0.1:${server.port}/api/embed`,
    QUIXIMIND_EMBEDDING_MODEL: "embeddinggemma-2",
  };
  const before = { ...process.env };
  Object.assign(process.env, settings);
  const a = join(temp, "a"), b = join(temp, "b");
  const scan = (dir: string, ...args: string[]) => ingestFiles([dir, "--tenant", tenant, "--shared", ...args]);
  async function inspect(sql: string) {
    const db = await openMindDb();
    try {
      return await db.withContext(tenant, null, tx => tx.query(sql), null);
    } finally {
      await db.close();
    }
  }
  try {
    await mkdir(a);
    await mkdir(b);
    const doc = join(a, "README.md");
    await writeFile(doc, "# Guide\n## Login\nToken\n## Logout\n[Previous](old.md)");
    await writeFile(join(a, ".gitignore"), "skip*.md\n*.ppm.txt\n");
    await writeFile(join(a, "image.ppm.txt"), "Ignored caption");
    await writeFile(join(a, "skip.md"), "Hidden");
    await writeFile(join(a, "image.ppm"), Buffer.from("P6\n1 1\n255\nabc"));
    await writeFile(join(b, "README.md"), "Other root");
    expect(await scan(a, "--no-embed")).toMatchObject({ files_scanned: 2, ingested: 2, links_upserted: 1 });
    expect(inputs).toHaveLength(0);
    expect(await scan(a)).toMatchObject({ unchanged: 2, embeddings_backfilled: 3 });
    expect(inputs).toContain("title: Guide > Login | text: # Guide\n## Login\nToken");
    expect(inputs).toHaveLength(3);
    inputs.length = 0;
    expect(await scan(a)).toMatchObject({ unchanged: 2, links_upserted: 0 });
    expect(inputs).toHaveLength(0);
    await inspect("SELECT mind.link('source','README.md','LINKS_TO','source','manual.md')");
    await writeFile(doc, "# Guide\n## Login\nToken\n## Logout\n[Current](new.md)");
    expect(await scan(a)).toMatchObject({ ingested: 1, unchanged: 1, links_upserted: 1 });
    expect(inputs).toEqual(["title: Guide > Logout | text: ## Logout\n[Current](new.md)"]);
    expect(await inspect("SELECT dst_id FROM mind.edges ORDER BY dst_id")).toEqual([
      { dst_id: "manual.md" }, { dst_id: "new.md" },
    ]);
    expect((await scan(b)).ingested).toBe(1);
    await unlink(doc);
    expect((await scan(a)).removed).toBe(0);
    await writeFile(join(a, "broken.jpg"), "invalid image");
    await expect(scan(a, "--sync")).rejects.toThrow("Expected a PNG");
    await unlink(join(a, "broken.jpg"));
    expect((await scan(a, "--sync")).removed).toBe(1);
    expect(await inspect("SELECT dst_id FROM mind.edges")).toEqual([{ dst_id: "manual.md" }]);
    const live = await inspect("SELECT uri FROM mind.sources WHERE deleted_at IS NULL ORDER BY uri");
    expect(live).toEqual([{ uri: expect.stringMatching(/^@[a-f0-9]+\/README.md$/) }, { uri: "image.ppm" }]);
    expect((await scan(b, "--sync")).unchanged).toBe(1);
    expect(await inspect("SELECT content FROM mind.source_chunks WHERE modality = 'image'"))
      .toEqual([{ content: expect.stringContaining("Image asset: image.ppm") }]);
    await writeFile(doc, "# Guide\n## Login\nRestored");
    expect((await scan(a, "--sync")).ingested).toBe(1);
    expect(await inspect("SELECT uri FROM mind.sources WHERE uri='README.md' AND deleted_at IS NULL"))
      .toEqual([{ uri: "README.md" }]);
    await expect(scan(join(b, "README.md"), "--sync")).rejects.toThrow("requires a directory");
  } finally {
    server.stop(true);
    for (const key of Object.keys(settings)) {
      if (before[key] == null) delete process.env[key];
      else process.env[key] = before[key];
    }
    await rm(temp, { recursive: true, force: true });
  }
}, 30000);

test("Git remote identity discards userinfo, query and transport", async () => {
  const { remoteIdentity } = await import("../src/projects");
  expect(remoteIdentity("git@HOST:org/project.git")).toBe("host/org/project");
  expect(remoteIdentity("https://me:secret@host/org/project.git?key=value")).toBe("host/org/project");
});

test("an embedded writer excludes concurrent opens and releases on close", async ()=>{
  const temp=await mkdtemp(join(tmpdir(),"qm-writer-"));
  const original={...process.env};
  Object.assign(process.env,{QUIXIMIND_ENGINE:"pglite",QUIXIMIND_DATA_DIR:join(temp,"db")});
  try {
    const db=await openMindDb();
    try { await expect(openMindDb()).rejects.toThrow("already open"); }
    finally { await db.close(); }
    const reopened=await openMindDb();
    await reopened.close();
  } finally {
    for(const k of ["QUIXIMIND_ENGINE","QUIXIMIND_DATA_DIR"]) if(original[k]===undefined) delete process.env[k];else process.env[k]=original[k];
    await rm(temp,{recursive:true,force:true});
  }
},15000);
