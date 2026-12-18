import { createHash } from "node:crypto";
import { homedir } from "node:os";
import { join } from "node:path";
import { mkdir } from "node:fs/promises";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import type { Mode } from "./deep.js";

export type Options = {
  command?: string;
  dataDir?: string;
  httpUrl?: string;
  tokenEnv?: string;
  rewrite?:boolean;
  autoRecall?: boolean;
  deepRecall?: Mode;
  learning?: boolean;
  reviewInterval?: number;
  reviewLimit?: number;
  reviewModel?: string;
  policy?: "manual"|"always"|"trusted";
  captureTranscript?: boolean;
  projectId?: string;
};
export const key = (value: string) => createHash("sha256").update(value).digest("hex");
export type Request = Record<string, unknown>;
export type Call = (name: string, args: Request, signal?: AbortSignal) => Promise<any>;

export function createBridge(options: Options) {
  const children = new Map<string, Promise<Client>>();
  async function start(agent: string) {
    const dir = join(options.dataDir ?? join(homedir(), ".quiximind", "openclaw"), agent);
    await mkdir(dir, { recursive: true, mode: 0o700 });
    const client = new Client({ name: "quiximind-openclaw", version: "0.1.0" });
    const env: Record<string, string> = {
      QUIXIMIND_HOST: "1",
      QUIXIMIND_ENGINE: "pglite",
      QUIXIMIND_DATA_DIR: join(dir, "brain.pglite"),
      QUIXIMIND_OWNER_ID: agent,
    };
    for (const name of [
      "QUIXIMIND_EMBEDDING_URL",
      "QUIXIMIND_EMBEDDING_MODEL",
      "QUIXIMIND_EMBEDDING_SERVER",
      "PATH",
      "HOME",
    ]) {
      if (process.env[name]) env[name] = process.env[name]!;
    }
    const transport = new StdioClientTransport({
      command: options.command ?? "qm",
      args: ["mcp"],
      env,
      stderr: "inherit",
    });
    client.onclose = () => children.delete(agent);
    try {
      await client.connect(transport);
    } catch (err) {
      await transport.close();
      throw err;
    }
    return client;
  }
  function forAgent(id: string): Call {
    if (!id.trim()) throw new Error("Missing agent ID");
    const agent = key(id);
    return async (name, args, signal) => {
      signal?.throwIfAborted();
      const scoped = { ...args, namespace: "oc-" + agent };
      if (options.httpUrl) {
        const url = new URL("/" + name, options.httpUrl);
        if (
          url.protocol !== "https:" &&
          !(url.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname))
        )
          throw new Error("Nonlocal HTTP requires TLS");
        const token = process.env[options.tokenEnv ?? "QUIXIMIND_TOKEN"];
        if (!token) throw new Error("Missing QuixiMind bearer token");
        const result = await fetch(url, {
          method: "POST",
          redirect: "error",
          signal: signal ?? AbortSignal.timeout(15000),
          body: JSON.stringify(scoped),
          headers: { authorization: "Bearer " + token, "content-type": "application/json" },
        });
        if (!result.ok) throw new Error(`QuixiMind HTTP ${result.status}`);
        return result.json();
      }
      if (!children.has(agent))
        children.set(
          agent,
          start(agent).catch((err) => {
            children.delete(agent);
            throw err;
          }),
        );
      const client = await children.get(agent)!;
      signal?.throwIfAborted();
      const result = await client.callTool({ name, arguments: scoped }, undefined, {
        signal,
        timeout: 30000,
      });
      const first = (result.content as { text?: string }[])?.[0];
      if (result.isError || !first?.text) throw new Error("QuixiMind operation failed");
      return JSON.parse(first.text);
    };
  }
  return {
    forAgent,
    async close() {
      await Promise.allSettled([...children.values()].map(async (child) => (await child).close()));
      children.clear();
    },
  };
}
