import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { mkdir, mkdtemp, rename, rm, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";

// Release builds ship the native engine next to the compiled runtime.
declare const QM_PACKAGED: boolean;
export const runtimeDir = typeof QM_PACKAGED !== "undefined" && QM_PACKAGED ? dirname(process.execPath) : undefined;
const cache = join(homedir(), ".quiximind");
const engineRev = "cf466b0a1f5fdd6e6a63fc430c3ab6831cd1cf3e";
const modelRev = "bfcd298762cc34d0357ece5ebdd31791a3a374d8";
const base = `https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/${modelRev}`;
const text = {
  name: "embeddinggemma-2-Q8_0.gguf", base, size: 309855456,
  sha: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135",
};
const projector = {
  name: "mmproj-embeddinggemma-2-Q8_0.gguf", base, size: 554821024,
  sha: "c4a8a52691ecef40618438928bdf9e68379b854e24166f292592353db0aab64f",
};
const small = {
  name: "embeddinggemma-300M-qat-Q4_0.gguf", size: 277852192,
  base: "https://huggingface.co/ggml-org/embeddinggemma-300M-qat-q4_0-GGUF/resolve/8dd0ca2a66a8f14470acb0e2a71f801afbc5fb73",
  sha: "50d28e22432a148f6f8a86eab3700f92add5d1f54baf7790675a2a4dadbccf26",
};

export async function downloadVerified(url: string, target: string, sha: string) {
  const tmp = target + "." + crypto.randomUUID() + ".part";
  try {
    // Stream large GGUF files to disk. Avoid loading the whole projector into RAM.
    const curl = process.platform === "win32" ? "curl.exe" : "curl";
    const request = Bun.spawn([curl, "-q", "-fsSL", "--proto", "=https", "--retry", "3",
      "--connect-timeout", "20", "--max-time", "1800", "--speed-time", "60", "--speed-limit", "1024",
      "--output", tmp, url], { stdout: "ignore", stderr: "inherit" });
    if (await request.exited) throw new Error(`Download failed: ${url}`);
    const hash = createHash("sha256");
    for await (const chunk of Bun.file(tmp).stream()) hash.update(chunk);
    if (hash.digest("hex") !== sha) throw new Error(`SHA-256 verification failed for ${target}`);
    await rename(tmp, target);
  } finally {
    await rm(tmp, { force: true });
  }
}

// Source installs without a local checkout build the same pinned engine as releases.
export async function buildEngine(dest: string) {
  await mkdir(dest, { recursive: true });
  const dir = await mkdtemp(join(dest, ".build-"));
  try {
    console.error("QuixiMind: fetching and building embeddinggemma.c");
    const archive = join(dir, "source.tar.gz");
    await downloadVerified(`https://codeload.github.com/QuixiAI/embeddinggemma.c/tar.gz/${engineRev}`, archive,
      "62ae4936ae212648777d568c90596c12e680450c9b34824433da51fe9e475a9d");
    const env = { ...process.env };
    if (process.platform === "darwin" && env.SDKROOT && !existsSync(env.SDKROOT)) delete env.SDKROOT;
    const run = (args: string[], quiet = false) => Bun.spawn(args, {
      cwd: dir, env, stdout: "ignore", stderr: quiet ? "ignore" : "inherit",
    }).exited;
    if (await run(["tar", "-xzf", "source.tar.gz", "--strip-components=1"])) throw new Error("Could not unpack embeddinggemma.c");
    const metal = process.platform === "darwin" && process.arch === "arm64" &&
      Bun.which("xcrun") && await run(["xcrun", "-sdk", "macosx", "metal", "--version"], true) === 0 &&
      await run(["make", "-j4", "metal"]) === 0;
    console.error(`QuixiMind: using the ${metal ? "Metal" : "CPU"} embedding engine`);
    if (!metal && await run(["make", "-j4"])) throw new Error("Could not build embeddinggemma.c. Install make and a C compiler.");
    const exe = process.platform === "win32" ? "embeddinggemma.exe" : "embeddinggemma";
    await rename(join(dir, "LICENSE"), join(dest, "embeddinggemma-LICENSE"));
    await rename(join(dir, "build", metal ? "embeddinggemma-metal" : exe), join(dest, exe));
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}

export async function embeddingCommand(model: string) {
  if (model !== "embeddinggemma-2" && model !== "embeddinggemma-300m") {
    throw new Error(`Set QUIXIMIND_EMBEDDING_URL for external model ${model}`);
  }
  const home = process.env.QUIXIMIND_EMBEDDING_HOME;
  const root = resolve(home || join(homedir(), "embeddinggemma.c"));
  const exe = process.platform === "win32" ? "embeddinggemma.exe" : "embeddinggemma";
  const metal = join(root, "build", "embeddinggemma-metal");
  const local = process.platform === "darwin" && existsSync(metal) ? metal : join(root, "build", exe);
  const checkout = !!home || (!runtimeDir && existsSync(local));
  const engineDir = runtimeDir ?? join(cache, "engine", engineRev);
  const binary = resolve(process.env.QUIXIMIND_EMBEDDING_BIN || (checkout ? local : join(engineDir, exe)));
  if (!existsSync(binary)) {
    if (runtimeDir || checkout || process.env.QUIXIMIND_EMBEDDING_BIN) throw new Error(`Missing ${binary}`);
    await buildEngine(engineDir);
  }
  const dir = checkout ? join(root, "model") : join(cache, "models", model === "embeddinggemma-2" ? modelRev : "300m");
  await mkdir(dir, { recursive: true });
  const args = ["--profile", model];
  for (const file of model === "embeddinggemma-2" ? [text, projector] : [small]) {
    const path = join(dir, file.name);
    const existing = await stat(path).catch(err => {
      if (err.code !== "ENOENT") throw err;
      return undefined;
    });
    if (!existing || (!checkout && existing.size !== file.size)) {
      console.error(`QuixiMind: downloading ${file.name} (${Math.ceil(file.size / 1048576)} MiB)`);
      await downloadVerified(`${file.base}/${file.name}`, path, file.sha);
    }
    args.push(file === projector ? "--mmproj" : "--model", path);
  }
  return { binary, args };
}
