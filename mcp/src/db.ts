import { mkdir, readdir, readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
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

const SQL_DIR = resolve(dirname(fileURLToPath(import.meta.url)), "../../sql");

async function initPgliteSchema(pg: PGlite): Promise<void> {
  const check = await pg.query<{ exists: boolean }>(
    `SELECT EXISTS (
       SELECT 1 FROM information_schema.tables
       WHERE table_schema = 'mind' AND table_name = 'memories'
     ) AS exists`
  );
  if (check.rows[0]?.exists) return;

  const files = (await readdir(SQL_DIR))
    .filter((f) => f.endsWith(".sql"))
    .sort();

  for (const file of files) {
    // Skip role creation / GRANTs on single-user embedded PGLite; keep RLS policies
    if (file === "07_rls.sql") continue;
    const sqlText = await readFile(join(SQL_DIR, file), "utf8");
    await pg.exec(sqlText);
  }
}

export async function openMindDb(): Promise<MindDb> {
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
        ownerId: string | null = null
      ): Promise<T> {
        return (await sql.begin(async (tx) => {
          await tx.unsafe("SELECT mind.set_context($1, $2::uuid, true, $3)", [
            tenantId,
            principalId,
            ownerId,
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

  const pg = await PGlite.create({
    dataDir: dataDir === "memory://" ? undefined : dataDir,
    extensions: { vector, pg_trgm },
  });
  await initPgliteSchema(pg);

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
      ownerId: string | null = null
    ): Promise<T> {
      return pg.transaction(async (tx) => {
        await tx.query("SELECT mind.set_context($1, $2::uuid, true, $3)", [
          tenantId,
          principalId,
          ownerId,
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
      await pg.close();
    },
  };
}
