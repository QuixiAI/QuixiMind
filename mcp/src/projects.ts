import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { realpathSync } from "node:fs";
import type { QueryRunner } from "./db";

export const digest = (s: string) => createHash("sha256").update(s).digest("hex");

export function remoteIdentity(remote: string) {
  try {
    const url = new URL(
      remote.includes("://") ? remote : remote.replace(/^(?:[^@/]+@)?([^:/]+):/, "ssh://$1/"),
    );
    if (!["https:", "ssh:", "git:", "http:"].includes(url.protocol) || !url.hostname) return;
    return url.hostname.toLowerCase() + url.pathname.replace(/\/+$/, "").replace(/\.git$/, "");
  } catch {
    return;
  }
}

export function projectId(dir = process.cwd(), override = process.env.QUIXIMIND_PROJECT_ID) {
  if (override?.trim()) return override.trim();
  const git = (...args: string[]) => {
    try {
      return execFileSync("git", ["-C", dir, ...args], {
        encoding: "utf8",
        stdio: ["ignore", "pipe", "ignore"],
      }).trim();
    } catch {
      return "";
    }
  };
  const remote = remoteIdentity(git("config", "--get", "remote.origin.url"));
  return remote
    ? "git-" + digest(remote)
    : "local-" + digest(realpathSync(git("rev-parse", "--show-toplevel") || dir));
}

export async function roots(tx: QueryRunner, ns: string, action: string, path?: string) {
  await tx.query("SELECT mind.require_admin(), mind.require_write_access($1)", [ns]);
  const where =
    "tenant_id=mind.current_tenant() AND owner_id IS NOT DISTINCT FROM mind.current_owner() AND namespace=$1";
  if (action === "list")
    return tx.query(`SELECT path, root, project_id, trusted FROM mind.roots WHERE ${where} ORDER BY path`, [
      ns,
    ]);
  if (!path || !["trust", "untrust"].includes(action))
    throw new Error("Usage: qm roots list | trust PATH | untrust PATH");
  const rows = await tx.query(
    `UPDATE mind.roots SET trusted=$3 WHERE ${where} AND (root=$2 OR path=$2) RETURNING path,root,trusted`,
    [ns, /^[a-f0-9]{64}$/.test(path) ? path : realpathSync(path), action === "trust"],
  );
  if (!rows.length) throw new Error("Unknown root. Ingest it first.");
  return rows;
}
