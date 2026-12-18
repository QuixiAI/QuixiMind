/**
 * Thin HTTP client for QuixiAI/embeddinggemma.c (and OpenAI-compatible /embeddings endpoints).
 * https://github.com/QuixiAI/embeddinggemma.c
 *
 * Defaults to local embeddinggemma.c on http://127.0.0.1:42666/api/embed (768-dim).
 * Set QUIXIMIND_EMBEDDING_URL=off to force keyless lexical+graph mode.
 */

export interface EmbedConfig {
  url: string | null;
  model: string;
  dimension: number;
  timeoutMs: number;
  maxBatchSize: number;
  apiKey?: string;
}

export function loadEmbedConfig(): EmbedConfig {
  const rawUrl = (
    process.env.QUIXIMIND_EMBEDDING_URL ?? "http://127.0.0.1:42666/api/embed"
  ).trim();
  const disabled = !rawUrl || rawUrl.toLowerCase() === "off" || rawUrl.toLowerCase() === "none";

  return {
    url: disabled ? null : rawUrl,
    model: process.env.QUIXIMIND_EMBEDDING_MODEL ?? "embeddinggemma:300m-qat-q4_0",
    dimension: Number(process.env.QUIXIMIND_EMBEDDING_DIM ?? "768"),
    timeoutMs: Number(process.env.QUIXIMIND_EMBEDDING_TIMEOUT_MS ?? "15000"),
    maxBatchSize: 32, // embeddinggemma.c accepts up to 32 texts per batch
    apiKey: process.env.QUIXIMIND_EMBEDDING_API_KEY,
  };
}

function applyTaskPrefix(text: string, task: "search_query" | "search_document"): string {
  if (/^\s*(search_document|search_query|clustering|classification)\s*:/i.test(text)) {
    return text;
  }
  return `${task}: ${text}`;
}

export function toPgVectorLiteral(vec: number[]): string {
  return `[${vec.join(",")}]`;
}

export async function embedTexts(
  texts: string[],
  task: "search_query" | "search_document",
  cfg: EmbedConfig = loadEmbedConfig()
): Promise<number[][] | null> {
  if (!cfg.url || texts.length === 0) return null;

  const isApiEmbed = /\/api\/embed\/?$/.test(cfg.url);
  const prefixed = isApiEmbed ? texts.map((t) => applyTaskPrefix(t, task)) : texts;

  const results: number[][] = [];
  for (let i = 0; i < prefixed.length; i += cfg.maxBatchSize) {
    const batch = prefixed.slice(i, i + cfg.maxBatchSize);
    const body = isApiEmbed
      ? { model: cfg.model, input: batch, dimension: cfg.dimension }
      : { model: cfg.model, input: batch };

    const headers: Record<string, string> = { "content-type": "application/json" };
    if (cfg.apiKey) headers["authorization"] = `Bearer ${cfg.apiKey}`;

    const res = await fetch(cfg.url, {
      method: "POST",
      headers,
      body: JSON.stringify(body),
      signal: AbortSignal.timeout(cfg.timeoutMs),
    });

    if (!res.ok) {
      throw new Error(`embedding service HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
    }

    const data = (await res.json()) as Record<string, unknown>;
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
  task: "search_query" | "search_document",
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
