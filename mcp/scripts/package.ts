// Build the same native bundle for GitHub releases and local source installs.
import { copyFile, cp, mkdir } from "node:fs/promises";
import { join, resolve } from "node:path";
import { buildEngine } from "../src/assets.js";

const root = resolve(import.meta.dir, "../..");
const dest = resolve(process.argv[2] || "dist/package");
const runtime = join(dest, "quiximind");
const ext = process.platform === "win32" ? ".exe" : "";

async function run(cwd: string, cmd: string[]) {
  const proc = Bun.spawn(cmd, { cwd, stdout: "inherit", stderr: "inherit" });
  if (await proc.exited) throw new Error(`Failed to run ${cmd.join(" ")}`);
}

await mkdir(runtime, { recursive: true });
await run(join(root, "cli"), ["cargo", "build", "--release", "--locked"]);
await run(join(root, "ui"), ["cargo", "build", "--release", "--locked"]);
await copyFile(join(root, "ui/target/release/qm-ui" + ext), join(runtime, "qm-ui" + ext));
await copyFile(join(root, "cli/target/release/qm" + ext), join(dest, "qm" + ext));
await run(join(root, "mcp"), [
  process.execPath,
  "build",
  "src/runtime.ts",
  "--compile",
  "--define",
  "QM_PACKAGED=true",
  "--no-compile-autoload-dotenv",
  "--no-compile-autoload-bunfig",
  "--outfile",
  join(runtime, "qm-runtime" + ext),
]);
await cp(join(root, "sql"), join(runtime, "sql"), { recursive: true });
const pglite = join(root, "mcp/node_modules/@electric-sql/pglite");
for (const file of ["pglite.data", "pglite.wasm", "vector.tar.gz", "pg_trgm.tar.gz"]) {
  await copyFile(join(pglite, "dist", file), join(runtime, file));
}
await copyFile(join(pglite, "LICENSE"), join(runtime, "pglite-LICENSE"));
await copyFile(join(root, "LICENSE"), join(runtime, "LICENSE"));
if (process.platform === "darwin" && process.arch === "arm64") {
  const proc = Bun.spawn(
    [
      "xcrun",
      "swiftc",
      "-target",
      "arm64-apple-macosx13.0",
      "-parse-as-library",
      "-O",
      join(root, "ui/AppleModel.swift"),
      "-o",
      join(runtime, "qm-apple-model"),
    ],
    { stdout: "inherit", stderr: "inherit" },
  );
  if (await proc.exited)
    console.warn("Optional Apple model unavailable. Local HTTP and memory search still work.");
}
await buildEngine(runtime);
