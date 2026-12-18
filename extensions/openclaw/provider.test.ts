import { expect, test, mock } from "bun:test";
import { mkdtemp, writeFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createBridge } from "./bridge";
import { importNotes } from "./import";

mock.module("openclaw/plugin-sdk/routing", () => ({
  isIncognitoSessionKey: (s: string) => s?.includes("incognito"),
}));
const { register } = await import("./index");
const harness = (bridge: any) => {
  let cap: any;
  const hooks: any = {},
    tools: any = {};
  register(
    {
      pluginConfig: {},
      config: {},
      logger: console,
      registerMemoryCapability: (c: any) => (cap = c),
      registerTool: (fn: any, o: any) => (tools[o.name] = fn),
      on: (k: string, f: any) => (hooks[k] = f),
    } as any,
    bridge,
  );
  return { cap, tools, hooks };
};
const ctx = {
  agentId: "one",
  sessionId: "session",
  sessionKey: "private",
  memoryAudience: { kind: "owner-private", agentId: "one" },
  assertMemoryAudienceCurrent() {},
  toolAuthority: { allows: () => true, assertActive() {} },
};
test("private audience, sandbox and tool checks fail closed", async () => {
  let calls = 0;
  const { hooks, tools, cap } = harness({
    forAgent: () => async () => {
      calls++;
      return {};
    },
  });
  for (const override of [
    { sandboxed: true },
    { sessionKey: "incognito" },
    { agentId: "other" },
    { memoryAudience: undefined },
  ]) {
    const c = { ...ctx, ...override };
    expect(tools.memory_search(c)).toBeNull();
    expect(await hooks.before_prompt_build({ prompt: "hello" }, c)).toBeUndefined();
  }
  expect(tools.memory_flush(ctx)).toBeNull();
  await hooks.before_prompt_build({ prompt: "hello" }, { ...ctx, toolAuthority: undefined });
  expect(calls).toBe(0);
  const denied = await cap.providerRuntime.open({
    agentId: "two",
    context: { authority: { kind: "session", audience: ctx.memoryAudience } },
  });
  expect(denied.provider).toBeNull();
});
test.skipIf(!process.env.QM_TEST_BIN)(
  "packaged qm child handles provider reads, private capture, import and agent isolation",
  async () => {
    const dir = await mkdtemp(join(tmpdir(), "qm-plugin-"));
    const bridge = createBridge({ command: process.env.QM_TEST_BIN, dataDir: dir });
    const { hooks, tools, cap } = harness(bridge);
    const open = async (agentId: string) =>
      (
        await cap.providerRuntime.open({
          agentId,
          context: {
            authority: {
              kind: "session",
              sessionKey: "private",
              audience: { ...ctx.memoryAudience, agentId },
            },
            assertCurrent() {},
          },
        })
      ).provider;
    try {
      const one = await open("one");
      expect((await one.health()).status).toBe("ready");
      const saved = await one.store({ text: "Review only" });
      expect((await one.get(saved)).text).toBe("Review only");
      expect((await (await open("two")).get(saved)).status).toBe("not_found");
      const input = {
        facts: [
          { kind: "preference", content: "Prefer dark themes", evidence: [{ owner_quote: "Use dark mode" }] },
        ],
      };
      const flush = tools.memory_flush({
        ...ctx,
        memoryFlush: { flushId: "stable" },
        resolveUserMessageExcerpt: (s: string) => s,
      });
      expect((await flush.execute("id", input)).details.replayed).toBe(false);
      expect((await flush.execute("id", input)).details.replayed).toBe(true);
      expect((await hooks.before_prompt_build({ prompt: "editor" }, ctx)).prependContext).toContain(
        "Prefer dark themes",
      );
      expect((await hooks.before_prompt_build({ prompt: "editor" }, ctx)).prependContext).toContain("Prefer dark themes");
      const call = bridge.forAgent("one");
      await writeFile(join(dir, "USER.md"), "# Imported\nAmethyst mnemonic");
      const preview = await importNotes(dir, "one", call);
      expect((await one.search({ query: "Amethyst" })).hits.length).toBe(0);
      await importNotes(dir, "one", call, preview.fingerprint);
      const page = await one.search({ query: "Amethyst" });
      expect(page.hits.length).toBe(1);
      expect(page.hits[0].automaticRecall.eligible).toBe(false);
      await one.refresh();
      await one.close();
    } finally {
      await bridge.close();
      await rm(dir, { recursive: true, force: true });
    }
  },
  60000,
);
