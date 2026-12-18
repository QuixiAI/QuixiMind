import { test, expect } from "bun:test";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { openMindDb } from "../src/db";

test("bearer context and delegated capture check roles and owners", async () => {
  const dir = await mkdtemp(join(tmpdir(), "qm-http-"));
  const env = {
    QUIXIMIND_ENGINE: process.env.QM_TEST_URL ? "postgres" : "pglite",
    DATABASE_URL: process.env.QM_TEST_URL ?? "",
    QUIXIMIND_DATA_DIR: join(dir, "db"),
    QUIXIMIND_EMBEDDING_URL: "off",
  };
  const prev = { ...process.env };
  Object.assign(process.env, env);
  const db = await openMindDb().finally(() => {
    for (const k of Object.keys(env))
      if (prev[k] === undefined) delete process.env[k];
      else process.env[k] = prev[k];
  });
  const tenant = "test-" + crypto.randomUUID();
  const mint = async (role: string, owner: string) =>
    db.withContext(
      tenant,
      null,
      async (tx) =>
        (
          await tx.query<{ t: string }>("SELECT mind.mint_token($1,$2,p_owner_id:=$3)->>'token' t", [
            role + owner,
            role,
            owner,
          ])
        )[0].t,
    );
  const admin = await mint("admin", "one"),
    reader = await mint("reader", "one"),
    other = await mint("reader", "two");
  await db.close();
  const listener = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response() });
  const port = listener.port;
  listener.stop(true);
  const child = Bun.spawn([process.execPath, join(import.meta.dir, "../src/http.ts")], {
    env: { ...env, QUIXIMIND_HTTP_PORT: String(port) },
    stdout: "pipe",
    stderr: "inherit",
  });
  try {
    const base = `http://127.0.0.1:${port}`;
    for (let i = 0; i < 100; i++) {
      if (
        await fetch(base + "/health").then(
          (r) => r.ok,
          () => false,
        )
      )
        break;
      await Bun.sleep(50);
    }
    const send = (token: string, path: string, data: object) =>
      fetch(base + path, {
        method: "POST",
        headers: { authorization: "Bearer " + token, "content-type": "application/json" },
        body: JSON.stringify(data),
      });
    const fact = {
      flush_id: "one",
      session_id: "a",
      facts: [{ kind: "preference", content: "Use blue", evidence: [{ owner_quote: "I prefer blue" }] }],
      verified_quotes: ["I prefer blue"],
    };
    expect((await send("invalid", "/context", { query: "hello" })).status).toBe(401);
    expect((await send(reader, "/flush", fact)).status).toBe(403);
    const note = await (
      await send(admin, "/provider", { action: "store", namespace: "default", text: "Review this draft" })
    ).json();
    expect(note.proposal_id).toBeDefined();
    expect((await send(reader, "/memory", { action: "approve", id: note.proposal_id })).status).toBe(403);
    expect(await (await send(reader, "/memory_stats", {})).json()).toMatchObject({ pending: 1 });
    expect(await (await send(other, "/memory_stats", {})).json()).toMatchObject({ pending: 0 });
    expect(
      await (await send(admin, "/memory", { action: "approve", id: note.proposal_id })).json(),
    ).toMatchObject({ status: "approved" });
    expect(
      (
        await send(admin, "/provider", {
          action: "usage",
          namespace: "default",
          model_tokens: 100,
          cost_usd: 0.003,
        })
      ).ok,
    ).toBe(true);
    expect((await send(admin, "/prefetch", { query: "river bend", session_id: "a" })).ok).toBe(true);
    const prepared = await (
      await send(admin, "/context", { query: "river bend", session_id: "a", turn_id: "real" })
    ).json();
    expect(prepared.diagnostics.prefetch_hit).toBe(true);
    expect(await (await send(reader, "/memory_stats", {})).json()).toMatchObject({
      retrieval: { model_tokens: 100, cache_hits: 1, requests: 1 },
    });
    const saved = await send(admin, "/flush", fact);
    if (!saved.ok) throw Error(await saved.text());
    expect(await (await send(reader, "/context", { query: "hello" })).json()).toMatchObject({ count: 1 });
    expect(await (await send(other, "/context", { query: "hello" })).json()).toMatchObject({ count: 0 });
    expect((await send(reader, "/context", { query: "hello", turn_id: "turn" })).status).toBe(403);
  } finally {
    child.kill();
    await child.exited;
    await rm(dir, { recursive: true, force: true });
  }
}, 20000);
