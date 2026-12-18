import { prepareImage, storeImage, maxImageBytes } from "./images.js";
import { readdir, readFile, stat } from "node:fs/promises";
import { extname, join, posix, relative, resolve } from "node:path";
import { openMindDb } from "./db.js";
import { documentText, embedTexts, loadEmbedConfig, toPgVectorLiteral } from "./embed.js";

/**
 * Zero-LLM Markdown, Code, and Image folder ingestor for QuixiMind.
 * Works zero-Docker on embedded PGLite by default, or on PostgreSQL when DATABASE_URL is set.
 *
 * Usage:
 *   bun run ingest <path> [--tenant default] [--namespace default] [--embed|--no-embed] [--force]
 */

const CODE_LANG_BY_EXT: Record<string, string> = {
  ".ts": "typescript",
  ".tsx": "typescript",
  ".js": "javascript",
  ".jsx": "javascript",
  ".py": "python",
  ".rs": "rust",
  ".go": "go",
  ".sql": "sql",
};

const IMAGE_MIME_BY_EXT: Record<string, string> = {
  ".bmp": "image/bmp",
  ".pnm": "image/x-portable-anymap",
  ".pgm": "image/x-portable-anymap",
  ".ppm": "image/x-portable-anymap",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".webp": "image/webp",
  ".gif": "image/gif",
  ".svg": "image/svg+xml",
};

const TEXT_EXTS = new Set([".md", ".markdown", ".txt", ".json", ".toml", ".yml", ".yaml"]);

const SKIP_DIRS = new Set([
  ".git",
  "node_modules",
  "target",
  ".venv",
  "dist",
  "build",
  ".next",
  "__pycache__",
]);

const MAX_CHUNK_CHARS = 1500;

interface ParsedChunk {
  content: string;
  line_start: number;
  line_end: number;
  language?: string;
  symbol_name?: string;
  symbol_kind?: string;
  modality?: "text" | "image";
  metadata: Record<string, string>;
  embedding?: string;
  embedding_model?: string;
}

interface Frontmatter {
  title?: string;
  aliases: string[];
  tags: string[];
  bodyStartLine: number;
}

export function parseFrontmatter(lines: string[]): Frontmatter {
  const fm: Frontmatter = { aliases: [], tags: [], bodyStartLine: 0 };
  if (lines[0]?.trim() !== "---") return fm;

  let endIdx = -1;
  for (let i = 1; i < Math.min(lines.length, 100); i++) {
    if (lines[i].trim() === "---") {
      endIdx = i;
      break;
    }
  }
  if (endIdx === -1) return fm;

  let activeListKey: "aliases" | "tags" | null = null;
  for (let i = 1; i < endIdx; i++) {
    const line = lines[i];
    const listItem = line.match(/^\s*-\s+(.+)$/);
    if (listItem && activeListKey) {
      const val = listItem[1].trim().replace(/^["']|["']$/g, "");
      if (val) fm[activeListKey].push(val);
      continue;
    }

    const kv = line.match(/^([a-zA-Z0-9_-]+)\s*:\s*(.*)$/);
    if (!kv) {
      activeListKey = null;
      continue;
    }

    const key = kv[1].toLowerCase();
    const rawVal = kv[2].trim();
    if (key === "title" && rawVal) {
      fm.title = rawVal.replace(/^["']|["']$/g, "");
      activeListKey = null;
    } else if (key === "aliases" || key === "tags") {
      if (rawVal.startsWith("[") && rawVal.endsWith("]")) {
        const items = rawVal
          .slice(1, -1)
          .split(",")
          .map((s) => s.trim().replace(/^["']|["']$/g, ""))
          .filter(Boolean);
        fm[key].push(...items);
        activeListKey = null;
      } else if (!rawVal) {
        activeListKey = key;
      } else {
        fm[key].push(rawVal.replace(/^["']|["']$/g, ""));
        activeListKey = null;
      }
    } else {
      activeListKey = null;
    }
  }

  fm.bodyStartLine = endIdx + 1;
  return fm;
}

function detectCodeSymbol(line: string, lang: string): { name: string; kind: string } | null {
  if (lang === "typescript" || lang === "javascript") {
    const m = line.match(
      /^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?(function|class|interface|type|enum)\s+([A-Za-z_][A-Za-z0-9_]*)/
    );
    if (m) return { kind: m[1], name: m[2] };
    const arrow = line.match(/^(?:export\s+)?(?:const|let|var)\s+([A-Za-z_]\w*)\s*=\s*(?:async\s+)?(?:function\b|(?:\([^)]*\)|\w+)\s*=>)/);
    if (arrow) return { kind: "function", name: arrow[1] };
    const method = line.match(/^\s+(?:(?:public|private|protected|static|async|override)\s+)*([A-Za-z_]\w*)\s*\([^)]*\)\s*(?::\s*[^{};]+)?\s*\{/);
    if (method && !/^(if|while|for|switch|catch|with|function)$/.test(method[1])) {
      return { kind: "method", name: method[1] };
    }
  } else if (lang === "python") {
    const m = line.match(/^\s*(?:async\s+)?(def|class)\s+([A-Za-z_][A-Za-z0-9_]*)/);
    if (m) return { kind: m[1] === "def" ? "function" : "class", name: m[2] };
  } else if (lang === "rust") {
    const m = line.match(
      /^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(fn|struct|enum|trait)\s+([A-Za-z_][A-Za-z0-9_]*)/
    );
    if (m) return { kind: m[1] === "fn" ? "function" : m[1], name: m[2] };
  } else if (lang === "go") {
    const m = line.match(/^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)/);
    if (m) return { kind: "function", name: m[1] };
    const t = line.match(/^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+(struct|interface)/);
    if (t) return { kind: t[2], name: t[1] };
  } else if (lang === "sql") {
    const m = line.match(
      /^\s*CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+([A-Za-z0-9_.]+)/i
    );
    if (m) return { kind: "sql_function", name: m[1] };
  }
  return null;
}

function chunkCode(raw: string, lang: string): ParsedChunk[] {
  const lines = raw.split(/\r?\n/);
  const chunks: ParsedChunk[] = [];
  let buf: string[] = [];
  let bufStartLine = 1;
  let bufChars = 0;
  let activeSymbol: { name: string; kind: string } | null = null;

  const flush = (endLine: number) => {
    const text = buf.join("\n").trim();
    if (!text) return;
    chunks.push({
      content: text,
      line_start: bufStartLine,
      line_end: endLine,
      language: lang,
      symbol_name: activeSymbol?.name,
      symbol_kind: activeSymbol?.kind,
      modality: "text",
      metadata: {},
    });
    buf = [];
    bufChars = 0;
  };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const lineNo = i + 1;
    const sym = detectCodeSymbol(line, lang);

    if (sym && buf.length > 0) {
      flush(lineNo - 1);
      bufStartLine = lineNo;
    }
    if (sym) activeSymbol = sym;
    if (buf.length === 0) bufStartLine = lineNo;

    buf.push(line);
    bufChars += line.length + 1;
    if (bufChars >= MAX_CHUNK_CHARS && line.trim() === "") {
      flush(lineNo);
    }
  }
  if (buf.length > 0) flush(lines.length);
  return chunks;
}

export function chunkMarkdown(raw: string, startLineIdx: number): ParsedChunk[] {
  const lines = raw.split(/\r?\n/);
  const chunks: ParsedChunk[] = [];
  let currentHeading = "";
  let buf: string[] = [];
  let bufStartLine = startLineIdx + 1;
  let bufChars = 0;

  const flush = (endLine1Based: number) => {
    const text = buf.join("\n").trim();
    if (!text) return;
    chunks.push({
      content: text,
      line_start: bufStartLine,
      line_end: endLine1Based,
      modality: "text",
      metadata: currentHeading ? { heading: currentHeading } : {},
    });
    buf = [];
    bufChars = 0;
  };

  for (let i = startLineIdx; i < lines.length; i++) {
    const line = lines[i];
    const lineNo = i + 1;
    const isHeading = /^#{1,4}\s+/.test(line);

    if (isHeading && buf.length > 0) {
      flush(lineNo - 1);
      bufStartLine = lineNo;
    }
    if (isHeading) currentHeading = line.replace(/^#{1,4}\s+/, "").trim();
    if (buf.length === 0) bufStartLine = lineNo;

    buf.push(line);
    bufChars += line.length + 1;
    if (bufChars >= MAX_CHUNK_CHARS && line.trim() === "") {
      flush(lineNo);
    }
  }

  if (buf.length > 0) flush(lines.length);
  return chunks;
}

export function parseTextSource(uri: string, input: string) {
  const ext = extname(uri).toLowerCase();
  const codeLang = CODE_LANG_BY_EXT[ext];
  const kind = codeLang ? "code" : ext === ".txt" ? "text" : "markdown";
  // PostgreSQL text rejects literal NULs, which can occur in source regexes.
  const content = codeLang ? input.replaceAll("\0", "\\0") : input;
  const lines = content.split(/\r?\n/);
  const fm = kind === "markdown" ? parseFrontmatter(lines) : { aliases: [], tags: [], bodyStartLine: 0 };
  const firstHeading = lines.find((l) => /^#\s+/.test(l))?.replace(/^#\s+/, "").trim();
  const title = fm.title ?? firstHeading ?? uri;
  const chunks = codeLang ? chunkCode(content, codeLang) : chunkMarkdown(content, fm.bodyStartLine);
  return { uri, content, title, kind, chunks, aliases: fm.aliases, tags: fm.tags };
}

function extractLinks(raw: string, sourceUri: string): string[] {
  const targets = new Set<string>();
  const baseDir = posix.dirname(sourceUri);
  for (const m of raw.matchAll(/\[\[([^\]|#]+)(?:[|#][^\]]*)?\]\]/g)) {
    const t = m[1].trim();
    if (t) targets.add(t);
  }
  for (const m of raw.matchAll(/\[[^\]]+\]\(([^)#]+)(?:#[^)]*)?\)/g)) {
    const href = m[1].trim();
    if (href && !/^(https?:|mailto:|#)/i.test(href)) {
      const resolved = baseDir === "."
        ? posix.normalize(href)
        : posix.normalize(posix.join(baseDir, href));
      targets.add(resolved.replace(/^\.\//, ""));
    }
  }
  return Array.from(targets);
}

function isSupportedFile(filePath: string): boolean {
  const ext = extname(filePath).toLowerCase();
  return TEXT_EXTS.has(ext) || ext in CODE_LANG_BY_EXT || ext in IMAGE_MIME_BY_EXT;
}

async function collectFiles(targetPath: string): Promise<string[]> {
  const info = await stat(targetPath);
  if (info.isFile()) return [targetPath];

  const out: string[] = [];
  const entries = await readdir(targetPath, { withFileTypes: true });
  for (const entry of entries) {
    if (entry.name.startsWith(".") && entry.name !== ".well-known") continue;
    const full = join(targetPath, entry.name);
    if (entry.isDirectory()) {
      if (SKIP_DIRS.has(entry.name)) continue;
      out.push(...(await collectFiles(full)));
    } else if (entry.isFile() && isSupportedFile(full)) {
      out.push(full);
    }
  }
  return out;
}

function parseArgs(argv: string[]) {
  let target = "";
  let tenant = process.env.QUIXIMIND_TENANT_ID ?? "default";
  let owner: string | null = process.env.QUIXIMIND_OWNER_ID?.trim() || null;
  let namespace = "default";
  let embed = Boolean(loadEmbedConfig().url);
  let force = false;

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--tenant" && argv[i + 1]) tenant = argv[++i];
    else if (a === "--owner" && argv[i + 1]) owner = argv[++i].trim() || null;
    else if (a === "--shared") owner = null;
    else if (a === "--namespace" && argv[i + 1]) namespace = argv[++i];
    else if (a === "--embed") embed = true;
    else if (a === "--no-embed") embed = false;
    else if (a === "--force") force = true;
    else if (!a.startsWith("-") && !target) target = a;
  }

  if (!target) {
    console.error(
      "Usage: bun run ingest <file-or-dir> [--tenant <id>] [--owner <id>|--shared] [--namespace <ns>] [--embed|--no-embed] [--force]"
    );
    process.exit(1);
  }
  return { target: resolve(target), tenant, owner, namespace, embed, force };
}

export async function ingest() {
  const { target, tenant, owner, namespace, embed, force } = parseArgs(process.argv.slice(2));
  const embedCfg = loadEmbedConfig();
  if (embed && !embedCfg.url) throw new Error("--embed requires QUIXIMIND_EMBEDDING_URL to be enabled");
  const db = await openMindDb();

  const targetInfo = await stat(target);
  const rootDir = targetInfo.isDirectory() ? target : resolve(target, "..");
  const files = await collectFiles(target);

  let ingested = 0;
  let unchanged = 0;
  let totalChunks = 0;
  let backfilled = 0;
  let totalSymbols = 0;
  let totalImages = 0;
  let imagesEmbedded = 0;
  let totalLinks = 0;

  for (const filePath of files) {
    const ext = extname(filePath).toLowerCase();
    const uri = relative(rootDir, filePath).split("\\").join(posix.sep);

    if (ext in IMAGE_MIME_BY_EXT) {
      const visual = embed && ![".gif", ".svg", ".webp"].includes(ext);
      if (embed && !visual) console.warn(`${uri}: indexing metadata only (unsupported image format)`);
      if (visual && (await stat(filePath)).size > maxImageBytes) throw new Error(`${uri} exceeds 11 MiB`);
      const caption = await readFile(`${filePath}.txt`, "utf8").catch(err => {
        if (err.code !== "ENOENT") throw err;
        return undefined;
      });
      const image = await prepareImage(uri, await readFile(filePath), visual ? embedCfg : null,
        caption, IMAGE_MIME_BY_EXT[ext]);
      const res = await db.withContext(tenant, null, tx => storeImage(tx, image, namespace, force), owner);
      backfilled += res.embeddings_backfilled ?? 0;
      if (visual && (!res.unchanged || res.embeddings_backfilled)) imagesEmbedded++;
      if (res.unchanged) unchanged++;
      else {
        ingested++;
        totalImages++;
        totalChunks += res.chunks_created;
      }
      continue;
    }

    const { content: raw, kind: sourceKind, title, chunks, aliases, tags } =
      parseTextSource(uri, await readFile(filePath, "utf8"));
    if (!raw.trim()) continue;
    const links = sourceKind === "markdown" ? extractLinks(raw, uri) : [];
    const symbolsInFile = chunks.filter((c) => c.symbol_name).length;

    if (embed && chunks.length > 0) {
      const vecs = await embedTexts(
        chunks.map((c) => documentText(title, c.content, embedCfg)),
        "search_document",
        embedCfg
      );
      if (vecs) {
        for (let i = 0; i < chunks.length; i++) {
          chunks[i].embedding = toPgVectorLiteral(vecs[i]);
          chunks[i].embedding_model = embedCfg.model;
        }
      }
    }

    const res = await db.withContext(tenant, null, async (tx) => {
      const [row] = await tx.query<{ result: { unchanged: boolean; chunks_created: number; embeddings_backfilled?: number } }>(
        `SELECT mind.ingest_source_chunks(
           p_uri := $1, p_content := $2, p_chunks := $3::text::jsonb,
           p_title := $4, p_trust := 'verified_doc'::mind.trust_tier,
           p_namespace := $5, p_aliases := $6, p_metadata := $7::text::jsonb,
           p_force := $8, p_source_kind := $9
         ) AS result`,
        [
          uri,
          raw,
          JSON.stringify(chunks),
          title,
          namespace,
          aliases,
          JSON.stringify({ tags }),
          force,
          sourceKind,
        ]
      );

      for (const dst of links) {
        await tx.query(
          "SELECT mind.link('source', $1, 'LINKS_TO', 'source', $2, 1.0, '{}'::jsonb, $3)",
          [uri, dst, namespace]
        );
      }
      return row.result;
    }, owner);

    if (res.unchanged) {
      unchanged++;
      backfilled += res.embeddings_backfilled ?? 0;
    } else {
      ingested++;
      totalChunks += res.chunks_created;
      totalSymbols += symbolsInFile;
    }
    totalLinks += links.length;
  }

  console.log(
    JSON.stringify(
      {
        engine: db.kind,
        tenant,
        owner_id: owner,
        shared: owner === null,
        namespace,
        files_scanned: files.length,
        ingested,
        unchanged,
        chunks_created: totalChunks,
        embeddings_backfilled: backfilled,
        symbols_indexed: totalSymbols,
        images_indexed: totalImages,
        images_embedded: imagesEmbedded,
        links_upserted: totalLinks,
      },
      null,
      2
    )
  );

  await db.close();
}

if (import.meta.main) ingest().catch((err) => {
  console.error("ingest failed:", err);
  process.exit(1);
});
