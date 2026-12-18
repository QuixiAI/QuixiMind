import { expect, test } from "bun:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { parseTextSource } from "../src/ingest.js";

test("source regexes with literal NULs can be stored as PostgreSQL text", () => {
  const page = parseTextSource("example.ts", "const re = /\0/;");
  expect(page.content).toBe("const re = /\\0/;");
  expect(page.chunks[0].content).toBe(page.content);
});

test("MCP preserves namespaces, evidence and historical confidence", async () => {
  const client = new Client({ name: "temporal-test", version: "1" });
  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [new URL("../src/index.ts", import.meta.url).pathname],
    env: {
      QUIXIMIND_TENANT_ID: "test-" + crypto.randomUUID(),
      QUIXIMIND_EMBEDDING_URL: "off",
      QUIXIMIND_DATA_DIR: "memory://",
      QUIXIMIND_ENGINE: process.env.QM_TEST_URL ? "postgres" : "pglite",
      DATABASE_URL: process.env.QM_TEST_URL || "",
    },
  });
  async function call(name: string, args: Record<string, unknown>) {
    const result = await client.callTool({ name, arguments: args });
    const [item] = result.content as { text: string }[];
    if (result.isError) throw Error(item.text);
    return JSON.parse(item.text);
  }
  try {
    await client.connect(transport);
    const namespace = "deploy";
    const doc = { namespace, uri: "guide.md", content: "# Operations\n## Region\nDublin" };
    const imported = await call("ingest_source", doc);
    expect(imported.chunks_created).toBe(1);
    expect((await call("ingest_source", doc)).source_id).toBe(imported.source_id);
    const match = await call("search_sources", { namespace, query: "Dublin", context_tokens: 0 });
    expect(match.results[0].heading_path).toEqual(["Operations", "Region"]);
    const { memory_id, proposal_id } = await call("remember", {
      namespace, content: "Deploy to Dublin", source_ref: "ops:0", confidence: 0.6,
    });
    expect(proposal_id).toBeDefined();
    const before = await call("recall", { query: "Dublin", namespace });
    expect(before.results[0].source_refs[0].ref).toBe("ops:0");
    const { events } = await call("belief_history", { memory_id });
    await Bun.sleep(5); // PGLite's wall clock has millisecond precision.
    const evidence = { memory_id, stance: "contradicts", source_ref: "ops:1", trust: 1 };
    expect((await call("add_evidence", evidence)).posterior_confidence).toBe(0.39);
    expect((await call("add_evidence", evidence)).applied).toBe(false);
    const snapshot = await call("as_of", { at: events[0].recorded_at, namespace });
    expect(snapshot[0].confidence).toBe(0.6);
    expect((await call("recall", { query: "Dublin", namespace })).results[0].confidence).toBe(0.39);
  } finally {
    await client.close();
  }
}, 30000);
