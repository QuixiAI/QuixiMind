/**
 * Optional cross-encoder reranker adapter (Voyage, Cohere, Jina, or local TEI).
 * Fails open to SQL RRF order when unconfigured or unreachable.
 *
 * Configure via:
 *   QUIXIMIND_RERANK_API_KEY=... (or VOYAGE_API_KEY)
 *   QUIXIMIND_RERANK_URL=https://api.voyageai.com/v1/rerank
 *   QUIXIMIND_RERANK_MODEL=rerank-2-lite
 */

export interface RerankConfig {
  url: string | null;
  apiKey: string | null;
  model: string;
  timeoutMs: number;
}

export function loadRerankConfig(): RerankConfig {
  const apiKey =
    process.env.QUIXIMIND_RERANK_API_KEY?.trim() ||
    process.env.VOYAGE_API_KEY?.trim() ||
    null;
  const rawUrl = process.env.QUIXIMIND_RERANK_URL?.trim();
  const disabled = rawUrl?.toLowerCase() === "off" || rawUrl?.toLowerCase() === "none";

  // Enable automatically if a URL is set or an API key is provided
  const url = disabled
    ? null
    : rawUrl || (apiKey ? "https://api.voyageai.com/v1/rerank" : null);

  return {
    url,
    apiKey,
    model: process.env.QUIXIMIND_RERANK_MODEL ?? "rerank-2-lite",
    timeoutMs: Number(process.env.QUIXIMIND_RERANK_TIMEOUT_MS ?? "8000"),
  };
}

export async function tryRerank<T extends Record<string, unknown>>(
  query: string,
  items: T[],
  getText: (item: T) => string,
  topK: number,
  cfg: RerankConfig = loadRerankConfig()
): Promise<{ items: T[]; reranked: boolean; model?: string }> {
  // A text-only reranker cannot see pixels, graph edges or symbol resolution.
  const first = String(items[0]?.evidence_kind);
  if (!cfg.url || items.length <= 1 || first === "graph_relation" || first.startsWith("code_") ||
      items.some(item => item.modality === "image")) {
    return { items: items.slice(0, topK), reranked: false };
  }

  try {
    const documents = items.map(getText);
    const headers: Record<string, string> = { "content-type": "application/json" };
    if (cfg.apiKey) headers["authorization"] = `Bearer ${cfg.apiKey}`;

    const res = await fetch(cfg.url, {
      method: "POST",
      headers,
      body: JSON.stringify({
        model: cfg.model,
        query,
        documents,
        top_k: Math.min(topK, items.length),
      }),
      signal: AbortSignal.timeout(cfg.timeoutMs),
    });

    if (!res.ok) {
      return { items: items.slice(0, topK), reranked: false };
    }

    const payload = (await res.json()) as {
      data?: Array<{ index: number; relevance_score: number }>;
      results?: Array<{ index: number; relevance_score: number }>;
    };
    const ranked = payload.data ?? payload.results;
    if (!Array.isArray(ranked) || ranked.length === 0) {
      return { items: items.slice(0, topK), reranked: false };
    }

    const reordered: T[] = [];
    for (const hit of ranked.slice(0, topK)) {
      const orig = items[hit.index];
      if (orig) {
        reordered.push({
          ...orig,
          rerank_score: Number(hit.relevance_score.toFixed(4)),
        });
      }
    }

    return { items: reordered, reranked: true, model: cfg.model };
  } catch {
    return { items: items.slice(0, topK), reranked: false };
  }
}

/** Use the same ranking metadata on the HTTP and MCP transports. */
export async function rankResponse(
  result: Record<string, unknown>,
  query: string,
  limit: number,
  cfg: RerankConfig
) {
  const rows = (result.results ?? []) as Array<Record<string, unknown>>;
  const local = result.local_rerank === true && rows.length > 0;
  const ranked = await tryRerank(query, rows, row => String(row.snippet ?? row.content ?? ""), limit, cfg);
  return {
    ...result,
    count: ranked.items.length,
    results: ranked.items,
    reranked: ranked.reranked || local,
    rerank_model: ranked.model ?? (local ? "local-sql" : undefined),
  };
}
