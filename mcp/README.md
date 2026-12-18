# QuixiMind MCP Server & `embeddinggemma.c` Worker

First-party thin MCP adapter for QuixiMind.

**Design invariant:** Zero cognitive logic lives here. Every memory operation, hybrid RRF ranker, belief revision, relational subgraph traversal, and RLS policy lives in [`../sql/`](../sql/). This package handles only:
1. MCP stdio transport & Zod input validation
2. Per-request tenant binding (`SELECT mind.set_tenant($1, true)`) as `quiximind_app`
3. Optional local embeddings via **[QuixiAI/embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c)** (automatically managed EmbeddingGemma 2 sidecar, 768 dimensions) — gracefully falling back to keyless lexical + alias + graph recall when offline.

## Setup

The [full installer](../README.md#quickstart) includes the runtime, database assets and native embedding engine. Use `qm mcp` to start the installed server. For clients without your shell PATH, replace `qm` with the absolute path printed by the installer.

```json
{
  "mcpServers": {
    "quiximind": { "command": "qm", "args": ["mcp"] }
  }
}
```

For development, run these commands from `mcp/`. The optional `setup` step prepares the cache before a client connects.

```sh
bun install --frozen-lockfile
bun run setup
bun run start
```

Both paths use embedded PGlite by default. Set `DATABASE_URL` to switch to an initialized PostgreSQL database.

### Text and image embeddings

QuixiMind defaults to `QUIXIMIND_EMBEDDING_MODEL=embeddinggemma-2`. It follows [Google’s model card](https://huggingface.co/google/embeddinggemma-2) and [prompt configuration](https://huggingface.co/google/embeddinggemma-2/blob/main/config_sentence_transformers.json). Search uses `task: search result | query: …`. Explicit code searches use `task: code retrieval | query: …`. Documents use `title: … | text: …` with `none` for missing titles. Only text receives a prompt, including in mixed queries. Text and images use the same `embedding vector(768)` column.

The MCP and HTTP servers and queue worker automatically launch one local [embeddinggemma.c](https://github.com/QuixiAI/embeddinggemma.c) child per process. Search, ingestion and hybrid benchmarks start it when they need a vector. Use `--no-embed` to skip startup during import. Each sidecar binds to its own OS-selected port on `127.0.0.1`. Its address and PID go to stderr. QuixiMind checks the loaded profile before use, restarts a crashed sidecar on the next request, and stops its own child on normal exit or termination.

The installer runs `qm setup` before replacing the existing program. The managed default downloads [the text model and projector](https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/tree/bfcd298762cc34d0357ece5ebdd31791a3a374d8) with curl to a revision-specific directory under `~/.quiximind/models/`. Each download is staged and SHA-256 verified. Setup starts the server, tests both modalities, then exits. Missing or truncated managed files are fetched again on the next launch.

The source runtime looks for a built engine in `~/embeddinggemma.c/build`. When absent, it fetches the pinned source and builds into `~/.quiximind/engine/` using tar, Make and a C compiler. Apple Silicon builds prefer Metal if the toolchain is available. A CPU build works without Metal.

| Environment variable | Behavior |
| --- | --- |
| `QUIXIMIND_EMBEDDING_URL` | Unset or `auto` starts a sidecar. An explicit URL uses an independently managed server. `off` disables embeddings. |
| `QUIXIMIND_EMBEDDING_HOME` | Override the directory containing `build/` and `model/`. |
| `QUIXIMIND_EMBEDDING_BIN` | Override the executable, for example to use a CUDA build. |
| `QUIXIMIND_EMBEDDING_MODEL` | Defaults to `embeddinggemma-2`. For text only, `embeddinggemma-300m` loads `model/embeddinggemma-300M-qat-Q4_0.gguf`. |

Remove any old fixed URL from your shell, `.env.local` or MCP client configuration to enable managed startup. When local startup fails, MCP and HTTP log the reason and continue with lexical and graph search. Explicit embedding operations require a working endpoint. MCP and HTTP only compare vectors with the configured model label. Other sources remain searchable by their words and links. Direct SQL callers can pass `embedding_model` in the options.

### Ingest a Markdown, code or image folder

Walks files, parses YAML frontmatter (`title`, `aliases`, `tags`), chunks by Markdown headings with exact `line_start`/`line_end`, extracts `[[wikilinks]]` and relative Markdown links into `mind.edges`, and skips unchanged files by `content_hash`:

```bash
bun run ingest /path/to/notes --tenant default --namespace wiki
bun run ingest /path/to/notes --tenant default --namespace wiki --no-embed  # metadata and lexical search
```

Rerunning the same import with embedding enabled fills missing vectors and updates vectors from a different model on matching, unchanged chunks and reports `embeddings_backfilled`. This preserves chunk IDs and skips jobs a worker has already claimed. Use `--force` only if you want to replace existing chunks, for example after changing the chunker. Explicit `--embed` requires an enabled endpoint. For inputs above the local model's token limit, the client splits the input and pools the vectors while keeping the original chunk and its line spans.

### Image search

Run these commands from `mcp/`. They use the configured embedding server and database. The image file stays at its original location. QuixiMind sends the bytes to the configured model endpoint and stores the source URI, MIME type, byte count, SHA-256, caption or fallback description, and vector. A sidecar named `photo.jpg.txt` supplies the searchable caption for `photo.jpg`. The vector comes from the pixels alone.

```sh
bun run ingest /path/to/photos
bun run search "red bicycle" --modality image
bun run search --image /path/to/example.jpg --modality text
bun run search "similar shape" --image /path/to/example.jpg --modality image
```

Omit `--modality` to search both text and images. Use `--namespace`, `--tenant` and `--owner` to select the same collection at import and search. With `--no-embed` the importer indexes captions and metadata only. Rerun with `--embed` to add visual search. PNG, JPEG, BMP and binary PGM/PPM are supported up to 11 MiB per image and the server's 16 megapixel limit. GIF, WebP and SVG imports keep metadata and captions only.

| Task | MCP tool and arguments | Bearer-authenticated HTTP |
| --- | --- | --- |
| Add an image | `ingest_image` with `uri`, `image_base64` and optional `caption`, `namespace` | `POST /ingest-image` with the same JSON fields |
| Find images by text | `search_sources` with `query` and `modality: "image"` | `GET /search-sources?q=red%20bicycle&modality=image` |
| Search using an image | `search_sources` with `image_base64`, optional `query` and optional `modality` | `POST /search-sources?modality=image` with `image_base64` and optional `query` in JSON |

Use raw padded base64 without a data URL prefix. HTTP search filters such as `namespace` and `limit` go in the URL for both methods. Image ingestion requires write access. Image queries require the model to be available. Text-only cross-encoders are bypassed for image queries and result sets containing images.

### Search and automatic context

Both `search_sources` and `recall` accept `local_rerank` (default true) and `context` (default false). The former runs entirely in SQL. Set `QUIXIMIND_RERANK_URL=off` to disable the optional external cross-encoder even if a provider key is present. To limit automatic context, set `context` to true and pass the URIs already used in the conversation to `search_sources` as `seen_uris`. An empty result means to skip injection.

| Operation | MCP arguments | HTTP GET query | Rust CLI flags |
| --- | --- | --- | --- |
| Filter automatic context | `{"context":true}` | `context=true` | `--context` |
| Skip local rescoring | `{"local_rerank":false}` | `local_rerank=false` | `--no-local-rerank` |
| Skip an already supplied source | `{"seen_uris":["org/a"]}` | `seen_uri=org%2Fa` | `--seen-uri org/a` |
| Follow source links | `{"relation_path":["-FOUNDED","+WORKS_AT"]}` | `step=-FOUNDED&step=%2BWORKS_AT` | `--step=-FOUNDED --step=+WORKS_AT` |

Use HTTP `/search-sources?q=...` or `/recall?q=...`. The last two options apply to source search only. For example, the following CLI query finds the employers of North Star's founders.

```sh
qm search-sources 'North Star' --step=-FOUNDED --step=+WORKS_AT
```

Embedded PGlite applies the SQL bundle on the next open. For PostgreSQL, apply the updated SQL as the database owner or rebuild the CLI before running `qm init-db`.

### Run the background `embeddinggemma.c` queue worker (optional)

Drains `mind.embedding_queue` across all tenants using the narrow `quiximind_worker` role:

```bash
export WORKER_DATABASE_URL="postgres://quiximind_worker:quiximind_worker@127.0.0.1:5439/quiximind"
bun run worker          # continuous polling
bun run worker -- --once # drain once and exit
```
