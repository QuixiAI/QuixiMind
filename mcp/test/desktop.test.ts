import { test, expect } from "bun:test";
import { openMindDb } from "../src/db";
import { Desktop } from "../src/desktop";
import { loadEmbedConfig } from "../src/embed";

test("desktop chat persists, recalls earlier chats, tracks trust, and forgets", async () => {
  const old = { ...process.env };
  const tenant = "ui-test-" + crypto.randomUUID();
  const vars = {
    QUIXIMIND_DATA_DIR: "memory://",
    QUIXIMIND_TENANT_ID: tenant,
    QUIXIMIND_ENGINE: old.QM_TEST_URL ? "postgres" : "pglite",
    DATABASE_URL: old.QM_TEST_URL ?? "",
    QUIXIMIND_EMBEDDING_URL: "off",
  };
  Object.assign(process.env, vars);
  const db = await openMindDb();
  try {
    const ui = new Desktop(db, loadEmbedConfig());
    const call = (action: string, input = {}) => ui.call(action, input);
    const id = "ui-" + crypto.randomUUID();
    const msg = { id, message: crypto.randomUUID(), text: "My orchard is in Montpellier.", role: "user" };
    const saved = await call("record", msg);
    await call("record", msg);
    await call("record", {
      ...msg,
      message: crypto.randomUUID(),
      role: "assistant",
      text: "False orchard claim",
    });
    const reopened = new Desktop(db, loadEmbedConfig());
    expect((await reopened.call("thread", { id })).map((m: any) => m.role)).toEqual(["user", "assistant"]);
    expect((await call("search", { text: "Montpellier" }))[0].id).toBe(id);
    const second = "ui-" + crypto.randomUUID();
    const q = { id: second, text: "Where is my orchard?", role: "user", message: crypto.randomUUID() };
    const turn = (await call("record", q)).chunk_id;
    const refs = async () => JSON.stringify((await call("recall", { ...q, turn })).refs);
    expect(await refs()).toContain("Montpellier");
    expect(await refs()).not.toContain("False orchard");
    const pin = await call("pin", { id: saved.chunk_id });
    expect((await call("home")).profile.items[0].memory_id).toBe(pin.id);
    const file = { uri: "desktop/000000000000000000000000/test.txt", text: "Orchard launch in September." };
    await call("ingest", file);
    expect(await refs()).not.toContain("September");
    await call("ingest", { ...file, trust: true });
    expect(await refs()).toContain("September");
    const citations = JSON.parse(await refs()).map(({ text, ...ref }: any) => ref);
    await call("record", {
      id: second,
      role: "assistant",
      text: "Found a match.",
      message: crypto.randomUUID(),
      model: "Memory search",
      citations,
    });
    expect((await call("thread", { id: second })).at(-1).citations).toEqual(citations);
    const doc = (await call("home")).docs[0];
    expect((await call("document", { id: doc.id })).content).toBe(file.text);
    await call("unpin", { id: pin.id });
    const preview = await call("forget", { kind: "session", id });
    await call("forget", { kind: "session", id, confirm: preview.fingerprint });
    expect((await call("home")).chats).toHaveLength(1);
    expect(await refs()).not.toContain("Montpellier");
  } finally {
    await db.close();
    for (const name of Object.keys(vars))
      if (old[name] === undefined) delete process.env[name];
      else process.env[name] = old[name];
  }
}, 30000);
