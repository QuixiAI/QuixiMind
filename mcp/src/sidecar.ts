import { spawn, type ChildProcess } from "node:child_process";
import { embeddingCommand } from "./assets.js";
import type { Socket } from "node:net";

const host = "127.0.0.1";

let child: ChildProcess | undefined;
let active: { model: string; ready: Promise<string> } | undefined;
let installed = false;

function installShutdownHooks() {
  if (installed) return;
  installed = true;
  // Only signal a process spawned by this instance. Never look up PIDs by port.
  process.once("exit", () => child?.kill("SIGTERM"));
  process.once("SIGINT", () => process.exit(130));
  process.once("SIGTERM", () => process.exit(143));
  process.once("SIGHUP", () => process.exit(129));
}

async function start(model: string): Promise<string> {
  const { binary, args } = await embeddingCommand(model);
  installShutdownHooks();
  for (let attempt = 0; attempt < 3; attempt++) {
    // The native server rejects --port 0. Ask the kernel for a port, then
    // require the child's own post-bind announcement before sending any data.
    const probe = Bun.listen({ hostname: host, port: 0, socket: { data() {} } });
    const port = probe.port;
    probe.stop(true);
    const origin = `http://${host}:${port}`;
    const proc = spawn(binary, [...args, "--bind", host, "--port", String(port)], { stdio: ["ignore", "ignore", "pipe"] });
    child = proc;
    let log = "";
    let running = false;
    try {
      await new Promise<void>((accept, reject) => {
        const timeout = setTimeout(() => reject(new Error("Embedding sidecar startup timed out")), 30000);
        const finish = (error?: Error) => {
          clearTimeout(timeout);
          if (error) reject(error);
          else accept();
        };
        proc.once("error", finish);
        proc.once("close", code => {
          if (child === proc) {
            child = undefined;
            if (running) active = undefined;
          }
          finish(new Error(`Embedding sidecar exited (${code}): ${log.trim()}`));
        });
        proc.stderr.setEncoding("utf8");
        proc.stderr.on("data", (chunk: string) => {
          if (running) return;
          log = (log + chunk).slice(-4096);
          if (log.includes(`serving ${model} on ${origin} `)) finish();
        });
      });
      const response = await fetch(origin + "/api/tags", { signal: AbortSignal.timeout(3000) });
      const tags = await response.json() as { models?: { name: string }[] };
      if (!response.ok || !tags.models?.some(m => m.name === model) || child !== proc) {
        throw new Error(`Embedding sidecar did not load ${model}`);
      }
      // A one-shot command must be able to exit while the server is listening.
      running = true;
      proc.unref();
      (proc.stderr as Socket).unref();
      console.error(`QuixiMind embedding sidecar serving ${model} on ${origin} (pid ${proc.pid})`);
      return origin + "/api/embed";
    } catch (error) {
      if (child === proc) {
        proc.kill("SIGKILL");
        child = undefined;
      }
      if (attempt === 2 || !/bind .* failed|address already in use/i.test(log)) throw error;
    }
  }
  throw new Error("Could not bind embedding sidecar");
}

// Concurrent calls share startup. A later request can replace a crashed child.
export function sidecarUrl(model: string): Promise<string> {
  if (active) {
    if (active.model !== model) throw new Error(`Sidecar already running ${active.model}`);
    return active.ready;
  }
  const ready = start(model).catch(err => {
    if (active?.ready === ready) active = undefined;
    throw err;
  });
  active = { model, ready };
  return ready;
}
