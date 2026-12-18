// Exercise the installed command from outside the checkout, using only cached weights.
import { strict as assert } from "node:assert";
import { mkdir, mkdtemp, realpath, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";

const dir = await mkdtemp(join(tmpdir(), "qm install "));
const qm = process.argv[2];
async function run(...args: string[]) {
  const p = Bun.spawn([qm, ...args], {
    cwd: dir, stdout: "pipe", stderr: "inherit",
    env: { ...process.env,
      ...(["memory","sessions","profile","roots","context","forget-origin","intent"].includes(args[0]) || args.includes("--no-embed")
        ? { QUIXIMIND_EMBEDDING_URL: "off" } : {}),
      QUIXIMIND_DATA_DIR: join(dir, "db"), QUIXIMIND_ENGINE: "pglite",
      HTTPS_PROXY: "http://127.0.0.1:1", NO_PROXY: "127.0.0.1" },
  });
  const out = await new Response(p.stdout).text();
  assert.equal(await p.exited, 0);
  return JSON.parse(out);
}
try {
  const sibling = join(dirname(await realpath(qm)), "quiximind");
  assert.ok(await Bun.file(join(sibling, process.platform === "win32" ? "qm-ui.exe" : "qm-ui")).exists());
  await mkdir(join(dir, "inputs"));
  const ppm = Buffer.concat([Buffer.from("P6\n32 32\n255\n"), Buffer.alloc(32 * 32 * 3, 128)]);
  await Bun.write(join(dir, "inputs/sample.ppm"), ppm);
  await Bun.write(join(dir, "inputs/sample.txt"), "A grey square.");
  const ingest = await run("ingest", "inputs");
  assert.equal(ingest.images_embedded, 1);
  const text = await run("search", "grey square", "--modality", "image");
  assert.equal(text.mode, "hybrid");
  assert.equal(text.results[0].uri, "sample.ppm");
  const image = await run("search", "--image", "inputs/sample.ppm", "--modality", "text");
  assert.equal(image.results[0].uri, "sample.txt");
  assert.ok(image.results[0].cosine > 0);
  await Bun.write(join(dir,"inputs/notes.md"),"# Nightingale\nBirdsong in June");
  await run("ingest","inputs","--project","garden","--no-embed");
  const context=()=>run("context","Nightingale","--project","garden");
  assert.equal((await context()).count,0);
  await run("roots","trust","inputs");
  assert.equal((await context()).count,1);
  await run("roots","untrust","inputs");
  assert.equal((await context()).count,0);
  const preview=await run("forget-origin","--source","notes.md","--dry-run");
  assert.ok(preview.count>=2);
  const erased=await run("forget-origin","--source","notes.md","--confirm",preview.fingerprint);
  assert.equal(erased.removed,preview.count);
  const rescan=await run("ingest","inputs","--project","garden","--no-embed");
  assert.equal(rescan.ingested,0);
  assert.deepEqual(await run("intent","list"),[]);
  const change=await run("memory","propose",JSON.stringify([{op:"add",type:"preference",content:"Use metric units"}]));
  assert.equal((await run("memory","status")).pending,1);
  assert.equal((await run("memory","approve",change.id)).status,"approved");
  assert.equal((await run("profile","show")).items.length,1);
  await Bun.write(join(dir,"turns.jsonl"),JSON.stringify({session_id:"archive",message_id:"m",speaker:"user",text:"green tea"}));
  const batch=await run("sessions","import","turns.jsonl","--dry-run");
  assert.equal((await run("sessions","browse")).count,0);
  await run("sessions","import","turns.jsonl","--confirm",batch.fingerprint);
  assert.equal((await run("sessions","search","green tea")).count,1);
} finally {
  await rm(dir, { recursive: true, force: true });
}
