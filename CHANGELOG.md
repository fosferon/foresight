# Changelog

All notable changes to this project are documented here. This project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.7] — 2026-12-31

### Fixed

- The Python ML worker's boot warmup (`preload_models: true`) now loads only
  the models the engine runs in Python. It loaded both the embedding model and
  the reranker whenever either one was a sentence-transformers module, so a
  deployment with a remote or Bumblebee embedder and the sentence-transformers
  reranker held an embedding model in memory that it never called. A worker
  started outside the supervisor still warms both, as before.

## [0.5.6] — 2026-12-31

### Fixed

- An authority started from the full-ML authority profile without `erlport`
  failed to boot on 0.5.5 ("capability preflight failed: optional dependency
  :erlport is not available"). The capability preflight held a fixed list for
  a deployment with HTTP, the repo, Oban and ML all enabled, and demanded
  `erlport`, `exla` and `tokenizers` whether or not the deployment ingested
  files or ran a Python model. 0.5.5 turned Oban on in that profile, so the
  list applied for the first time. The preflight now derives every required
  optional dependency from what the configuration enables: `erlport` only for
  file ingestion or a Python embedder or reranker, the Bumblebee stack only for
  a Bumblebee model.

## [0.5.5] — 2026-12-30

### Fixed

- An authority started from the full-ML authority profile now runs its own Oban
  instance. It ran without one, so every async request (an async retain, a
  file retain, consolidation, mental-model refresh, webhook delivery, bank
  migration) answered 503 "failed to enqueue". The instance elects a leader
  through the database, prunes finished jobs after seven days and rescues jobs
  a restart left executing. Set `FORESIGHT_OBAN=0` for a process that only needs
  synchronous calls; the bundled evaluation and benchmark scripts do so by
  default, so their runs behave as before. A bank with `auto_consolidate` on
  now gets its consolidation runs after a retain.
- `Foresight.Supervisor` starts Oban after the repos and the usage-log writer,
  so on shutdown Oban stops first: jobs still running in its grace period can
  reach the database and record their usage.

### Added

- `FORESIGHT_REPO_POOL_SIZE` sets the full-ML authority's repo pool (default
  10), which requests and background jobs share.

## [0.5.4] — 2026-12-30

One new tenant migration ships, `20261229120000` (run
`Foresight.Migrations.install/2` and re-provision or reconcile Mode C tenants as
usual). A host that implements `Foresight.Backend` or the storage behaviour itself
adds the new `list_usage_log/3` callback.

### Added

- Foresight keeps its own durable usage log. Every chargeable call (LLM call or
  remote embedding) is now also written as a row in a new `usage_log` table, so
  the record no longer depends on a host listening to the
  `[:foresight, :usage, :call]` event. Rows live where the bank lives, as
  `audit_log` rows do: a Mode C tenant's banks log into that tenant's schema,
  everything else (including calls made outside any scoped operation) into the
  default schema. The rows are written by a writer process that
  `Foresight.Supervisor` starts when the repo is enabled; it batches inserts,
  writes outside the caller's transaction (an operation that rolls back still
  logs the tokens it spent), flushes on a short interval and on shutdown, and
  logs and drops a batch it cannot write. When inserts fall behind, the writer
  holds at most `max_queue` waiting rows (10 000 by default) and drops new ones
  beyond that. Every dropped row is reported with the
  `[:foresight, :usage, :log_dropped]` telemetry event. Without the writer (no repo, the Noop
  backend) charging is unchanged. A writer started under a host's own name
  (`runtime_names[:usage_log]`) receives the charges too. When a bank migrates
  to another schema, its usage rows stay where the calls were made.
- `Foresight.list_usage_log/3` and `GET /v1/default/banks/:bank_id/usage-log`
  list a bank's rows, newest first, filtered by `operation`, `origin`, `job`,
  `start_date` and `end_date`, with `limit` and `offset`. The response carries
  `"totals"` for the whole filtered set: input, output and total tokens over the
  successful calls, the call count and the failed-call count.

## [0.5.3] — 2026-12-28

### Fixed

- Background jobs now run with the engine's settings, exactly as a synchronous
  call does. An async retain (`"async" => true`) used to run without the
  engine's `retain_extraction_mode`, so it made no extraction call and stored
  each item as it came; it now extracts atomic facts like a synchronous retain.
  Consolidation run by a job (including auto-consolidation after a retain) now
  gets `consolidation_provider_opts` and `sleep_ms`, a mental-model refresh run
  by a job gets the `reflect_*` settings, and all three use the engine's
  `oban_name` when they enqueue follow-up work.
- With no `oban_name` in the engine config, the engine now uses the top-level
  `config :foresight, oban_name: ...` when it is set, rather than the library's
  own Oban instance. Synchronous calls and jobs now enqueue on the same Oban
  instance the queue adapter would pick for itself.

### Changed

- With no `llm:` in the engine config, the retain and mental-model refresh jobs
  now default to the Noop LLM adapter, as synchronous calls always have,
  instead of the LlmCore adapter.

## [0.5.2] — 2026-12-26

### Added

- Every chargeable call (LLM or remote embedding) now emits a
  `[:foresight, :usage, :call]` telemetry event with its token counts and its
  scope: operation, bank, tenant, mode, whether it served a request or
  background work, and the background job that started it. Work no caller waits
  for, such as consolidation run by a job, an async retain or a mental-model
  refresh, can now be metered by the host. `Foresight.Usage.event/0` returns the
  event name; the getting-started guide shows how to attach.
- Consolidation results and their audit rows carry `"usage"`, like retain and
  recall results.
- Each LLM usage entry records whose key the call carried: `"key_source"` is
  `"bank"`, `"server"`, `"caller"` (a key passed explicitly in the call's
  options) or `"none"` (the provider sends no key, such as Ollama).
- `engine: [provider_key_modes: %{MyProvider => :per_call | :keyless}]` tells
  Foresight how a provider of your own handles keys (see below). The built-in
  classification: OpenAI and Appliance send a per-call key, Ollama sends none,
  every other provider (llm_core's Native router, Anthropic) uses only its own
  configured credential.

### Changed

- A bank's own LLM settings now win over provider options a caller passes
  explicitly to reflect, as they already won over the server's configuration.
  Before, a caller's `provider_opts` were merged on top, so a caller's key could
  be sent to a base URL the bank had set.
- A bank that names its own `llm_provider` no longer inherits the server's base
  URL, model or key; it gets its own `llm_base_url` and `llm_model` if it sets
  them, and that provider's defaults otherwise.

### Fixed

- A bank's own LLM settings (`llm_api_key` and the other `llm_*` fields) now
  reach every LLM call the bank causes. Before, only reflect used them: retain's
  fact and entity extraction and consolidation always ran on the server's
  settings, so a host giving each tenant its own key had those calls billed to
  the server's key, or failing when the server had none. Extraction, entity
  extraction and consolidation use the bank's `llm_extract_*` settings, then its
  generic ones. Reflect's tool-calling loop and its answer check (`llm_judge_*`)
  follow the same rule.
- The server's credential is no longer used for an endpoint a bank chose. A bank
  that sets its own provider or base URL without a key used to be sent the
  server's key, or, through llm_core's fallback, the key in the service
  environment (`OPENAI_API_KEY`). Such a call is now refused before it is sent,
  with an `:authentication` error and a usage entry with status `"error"`,
  unless the provider sends no key at all.
- A bank's key on a provider that ignores per-call keys (the default Native
  router, Anthropic) is refused the same way, instead of running the call on the
  server's credential while the bank's key appears to pay. To use a bank's own
  key, configure a provider that takes one per call.

- Consolidation's merge calls were not counted anywhere: no ledger was open in
  the job that ran them, so their token counts were dropped.
- Reflect's tool-calling LLM calls were not added to the usage ledger.
- Usage ledgers nest. A ledger opened inside another, such as a recall run by
  reflect or a refresh inside consolidation, used to reset the outer one; its
  entries are now reported on its own result and also counted by the enclosing
  operation.

## [0.5.1] — 2026-12-23

### Fixed

- Recall and reflect against a bank with no memories no longer fail when the
  local Bumblebee reranker is configured. The reranker was handed an empty
  candidate list, and Bumblebee's tokenizer raises on an empty batch: recall
  returned 500 and reflect 503. It now returns no results without calling the
  model, as the sentence-transformers reranker already did.
- A retained item without a `context` is stored with a blank context, as
  Hindsight accepts it, instead of failing with a 500. A validation error
  inside the retain transaction is now returned as `invalid_request` (400)
  rather than raising.

## [0.5.0] — 2026-12-19

### Changed

- The optional local-ML dependencies move to their current releases: `nx` and
  `exla` `~> 1.1` (from `~> 0.12.0`) and `bumblebee` `~> 0.8.0` (from
  `~> 0.7.0`). An application that uses the local Bumblebee embedder, reranker
  or entailment verifier must update its own `nx`, `exla` and `bumblebee`
  entries to match.
- `pgvector` is now `~> 0.4.1` (from `~> 0.3.0`), the first release that accepts
  Nx 1.

### Removed

- `ortex` is no longer an optional dependency, and the local-Bumblebee preflight
  no longer requires it. Foresight never called it, and its latest release pins
  `nx ~> 0.6`, which blocks Nx 1. Remove `{:ortex, ...}` from your `mix.exs`
  unless you use it directly.

## [0.4.3] — 2026-11-15

### Fixed

- The entity-link upsert streams its rows, so peak memory is one chunk rather
  than every pair. Each statement was already bounded to 1,000 rows, but all of
  a unit's n(n-1)/2 link rows were built first and held for the length of the
  tenant write transaction: about 120 MB for a unit with 1,000 entities. Link
  weights are unchanged.
- Deleting memory units, directly, by deleting or replacing a document, or by
  clearing observations, takes back their entity co-occurrence weights with one
  statement per 1,000 pairs instead of one per pair, streaming the pairs as the
  upsert does. A unit with 1,000 entities issued about 500,000 updates inside
  the delete transaction. Links are still removed when their weight reaches
  zero.
- A retain batch or deletion that covers several memory units takes its
  entity-link row locks in one canonical pair order for the whole batch, rather
  than restarting for each unit. Two such transactions over overlapping units
  could previously lock the same links in opposite orders and deadlock. A
  retain now writes the batch's links once, after its entities, with each link
  gaining the number of the batch's units it occurs in. Clearing observations
  now retries on deadlock, as the other delete paths already did.

## [0.4.2] — 2026-11-14

### Fixed

- Retain writes each memory unit's entity co-occurrence links with one bulk
  upsert per 1,000 pairs instead of a read and a write per pair. A unit's link
  count grows with the square of its entity count, and these writes run inside
  the tenant write transaction, so a large converted document could outlast the
  connection checkout. Link weights still count the units in which a pair
  co-occurs.
- A unit's entity mentions are written with one insert instead of one per
  entity.

## [0.4.1] — 2026-11-11

### Fixed

- Retain no longer holds the tenant's database connection while conversion,
  fact extraction, entity extraction or embedding runs. These steps now happen
  before the tenant-scoped write section, so a slow converter or embedder cannot
  exhaust the pool or exceed the connection's checkout timeout in Mode C.
- Entity-name embeddings are computed alongside the other pre-write work, so the
  entity-materialisation step inside the retain transaction makes no LLM or
  embedder calls. Its resolver snapshot is built inside that transaction, after
  the write lock, so entities committed by a concurrent retain remain candidates
  for fuzzy merging.
- File retain uses the same connection-free conversion and embedding phases as
  a direct retain, and links are built after commit in their own short scope.
- Consolidation, mental-model refresh and embedding backfill were reshaped the
  same way: LLM and embedding calls run between short tenant-scoped reads and
  writes rather than inside one long-lived tenant scope.
- Embedding backfill walks a bank in bounded chunks, reading one chunk, embedding
  it with no connection held, and writing it before moving on, instead of
  buffering every stale unit's vector for a single write.

## [0.4.0] — 2026-11-10

### Changed

- The optional `llm_core` dependency is now required as `~> 0.9.0` (was
  `~> 0.5.0`). This is a minor release because a host that uses llm_core must
  move across its breaking 0.7 and 0.8 lines. Foresight's own API is unchanged.
- Foresight's default LLM provider is still `LlmCore.LLM.Native`. Since llm_core
  0.8, Native has no built-in provider cascade: it uses the `[native]` cascade
  in the host's llm_core configuration, or else the single provider named by
  `[routing] default`, and fails with an `LlmCore.LLM.Error` when neither is
  usable. A host that relied on the old hard-coded cascade (appliance, then
  zai, then anthropic) must now configure one, or set `config :foresight,
  :engine, provider:` explicitly.
- Every llm_core function Foresight calls (`LlmCore.LLM.Provider.dispatch/3`,
  `LlmCore.Structured.process/2`, `LlmCore.Agent.Loop.run/3`, and the
  providers' `capabilities/0` and `provider_type/0`) has the same arity and
  return shape in 0.9.4.
- Lock: llm_core 0.9.4, llm_toolkit 0.1.1, req 0.7.5, finch 0.24.0, mint
  1.11.0; third-party packages updated, including decimal 3.2.0, ecto 3.14.3,
  ecto_sql 3.14.0, oban 2.24.2 and bandit 1.14.1. `mix hex.audit` is clean.

## [0.3.2] — 2026-11-08

### Added

- File ingestion takes an optional OCR model directory: `config :foresight,
  :file_ingestion, ocr_model_dir: "/path"`, the Docling worker's `:ocr_model_dir`
  start option, or the `FORESIGHT_DOCLING_OCR_MODEL_DIR` environment variable (the
  option wins over the variable; blank means unset). When set, OCR for PDFs and
  images uses RapidOCR with its model root at that directory, so OCR models are
  read from it and, on first use, downloaded into it; the directory must be
  writable by the worker. RapidOCR runs on onnxruntime when it imports, otherwise
  on torch. Setting the directory always selects RapidOCR, even on hosts where
  Docling's automatic selection would pick another installed OCR engine.

  This fixes PDF conversion where the Python environment is read-only, for
  example under a systemd unit with `ProtectSystem=strict`. There, Docling's
  default pipeline makes RapidOCR fetch its models into its own package directory,
  and every PDF failed with `[Errno 30] Read-only file system:
  …/rapidocr/models/PP-OCRv6_det_small.pth`. When no directory is set, the worker
  calls Docling exactly as before.

## [0.3.1] — 2026-11-05

### Fixed

- Foresight now requires Elixir `~> 1.19`, matching its required dependency
  `llm_toolkit`. 0.3.0 declared `~> 1.18`, and on Elixir 1.18 with Erlang/OTP 28
  it did not compile: OTP 28 represents compiled regular expressions as
  references, and Elixir 1.18 cannot embed a module attribute that holds them
  inside a collection (`Foresight.Recall.QueryAnalyzer` keeps its month patterns
  in a list). Elixir 1.19 can, so the fix needed no code change. On OTP 27,
  0.3.0 compiled as released.
- The package's `.pyc` exclusion pattern never matched, so stray Python bytecode
  under `priv/python` could have shipped. It now matches.

### Changed

- `mix foresight.labeling.judge --route dgx` defaults `FORESIGHT_DGX_BASE_URL` to
  `http://localhost:11434/v1` instead of a fixed LAN address. Set the variable to
  point at a remote GPU host.
- `mix foresight.labeling.generate` sets the display name of the label bank it
  creates or updates to "<dataset> relevance labels", replacing an internal
  project label. Bank ids and labels are unchanged.

## [0.3.0] — 2026-10-15

### Added

- `Foresight.delete_memory/4` and `DELETE /v1/default/banks/:bank_id/memories/:memory_id`
  delete one memory unit (a Foresight extension; Hindsight only clears a bank or
  deletes a document). Deleting a source fact also deletes the observations
  consolidated from it and sends their other sources back to consolidation;
  deleting an observation sends its sources back. Entity mention counts are
  retracted, links are removed, and a `delete_memory` row is written to the
  mutation audit log. Returns `memory_id`, `memory_units_deleted` and
  `observations_deleted`; an unknown or malformed id is `not_found`.
- Every recall response now carries `"stats"`: fused candidate count, the rerank
  window in force, how many candidates were reranked, how many results survived,
  and retrieval, rerank and total milliseconds. The HTTP recall response passes
  it through. The trace remains opt-in.
- New bank config field `recall_semantic_floor` (default `0.3`): the
  cosine-similarity floor the semantic arm applies before fusion, previously a
  compile-time constant. Numeric or numeric-string values in `[0, 1]` are
  honoured; anything else falls back to the default. The trace's
  `semantic_similarity_floor` reports the value in force.

### Changed

- Recall no longer holds the tenant's database connection while the embedder and
  the reranker run. Under Mode C a scope is a checked-out connection (`SET ROLE`)
  and the pool's checkout timeout (15 s by default) counted everything inside it,
  so a cross-encoder taking several seconds on a large bank turned into a dropped
  connection and an HTTP 500 instead of a slow recall. Recall now runs as three
  scoped phases (bank config, retrieval, result enrichment) with the model calls
  between them. Mode A, which has no scope, is unchanged; a recall issued from
  inside an existing scope (reflect's observation search) stays inside it.
- `list_memories` and `list_documents` page in SQL (one `COUNT` plus one
  `LIMIT`/`OFFSET` read per page) instead of loading every row in the bank and
  slicing in memory, which made paging O(pages × rows). `list_memories` with the
  Foresight-only `scope_keys` or `min_score` filters keeps the in-memory path, as
  those are derived from the mapped response. A negative `limit` or `offset`
  now clamps to 0.
- The local sentence-transformers embedder honours a per-call `model_id`, so a
  bank's `embed_model`/`embedding_dim` configuration works with
  `Embedders.SentenceTransformers` as it already did with the remote embedder. Previously the Python worker always used the engine default, so a
  bank config `PATCH` to a different local model failed with "configured
  embedding_dim … does not match active embedder dimension", and when the engine
  default already was the target model the pin was never reset and no backfill
  was enqueued. The Python worker now caches loaded models per model id (up to
  four embedders and two rerankers, least recently used evicted) instead of
  holding one slot, so banks on different models do not reload on every
  alternation. A per-call `reranker_model_id` is honoured the same way.
- Retain fact extraction takes an optional wall-clock deadline and a bounded
  chunk concurrency: engine options `retain_extraction_deadline_ms` (default nil,
  unbounded) and `retain_extraction_concurrency` (default 1, sequential), also
  `FORESIGHT_RETAIN_EXTRACTION_DEADLINE_MS` / `FORESIGHT_RETAIN_EXTRACTION_CONCURRENCY`
  under the full-ML profile. Once the deadline has elapsed, items and chunks not
  yet started are stored as-is, counted in `extraction.fallback_items`, and
  reported through the `[:foresight, :retain, :extraction_fallback]` telemetry
  event with reason `:deadline`; a chunk already in flight finishes or hits the
  LLM timeout. With concurrency above 1 the chunks of one item extract in
  parallel in stable order, so a long session costs the slowest chunk rather than
  the sum, and the LLM usage recorded inside the parallel calls is folded back
  into the retain's `usage`. Defaults leave the previous sequential, unbounded
  behaviour in place.
- The embeddings backfill entry point (`Embeddings.Backfill.run/3`) loads the
  storage module before checking for `backfill_embeddings/3`, so an in-process
  call ahead of the first storage use no longer reports `not_implemented`.
- The recall guide documents the rerank window default (2× the recall budget, or
  `recall_rerank_window`), the cost of heavy cross-encoders over it, and the
  reranker choice for abstract corpora (`BAAI/bge-reranker-v2-m3` lifted hit@1
  from 13/20 to 18/20 on a labelled paraphrase set where MS MARCO MiniLM flattens
  paraphrase and off-topic text to the same logit).

### Fixed

- The sentence-transformers reranker worker now always returns raw cross-encoder
  logits. `CrossEncoder.predict` applies the model's default activation, which is
  `Identity` for e.g. `cross-encoder/ms-marco-MiniLM-L-6-v2` but `Sigmoid` for
  models such as `BAAI/bge-reranker-v2-m3`; the Elixir reranker then applied its
  own sigmoid, so with sigmoid-default models every pre-boost `rerank_score` was
  squeezed into `(0.5, 0.73)`: the conventional cutoffs at or below 0.5 kept
  everything, and strongly negative logits (below about −13) rounded to exactly
  0.5, erasing the distance between an off-topic candidate and a weak match. The
  worker now pins an `Identity` activation through the sentence-transformers >= 4
  constructor (`priv/python/requirements.txt` now requires `>=4`; the worker's
  `model_kwargs` argument already needed it), so
  `raw_rerank_score` is a logit and `rerank_score` is sigmoid(logit) for every
  model; `device_info` reports the activation as `reranker_activation`. Ranking
  order is unchanged. **Upgrade note:** with a sigmoid-default model a `min_score`
  of 0.5 used to let nearly everything through; it now drops every result whose
  pre-boost logit is negative (the recall boosts, up to ±25%, still apply on top).
  Re-measure any `min_score` you set under 0.2.1 for such a model. Default installs
  (`Passthrough`, or `cross-encoder/ms-marco-MiniLM-L-6-v2`) see no change.

## [0.2.1] — 2026-10-13

Package hygiene. No behaviour changes.

- Removed internal issue-tracker references from every shipped file: migration
  comments, the Python requirements file, and the default artifact paths of the
  `foresight.labeling.*` mix tasks (now `tmp/labeling/gold.json`,
  `tmp/labeling/pools.json`, `tmp/labeling/judge-prefilled.json`, ...). The kappa
  task's default bank is now `d2-longmemeval-s`, matching the generate task.
- Consumers that omit the optional `bumblebee`, `nx`, `tokenizers`, `erlport` or
  `llm_core` dependencies no longer see "module is undefined" compiler warnings
  from the library; those modules are listed as xref exclusions.
- Install snippets in the README and guides read `~> 0.2`; the evaluation guide
  links to the bench write-up on GitHub, since `docs/` is not part of the package.

## [0.2.0] — 2026-10-12

The "workhorse" release: every open defect, question mark and missing feature that
stood between Foresight and dependable production use, closed in one sweep. Two new
tenant migrations ship (run `Foresight.Migrations.install/2` and re-provision or
reconcile Mode C tenants as usual); every public result shape is extended, none is
broken.

### Fixed

- **Concurrent consolidation could duplicate observations.** Two overlapping
  `consolidate` runs for one bank read the same pending facts and both wrote.
  Every chunk now applies under a per-bank-and-scope advisory lock, re-checks under
  that lock that its facts are still pending and that the pooled observations it
  merged against are unchanged, and otherwise defers the chunk (`chunks_deferred`
  on the result) so the next round re-plans from committed state. The Oban worker
  declares uniqueness per bank and payload, so a second enqueue while one is in
  flight returns the existing job.
- **Consolidation ignored the slot cap until after the fact.** The merge prompt now
  carries Hindsight's capacity note when a scope is at or near
  `max_observations_per_scope`, and the response schema caps `creates` to the
  remaining slots, instead of only truncating the model's output.
- **Model output was stored unsanitised.** Control characters, DEL and invalid
  UTF-8 in extracted facts and merged observations are stripped
  (`Foresight.Text.Sanitize`), as Hindsight does.
- **Banks on 1536-dimension embeddings never got semantic memory links.** Link
  construction knew only the 384 and 1024 columns, so their graph arm stayed dark.
  It now follows the bank's embedding profile for every width.
- **`FakeStorage` scored temporal recall by `mentioned_at`.** The test double now
  mirrors Storage.Ecto's precedence (`occurred_end`, `occurred_start`,
  `occurred_at`, then `mentioned_at`) and persists the occurred fields it is given.
- **The reflect `expand` tool ignored `depth` and trusted the model's id list.**
  `"chunk"` returns provenance plus the neighbouring chunks of the same document,
  `"document"` the owning document's title and text; ids are de-duplicated,
  validated and capped at 25. Reflect refuses an asynchronous agent pipeline up
  front, since grounding is accumulated in the calling process.
- **Unbounded free-form JSON on retain items.** `metadata` over 64 KiB or
  `source_location` over 16 KiB (encoded) is rejected as `:invalid_request` before
  anything is written.
- **Test harness.** `PostgresHarness.cleanup_stale!/0` only removes instances whose
  postmaster is gone; it used to wipe every harness instance on the machine, so two
  runs destroyed each other's database.

### Added

- **Auditable usage on retain and recall.** When an operation makes a chargeable
  call, its result carries `"usage"`: token totals plus one entry per call with
  kind (`llm` or `embedding`), pipeline role (`extract`, `consolidate`), provider,
  model, endpoint host for remote embeddings, request id when the provider returned
  one, unit count, and status (failed calls are listed with zero tokens and counted
  in `failed_calls`). Local embedders and the Noop LLM record nothing, so `"usage"`
  stays `nil`/absent for them. The HTTP retain and recall responses carry it.
- **3072-dimension embeddings** (OpenAI text-embedding-3-large at full width) via a
  `halfvec(3072)` column with a halfvec HNSW index; pin a bank with
  `"embedding_dim" => 3072`. Requires pgvector 0.7.0 or newer; the migration says so
  if it is older. Tenant migration `20261012120000`.
- **Mental models at Hindsight parity.** `search_mental_models` ranks a bank's
  mental models by embedding similarity to the query (embeddings are kept in a new
  `mental_model_embeddings` table and refreshed lazily when content or the bank's
  embedding profile changes; lexical ranking remains the fallback), honours
  `max_results`, and reports per model `relevance`, `updated_at`, `is_stale` and
  `staleness_reason`. Staleness means a memory in the model's scope (its tags under
  `trigger.tags_match`, its `trigger.fact_types`) was written after
  `last_refreshed_at`; a never-refreshed model is stale. The most relevant models
  are pre-seeded into the agentic reflect opening context, and `get_mental_model`,
  `list_mental_models` and `update_mental_model` report the computed verdict.
  Tenant migration `20261012121000`.
- `Foresight.Reflect.Expand`, `Foresight.Reflect.MentalModels`, `Foresight.Usage`,
  `Foresight.Text.Sanitize`, `Foresight.Reflect.LoopOptions`.

## [0.1.5] — 2026-10-12

### Fixed

- **`update_mode: "replace"` no longer rebuilds every entity in the bank.** Any
  replace (and `delete_document`, `update_document`, `clear_observations`,
  `clear_memory_observations`) used to delete all entities and links in the bank
  and re-derive them from stored text with the regex extractor: O(bank) per
  call, and LLM-extracted entities and their name embeddings were lost for good.
  These paths now retract only the deleted units' mentions: mention counts and
  co-occurrence weights are decremented, exhausted links dropped, and entities
  nobody mentions any more pruned. Entities the surviving units mention keep
  their identity, type, and embedding. `replace` is still opt-in, as in
  Hindsight, but it is no longer expensive or lossy.
- **Concurrent retains of one `document_id` are safe.** The document upsert is a
  single `INSERT ... ON CONFLICT DO UPDATE`; the former read-then-write pair
  raised `Ecto.ConstraintError` (HTTP 500) for the loser of a concurrent first
  insert. Replace mode takes a transaction-scoped advisory lock per document, so
  overlapping replaces serialise and leave exactly one set of memory units.
  `delete_document` and `update_document` take the same lock before touching the
  document, and a batch upserts its document rows in a stable order, so no pair of
  these writers can deadlock with each other. Post-commit link construction can
  still cross a concurrent replace or delete of the units it links to; Postgres
  then aborts one side, and the retain or document write is retried instead of
  failing with `deadlock_detected`. `delete_document` and `update_document`
  re-read the document under the lock, so a row deleted by a concurrent writer
  yields `:not_found` rather than `Ecto.StaleEntryError`. `Document.changeset/2`
  declares the unique constraint.
- **Co-occurrence link weights start at 1.** A fresh `EntityLink` struct's
  schema default made the first co-occurrence of a pair count as 2.
- **A failed recall normalisation returned the timing wrapper.** Rejected
  payloads (an unsupported field, a bad `min_score`) came back as
  `{{:error, _}, ms}` instead of `{:error, %Foresight.Error{}}`.
- **Retain extraction fallback is fully reported and no longer leaks.** A model
  response that was valid JSON but not a facts list fell back to storing the
  raw text with no log line and no telemetry; it now reports like every other
  fallback. The warning names only the failure kind: the raw reason, which for
  a structured-output failure carries facts the model derived from the user's
  text, is no longer written to the log. Telemetry handlers still receive it,
  plus a `reason_kind`.
- **The regex entity extractor no longer reads `When` and `Involving` as
  entities.** Stored facts are assembled as `what | When: x | Involving: y`, and
  the capitalised labels matched the entity pattern on every fact.
- **Cross-encoder scores are no longer NaN on CPU.** transformers 5.x leaves
  CPU weights backed by the memory-mapped checkpoint; on macOS/arm64 a forward
  pass over those tensors bus-faults or returns NaN for every pair (reproduced
  with torch 2.10 and 2.13, transformers 5.8 and 5.13) while MPS is correct. The
  Python worker now copies CPU-resident weights into ordinary tensors after
  loading, and refuses to return non-finite scores or vectors (a clean error
  instead of the erlport protocol failure a NaN used to cause). The Elixir
  reranker fails closed on a non-numeric score.

### Added

- **`score` on every recall result, and an optional `min_score` cutoff.**
  Both are Foresight extensions to the Hindsight recall contract. `score` is the
  reranked, boosted score the results are ordered by; `min_score` (a
  non-negative number) drops results below it after boosting and before the
  token trim. `after`, `before`, `limit`, and `offset` stay rejected.
- **`extraction` on the retain result**: `%{"enabled", "mode",
  "fallback_items", "empty_items"}`. `fallback_items` counts items stored as raw
  text because extraction errored; `empty_items` counts items stored raw
  because extraction found no facts. The HTTP retain response carries it. It
  describes the synchronous write: an async retain answers with operation ids,
  and the report is on the completed operation's result. The
  `[:foresight, :retain, :extraction_fallback]` telemetry event fires once per
  failed chunk, so its count can exceed `fallback_items`, which counts items.
  The MCP `recall` tool schema declares `min_score`.
- **`Foresight.Retain.FactExtraction.extract/2`** returns `{items, stats}`;
  `maybe_extract/2` is unchanged.

## [0.1.4] — 2026-10-05

### Added

- **Text-body documents in `retain_files`.** A file given as `%{"text" => body}`
  (or a bare binary) is retained as-is by a dedicated text converter,
  bypassing the configured converter and never reading a `"path"`. This is the
  shape a Hindsight migration carries by construction. Without a `"document_id"`
  or `"filename"` the document gets a content-addressed id (`text:<sha256>`), so
  single-file calls cannot collide on `file-0`. Pass `"request" => %{"async" =>
  false}` for a synchronous write. Request options are read with
  string keys; atom keys are ignored.
- **Blank text bodies are rejected**, not silently dropped: retain discards
  items with no alphanumeric content, which would make a blank document vanish
  from a copy without trace.
- **`update_mode` passthrough** on `retain_files` (per file or in `"request"`).
  Re-retaining a `document_id` upserts the document but, by default, appends a
  second set of memory units. `"update_mode" => "replace"` deletes the prior set
  but also rebuilds every entity in the bank on each call, so it is opt-in only;
  bulk copies should rely on their own once-only ledger. Large text bodies are
  retained as a single unchunked memory unit: pre-chunk them.

### Documentation

- **`config :foresight, backend:` is now documented** in the getting-started
  guide, whose "working configuration" omitted it and so left new consumers on
  the Noop backend. Use `backend: Foresight.Backend.Store`;
  `storage: Foresight.Storage.Ecto` belongs under `engine:` and lacks
  `retain_files/3` as a backend.

### Fixed

- **`update_mode: "replace"` raised on any document that already had memory
  units** (`Postgrex expected a binary of 16 bytes` in `affected_observation_ids`):
  the source-unit id array is now bound with an explicit `{:array, Ecto.UUID}`
  type. The path had no Postgres coverage before.
- **`update_mode: "replace"` now releases sibling units for reconsolidation.**
  Units that fed an observation deleted by the replace were left marked
  consolidated; they are reset as `delete_documents` already did.

## [0.1.3] — 2026-09-28

### Changed

- **Trademark acknowledgment in the README.** Upstream Hindsight now carries
  a claimed trademark mark alongside a commercial cloud offering. Foresight
  is an independent port and is not affiliated with, endorsed by, or
  sponsored by Vectorize AI, Inc.; references to Hindsight serve attribution
  (the MIT notice in `LICENSE`, unchanged since 0.1.0) and interoperability
  description only. No code changes.

## [0.1.2] — 2026-09-28

### Fixed

- **`Foresight.Migrations.install/2` no longer collides across BEAMs.** The
  scratch directory used to materialize control-plane migrations was named with
  `System.unique_integer/1`, which is unique only within a single BEAM. Two VMs
  sharing a `TMPDIR` — a release beside a migration task, concurrent cold boots,
  CI jobs on a shared volume — could land on the same path and silently load
  each other's partial link trees. Scratch directories are now allocated under
  cryptographically random names with an exclusive `mkdir` (retried on the
  astronomically unlikely collision), partial link trees are removed on failure,
  and stale directories left by another BEAM are ignored.

## [0.1.1] — 2026-09-27

### Added

- `Foresight.Migrations.install/2`, an idempotent in-BEAM installer for packaged
  control-plane migrations using the collision-safe
  `foresight_schema_migrations` ledger.
- `Foresight.Tenancy.provision_mode_c_schema/4`, the supported role-neutral
  consumer seam for installing the control plane and provisioning a tenant
  schema without creating roles or tenant keys.
- An exhaustive packaged-migration classification manifest.
- Automatic adoption of structurally verified 0.1.0 control-plane migrations
  into the dedicated Foresight ledger.

### Fixed

- Explicit per-call `rls_enabled: false` now reaches every Ecto tenant scope,
  parallel recall strategy, nested reflect helper, and applicable async worker
  instead of being replaced by the application default.
- Tenant webhook discovery and delivery creation now execute inside the same
  RLS scope as the operation that emitted them.

## [0.1.0] — 2026-09-07

Initial public release, published as `foresight_memory`.

Foresight is an Elixir port of Hindsight (MIT, Vectorize AI, Inc.). The ported
architecture is theirs and is attributed in the README (Provenance) and the
LICENSE (third-party notice); divergence from it is documented where introduced.
Everything below predates the first publish and is part of the 0.1.0 story.

### Changed

- **Recall fusion now defaults to `:normalized` / `:zscore`** (was `:rrf` /
  `:min_max`). Measured over 134 graded-relevance queries: +0.1009 nDCG@10, 95%
  CI [0.0597, 0.1476], and MRR 0.776 → 0.903. `:rrf` merges on rank position and
  discards the arm scores; normalizing keeps them. Existing banks with an
  explicit `recall_fusion` override are unaffected.
- **Default reranker is now `Rerankers.Passthrough`** (was `Rerankers.Bumblebee`).
  The old default made a bare install demand the Nx/Bumblebee/EXLA stack and fail
  its capability preflight, so Foresight could not boot without ML dependencies
  nobody had asked for.

### Fixed

- **Foresight is installable.** `:plug` and `:llm_core` were declared
  `optional: true` while being referenced unconditionally at compile time, so
  `{:foresight, "~> 0.1"}` on its own failed `mix compile`. `:plug` and the new
  direct `:llm_toolkit` are now required; `:llm_core` remains optional and its
  adapter is guarded, with a stub that names the missing dependency.
- **Recall trace reports the fusion algorithm actually in use.** It was hardcoded
  to `"rrf"` and reported the wrong algorithm on every request once the default
  changed.
- **MCP:** `async_processing` accepted as an alias for `async`; fabricated
  lenient sessions are closed at the end of the request that created them;
  undeclared tool arguments are named in the log instead of being dropped.
- **Enqueueing without Oban** returns a structured `:unavailable` error instead
  of raising.
- **Scrivener ingestion:** path traversal via an unvalidated bundle UUID, escape
  via symlinked path components, and unbounded reads from non-regular files are
  all closed.

### Security

- Mode C schema-per-tenant isolation verified under a genuine least-privilege
  role (`rolsuper = false`, RLS forced): five forged-header cross-tenant attacks,
  5/5 blocked, verified by canary rather than status code.

## [0.1.0]

Initial development version.
