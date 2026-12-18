import { lstat, readdir, readFile, realpath } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { createBridge, key, type Call } from "./bridge.js";

export async function importNotes(
  workspace: string,
  agent: string,
  call: Call,
  confirm?: string,
  project?: string,
) {
  const root = await realpath(workspace);
  const dir = join(root, "memory");
  const names = ["USER.md", "MEMORY.md"];
  if ((await lstat(dir).catch(() => null))?.isDirectory()) {
    for (const file of (await readdir(dir)).sort()) if (file.endsWith(".md")) names.push("memory/" + file);
  }
  const notes: { uri: string; text: string }[] = [];
  for (const uri of names) {
    const path = join(root, uri);
    const stat = await lstat(path).catch(() => null);
    if (stat?.isFile() && (await realpath(path)) === path && stat.size <= 2_000_000) {
      const text = await readFile(path, "utf8");
      if (text.trim()) notes.push({ uri, text });
    }
  }
  const fingerprint = key(JSON.stringify([root, agent, project, notes]));
  if (!confirm) return { files: notes.map((n) => n.uri), fingerprint };
  if (confirm !== fingerprint) throw new Error("Preview changed");
  for (const note of notes)
    await call("provider", { action: "import", root: key("openclaw/" + root), ...note, project_id: project });
  return { imported: notes.length };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [workspace, agent, flag, confirm] = process.argv.slice(2);
  if (!agent || (flag && (flag !== "--confirm" || !confirm)))
    throw new Error("Usage: import.ts WORKSPACE AGENT [--confirm FINGERPRINT]");
  const bridge = createBridge({ command: process.env.QM_COMMAND, dataDir: process.env.QM_DATA_DIR });
  try {
    console.log(
      await importNotes(workspace, agent, bridge.forAgent(agent), confirm, process.env.QUIXIMIND_PROJECT_ID),
    );
  } finally {
    await bridge.close();
  }
}
