import { expect, test } from "bun:test";
import { chmod, mkdtemp, mkdir, rm, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { loadEmbedConfig, resolveEndpoint } from "../src/embed.js";

test("explicit embedding endpoints and disabled mode bypass startup", async () => {
  const cfg = loadEmbedConfig();
  for (const url of [null, "http://127.0.0.1:8900/api/embed", "https://example.invalid/v1/embeddings"]) {
    const config = { ...cfg, url };
    expect(await resolveEndpoint(config)).toBe(config);
  }
});

// Run in a separate process to exercise the real parent exit hook without
// requiring model weights, a GPU or an installed embeddinggemma.c.
test("auto mode retries a lost port, shares concurrent startup and stops its child", async () => {
  const root = await mkdtemp(join(tmpdir(), "qm-sidecar-"));
  const binary = join(root, "fake-server");
  const attempts = join(root, "attempts");
  try {
    await mkdir(join(root, "model"));
    for (const prefix of ["", "mmproj-"]) {
      await Bun.write(join(root, "model", prefix + "embeddinggemma-2-Q8_0.gguf"), "");
    }
    await Bun.write(binary, `#!/usr/bin/env bun
import { appendFileSync, existsSync } from "node:fs";
const arg = name => process.argv[process.argv.indexOf(name) + 1];
const hostname = arg("--bind"), port = Number(arg("--port")), model = arg("--profile");
if (hostname !== "127.0.0.1" || model !== "embeddinggemma-2" ||
    !process.argv.includes("--mmproj") || !existsSync(arg("--mmproj")) || !existsSync(arg("--model"))) process.exit(3);
const attempts = process.env.QUIXIMIND_EMBEDDING_HOME + "/attempts";
const first = !existsSync(attempts);
appendFileSync(attempts, port + "\\n");
if (first) {
  console.error("bind " + hostname + ":" + port + " failed: Address already in use");
  process.exit(1);
}
const server = Bun.serve({hostname, port, fetch: req => {
  if (new URL(req.url).pathname === "/api/tags") return Response.json({models: [{name: model}]});
  return Response.json({ embeddings: [Array(768).fill(0.5)] });
}});
console.error("embeddinggemma.c serving " + model + " on http://" + hostname + ":" + server.port + " (test backend)");
`);
    await chmod(binary, 0o700);
    const command = `
      import { embedTexts, loadEmbedConfig, resolveEndpoint } from "./src/embed.ts";
      const cfg = loadEmbedConfig();
      const [a,b] = await Promise.all([resolveEndpoint(cfg), resolveEndpoint(cfg)]);
      if (a.url !== b.url) throw new Error("duplicate sidecars");
      const result = await embedTexts(["test"], "search_query", cfg);
      console.log(JSON.stringify({url:a.url, dimensions:result[0].length}));
    `;
    const proc = Bun.spawn([process.execPath, "-e", command], {
      cwd: join(import.meta.dir, ".."),
      env: { ...process.env, QUIXIMIND_EMBEDDING_URL: "auto", QUIXIMIND_EMBEDDING_MODEL: "embeddinggemma-2",
        QUIXIMIND_EMBEDDING_DIM: "768", QUIXIMIND_EMBEDDING_HOME: root, QUIXIMIND_EMBEDDING_BIN: binary },
      stdout: "pipe", stderr: "pipe", timeout: 8000,
    });
    const [status, stdout, stderr] = await Promise.all([
      proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text(),
    ]);
    expect(status, stderr).toBe(0);
    const { url, dimensions } = JSON.parse(stdout);
    expect(dimensions).toBe(768);
    const ports = (await readFile(attempts, "utf8")).trim().split("\n");
    expect(ports).toHaveLength(2);
    expect(Number(ports[1])).toBeGreaterThan(0);
    expect(url).toBe(`http://127.0.0.1:${ports[1]}/api/embed`);
    let alive = true;
    for (let i = 0; i < 30 && alive; i++) {
      alive = await fetch(url, { signal: AbortSignal.timeout(200) }).then(() => true, () => false);
      if (alive) await Bun.sleep(25);
    }
    expect(alive).toBe(false);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}, 12000);
