import { Database } from "bun:sqlite";
import { createHash } from "node:crypto";
import { mkdir, readdir, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { runtimeDir } from "./assets.js";
import { fileURLToPath, pathToFileURL } from "node:url";
import { PGlite } from "@electric-sql/pglite";
import { pg_trgm } from "@electric-sql/pglite/contrib/pg_trgm";
import { vector } from "@electric-sql/pglite/vector";
import postgres from "postgres";

/**
 * Unified thin database handle for QuixiMind:
 *  - Uses PostgreSQL (`postgres`) when `DATABASE_URL` is set.
 *  - Defaults to zero-Docker embedded PGLite WASM (`~/.quiximind/brain.pglite`)
 *    when `DATABASE_URL` is unset or `QUIXIMIND_ENGINE=pglite`.
 *
 * Both engines run the exact same `sql/*.sql` files verbatim.
 */

export interface QueryRunner {
  query<T = Record<string, unknown>>(sqlText: string, params?: unknown[]): Promise<T[]>;
}

export interface MindDb {
  kind: "postgres" | "pglite";
  query<T = Record<string, unknown>>(sqlText: string, params?: unknown[]): Promise<T[]>;
  withContext<T>(
    tenantId: string,
    principalId: string | null,
    fn: (tx: QueryRunner) => Promise<T>,
    ownerId?: string | null
  ): Promise<T>;
  close(): Promise<void>;
}

const SQL_DIR = runtimeDir ? join(runtimeDir, "sql") : resolve(dirname(fileURLToPath(import.meta.url)), "../../sql");

async function initPgliteSchema(pg: PGlite): Promise<void> {
  const files = (await readdir(SQL_DIR))
    .filter((f) => f.endsWith(".sql") && f !== "07_rls.sql")
    .sort();

  const contents: Array<{ file: string; sql: string }> = [];
  const hasher = createHash("sha256");
  for (const file of files) {
    const sqlText = await readFile(join(SQL_DIR, file), "utf8");
    hasher.update(file).update("\0").update(sqlText).update("\0");
    contents.push({ file, sql: sqlText });
  }
  const desiredHash = hasher.digest("hex");

  // Check if schema is already up to date with the exact SQL bundle hash
  try {
    const existing = await pg.query<{ val: string }>(
      `SELECT value #>> '{}' AS val FROM mind.config WHERE tenant_id = 'default' AND key = 'pglite.schema_hash'`
    );
    if (existing.rows[0]?.val === desiredHash) return;
  } catch {
    // mind.config does not exist yet — fresh DB
  }

  // Publish the new hash and schema together. Failed upgrades leave the
  // previous database available for a corrected bundle.
  await pg.transaction(async tx => {
    for (const item of contents) await tx.exec(item.sql);
    await tx.query(
      `INSERT INTO mind.config (tenant_id, key, value, description)
     VALUES ('default', 'pglite.schema_hash', to_jsonb($1::text), 'Auto-migration hash for embedded PGLite')
     ON CONFLICT (tenant_id, key) DO UPDATE SET value = EXCLUDED.value, updated_at = now()`,
      [desiredHash]
    );
  });
}

export async function openMindDb(embeddingModel = ""): Promise<MindDb> {
  const databaseUrl = process.env.DATABASE_URL?.trim();
  const forcePglite = process.env.QUIXIMIND_ENGINE?.toLowerCase() === "pglite";

  if (databaseUrl && !forcePglite) {
    const sql = postgres(databaseUrl, { max: 10 });
    return {
      kind: "postgres",
      async query<T = Record<string, unknown>>(sqlText: string, params: unknown[] = []): Promise<T[]> {
        return (await sql.unsafe(sqlText, params as never[])) as unknown as T[];
      },
      async withContext<T>(
        tenantId: string,
        principalId: string | null,
        fn: (tx: QueryRunner) => Promise<T>,
        ownerId?: string | null
      ): Promise<T> {
        const resolvedOwner =
          ownerId === undefined ? process.env.QUIXIMIND_OWNER_ID?.trim() || null : ownerId;
        return (await sql.begin(async (tx) => {
          await tx.unsafe("SELECT mind.set_context($1, $2::uuid, true, $3), set_config('mind.embedding_model', $4, true)", [
            tenantId,
            principalId,
            resolvedOwner, embeddingModel,
          ] as never[]);
          const runner: QueryRunner = {
            query: async <R = Record<string, unknown>>(q: string, p: unknown[] = []) =>
              (await tx.unsafe(q, p as never[])) as unknown as R[],
          };
          return fn(runner);
        })) as T;
      },
      async close() {
        await sql.end();
      },
    };
  }

  // Zero-Docker embedded PGLite WASM
  const dataDir =
    process.env.QUIXIMIND_DATA_DIR?.trim() ||
    join(homedir(), ".quiximind", "brain.pglite");
  if (dataDir !== "memory://") {
    await mkdir(dirname(dataDir), { recursive: true });
  }

  // Hold an OS-backed exclusive file lock for the lifetime of the writer.
  // This empty file contains no memory data. The OS releases it on a crash.
  const lock = dataDir === "memory://" ? null : new Database(resolve(dataDir) + ".writer-lock");
  try {
    lock?.exec("BEGIN EXCLUSIVE");
  } catch {
    lock?.close();
    throw new Error("This PGlite directory is already open. Use QUIXIMIND_WATCH on the running service or stop it first.");
  }
  const pg = await PGlite.create({
    dataDir: dataDir === "memory://" ? undefined : dataDir,
    ...(runtimeDir ? {
      wasmModule: await WebAssembly.compile(await Bun.file(join(runtimeDir, "pglite.wasm")).arrayBuffer()),
      fsBundle: Bun.file(join(runtimeDir, "pglite.data")),
      extensions: {
        vector: pathToFileURL(join(runtimeDir, "vector.tar.gz")),
        pg_trgm: pathToFileURL(join(runtimeDir, "pg_trgm.tar.gz")),
      },
    } : { extensions: { vector, pg_trgm } }),
  }).catch(err => { lock?.close(); throw err; });
  try {
    await initPgliteSchema(pg);
  } catch (err) {
    try { await pg.close(); } finally { lock?.close(); }
    throw err;
  }

  return {
    kind: "pglite",
    async query<T = Record<string, unknown>>(sqlText: string, params: unknown[] = []): Promise<T[]> {
      const res = await pg.query<T>(sqlText, params);
      return res.rows;
    },
    async withContext<T>(
      tenantId: string,
      principalId: string | null,
      fn: (tx: QueryRunner) => Promise<T>,
      ownerId?: string | null
    ): Promise<T> {
      const resolvedOwner =
        ownerId === undefined ? process.env.QUIXIMIND_OWNER_ID?.trim() || null : ownerId;
      return pg.transaction(async (tx) => {
        await tx.query("SELECT mind.set_context($1, $2::uuid, true, $3), set_config('mind.embedding_model', $4, true)", [
          tenantId,
          principalId,
          resolvedOwner, embeddingModel,
        ]);
        const runner: QueryRunner = {
          query: async <R = Record<string, unknown>>(q: string, p: unknown[] = []) => {
            const r = await tx.query<R>(q, p);
            return r.rows;
          },
        };
        return fn(runner);
      });
    },
    async close() {
      try { await pg.close(); } finally { lock?.close(); }
    },
  };
}
