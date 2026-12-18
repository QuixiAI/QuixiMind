/**
 * Thin HTTP client for QuixiAI/embeddinggemma.c (and OpenAI-compatible /embeddings endpoints).
 * https://github.com/QuixiAI/embeddinggemma.c
 *
 * Defaults to a process-owned embeddinggemma.c sidecar on an ephemeral loopback port.
 * Set QUIXIMIND_EMBEDDING_URL=off to force keyless lexical+graph mode.
 */

import { sidecarUrl } from "./sidecar.js";

export interface EmbedConfig {
  url: string | null;
  model: string;
  dimension: number;
  timeoutMs: number;
  maxBatchSize: number;
  apiKey?: string;
}

export function loadEmbedConfig(): EmbedConfig {
  const rawUrl = (process.env.QUIXIMIND_EMBEDDING_URL ?? "auto").trim();
  const disabled = !rawUrl || rawUrl.toLowerCase() === "off" || rawUrl.toLowerCase() === "none";

  return {
    url: disabled ? null : rawUrl,
    model: process.env.QUIXIMIND_EMBEDDING_MODEL ?? "embeddinggemma-2",
    dimension: Number(process.env.QUIXIMIND_EMBEDDING_DIM ?? "768"),
    timeoutMs: Number(process.env.QUIXIMIND_EMBEDDING_TIMEOUT_MS ?? "15000"),
    maxBatchSize: 32, // embeddinggemma.c accepts up to 32 texts per batch
    apiKey: process.env.QUIXIMIND_EMBEDDING_API_KEY,
  };
}

// Keep "auto" in the service config so a crashed child can be replaced.
// An explicit URL is always externally managed, including loopback URLs.
export async function resolveEndpoint(cfg: EmbedConfig): Promise<EmbedConfig> {
  if (cfg.url !== "auto") return cfg;
  return { ...cfg, url: await sidecarUrl(cfg.model), apiKey: undefined };
}

export async function loadServiceEmbeddings(): Promise<EmbedConfig> {
  const cfg = loadEmbedConfig();
  try {
    await resolveEndpoint(cfg);
    return cfg;
  } catch (err) {
    console.error("Embedding sidecar unavailable. Using lexical and graph search.", String(err));
    return { ...cfg, url: null };
  }
}

type EmbedTask = "search_query" | "code_query" | "search_document";

// The original Ollama-style alias keeps its legacy input format so existing
// vectors remain comparable. Explicit embeddinggemma.c profiles use its prompts.
export function isGemmaProfile(cfg: EmbedConfig): boolean {
  return cfg.model === "embeddinggemma-2" || cfg.model === "embeddinggemma-300m";
}

export function documentText(title: string | null | undefined, content: string, cfg: EmbedConfig): string {
  if (isGemmaProfile(cfg)) return `title: ${title || "none"} | text: ${content}`;
  return title ? `${title}: ${content}` : content;
}

function applyTaskPrefix(text: string, task: EmbedTask, cfg: EmbedConfig): string {
  if (isGemmaProfile(cfg)) {
    if (task === "search_document") {
      return /^title: .*? \| text: /s.test(text) ? text : documentText(undefined, text, cfg);
    }
    return (task === "code_query" ? "task: code retrieval | query: " : "task: search result | query: ") + text;
  }
  if (task === "code_query") task = "search_query";
  if (/^\s*(search_document|search_query|clustering|classification)\s*:/i.test(text)) {
    return text;
  }
  return `${task}: ${text}`;
}

export function toPgVectorLiteral(vec: number[]): string {
  return `[${vec.join(",")}]`;
}

function headersFor(cfg: EmbedConfig): Record<string, string> {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (cfg.apiKey) headers.authorization = `Bearer ${cfg.apiKey}`;
  return headers;
}

// embeddinggemma.c selects the model at startup, ignoring the request's model name.
async function checkProfile(cfg: EmbedConfig) {
  if (!cfg.url || !isGemmaProfile(cfg) || !/\/api\/embed\/?$/.test(cfg.url)) return;
  const res = await fetch(cfg.url.replace(/embed\/?$/, "tags"), {
    headers: headersFor(cfg), signal: AbortSignal.timeout(cfg.timeoutMs),
  });
  const tags = res.ok && await res.json() as { models?: { name: string }[] };
  if (!tags || !tags.models?.some(m => m.name === cfg.model)) {
    throw new Error(`Expected ${cfg.model} at /api/tags. Check the embeddinggemma.c startup profile.`);
  }
}

type Part = { type: "image"; data: string } | { type: "text"; text: string };

async function requestVectors(batch: (string | { content: Part[] })[], cfg: EmbedConfig): Promise<number[][]> {
  if (!cfg.url) throw new Error("Embedding endpoint disabled");
  const isApiEmbed = /\/api\/embed\/?$/.test(cfg.url);
  const native = isGemmaProfile(cfg);
  const body = {
    model: cfg.model,
    input: batch,
    dimensions: native ? cfg.dimension : undefined,
    dimension: isApiEmbed && !native ? cfg.dimension : undefined,
  };

  const res = await fetch(cfg.url, {
    method: "POST",
    headers: headersFor(cfg),
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(cfg.timeoutMs),
  });

  if (!res.ok) {
    const error = (await res.text()).slice(0, 200);
    throw new Error(`embedding service HTTP ${res.status}: ${error}`);
  }

  const data = (await res.json()) as Record<string, unknown>;
  const results: number[][] = [];
  if (Array.isArray(data.embeddings)) {
    results.push(...(data.embeddings as number[][]));
  } else if (Array.isArray(data.data)) {
    for (const entry of data.data as Array<{ embedding: number[] }>) {
      results.push(entry.embedding);
    }
  } else if (Array.isArray(data.embedding)) {
    results.push(data.embedding as number[]);
  } else {
    throw new Error("unexpected embedding response payload");
  }
  if (results.length !== batch.length || results.some(v =>
    !Array.isArray(v) || v.length !== cfg.dimension || !v.every(Number.isFinite) || v.every(x => x === 0)
  )) {
    throw new Error(`expected ${batch.length} finite nonzero embeddings of dimension ${cfg.dimension}`);
  }
  return results;
}

export async function embedImage(bytes: Buffer, cfg: EmbedConfig, query = ""): Promise<number[]> {
  if (!cfg.url || cfg.model !== "embeddinggemma-2" || cfg.dimension !== 768) {
    throw new Error("Image embedding requires an enabled embeddinggemma-2 endpoint at 768 dimensions");
  }
  cfg = await resolveEndpoint(cfg);
  await checkProfile(cfg);
  const content: Part[] = [];
  if (query.trim()) content.push({ type: "text", text: applyTaskPrefix(query, "search_query", cfg) });
  content.push({ type: "image", data: bytes.toString("base64") });
  const [vec] = await requestVectors([{ content }], cfg);
  return vec;
}

export async function embedTexts(
  texts: string[],
  task: EmbedTask,
  cfg: EmbedConfig = loadEmbedConfig()
): Promise<number[][] | null> {
  if (texts.length === 0) return null;
  cfg = await resolveEndpoint(cfg);
  if (!cfg.url) return null;

  const isApiEmbed = /\/api\/embed\/?$/.test(cfg.url);
  const native = isGemmaProfile(cfg);
  await checkProfile(cfg);
  async function request(inputs: string[]): Promise<number[][]> {
    const batch = isApiEmbed || native ? inputs.map(t => applyTaskPrefix(t, task, cfg)) : inputs;
    try {
      return await requestVectors(batch, cfg);
    } catch (err) {
      if (isApiEmbed && err instanceof Error && err.message.includes("HTTP 400:") &&
          err.message.includes("input token count must be")) {
        // Isolate an oversized input without losing the rest of its batch.
        if (inputs.length > 1) {
          const mid = Math.floor(inputs.length / 2);
          return [...await request(inputs.slice(0, mid)), ...await request(inputs.slice(mid))];
        }
        // Keep the original chunk and citations intact. Pool equal-length
        // segments into one unit vector, preserving Unicode code points.
        const chars = Array.from(inputs[0]);
        if (chars.length > 1) {
          const mid = Math.floor(chars.length / 2);
          const [left] = await request([chars.slice(0, mid).join("")]);
          const [right] = await request([chars.slice(mid).join("")]);
          const sum = left.map((x, i) => x + right[i]);
          const norm = Math.hypot(...sum);
          if (norm > 0) return [sum.map(x => x / norm)];
        }
      }
      throw err;
    }
  }

  const results: number[][] = [];
  for (let i = 0; i < texts.length; i += cfg.maxBatchSize) {
    results.push(...await request(texts.slice(i, i + cfg.maxBatchSize)));
  }
  return results;
}

/**
 * Best-effort single-text embedding for MCP hot paths: returns NULL when
 * embeddinggemma.c is disabled or unreachable so QuixiMind gracefully falls
 * back to keyless lexical + alias + graph recall.
 */
export async function tryEmbedOne(
  text: string,
  task: EmbedTask,
  cfg: EmbedConfig = loadEmbedConfig()
): Promise<string | null> {
  try {
    const vecs = await embedTexts([text], task, cfg);
    if (!vecs || vecs.length === 0 || vecs[0].length === 0) return null;
    return toPgVectorLiteral(vecs[0]);
  } catch {
    return null;
  }
}
