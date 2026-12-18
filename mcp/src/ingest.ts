import { projectId } from "./projects";
import { watch } from "node:fs";
import ignore from "ignore";
import { createHash } from "node:crypto";
import { imageContent, imageQuery, prepareImage, storeImage, maxImageBytes } from "./images.js";
import { readdir, readFile, realpath, stat } from "node:fs/promises";
import { basename, extname, join, posix, relative, resolve, sep } from "node:path";
import { type QueryRunner, openMindDb } from "./db.js";
import { type EmbedConfig, documentText, embedTexts, loadEmbedConfig, toPgVectorLiteral } from "./embed.js";

/**
 * Zero-LLM Markdown, Code, and Image folder ingestor for QuixiMind.
 * Works zero-Docker on embedded PGLite by default, or on PostgreSQL when DATABASE_URL is set.
 *
 * Usage:
 *   bun run ingest <path> [--tenant default] [--namespace default] [--embed|--no-embed] [--force] [--sync]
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
  heading_path: string[];
  heading_lines: number[];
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

interface Section {
  name: string;
  line: number;
  level: number;
}

// Emit only citable passages. Section start lines distinguish repeated headings
// with the same name. SQL materializes their shared parents once per source.
function passages(lines: string[], start: number, end: number, path: Section[],
                  chunks: ParsedChunk[], language?: string, symbol?: { name: string; kind: string }) {
  const heading_path = path.map(s => s.name);
  const heading_lines = path.map(s => s.line);
  let text = "";
  let first = start;
  let last = start;
  function flush() {
    if (text.trim()) chunks.push({
      content: text.trim(), line_start: first + 1, line_end: last + 1,
      heading_path, heading_lines, language,
      symbol_name: symbol?.name, symbol_kind: symbol?.kind, modality: "text",
      metadata: !language && path.length ? { heading: path[path.length - 1].name } : {},
    });
    text = "";
  }
  for (let i = start; i < end; i++) {
    let line = lines[i];
    if (text && text.length + line.length + 1 > MAX_CHUNK_CHARS) flush();
    if (!line.trim()) {
      if (text.length >= MAX_CHUNK_CHARS / 2) flush();
      else if (text) text += "\n";
      continue;
    }
    // Bound minified files and very long paragraphs without splitting a surrogate pair.
    while (line.length > MAX_CHUNK_CHARS) {
      let cut = line.lastIndexOf(" ", MAX_CHUNK_CHARS);
      if (cut < MAX_CHUNK_CHARS / 2) cut = MAX_CHUNK_CHARS;
      if (/[\uD800-\uDBFF]/.test(line[cut - 1])) cut--;
      first = last = i;
      text = line.slice(0, cut);
      flush();
      line = line.slice(cut);
    }
    if (!text) first = i;
    text += (text ? "\n" : "") + line;
    last = i;
  }
  flush();
}

function chunkCode(raw: string, lang: string): ParsedChunk[] {
  const lines = raw.split(/\r?\n/);
  const chunks: ParsedChunk[] = [];
  const path: Section[] = [];
  let start = 0;
  let symbol: ReturnType<typeof detectCodeSymbol> = null;
  for (let i = 0; i < lines.length; i++) {
    const next = detectCodeSymbol(lines[i], lang);
    if (!next) continue;
    passages(lines, start, i, path, chunks, lang, symbol ?? undefined);
    const level = lines[i].search(/\S/);
    while (path.length && path[path.length - 1].level >= level) path.pop();
    path.push({ level, line: i + 1, name: next.name });
    start = i;
    symbol = next;
  }
  passages(lines, start, lines.length, path, chunks, lang, symbol ?? undefined);
  return chunks;
}

export function chunkMarkdown(raw: string, startLineIdx: number): ParsedChunk[] {
  const lines = raw.split(/\r?\n/);
  const chunks: ParsedChunk[] = [];
  const path: Section[] = [];
  let start = startLineIdx;
  let fence = "";
  for (let i = start; i < lines.length; i++) {
    const marker = lines[i].match(/^ {0,3}(`{3,}|~{3,})(.*)$/);
    if (fence) {
      if (marker?.[1].startsWith(fence) && !marker[2].trim()) fence = "";
      continue;
    }
    if (marker) { fence = marker[1]; continue; }
    const match = lines[i].match(/^ {0,3}(#{1,6})\s+(.+?)\s*$/);
    if (!match) continue;
    const level = match[1].length;
    const parent = path.at(-1);
    // Keep a chain of bare headings with its first passage. A header alone
    // should not consume a vector or outrank its own content.
    if (!parent || parent.level >= level || lines.slice(parent.line, i).some(line => line.trim())) {
      passages(lines, start, i, path, chunks);
      start = i;
    }
    while (path.length && path[path.length - 1].level >= level) path.pop();
    path.push({ level, line: i + 1, name: match[2].replace(/\s+#+$/, "").slice(0, 256) });
  }
  passages(lines, start, lines.length, path, chunks);
  return chunks;
}

export function passageTitle(title: string, chunk: { heading_path?: string[] }): string {
  const path = chunk.heading_path ?? [];
  return [title, ...path.slice(path[0] === title ? 1 : 0)].filter(Boolean).join(" > ");
}

export function parseTextSource(uri: string, input: string) {
  const ext = extname(uri).toLowerCase();
  const codeLang = CODE_LANG_BY_EXT[ext];
  const kind = codeLang ? "code" : ext === ".txt" ? "text" : "markdown";
  // PostgreSQL text rejects literal NULs, which can occur in source regexes.
  const content = codeLang ? input.replaceAll("\0", "\\0") : input;
  const lines = content.split(/\r?\n/);
  const fm = kind === "markdown" ? parseFrontmatter(lines) : { aliases: [], tags: [], bodyStartLine: 0 };
  const chunks = codeLang ? chunkCode(content, codeLang) : chunkMarkdown(content, fm.bodyStartLine);
  const firstHeading = !codeLang && chunks.find(c =>
    c.heading_lines.length && /^ {0,3}#\s+/.test(lines[c.heading_lines[0] - 1]));
  const title = fm.title ?? (firstHeading ? firstHeading.heading_path[0] : uri);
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

const parserVersion = "hierarchy-v1";
const sha256 = (text: string) => createHash("sha256").update(text).digest("hex");
type Run = <T>(fn: (tx: QueryRunner) => Promise<T>) => Promise<T>;
interface State {
  id: string;
  uri: string;
  title: string;
  root: string | null;
  prefix: string | null;
  version: string | null;
  hash: string;
  live: boolean;
  ready: boolean;
}
interface ImportResult {
  source_id: string;
  unchanged: boolean;
  chunks_created: number;
  embeddings_backfilled?: number;
  links_upserted?: number;
}

// One inventory per scan, including tombstones so resurrected files retain their URIs.
async function inventory(tx: QueryRunner, namespace: string, model: string | null, uri?: string) {
  await tx.query("SELECT mind.require_write_access($1)", [namespace]);
  return tx.query<State>(
    `SELECT s.id, s.uri, s.title, s.content_hash AS hash, s.deleted_at IS NULL AS live,
            s.metadata->>'ingest_root' AS root, s.metadata->>'ingest_prefix' AS prefix,
            s.metadata->>'parser_version' AS version,
            ($2::text IS NULL OR NOT EXISTS (
              SELECT FROM mind.source_chunks c WHERE c.source_id = s.id AND c.chunk_index >= 0
                AND (c.embedding IS NULL OR c.embedding_model IS DISTINCT FROM $2)
            )) AS ready
     FROM mind.sources s
     WHERE s.tenant_id = mind.current_tenant() AND s.owner_id IS NOT DISTINCT FROM mind.current_owner()
       AND s.namespace = $1 AND ($3::text IS NULL OR s.uri = $3)`,
    [namespace, model, uri ?? null]);
}

function current(old: State | undefined, content: string, title: string): old is State {
  return !!old?.live && old.version === parserVersion && old.title === title && old.hash === sha256(content);
}

type Page = ReturnType<typeof parseTextSource>;
async function embedPassages(run: Run, page: Page, cfg: EmbedConfig, old?: State) {
  const cache = new Map<string, string>();
  const key = (chunk: { heading_path: string[]; content: string }) =>
    JSON.stringify([chunk.heading_path, chunk.content]);
  if (old?.version === parserVersion && old.title === page.title) {
    const previous = await run(tx => tx.query<{ heading_path: string[]; content: string; vector: string }>(
      `SELECT heading_path, content, embedding::text AS vector FROM mind.source_chunks
       WHERE source_id = $1 AND tenant_id = mind.current_tenant()
         AND owner_id IS NOT DISTINCT FROM mind.current_owner()
         AND embedding_model = $2 AND embedding IS NOT NULL AND chunk_index >= 0`,
      [old.id, cfg.model]));
    for (const c of previous) cache.set(key(c), c.vector);
  }
  const missing = page.chunks.filter(c => !cache.has(key(c)));
  const vectors = await embedTexts(missing.map(c => documentText(passageTitle(page.title, c), c.content, cfg)),
    "search_document", cfg) ?? [];
  let i = 0;
  for (const c of page.chunks) {
    c.embedding = cache.get(key(c)) ?? toPgVectorLiteral(vectors[i++]);
    c.embedding_model = cfg.model;
  }
}

async function replaceLinks(tx: QueryRunner, namespace: string, uri: string, links: string[]) {
  // A manually asserted link wins a conflict and remains outside importer ownership.
  await tx.query(
    `DELETE FROM mind.edges WHERE tenant_id = mind.current_tenant()
       AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace = $1
       AND src_type = 'source' AND src_id = $2 AND rel_type = 'LINKS_TO' AND dst_type = 'source'
       AND properties->>'origin' = 'file_import'`, [namespace, uri]);
  if (!links.length) return 0;
  const rows = await tx.query(
    `INSERT INTO mind.edges(namespace, src_type, src_id, rel_type, dst_type, dst_id, properties)
     SELECT $1, 'source', $2, 'LINKS_TO', 'source', dst, '{"origin":"file_import"}'::jsonb
     FROM unnest($3::text[]) dst ON CONFLICT DO NOTHING RETURNING id`, [namespace, uri, links]);
  return rows.length;
}

export async function indexText(run: Run, page: Page, namespace: string, cfg: EmbedConfig | null,
  options: { trust?: string; force?: boolean; file?: { old?: State; root: string; prefix: string; project: string } } = {}) {
  const { file, force, trust = "verified_doc" } = options;
  const { uri, title, content, chunks, kind, aliases, tags } = page;
  const old = file ? file.old : (await run(tx => inventory(tx, namespace, cfg?.model ?? null, uri)))[0];
  const same = !force && current(old, content, title) && old.root === (file?.root ?? null);
  if (same && old.ready) {
    return { source_id: old.id, uri, content_hash: old.hash, source_kind: kind,
      unchanged: true, chunks_created: 0, embeddings_backfilled: 0, links_upserted: 0 };
  }
  if (cfg?.url) {
    try {
      await embedPassages(run, page, cfg, force ? undefined : old);
    } catch (err) {
      if (file) throw err;
      console.error("Inline embedding failed. Queuing passages.", String(err));
    }
  }
  const metadata = { tags, parser_version: parserVersion, ingest_root: file?.root ?? null,
    ingest_prefix: file?.prefix ?? null, project_id: file?.project };
  return run(async tx => {
    const [row] = await tx.query<{ result: ImportResult }>(
      `SELECT mind.ingest_source_chunks(
         p_uri := $1, p_content := $2, p_chunks := $3::text::jsonb,
         p_title := $4, p_trust := $5::mind.trust_tier, p_namespace := $6,
         p_aliases := $7, p_metadata := $8::text::jsonb, p_force := $9, p_source_kind := $10
       ) AS result`,
      [uri, content, JSON.stringify(chunks), title, trust, namespace, aliases, JSON.stringify(metadata),
        !same, kind]);
    if (!row.result.unchanged && file) {
      const links = kind === "markdown"
        ? extractLinks(content, uri.slice(file.prefix.length)).map(dst => file.prefix + dst) : [];
      row.result.links_upserted = await replaceLinks(tx, namespace, uri, links);
    }
    return row.result;
  });
}

async function prune(tx: QueryRunner, namespace: string, root: string, seen: string[]) {
  await tx.query("SELECT mind.require_write_access($1)", [namespace]);
  const removed = await tx.query<{ id: string; uri: string }>(
    `UPDATE mind.sources SET deleted_at = now(), updated_at = now()
     WHERE tenant_id = mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
       AND namespace = $1 AND metadata->>'ingest_root' = $2 AND deleted_at IS NULL
       AND NOT (uri = ANY($3::text[])) RETURNING id, uri`, [namespace, root, seen]);
  for (const source of removed) {
    await replaceLinks(tx, namespace, source.uri, []);
    await tx.query(`DELETE FROM mind.embedding_queue WHERE target_kind = 'source_chunk'
      AND target_id IN (SELECT id FROM mind.source_chunks WHERE source_id = $1)`, [source.id]);
  }
  return removed.length;
}

async function collectFiles(dir: string, rules: ((path: string) => ignore.TestResult)[] = []): Promise<string[]> {
  const entries = await readdir(dir, { withFileTypes: true });
  if (entries.some(e => e.name === ".gitignore" && e.isFile())) {
    const matcher = ignore().add(await readFile(join(dir, ".gitignore"), "utf8"));
    // Evaluate the closest file first so a nested negation can override a parent rule.
    rules = [path => matcher.test(relative(dir, path).split(sep).join("/") +
      (path.endsWith(sep) ? "/" : "")), ...rules];
  }
  const out: string[] = [];
  for (const entry of entries) {
    if (entry.name.startsWith(".") && entry.name !== ".well-known") continue;
    const full = join(dir, entry.name);
    const path = full + (entry.isDirectory() ? sep : "");
    let ignored = false;
    for (const test of rules) {
      const match = test(path);
      if (match.ignored || match.unignored) {
        ignored = match.ignored;
        break;
      }
    }
    if (ignored) continue;
    if (entry.isDirectory() && !SKIP_DIRS.has(entry.name)) out.push(...await collectFiles(full, rules));
    else if (entry.isFile() && isSupportedFile(full)) out.push(full);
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
  let project: string | undefined;
  let sync = false;

  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--tenant" && argv[i + 1]) tenant = argv[++i];
    else if (a === "--project" && argv[i+1]) project = argv[++i];
    else if (a === "--owner" && argv[i + 1]) owner = argv[++i].trim() || null;
    else if (a === "--shared") owner = null;
    else if (a === "--namespace" && argv[i + 1]) namespace = argv[++i];
    else if (a === "--embed") embed = true;
    else if (a === "--no-embed") embed = false;
    else if (a === "--sync") sync = true;
    else if (a === "--force") force = true;
    else if (!a.startsWith("-") && !target) target = a;
    else throw new Error(`Unexpected ingest argument: ${a}`);
  }

  if (!target) {
    console.error(
      "Usage: bun run ingest <file-or-dir> [--tenant <id>] [--owner <id>|--shared] [--namespace <ns>] [--embed|--no-embed] [--force] [--sync] [--watch] [--project id]"
    );
    process.exit(1);
  }
  return { target: resolve(target), project, tenant, owner, namespace: namespace.trim() || "default", embed, force, sync };
}

export async function ingestFiles(argv: string[], sharedDb?: Awaited<ReturnType<typeof openMindDb>>) {
  const { target, project: override, tenant, owner, namespace, embed, force, sync } = parseArgs(argv);
  const cfg = loadEmbedConfig();
  if (embed && !cfg.url) throw new Error("--embed requires QUIXIMIND_EMBEDDING_URL to be enabled");
  const directory = (await stat(target)).isDirectory();
  if (sync && !directory) throw new Error("--sync requires a directory");
  const rootDir = await realpath(directory ? target : resolve(target, ".."));
  const root = sha256(rootDir);
  const project = projectId(rootDir, override);
  const files = directory ? await collectFiles(rootDir) : [join(rootDir, basename(target))];
  const scanned = new Set(files);
  const paths = files.map(file => relative(rootDir, file).split(sep).join("/"));
  const db = sharedDb ?? await openMindDb();
  const principal = process.env.QUIXIMIND_PRINCIPAL_ID?.trim() || null;
  const run: Run = fn => db.withContext(tenant, principal, fn, owner);
  try {
    const rows = await run(tx => inventory(tx, namespace, embed ? cfg.model : null));
    const suppressed = await run(async tx => {
      const [blocked] = await tx.query("SELECT mind.suppressed($1,'root',$2) blocked", [namespace,root]);
      if (blocked.blocked) throw new Error("This folder has been permanently forgotten");
      await tx.query(`INSERT INTO mind.roots(namespace,root,path,project_id) VALUES($1,$2,$3,$4)
        ON CONFLICT(tenant_id,owner_id,namespace,root) DO UPDATE SET project_id=excluded.project_id, path=excluded.path`,
        [namespace, root, rootDir, project]);
      await tx.query(`UPDATE mind.sources SET metadata=metadata||jsonb_build_object('project_id',$3::text)
        WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner()
        AND namespace=$1 AND metadata->>'ingest_root'=$2 AND metadata->>'project_id' IS DISTINCT FROM $3`,[namespace,root,project]);
      return new Set((await tx.query<{digest:string}>(`SELECT digest FROM mind.suppression
        WHERE tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace=$1`,[namespace])).map(r=>r.digest));
    });
    const byUri = new Map(rows.map(row => [row.uri, row]));
    // Preserve relative URIs for the first collection. Persist the prefix even if
    // the filename that originally collided later disappears.
    const prefix = rows.find(row => row.root === root)?.prefix ??
      (rows.some(row => row.root) || paths.some(path => byUri.has(path) && !force)
        ? `@${root.slice(0, 16)}/` : "");
    const stats = { engine: db.kind, tenant, owner_id: owner, shared: owner === null, namespace,
      files_scanned: files.length, ingested: 0, unchanged: 0, removed: 0, chunks_created: 0,
      embeddings_backfilled: 0, symbols_indexed: 0, images_indexed: 0, images_embedded: 0, links_upserted: 0 };
    const seen: string[] = [];
    for (const [i, filePath] of files.entries()) {
      const ext = extname(filePath).toLowerCase();
      const uri = prefix + paths[i];
      if (suppressed.has(sha256(`["source", ${JSON.stringify(uri)}]`))) continue;
      const old = byUri.get(uri);
      if (old && old.root !== root && (old.root || !force)) {
        throw new Error(`${uri} belongs to another source. Choose a separate namespace.`);
      }
      let res: ImportResult;
      if (ext in IMAGE_MIME_BY_EXT) {
        const visual = embed && ![".gif", ".svg", ".webp"].includes(ext);
        if (embed && !visual) console.warn(`${uri}: indexing metadata only (unsupported image format)`);
        if (visual && (await stat(filePath)).size > maxImageBytes) throw new Error(`${uri} exceeds 11 MiB`);
        const sidecar = `${filePath}.txt`;
        const caption = directory && !scanned.has(sidecar) ? undefined : await readFile(sidecar, "utf8").catch(err => {
          if (err.code !== "ENOENT") throw err;
          return undefined;
        });
        const bytes = await readFile(filePath);
        const image = await prepareImage(uri, bytes, null, caption, IMAGE_MIME_BY_EXT[ext]);
        const same = !force && current(old, imageContent(image), uri);
        seen.push(uri);
        if (same && (!visual || old.ready)) {
          stats.unchanged++;
          continue;
        }
        if (visual) {
          image.chunk.embedding = await imageQuery(bytes, cfg, "");
          image.chunk.embedding_model = cfg.model;
        }
        res = await run(tx => storeImage(tx, image, namespace, !same,
          { parser_version: parserVersion, ingest_root: root, ingest_prefix: prefix, project_id: project }));
        if (visual && (!res.unchanged || res.embeddings_backfilled)) stats.images_embedded++;
        if (!res.unchanged) stats.images_indexed++;
      } else {
        const page = parseTextSource(uri, await readFile(filePath, "utf8"));
        if (!page.content.trim()) continue;
        seen.push(uri);
        res = await indexText(run, page, namespace, embed ? cfg : null, { force, file: { old, root, prefix, project } });
        if (!res.unchanged) stats.symbols_indexed += page.chunks.filter(c => c.symbol_name).length;
      }
      stats.links_upserted += res.links_upserted ?? 0;
      stats.embeddings_backfilled += res.embeddings_backfilled ?? 0;
      stats.chunks_created += res.chunks_created;
      if (res.unchanged) stats.unchanged++;
      else stats.ingested++;
    }
    if (sync) stats.removed = await run(tx => prune(tx, namespace, root, seen));
    return stats;
  } finally {
    if (!sharedDb) await db.close();
  }
}

export async function ingest() {
  const args = process.argv.slice(2);
  if (!args.includes("--watch")) return console.log(JSON.stringify(await ingestFiles(args), null, 2));
  const db = await openMindDb();
  const controller = new AbortController();
  const stop = () => controller.abort();
  process.once("SIGINT", stop);
  process.once("SIGTERM", stop);
  try { await watchFolder(args.filter(a => a !== "--watch"), db, controller.signal); }
  finally { await db.close(); }
}

// One writer, including initial reconciliation. Events during a scan schedule
// another pass. A periodic scan covers dropped events and unsupported backends.
export async function watchFolder(args: string[], db: Awaited<ReturnType<typeof openMindDb>>, signal: AbortSignal) {
  const { target } = parseArgs(args);
  if (!(await stat(target)).isDirectory()) throw new Error("--watch requires a directory");
  let due = 0;
  let failures = 0;
  let watcher: ReturnType<typeof watch> | undefined;
  try {
    watcher = watch(target, { recursive: true }, () => { due = Date.now() + 1500; });
    watcher.on("error", () => { watcher?.close(); watcher = undefined; due = 0; });
  } catch { console.error("Native watch unavailable. Polling."); }
  try {
    while (!signal.aborted) {
      if (Date.now() < due) { await Bun.sleep(250); continue; }
      due = Date.now() + (watcher ? 60000 : 2000);
      try {
        const stats = await ingestFiles(args,db);
        failures = 0;
        console.error(JSON.stringify(stats));
        args = args.filter(a => a !== "--force");
      } catch (err) {
        console.error("Watch scan failed", String(err));
        due = Date.now() + Math.min(30000, 1000 * 2 ** Math.min(5, failures++));
      }
    }
  } finally { watcher?.close(); }
}

if (import.meta.main) ingest().catch(err => {
  console.error("ingest failed:", err);
  process.exit(1);
});

// Services can watch in-process without opening a second embedded database.
export function startWatch(db: Awaited<ReturnType<typeof openMindDb>>) {
  const dir = process.env.QUIXIMIND_WATCH;
  if (!dir) return;
  const args = [dir];
  if (process.env.QUIXIMIND_WATCH_SYNC === "1") args.push("--sync");
  const controller = new AbortController();
  process.once("beforeExit", () => controller.abort());
  void watchFolder(args, db, controller.signal).catch(err => console.error("Watch failed", String(err)));
  return controller;
}
