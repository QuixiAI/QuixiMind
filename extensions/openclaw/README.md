# QuixiMind for OpenClaw

This optional memory-slot plugin targets the public OpenClaw 2026.12.14 SDK. Install a matching QuixiMind build and make `qm` available to the gateway. From this directory run `bun install --frozen-lockfile`. Add this directory to the gateway's plugin load paths, allow `quiximind` if you use an allowlist, and select it in the memory slot. Merge these settings with your existing configuration.

```json
{
  "plugins": {
    "load": { "paths": ["/absolute/path/to/QuixiMind/extensions/openclaw"] },
    "slots": { "memory": "quiximind" },
    "entries": {
      "quiximind": {
        "enabled": true,
        "config": {
          "command": "/absolute/path/to/qm",
          "autoRecall": true,
          "captureTranscript": false,
          "deepRecall": "off"
        }
      }
    }
  }
}
```

Each agent lazily starts one private `qm mcp` child. The default directory is `~/.quiximind/openclaw/<sha256(agentId)>/brain.pglite`. Set `dataDir` to change the parent directory. For a remote server, set `httpUrl` to its HTTPS origin and `tokenEnv` to the name of an environment variable holding its admin bearer token. Plain HTTP is restricted to loopback. Keep this privileged token in the gateway environment. Each request uses the agent's own namespace. Set `projectId` to pin one project or let the adapter use the first active host project key.

## Behavior

- Tools and prompt hooks require current, matching owner-private authority. Sandboxed, incognito, conversation-only and unauthorized requests are skipped. Automatic injection requires `memory_search` and skips the prompt hook when the active-memory plugin is explicitly enabled.
- `memory_search` and `memory_get` are explicit lookup tools. `memory_store` creates review-only notes. The native provider also exposes health, refresh and project or trigger candidates.
- Compaction delegates a single `memory_flush` call to the host model. The host supplies authority and a stable flush ID. The model can cite a trusted chunk or memory or give a short owner quote that the host verifies. Claims without evidence stay outside automatic recall. No transcript capture runs by default. Opting in records raw text from the last two messages at successful agent end. Raw turns require review.
- `deepRecall` accepts `off`, `auto` and `always`. Auto uses the context recommendation on sparse or historical questions. Allow the plugin to use the host's LLM completion capability if you enable this. The model receives the question and retrieved evidence. It can request up to three read-only lookups with an eight-second deadline. The adapter injects only retrieved records, limits combined context to roughly 3,000 tokens and falls back to ordinary context on failure. Reminders are text only.

## Import legacy notes

Stop the managed writer before importing. Use the same agent ID, `QM_COMMAND` and `QM_DATA_DIR` as the gateway. Optionally set `QUIXIMIND_PROJECT_ID`. Run `bun import.ts /path/to/workspace AGENT_ID` to preview `USER.md`, `MEMORY.md` and immediate `memory/*.md` files. Symlinks and files over 2 MB are skipped. Repeat with `--confirm FINGERPRINT`. A changed snapshot requires a new preview. Import never edits the workspace files.

To review or approve a local import, set `QUIXIMIND_DATA_DIR` to the agent's `brain.pglite` path and `QUIXIMIND_OWNER_ID` to the agent hash. Run `qm roots list --namespace oc-AGENT_HASH` and use `qm roots trust ROOT_HASH --namespace oc-AGENT_HASH` only after reviewing the notes. `qm roots untrust` reverses eligibility. Automatic folder approval is disabled.

## Tests

Run `bun test` here. Set `QM_TEST_BIN` to an absolute packaged `qm` path and `QUIXIMIND_EMBEDDING_URL=off` to include the two-agent MCP transport test. The test uses a simulated host and isolated real child processes.
