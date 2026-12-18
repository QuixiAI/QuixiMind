# Retrieval benchmarks

The two engines ran locally on the same machine with Bun. QuixiMind used PGlite 0.3.16 and GBrain used its pinned PGlite 0.4.3. GBrain's checkout was [adab26263d](https://github.com/garrytan/gbrain/tree/adab26263d7c75dc51a18ec449bb35600bdf4903). QuixiMind used the working tree based on `4b2c02f`.

These tests measure retrieval without an LLM reader or judge. The memory tests count a question as an **all** hit when every required session appears in the first five results. An **any** hit needs at least one required session. GBrain ranks chunks and deduplicates the first five. QuixiMind returns up to five distinct sources, one per session.

## Hierarchical ingestion and search performance

The code suite used 4,983 GBrain files and 30 keyless queries. Hierarchical ingestion produced 91,162 passages. It also changed passage boundaries, so the comparison with v0.3.0 measures the combined changes.

| PGlite code retrieval | v0.3.0 | Hierarchical | Optimized hierarchical |
| --- | ---: | ---: | ---: |
| Questions meeting the recall threshold @ 5 | 8/30 | 10/30 | 10/30 |
| Mean precision @ 5 | 19.1% | 21.2% | 21.2% |

Each engine returned the same ordered top-five files before and after the SQL optimization on every question. Timings below cover the 30 search calls and exclude ingestion.

| Keyless search | Before | After | Median before | Median after |
| --- | ---: | ---: | ---: | ---: |
| PGlite | 34.01 s | 2.05 s | 499 ms | 44 ms |
| PostgreSQL 16 | 32.32 s | 16.84 s | 990 ms | 560 ms |

PGlite used the standard in-memory benchmark. The PostgreSQL comparison ran the same queries with the app role on a preloaded pgvector database with row-level security and query profiling enabled. A separate standard run on a fresh PostgreSQL import finished the searches in 20.12 seconds with the same rankings. Compare within each row. Different database settings and concurrent work can affect timings.

On PGlite, EmbeddingGemma 2 retained 38/38 first-place relational hits and all required sessions in the top five for 5/5 mini and 10/10 nightly questions. Those small fixtures do not measure the usefulness of neighboring passages.

## After relevance gating, local reranking, multi-hop and code search

All full QuixiMind runs below used the local SQL ranker. To isolate the retrieval changes, the full hybrid runs kept the prior 300M Q4 model and its legacy prompts. GBrain numbers come from the earlier keyless run on the same fixtures. The hybrid column has no corresponding GBrain hybrid run.

| Measure | GBrain keyless | QuixiMind keyless | QuixiMind hybrid (300M) |
| --- | ---: | ---: | ---: |
| LongMemEval-S all @ 5 | 50/470 | 63/470 | 439/470 |
| LongMemEval-S any @ 5 | 96/470 | 131/470 | 466/470 |
| LoCoMo dev all @ 5 | 147/464 | 156/464 | 364/464 |
| LoCoMo dev any @ 5 | 174/464 | 187/464 | 409/464 |
| Mini / nightly all @ 5 | 4/5, 3/10 | 4/5, 3/10 | 5/5, 10/10 |
| NamedThing hit @ 1 | 12/12 | 10/12 | 11/12 |
| Relational mean recall @ 10 | 100% | 100% | 100% |
| Code questions reaching the recall threshold @ 5 | 6/30 | 8/30 | 8/30 |
| Code mean precision @ 5 | 12.8% | 19.1% | 11.3% |
| BrainBench relevant turns with a hit | 62/62 | 62/62 | 62/62 |
| BrainBench unwanted retrievals | 0/87 | 0/87 | 0/87 |
| BrainBench required pages retrieved | 96/96 | 79/96 | 79/96 |

BrainBench uses `--context`, passing previously supplied URIs and limiting QuixiMind to three pages per turn. Raising that cap to 10 recovered 96/96 pages at 100% precision for both QuixiMind runs. GBrain used its OpenClaw integration. The gate was developed on these fixtures. Use ordinary search for explicit requests where weaker matches may help.

On the 71 multi-hop LoCoMo questions, hybrid all @ 5 went from 24 to 26 and any @ 5 went from 66 to 65. Source traversal requires actual typed links. Code search uses syntax heuristics and produced 67,489 chunks from 4,983 files. Both modes still miss most of the code questions. The hybrid run scored lower precision than keyless despite reaching the same number of thresholds.

## EmbeddingGemma 2 and 300M with model prompts

The new default is EmbeddingGemma 2. Both native profiles ran locally on Metal with their search and document prompts and 768 dimensions. The quantizations differ. The samples are deterministic and too small to establish a general text retrieval winner.

| Measure | 300M Q4 | EmbeddingGemma 2 Q8 |
| --- | ---: | ---: |
| LongMemEval-S all @ 5, every tenth question (46 scored) | 42/46 | 40/46 |
| LoCoMo dev all @ 5, every fifth question | 79/93 | 78/93 |
| Mini / nightly all @ 5 | 5/5, 10/10 | 5/5, 10/10 |
| NamedThing hit @ 1 | 11/12 | 11/12 |
| Relational hit @ 1 | 38/38 | 38/38 |

A separate cosine comparison used one vector per file from its path, symbols and opening text. Both profiles reached the threshold on 4/30 code questions. That experiment omits chunking and SQL ranking. With `--context --context-limit=10` on the final schema, EmbeddingGemma 2 passed 149/149 BrainBench turns, retrieved 96/96 required pages and retained 38/38 first-place relational hits. No full EmbeddingGemma 2 code or memory run is included.

## Earlier QuixiMind run after the source search and vector fixes

**Relational mean recall @ 10 rose from 0% to 100% even with embeddings disabled.** All 38 questions had a correct result in first place on both PGlite and PostgreSQL 16, in both keyless and hybrid mode. The earlier search ignored source links. The new search follows explicit edges when it recognizes a relationship question. This is a development regression test on a known fixture with 19 pages. It does not measure extraction of relationships from prose or arbitrary paraphrases.

The hybrid run used Bun 1.3.14 and local `embeddinggemma:300m-qat-q4_0` with 768 dimensions, the ingestor's title and chunk text, and separate document and query prefixes. The adapter checks vector validity and records embedded chunk and query counts. No reranker ran. The GBrain comparison below is keyless only.

| Benchmark | Metric | QuixiMind hybrid |
| --- | --- | ---: |
| LongMemEval-S | All @ 5 | 434/470 (92.3%) |
| LongMemEval-S | Any @ 5 | 465/470 (98.9%) |
| LoCoMo dev | All @ 5 | 361/464 (77.8%) |
| LoCoMo dev | Any @ 5 | 409/464 (88.1%) |
| LongMemEval mini / nightly | All @ 5 | 5/5 and 10/10 |
| NamedThing | Hit @ 1 | 11/12 |
| Relational | Mean recall @ 10 | 100% |
| Code retrieval | Questions meeting their recall threshold @ 5 | 6/30 (20.0%) |
| Code retrieval | Mean precision @ 5 | 9.3% |
| BrainBench know-to-ask | Positive turns with a relevant result | 62/62 |
| BrainBench know-to-ask | Unwanted retrievals on quiet turns | 87/87 |
| BrainBench push | Required pages retrieved | 80/96 |
| BrainBench push | Precision | 49.1% |

The full LongMemEval-S run embedded 150,267 chunks and 500 queries. LoCoMo dev embedded 35,032 chunks and 464 queries. Both matched the data hashes and question order of the keyless runs. For the 71 multi-hop LoCoMo queries, hybrid search found at least one required session on 66 but all required sessions on only 24.

**Returning the nearest pages on every turn is a poor automatic context policy.** Raw hybrid search returned pages on all 87 quiet turns. It also missed NamedThing's negative case. The benchmark passes the top results straight to the scorer without an abstention policy.

**Code retrieval had mixed results.** All 61,355 chunks and 30 queries were embedded. Two more questions reached their recall threshold than in the keyless baseline, but mean precision fell by four percentage points.

## Earlier keyless baseline for both engines

These runs include the temporal and lexical tie fixes and predate typed source traversal. The historical 0% below is preserved for comparison. Repeating the relational run on the current tree gives 100%.

| Benchmark | Metric | QuixiMind | GBrain |
| --- | --- | ---: | ---: |
| LongMemEval-S | All @ 5 | 40/470 (8.5%) | 50/470 (10.6%) |
| LongMemEval-S | Any @ 5 | 84/470 (17.9%) | 96/470 (20.4%) |
| LoCoMo dev | All @ 5 | 133/464 (28.7%) | 147/464 (31.7%) |
| LoCoMo dev | Any @ 5 | 158/464 (34.1%) | 174/464 (37.5%) |
| LongMemEval mini / nightly | All @ 5 | 4/5 and 3/10 | 4/5 and 3/10 |
| NamedThing | Hit @ 1 | 10/12 | 12/12 |
| Relational | Mean recall @ 10 | 0% | 100% |
| Code retrieval | Questions meeting their recall threshold @ 5 | 4/30 (13.3%) | 6/30 (20.0%) |
| Code retrieval | Mean precision @ 5 | 13.3% | 12.8% |
| BrainBench know-to-ask | Positive turns with a relevant result | 8/62 | 62/62 |
| BrainBench know-to-ask | Unwanted retrievals on quiet turns | 0/87 | 0/87 |
| BrainBench push | Required pages retrieved | 8/96 | 96/96 |

In keyless mode, QuixiMind returned no source on 380 of 470 scored LongMemEval-S questions and 289 of 464 LoCoMo questions. The full-text path generally requires the search terms to occur together in one chunk.

| Search latency, p50 / p95 | QuixiMind | GBrain |
| --- | ---: | ---: |
| LongMemEval-S | 5.4 / 7.6 ms | 5.1 / 7.7 ms |
| LoCoMo dev | 2.1 / 3.6 ms | 3.2 / 5.5 ms |

These timings cover the search call across all questions, including abstentions and empty results. They exclude ingestion. Other benchmarks were running on the same machine, so treat them as diagnostics.

## How to interpret the earlier comparison

- **LongMemEval-S** used all 500 questions. GBrain's scoring convention excludes 30 abstentions. LoCoMo used the three development conversations `conv-44`, `conv-47` and `conv-48`. GBrain's converter excluded 123 adversarial questions. Both systems used the same question IDs in the same order. The adapter uses GBrain's opaque session IDs, page renderer and recall scorer. Each question gets an isolated haystack.
- **NamedThing** includes one negative query. Both systems correctly avoided the forbidden pages. QuixiMind missed both concept paraphrases. During initial testing, tied matches caused three failures in eight repetitions of the title gate. After adding the title and URI tie-break, the gate passed eight out of eight times. This is a regression fixture used during development.
- **Relational** uses the same 19 pages, typed edges and 38 questions. GBrain's relational search was enabled. QuixiMind stores links with `mind.link` and searches through `mind.search_sources` without explicit `mind.subgraph` calls.
- **BrainBench** uses its two read-only suites with holdouts excluded. QuixiMind maps each source to a namespace and sends the current user turn directly to source search, taking up to three pages. GBrain uses its OpenClaw integration with entity detection and prior-context suppression. The comparison measures different retrieval behaviors. Both scored 100% push precision, with very different coverage.
- **Code retrieval** uses GBrain's 30 baseline questions and the supported code files under `src/`. Each engine indexes the source with its own chunker and receives the human query. No expected symbol or path goes into the search. The reference adapter maps GBrain's flattened slugs back to the paths returned at import. The fixture still names one missing expected file, `src/core/search/intent.ts`. Its scoring rules were kept unchanged.
  Both importers received 4,983 files. QuixiMind produced 61,355 chunks. GBrain produced 4,982 distinct page IDs because `src/commands/jobs-watch.ts` and `src/commands/jobs/watch.ts` share a slug.

## Reproduce

Run from `mcp/` with Bun. The two public data files stay outside the repository. The [LongMemEval-S cleaned file](https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned) had SHA-256 `d6f21ea9d60a0d56f34a05b609c79c88a451d2ae03597821ea3d5a9678c3a442`. The [pinned LoCoMo file](https://github.com/snap-research/locomo/blob/3eb6f2c585f5e1699204e3c3bdf7adc5c28cb376/data/locomo10.json) had SHA-256 `79fa87e90f04081343b8c8debecb80a9a6842b76a7aa537dc9fdf651ea698ff4`.

```sh
bun install --frozen-lockfile
export GBRAIN_ROOT="$HOME/gbrain"
export DATA="$(mktemp -d)"
curl -fLsS https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/main/longmemeval_s_cleaned.json -o "$DATA/long.json"
curl -fLsS https://raw.githubusercontent.com/snap-research/locomo/3eb6f2c585f5e1699204e3c3bdf7adc5c28cb376/data/locomo10.json -o "$DATA/locomo.json"
bun bench/gbrain.mjs longmemeval "$DATA/long.json" > "$DATA/qm-long.json"
bun bench/gbrain.mjs locomo "$DATA/locomo.json" > "$DATA/qm-locomo.json"
for suite in mini nightly namedthing relational brainbench code; do
  bun bench/gbrain.mjs "$suite" > "$DATA/qm-$suite.json"
done
```

For hybrid runs, append `--embed` to launch [the selected profile as a sidecar](../README.md#text-and-image-embeddings). Use `--stride=10` for the LongMemEval sample and `--stride=5` for the LoCoMo sample. Select `QUIXIMIND_EMBEDDING_MODEL=embeddinggemma-300m` for the native 300M comparison. Reproducing the older hybrid runs requires the 300M server and `QUIXIMIND_EMBEDDING_MODEL=embeddinggemma:300m-qat-q4_0`. For that legacy alias, set `QUIXIMIND_EMBEDDING_URL` to the corresponding external server. Use `--no-local-rerank` to disable SQL reranking.

```sh
bun bench/gbrain.mjs brainbench --embed --context --context-limit=10 > "$DATA/brainbench-context.json"
bun bench/gbrain.mjs longmemeval "$DATA/long.json" --embed > "$DATA/hybrid-long.json"
bun bench/gbrain.mjs locomo "$DATA/locomo.json" --embed > "$DATA/hybrid-locomo.json"
for suite in mini nightly namedthing relational brainbench code; do
  bun bench/gbrain.mjs "$suite" --embed > "$DATA/hybrid-$suite.json"
done
```

The QuixiMind adapter defaults to in-memory PGlite. Set `QM_BENCH_URL` to use a disposable initialized PostgreSQL database with the application role. Fixtures roll back after each test. Large imports still consume disk and advance sequences.

For the reference runs, use an isolated checkout of GBrain at the revision above with its locked dependencies installed. Run these commands from `mcp/` with `GBRAIN_ROOT` and `DATA` set as above.

```sh
for suite in namedthing relational code; do
  bun bench/reference.mjs "$suite" > "$DATA/g-$suite.json"
done
cd "$GBRAIN_ROOT"
bun scripts/locomo-to-longmemeval.ts --input "$DATA/locomo.json" --conversations conv-44,conv-47,conv-48 --output "$DATA/dev.json"
for dataset in "$DATA/long.json" "$DATA/dev.json" test/fixtures/longmemeval-{mini,nightly}.jsonl; do
  bun src/cli.ts eval longmemeval "$dataset" --retrieval-only --keyword-only --top-k 5 --output "$DATA/g-$(basename "$dataset").jsonl"
done
bun src/cli.ts eval brainbench --suite know-to-ask,push --harness openclaw --out "$DATA/g-brainbench.json"
```

## Automatic memory regression checks

The December 18 development pass used EmbeddingGemma 2 with the supplied GBrain fixtures. PGlite and PostgreSQL 16 both returned 38/38 first-place relational hits, all required sessions for 5/5 mini and 10/10 nightly questions, and zero BrainBench failures across 149 turns and 96 push cases. BrainBench used `--context --context-limit=10`. This exercises automatic source selection. The combined context budget, provenance and reminder behavior have separate integration tests.

The larger keyless development samples retrieved all required sessions in 30/93 scored LoCoMo questions (stride 5) and 4/46 scored LongMemEval questions (stride 10). At least one required session appeared for 32/93 and 12/46 respectively. The small hybrid fixtures do not establish comparable accuracy on these larger datasets.

For a matched keyless component comparison, point `OPENCLAW_ROOT` at the OpenClaw checkout and `GBRAIN_ROOT` at GBrain. The adapter reads both checkouts without installing into them.

```sh
for suite in mini nightly; do
  bun bench/gbrain.mjs "$suite"
  bun bench/openclaw.mjs "$suite"
done
```

| All required sessions at five | Mini | Nightly |
| --- | ---: | ---: |
| QuixiMind keyless | 4/5 | 3/10 |
| OpenClaw components with SQLite FTS5 | 5/5 | 10/10 |
| QuixiMind hybrid | 5/5 | 10/10 |

The OpenClaw adapter uses the checkout's Markdown chunker (400 tokens, 80 overlap), keyword plan, BM25 score conversion and MMR (0.7) with a 50-row SQLite FTS5 pool. It uses the same GBrain session mapping and scorer as QuixiMind. This isolates retrieval components and omits gateway behavior, native provider orchestration and answer generation. No host-model quality score was measured. Deep-recall tests use a scripted planner for control flow and citation checks.

In the same development pass, the keyless code suite covered 4,983 files, 91,162 leaf chunks and 30 questions. Both engines answered 10/30 at 21.2% mean precision at five. The 30 calls took 2.47 seconds on embedded PGlite and 18.03 seconds on a preloaded PostgreSQL 16 database under the app role with RLS enabled. Both returned the same top-five sets. The two sync files in `blast-001` traded positions between engines. Timings exclude ingestion and vary with server settings and system load.

### Hermes integration development checks

The December 18 follow-up used the same hybrid retrieval flags on PGlite and PostgreSQL 16. Both returned 38/38 relational first hits, 5/5 mini and 10/10 nightly. BrainBench returned 146/149 turns and 93/96 required pages at 100% push precision. Automatic context suppressed three adversarial passages containing an explicit instruction override (`gen-adv-004`, `009` and `014`). Explicit source lookup remains available. The code run answered 10/30 with mean precision 0.2122 on both engines. The sampled lexical PGlite runs found all required sessions on 30/93 LoCoMo questions (stride 5) and 4/46 LongMemEval questions (stride 10).

The [matched session test](../../extensions/hermes/bench_sessions.py) pools all 29 mini and nightly sessions, with embeddings off and no model calls. QuixiMind found every required session in the first five results for 15/15 questions, Hermes for 13/15. This is a development check. We used these examples to improve free-text ranking after an initial 5/15 result. It does not measure generated answers or general memory quality.
