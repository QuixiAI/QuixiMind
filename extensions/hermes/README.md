# QuixiMind for Hermes

Install `qm` and put it on the agent's PATH. From the QuixiMind repository, use the Python environment that runs Hermes.

```sh
python -m pip install ./extensions/hermes
hermes memory setup
```

Choose `quiximind` as the external provider. Hermes continues to own `MEMORY.md` and `USER.md`. The plugin uses the `hermes_agent.memory_providers` entry point. Its static prompt contains guidance only. It requests fresh cited context on each nontrivial turn and skips standing profile injection to avoid duplicating the built-in store. Successful native edits are mirrored as review-only records. Replace and remove require the full previous entry from Hermes.

## Storage and privacy

The local default starts `qm mcp` and stores data in `$HERMES_HOME/quiximind/<owner>/brain.pglite`. The owner hash depends on the resolved profile path, agent identity, user and chat. Each instance uses a separate connection. A local directory supports one writer. For concurrent clients, configure `http_url` and the profile secret `QUIXIMIND_TOKEN` for an admin host endpoint. Use HTTPS or loopback HTTP. Never put the bearer token in `provider.json`.

The provider handles primary local CLI, GUI, desktop, TUI and ACP sessions and identified private gateway DMs. It skips unrecognized audiences, bots, group chats, incognito sessions and non-primary contexts. A compression boundary preserves the search lineage. A reset starts a new conversation. The pre-compression hook is best effort. It does not certify a durable Hermes v2 checkpoint.

The following settings in `$HERMES_HOME/quiximind/provider.json` are optional.

```json
{
  "command": "qm",
  "capture": false,
  "learning": false,
  "interval": 10,
  "limit": 6,
  "policy": "trusted",
  "rewrite": false
}
```

- `capture` archives completed user and assistant turns and enables `quiximind_sessions`. Ordinary context excludes unreviewed transcripts.
- `learning` sends bounded owner text to the configured Hermes background review model. It keeps only exact owner excerpts and skips a turn with a native memory commit. `interval` and `limit` bound the cadence and number of reviews. Session end and compression can trigger an early review.
- `policy` accepts `trusted`, `always` for human review of every generated change, or `manual` to disable automatic capture of facts.
- `rewrite` allows the Hermes query rewriter to prepare an alternative for ambiguous prompts. It never replaces the original search. Host models may be remote and incur charges.

Stop the writer before local review. Select the directory for the active profile and substitute its hash for `OWNER`.

```sh
export QUIXIMIND_OWNER_ID=OWNER
export QUIXIMIND_DATA_DIR="$HERMES_HOME/quiximind/$QUIXIMIND_OWNER_ID/brain.pglite"
qm memory status --global --namespace "hermes-$QUIXIMIND_OWNER_ID"
qm memory pending --global --namespace "hermes-$QUIXIMIND_OWNER_ID"
```

Use `--project NAME` in place of `--global` when the plugin has a `project` setting. HTTP clients can use `POST /memory` with an admin token and the matching namespace and project.

## Integration tests

The development checks used Hermes commit `5b65d74cc6a5ae49e7a063126c0c5c793f9a845b`. In a Hermes environment with this package installed and the matching packaged `qm` on PATH, run the following from the repository root.

```sh
export QUIXIMIND_EMBEDDING_URL=off
python extensions/hermes/test_provider.py
python extensions/hermes/bench_sessions.py ~/gbrain/test/fixtures/longmemeval-{mini,nightly}.jsonl
```

Both use temporary profiles. The benchmark compares the Hermes native `session_search` tool with the explicit QuixiMind `sessions discover` operation. Its fixture loader uses the pinned Hermes `SessionDB` compatibility API. This benchmark needs updating when Hermes removes that API.
