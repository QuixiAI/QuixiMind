import { createHash } from "node:crypto";
import { tryEmbedOne, type EmbedConfig } from "./embed";

type Entry = { hash: string; expires: number; vector: Promise<string | null> };
const prepared = new Map<string, Entry>();
const digest = (s: string) => createHash("sha256").update(s).digest("hex");

// Cache query vectors only. ACLs, reminders, citations and relevance are always
// checked by mind.context against the current transaction.
export async function prepareQuery(scope: unknown[], query: string, cfg: EmbedConfig, speculative = false) {
  const key = digest(JSON.stringify([...scope, cfg.model, cfg.url]));
  const hash = digest(query);
  const now = Date.now();
  const previous = prepared.get(key);
  if (previous && previous.expires > now && previous.hash === hash) {
    if (!speculative) prepared.delete(key);
    return { vector: await previous.vector, hit: true };
  }
  const vector = tryEmbedOne(query, "search_query", cfg);
  if (speculative) {
    if (prepared.size >= 128) prepared.delete(prepared.keys().next().value!);
    prepared.set(key, { hash, expires: now + 30000, vector });
  }
  return { vector: await vector, hit: false };
}
