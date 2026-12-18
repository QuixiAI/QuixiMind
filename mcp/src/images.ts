import { createHash } from "node:crypto";
import type { QueryRunner } from "./db.js";
import { embedImage, toPgVectorLiteral, type EmbedConfig } from "./embed.js";

// Leave room for base64 expansion and JSON in embeddinggemma.c's 16 MiB request.
export const maxImageBytes = 11 * 1024 * 1024;
export class InvalidImage extends Error {}

function imageMime(bytes: Buffer): string {
  if (bytes.length > maxImageBytes) throw new InvalidImage("Image exceeds 11 MiB");
  if (bytes.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex"))) return "image/png";
  if (bytes[0] === 255 && bytes[1] === 216 && bytes[2] === 255) return "image/jpeg";
  if (bytes.toString("latin1", 0, 2) === "BM") return "image/bmp";
  if (/^P[56]\s/.test(bytes.toString("latin1", 0, 3))) return "image/x-portable-anymap";
  throw new InvalidImage("Expected a PNG, JPEG, BMP or binary PGM/PPM image");
}

export function decodeImage(data: unknown): Buffer {
  if (typeof data !== "string" || !data || data.length > 4 * Math.ceil(maxImageBytes / 3)) {
    throw new InvalidImage("Supply image_base64 (up to 11 MiB decoded)");
  }
  const bytes = Buffer.from(data, "base64");
  if (bytes.toString("base64") !== data) throw new InvalidImage("Expected raw, padded base64");
  return bytes;
}

async function visualVector(bytes: Buffer, cfg: EmbedConfig, query?: string) {
  try {
    return toPgVectorLiteral(await embedImage(bytes, cfg, query));
  } catch (err) {
    if (err instanceof Error && err.message.startsWith("embedding service HTTP 400:")) {
      throw new InvalidImage("Model rejected image or query. Check image encoding, size and vision projector.");
    }
    throw err;
  }
}

export function imageQuery(data: unknown, cfg: EmbedConfig, query: string) {
  const bytes = Buffer.isBuffer(data) ? data : decodeImage(data);
  imageMime(bytes);
  return visualVector(bytes, cfg, query);
}

export async function prepareImage(uri: string, bytes: Buffer, cfg: EmbedConfig | null, caption?: string, mime?: string) {
  const mediaType = cfg || !mime ? imageMime(bytes) : mime;
  const sha256 = createHash("sha256").update(bytes).digest("hex");
  const content = caption?.trim() || `Image asset: ${uri} (${mediaType}, ${bytes.length} bytes)`;
  const chunk = {
    content, line_start: 1, line_end: 1, modality: "image",
    embedding: cfg ? await visualVector(bytes, cfg) : undefined,
    embedding_model: cfg?.model,
  };
  return { uri, mediaType, chunk, metadata: { byte_size: bytes.length, sha256 } };
}

export function imageContent(image: Awaited<ReturnType<typeof prepareImage>>) {
  return `sha256:${image.metadata.sha256}\n${image.chunk.content}`;
}

export async function storeImage(
  tx: QueryRunner, image: Awaited<ReturnType<typeof prepareImage>>, namespace: string, force = false,
  sourceMetadata: Record<string, string> = {}
) {
  const { uri, chunk, mediaType, metadata } = image;
  const [row] = await tx.query<{
    result: { source_id: string; unchanged: boolean; chunks_created: number; embeddings_backfilled?: number }
  }>(
    `SELECT mind.ingest_source_chunks(
       p_uri := $1, p_content := $2, p_chunks := $3::text::jsonb,
       p_title := $1, p_trust := (CASE WHEN $8::text::jsonb ? 'ingest_root' THEN 'verified_doc' ELSE 'external_raw' END)::mind.trust_tier,
       p_namespace := $4, p_force := $5, p_source_kind := 'image',
       p_mime_type := $6, p_media_metadata := $7::text::jsonb, p_metadata := $8::text::jsonb
     ) AS result`,
    [uri, imageContent(image), JSON.stringify([chunk]),
      namespace, force, mediaType, JSON.stringify(metadata), JSON.stringify(sourceMetadata)]
  );
  return row.result;
}
