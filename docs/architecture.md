# Yomiko Architecture

This overview describes the current repository contents. The external H@H
completion-marker behavior is cited where the implementation relies on it.
For operator-facing rating semantics, review steps, scoring policy management,
worker limits, retention guarantees, and troubleshooting, see
[Gallery Variants](./gallery-variants.md). The normative names for concepts and
the register of legacy aliases are in [Yomiko Domain Language](./domain-language.md).

## Golden Assertions

These are project design rules and should guide future changes:

- The CLI is the main interface.
- The web service is optional.
- API scripts may call library functions or CLI commands to perform work.
- Only the CLI may manipulate or query the database directly.
- If an API needs DB-backed data, expose that data through a CLI subcommand and have the API call the CLI.
- CLI commands are used by both terminal users and CGI/API scripts, so command output must be designed for both contexts.
- Human-facing progress and errors go through `lib/common.sh` `log`/`log_err`,
  which write to stderr and stay quiet when `YOMIKO_CLI_IN_API_MODE=1`.
- Machine-readable commands should keep stdout reserved for their documented payload format, such as JSON.
- Active local HTTP API routes with no accepted exception must meet a strict
  warm p95 limit of less than 500 ms, including the authenticated metrics API.
  Local query/read-only CLI modes, including the metrics CLI, retain a strict
  limit of less than 1 second. These limits apply to the complete command or
  response, not only its SQL statement.
  [ADR-0009](./adr/0009-external-interface-latency-budgets.md) maps these
  budgets to public route and CLI modes and records the accepted exceptions.
- A bounded external read must seed projection work from its requested GIDs or
  selected records. Do not use the global views `revision_members`,
  `current_revision_projection`, or `archive_source_galleries` there: the
  recursive walk starts from every gallery, and an outer key filter does not
  bound that work. Indexed target-seeded recursion and request-local materialized
  projections or grouped aggregates are permitted when they preserve the full
  validation contract. A full-table seed is appropriate only when the read
  contract itself covers the full table, as with an exhaustive metric.
- Per-group action writes must derive revision and archive sources from the
  target group's projection while holding the shared SQLite writer gate. Keep
  migration-028 terminal selection, predecessor fallback, and blocked archive
  fallback semantics; see [ADR-0011](./adr/0011-target-seeded-action-writer-projections.md).

## Current Purpose

Yomiko is a shell-based archive helper for ExHentai/E-Hentai galleries. It runs
as a small Alpine container with a SQLite database, a periodic scan loop, and a
CLI at `bin/yomiko`. An optional BusyBox `httpd` CGI server exposes the API, web
pages, and dynamically configured userscript.

The implemented workflow is:

1. Receive or refresh ExHentai cookies through a userscript/API endpoint.
2. Request Hath downloads by gallery GID.
3. Scan a Hath download directory for completed galleries.
4. Fetch and validate ExHentai gallery metadata.
5. Convert gallery images to WebP.
6. Compress converted files into `.7z` archives and store/update local SQLite
   records.
7. Record user feedback. Within the existing identity-scoped variant workflow,
   every local rating `1` through `11` persists identity intent and enqueues
   durable variant work without waiting for ExHentai; low ratings deactivate
   only operational retention/action intent. Ratingless feedback records only
   its timestamp.

## Runtime Layout

`lib/path.sh` defines the runtime directories under `$HOME`:

- `archived/`: stores final `.7z` archives.
- `cronjobs/`: stores the scan loop script.
- `hath/`: expected Hath download input directory.
- `logs/`: stores the SQLite writer diagnostic log.
- `migrations/`: stores SQL migrations.
- `data/db.sqlite3`: SQLite database.
- `data/cookie-jar.txt`: Netscape-format ExHentai cookie jar.
- `data/api-token`: persisted web/API bearer token.
- `data/db.sqlite3` also stores `runtime_component_state`, the persisted
  scheduler, worker, and scan heartbeat and outcome state.

It also creates those directories and prepends `$HOME/bin` to `PATH`.
The cookie jar is created and kept at mode `0600`, including when curl updates
an existing jar.

`lib/common.sh` defines shared shell helpers such as API-mode-aware `log` and `log_err`.
Load `lib/common.sh` before `lib/variant_projection.sh` to use the shared
SQL for revision checks and actionable reviews.

## Main Entrypoints

- `entrypoint.sh`
  - Validates `YOMIKO_ENABLE_WEB` as `true` or `false`; it defaults to `true`.
  - Sources path/database helpers.
  - Runs `db_init`. Database policy finalizers may run during every
    initialization, so they must be repeat-safe and gate one-time backfills
    or queue coalescing on a durable state transition. Migration 021's initial
    rediscovery only creates local durable jobs; the normal worker scheduler
    remains responsible for later stale or annual discovery.
  - With web enabled, starts `cronjobs/cron-simulate` in the background and
    executes BusyBox `httpd` on `0.0.0.0:80` using `server/httpd.conf`.
  - With web disabled, executes `cronjobs/cron-simulate` as the container's main
    process and does not start `httpd`.

- `bin/yomiko`
  - Main CLI.
  - Sources `lib/common.sh`, `lib/variant_projection.sh`, `lib/path.sh`,
    `lib/db.sh`, `lib/metrics.sh`, `lib/exh.sh`, and `lib/variants.sh`.
  - Supports `login`, `whoami`, `scan`, `metrics`, `archive`, `rate`, `hath`,
    `favorite`, `feedback`, `variants`, `list`, and `help`.
  - Each command has a `--help` synopsis. `whoami` emits JSON only.

- `cronjobs/cron-simulate`
  - Replaces `crond` with a busy loop.
  - Every minute, starts `yomiko variants work --max-jobs 5`; every five minutes, it
    independently starts `yomiko scan "$HATH_DOWNLOAD_DIR"`.
  - Records a scheduler tick before each dispatch. The CLI wraps worker and scan
    runs with best-effort runtime outcome updates without changing their exit
    status.
  - Each command owns a separate non-blocking lock. Each output line starts
    with `[variants]` or `[scan]`; lines can interleave in the container log
    stream. The Compose `local` logging driver retains up to five 10 MB files
    per container. See
    [ADR-0017](./adr/0017-bounded-scheduler-container-logs.md).

## CLI Commands

The CLI is not only a TTY tool. CGI endpoints also call `bin/yomiko` with `YOMIKO_CLI_IN_API_MODE=1`, so new commands should avoid unconditional stdout/stderr output. Source `lib/common.sh`, use `log`/`log_err` for human progress or diagnostics on stderr, and keep stdout reserved for documented command output. The scheduler combines command stdout and stderr and prefixes each line with `[scan]` or `[variants]` in the container log stream. CLI/API JSON uses the schema-021 canonical names directly; it does not translate responses back to legacy aliases.

| CLI commands | Normal stdout | Normal stderr | API-mode stdout |
| --- | --- | --- | --- |
| `whoami`, `gallery-status`, `list`, `variants list`, `variants pending-reviews`, `variants resolve`, `variants ungroup`, `variants policy-*`, hidden `internal archive-paths` | JSON | Diagnostics; `variants ungroup` also prompts for confirmation without `--force` | JSON |
| `metrics` | Prometheus payload | Diagnostics | Prometheus payload |
| `feedback`, `variants update`, `variants work` | No payload | Progress and diagnostics | JSON result; progress logs are quiet |
| `login`, `scan`, `archive`, `rate`, `hath`, `favorite` | No payload | Progress and diagnostics | No CLI payload; progress logs are quiet |
| `help` and command `--help` | Help text | Diagnostics | Help text is suppressed |

These rows describe each command's own output. API mode suppresses `log` and
`log_err`; `variants ungroup` still writes its confirmation prompt to stderr
unless the caller supplies `--force`. The scheduler sends combined scan and
worker output to the container log stream with `[scan]` or `[variants]` on
each line. Docker retains these logs by size, as described in ADR-0017.

### `yomiko login --cookie <cookie-string>`

Writes a browser cookie string to the ExHentai cookie jar, splitting each pair
at its first equals sign and preserving the full value. Empty names, missing
equals signs, empty segments, and control characters are rejected; empty
values are retained. Validation completes before the existing jar is replaced.
The resulting cookie jar is validated against
`https://exhentai.org/uconfig.php`.

### `yomiko whoami`

Tests the current cookie jar by loading authenticated ExHentai API credentials from `/mytags`. It returns JSON containing authentication state and `apiuid`, but does not print the API key.
JSON is its only format; the command's output and exit statuses are stable for
CLI scripts and are not selected by TTY state.

### Retired CLI commands

`variants evaluate <gid>` was removed as a public synchronous entry point;
evaluation continues through durable jobs dispatched by `variants work`.
`repair-tags` was also removed without a replacement. Existing legacy rows with
`galleries.tags IS NULL` may remain unrepaired. See
[ADR-0013](./adr/0013-retire-synchronous-variant-and-tag-repair-cli.md).

### `yomiko scan <downloaded_dir>`

Finds `galleryinfo.txt` files under the provided directory with `fd`, treats each parent directory as a gallery, and runs `yomiko archive <gallery_dir>`.

Yomiko treats `galleryinfo.txt` as the H@H completion marker. The
[H@H downloader contract](https://ehwiki.org/wiki/Hentai%40Home#H@H_Downloader)
states that the file is generated only after the download completes and its
files pass expected-hash verification, so the scanner does not add a separate
age or file-stability delay. The scheduled scanner uses `flock` to prevent its
own runs from overlapping. `yomiko scan` owns that non-blocking lock at
`/tmp/yomiko-scan.lockfile`, so independently started scans receive status `75`
instead of traversing the download directory concurrently. If a scan encounters
a gallery whose per-gallery archive lock is already held by a direct
`yomiko archive` call, it skips that gallery and continues scanning.

### `yomiko metrics`

Emits a deterministic Prometheus text-format snapshot from one read
transaction. It includes fixed zero-valued series for primary job, runtime,
discovery, actionable-review, and invariant dimensions, plus bounded observed
job/action error dimensions. The command reads only the known SQLite main/WAL/SHM files for size
gauges and never exposes their paths or application identifiers.

The `yomiko_gallery_status{state=...}` gauge is a nine-value, read-only,
exhaustive partition of current revision-terminal galleries. Each selected
terminal is assigned exactly once using this precedence: `rated_11_variant_canonical`,
`rated_11_variant_alternate`, `canonical_selection_unresolved`,
`rated_under_11_variant_grouped_galleries`, `candidate_identity_review_pending`,
`different_book`, `pending_rating`, `hath_requested`, then
`unclassified`. The first three states describe canonical selection for
confirmed membership in an active rating-11 group. Unresolved selection does
not necessarily have a pending canonical selection review.
`rated_under_11_variant_grouped_galleries`
retains confirmed same-book identity in an identity-active group without
current winner intent. `candidate_identity_review_pending` covers a current
terminal with an actionable identity review, before same-book confirmation;
`different_book` is an
endpoint of a current resolved `different_book` identity edge; and
`pending_rating` applies the raw `--pending-feedback` predicate to terminals.
`hath_requested` requires an empty archive path plus a latest
`hath_requested_at`/`hath_last_attempted_at` watermark newer than
`rated_then_deleted_at`. It describes an acquisition episode waiting for its
result, not an assertion that a client is transferring now. Earlier matches
exclude later states. The separate, label-free `yomiko_galleries` gauge counts
one selected current terminal per revision component, including blocked or
incomplete terminals. `yomiko_raw_galleries_rows` counts every `galleries`
table row, including revision predecessors, for inventory/debugging. Both
totals come from the same read snapshot, and
`sum without (state) (yomiko_gallery_status) == yomiko_galleries` must hold for
every successful scrape. The fixed zero series and `unclassified` residual keep
this contract exhaustive as data combinations evolve.

Migration 025's read-only `variant_review_product_lifecycle` view remains an
internal projection of durable review history, with one row per
`variant_reviews.id` and only `review_id`, `projected_status`, and `resolution`.
The view supports lifecycle and reconciliation logic; retained decisions and
superseded rows stay in SQLite. Public review reads expose only current
actionable pending cards. The outcome-audit metric family is no longer
exported. See [ADR-0001](./adr/0001-class-lifted-identity-review-projection.md)
for the identity projection boundary and [ADR-0003](./adr/0003-review-queue-and-audit-metrics.md)
for the historical metric decision and its subsequent contract. The current
`yomiko_variant_actionable_reviews{review_type}` family counts the same visible
pending cards as the read-only queue command, with fixed `candidate_identity`
and `winner` series including zeroes. It uses the request-local materialized
revision snapshot and identity projection; it does not read the
recursive global actionable-review view. `yomiko_variant_groups` is an
unlabeled count of current `identity_active=1` groups, so inactive history and
cached `review_state` are not exported as group categories.

Uploader-revision publication has its own fixed-cardinality blocked family:
`yomiko_uploader_revision_publication_blocked{reason}`. The exporter always
emits exactly these eight reason labels, including zero values:
`reference_incomplete`, `scope_incomplete`, `scoring_input_incomplete`,
`token_mismatch`, `relation_conflict`, `cycle`, `branch`, and
`multiple_terminals`. The labels contain no GID, token, path, title, or
diagnostic text. Operators correlate a nonzero sample with the discovery-run
diagnostics and the `scoreable_revision_terminals`/`archive_source_galleries` projections;
blocked publication never exposes a partial current snapshot. If a confirmed
target is fetched with `ready = 0`, the last committed confirmed member and
archive-source fallback remain authoritative; the blocked target is not a
scoreable revision terminal.

Runtime health uses successful completion freshness. The metrics exposition
also emits the fixed, component-only gauge
`yomiko_runtime_success_stale_after_seconds` with values `scheduler_tick=180`,
`variant_worker=240`, and `scan=900` seconds. These are code-owned scheduling
policy values, not rows in `runtime_component_state`; the CTE that defines the
three supported components supplies both runtime state zero-fills and these
threshold samples. The renderer rejects negative, duplicate, missing, or
unknown threshold rows so the public family remains deterministic and bounded.

Prometheus/Grafana derives freshness debt from the existing
`yomiko_runtime_last_success_timestamp_seconds` gauge by subtracting the
exported stale-after gauge and clamping at zero. A start or failure does not
refresh freshness, while a successful completion resets debt on the next
scrape. Components with a zero last-success timestamp are shown as
`Never succeeded` through a separate query; that timestamp is excluded from
the debt calculation. Missing or unavailable exporter data remains no data and
is owned by `up`/target availability rules rather than being zero-filled.
The raw last-success age query remains a non-stacked diagnostic only.

Schedule behavior and freshness policy are one operational contract: changing
cadence or a stale-after value requires updating the scheduler, startup log,
metric sample, tests, architecture text, dashboard description, and alert
expectations together. Runtime overdue alerts use the exported threshold,
require `up{job="yomiko"} == 1`, hold for two minutes, and create one alert per
component. Separate fixed-component never-successful alerts use 3m, 4m, and
15m initial holds for scheduler, worker, and scan; `absent(up{job="yomiko"})`
uses a five-minute availability hold.

Variant worker observability has a separate job lifecycle layer. The runtime
wrapper around `yomiko variants work --max-jobs 5` records exactly one success
or failure for the complete invocation and preserves the command's exit code.
Expected retryable, permanent, configuration, continuation, and successful job
results are durably persisted and return zero, so they refresh runtime success;
claim, orchestration, handler, output, or persistence failures that prevent the
invocation from completing return nonzero and remain runtime failures. Empty
queues and lock-busy invocations are successful no-ops. Runtime samples must
not be added to job events: one invocation may handle several jobs, a job may
continue or retry across invocations, and domain-state changes may cancel work
outside the worker.

`yomiko_variant_jobs` is a current persisted-state gauge. Queued and leased
rows describe active work, while completed, failed, and cancelled rows are
retained history. `yomiko_variant_job_errors` includes job type, lifecycle
status, and bounded error class, allowing queued retry/backoff state to be
distinguished from retained terminal history. The
`yomiko_variant_unresolved_job_failures` gauge counts applicable tasks whose
latest terminal job failed, so later completion or cancellation clears the
failure without deleting audit rows. Migration 024 adds the durable
`yomiko_variant_job_outcomes_total{job_type,outcome}` counter with 30 fixed
zero-initialized series. A guarded `AFTER UPDATE` trigger increments it in the
same SQLite transaction as `leased -> completed`, continuation, retryable,
permanent/configuration failure, and queued/leased cancellation transitions.
It does not backfill existing rows, count claims or same-status updates, or
expose IDs, owners, or raw diagnostics. Action outcomes remain owned by the
action metrics even when a reconciliation job dispatches them. The
`yomiko_variant_unresolved_action_failures` gauge counts the latest action
for each current `(action_type, gid)` task while its last recorded attempt
remains failed, including pending or in-flight retries; success,
supersession, or a newer action without a failed last attempt clears it
without deleting retained action rows.

This database partition is separate from the read-only gallery-status
projection. Projection version 2 returns the exact `self_rating`, current
identity class, acquisition evidence kind, and exact-versus-same-book state
relation
alongside `hath_requested`, `downloaded_unrated`, `rated_non_11`,
`rated_11_canonical`, `rated_11_alternate`, or `no_local_state`. Unknown GIDs
return `unknown`. It is not the source of the metrics total.

`web/api/metrics.sh` exposes this command as a GET-only private endpoint using
the dedicated `YOMIKO_METRICS_TOKEN_FILE` bearer secret. Missing configuration
returns `503`; missing or incorrect credentials return `401` with
`WWW-Authenticate: Bearer`; collection failures return a generic `500` while
details stay in the server error log. It intentionally does not use the
browser CORS middleware or `YOMIKO_API_TOKEN`.

### `yomiko archive <gallery_dir>`

Requires the directory and `galleryinfo.txt` to exist.

Current behavior:

- Parses the gallery directory name with `exh_parse_path_meta`.
- Expected naming shape is like:
  - `[xyz] foobar [123456]`
  - `[xyz] foobar [123456-1280x]`
- Extracts:
  - `gid`
  - filesystem-compatible title
- Takes a non-blocking per-gallery lock keyed by GID at
  `/tmp/yomiko-archive-<gid>.lock`. A direct concurrent archive attempt exits
  with status `75` before metadata, conversion, compression, database, or
  source-directory changes.
- Fetches metadata before conversion:
  - gets token via ExHentai search
  - calls the E-Hentai API `gdata` endpoint
  - validates and normalizes the metadata schema before any conversion or SQL:
    `gid`, `token`, `title`, `filecount`, `expunged`, `tags`, and `rating` are
    required; numeric strings are converted to numbers; and a missing or null
    `title_jpn` remains null
- Selects and sorts the supported image paths before conversion. It supports
  `jpg`, `jpeg`, `png`, `gif`, and `webp` files.
- Converts non-WebP files to WebP with ImageMagick. It writes each result to a
  separate directory in the archive staging area. It keeps the source files
  unchanged until the archive is committed.
- Copies existing WebP files without changing their bytes. It does not encode
  these files again.
- Maps each source image to one output path. If source files have the same
  output name, it adds the source extension and then a number when needed. It
  keeps source subdirectories in the archive.
- Shrinks an image only when a side exceeds the configured `8196`-pixel
  maximum.
- Compresses only the selected WebP outputs into a unique staging directory on
  the archive filesystem.
- Writes a `commit.json` manifest with the target path before the database
  update. The manifest lets recovery finish the archive commit after a crash.
- Writes or updates provider metadata and `updated_at` before the rename. It
  passes an empty archive path, so the metadata upsert keeps the current
  `file_path`.
- If `self_rating` is from `1` through `10` and
  `rated_then_deleted_at` is set, discards the staged archive without changing
  the archive path.
- Otherwise, atomically renames the staged archive to
  `$ARCHIVED_DIR/[<gid>]<parsed-title>.7z`, then commits `file_path`, clears
  `rated_then_deleted_at` in one database transaction. The same transaction
  queues retention and action work only for active identity groups with desired
  rating `11` and this gallery as canonical. If the transaction fails after the
  rename, recovery uses the manifest to retry.
- Metadata updates preserve local feedback state, including `self_rating` and
  `feedbacked_at`. A successful archive commit clears `rated_then_deleted_at`;
  the discarded-stage branch keeps it.
- For failures before the final rename, the cleanup trap removes staging and
  leaves any existing final archive in place. If a failure occurs after the
  final rename starts, the trap keeps the manifest and any remaining staging
  data for worker recovery; the final archive may already have been replaced.
- Removes the original gallery directory only after metadata and archive
  handling succeeds.

### `yomiko hath <gid>`

Looks up the gallery token, fetches gallery metadata, and submits an explicit
H@H download request to ExHentai `archiver.php` with `hathdl_xres=org`. Manual
requests bypass automatic archive, H@H-tree, and cooldown preflight, but take
the shared per-GID lock and write `galleries.hath_last_attempted_at`
immediately before the adapter call. Successful requests also update the
historical `hath_requested_at` timestamp.

### `yomiko rate <gid> <1~10>`

Looks up the token and submits a rating through the ExHentai API. API credentials are scraped from `/mytags`.

### `yomiko favorite <gid> <0~9>`

Looks up the token and posts an add-favorite request to ExHentai.

### `yomiko feedback <gid> [--rating <1~11>] [--dry-run]`

Uses the existing database record for `file_path`. The durable worker reads
gallery tokens from the database when it applies remote rating/favorite
actions.

The identity/read projection contract in this section is normative with
[ADR-0004](./adr/0004-userscript-local-state-hath-deduplication.md) and
[ADR-0015](./adr/0015-rating-driven-favorite-and-feedback-reconciliation.md).

Current behavior:

- Accepts local rating `1` through `11`.
- For every rated feedback request, atomically updates the exact `self_rating` and
  `feedbacked_at`, creates or reuses the current `identity_active` owner,
  confirms the source gallery, coalesces a high-priority discovery job, and
  records durable desired actions. A low rating sets operational
  `is_active=0` but does not remove identity membership. This includes fresh
  ungrouped ratings `1` through `7`.
- The variant feedback path makes no remote rating, favorite, or H@H mutation.
  Ratings `8` through `10` still delete an existing source archive on the
  request path. The independent worker synchronizes remote rating and favorite
  actions: ratings `1` through `7` remove favorites, `8` through `10` move
  confirmed members to the configured alternate category, and `11` routes the
  canonical winner and other confirmed members to their configured categories.
  The worker also cleans up low-rated group archives and sets
  `rated_then_deleted_at` only after an actual deletion.
- Local `11` is stored as desired remote rating `10`.
- Ratings `1` through `10` never create current canonical winner work or
  replacement H@H actions. Candidate identity reviews remain actionable.
- Rating `11` retains canonical scoring, winner review, one-file retention, and
  intentional canonical replacement behavior.
- `--favorite` is not accepted. Ratingless feedback records only
  `feedbacked_at` and performs no favorite operation.
- Ratings `8` through `10` delete an existing source archive after the enqueue
  transaction and set `rated_then_deleted_at` only after that deletion
  succeeds. Rating `11` retains the source archive.
- If no source archive exists for rating `8` through `10`,
  `rated_then_deleted_at` remains unchanged.
- `--dry-run` logs intended API, database, and file actions without making them.

### `yomiko variants <update|list|work|pending-reviews|resolve|ungroup|policy-*>`

Provides the durable gallery-variant workflow:

- `update <gid>` requires a stored local rating from `1` through `11`, updates
  `feedbacked_at`, reapplies stored group/identity intent, and schedules
  background discovery and actions. It returns before metadata refresh or
  worker actions finish. It can reopen a superseded rating action as pending;
  a worker may later send a remote rating, while an already completed action
  with the same target is not necessarily sent again. The former `enqueue`
  syntax is rejected; there is no alias. The exit status and API JSON payload
  shape are unchanged.
- `list [--gid <gid>] [--status <status>]` returns one JSON document containing
  matching groups and their members, jobs, and actions.
- `work [--max-jobs <N>] [--dry-run]` takes the independent non-blocking lock at
  `/tmp/yomiko-variants.lockfile`. A mutating run schedules stale discovery,
  recovers expired leases, repairs the archive-handoff gap, performs locked
  rating-11 archive/H@H recovery, and dispatches `discover`, `evaluate`,
  `policy_scoring_sweep`, `reconcile_actions`, and `reconcile_retention`. One
  invocation advances at most one network discovery group and sends at most 25
  remote mutations. Same-priority normal discovery continuations rank ahead
  of other due jobs, including other job types; higher-priority work still
  wins, and retryable discoveries honor `available_at` without continuation
  rank. Dry-run uses the same continuation ranking. See
  [ADR-0016](./adr/0016-discovery-continuation-scheduling-and-bounded-retries.md)
  for the bounded retry contract. Dry-run takes no lock or lease and makes no
  database, filesystem, or remote mutation; it reports canonical archive,
  H@H-tree, and cooldown state for rating-11 groups.
- Evaluation runs through durable `evaluate` jobs dispatched by `variants work`.
  There is no synchronous public evaluation subcommand; the worker calls
  `variants_evaluate_group` and stores the resulting immutable evaluation.
  It scores scoreable revision terminals with the active expanded policy; a
  lead of at least 30 points selects the top member, while a smaller lead
  creates a canonical-selection review. Valid manual canonical decisions remain
  authoritative, and each job's expected evaluation ID prevents stale work
  from replacing a newer decision.
- Action reconciliation projects the group's desired `self_rating` and effective
  `feedbacked_at` onto scoreable revision terminal galleries idempotently. A no-op
  projection does not advance `galleries.updated_at`; that watermark advances
  only when projected gallery metadata actually changes. Rating-11 cleanup is
  projected only when the `archive_source_galleries` effective archive is a safe
  regular file. During a replacement handoff, the predecessor exact archive
  remains the effective fallback and alternate cleanup is deferred until the
  new terminal archive is committed. A matching canonical GID directory
  anywhere in the H@H tree suppresses automatic requests indefinitely, even
  without `galleryinfo.txt`; otherwise automatic requests use the per-GID
  `hath_last_attempted_at` watermark and a 12-hour cooldown. This keeps
  retention self-healing and the durable retention-to-action handoff
  convergent while preserving action audit history and job coalescing.
- `pending-reviews` returns only currently actionable candidate-identity and
  canonical-selection cards as JSON addressed by review IDs and gallery GIDs.
  It takes no status argument and does not expose retained resolved or
  superseded rows. Cards include frozen evidence and metadata, cover thumbnails,
  and complete score breakdowns for canonical-selection choices. Reads use the
  query-only path and remain independent of the writer gate.
- `variants list` is group diagnostics and no longer includes a `.reviews`
  array. Its `--status` filter matches group activity (`active` or `inactive`),
  review state, job status, or action status; it is not a filter for actionable
  review cards. Use `pending-reviews` for that queue.
- `resolve <review-id> --decision <same-book|different-book|winner> [--gid
  <gid>]` atomically resolves one still-current review. Candidate decisions
  persist manual membership and review provenance without changing the
  automatic match score, then coalesce reevaluation; a same-book decision
  merges active groups into the older group while retaining
  historical rows and the latest feedback intent. Candidate reviews retained
  on merged inactive history remain resolvable through the active survivor and
  continue to block its evaluation until resolved. Winner decisions create a
  durable canonical decision plus a new immutable completed evaluation that
  copies the automatic member scores unchanged, cancel queued evaluations for
  the group, and coalesce action reconciliation. The resolved source review
  remains unsuperseded audit history (`superseded_at IS NULL`).
- `ungroup <gid>... [--force]` takes the worker lock, resolves each selected
  GID to its uploader-revision terminal, and destructively removes that whole
  indivisible chain from every membership, identity pair, and candidate
  identity review while preserving exact-GID rating and feedback timestamps. It
  resets affected durable canonical decisions with reason `identity_reset`,
  then atomically creates a fresh singleton source group for each selected
  terminal using the old group's desired rating and queues discovery without a
  remote rating action. Each non-selected group remainder is also rebuilt
  under a fresh active group before discovery is queued.
- `policy-show [--pretty] [--expanded]`, `policy-check <path|->`, and
  `policy-activate <path|->` provide the compact scoring-policy lifecycle.
  Preview is read-only; activation reuses immutable content and coalesces one
  global scoring sweep when scoring changes.

The feedback command uses one durable identity-aware enqueue path for every
rating `1` through `11`. Low ratings change operational intent and coalesce
rating, favorite-removal, and archive-cleanup actions, but keep the confirmed
same-book class and candidate reviews current. Rated feedback makes no
synchronous remote rating or favorite call. Low-rated archive cleanup is
worker-owned; ratings `8` through `10` still delete the submitted source
archive on the request path. Canonical selection and replacement work are
current only for rating `11`.

Variant-group IDs are relational database keys, not public identifiers. CLI and
API users address variant work by gallery GID or review ID. Normal list,
enqueue, feedback, and worker-reporting payloads omit group IDs; internal worker
and database functions may continue to use them.

The independent discovery worker/scheduler handler uses fixed-rule integer
`matching_revision = 6`. It refreshes every confirmed seed, follows provider
uploader-revision links, constructs deduplicated creator/title queries with the
required Manga plus Chinese tankoubon scope, sends `f_cats=1019`, and searches
normal and expunged results separately. Gdata still validates exact category
`Manga` before metadata enters the database, but category is omitted from all
normalized and public/database metadata shapes.
Search, `gdata`, and popularity work use durable bounded continuations.
Before publication, discovery checks staged data and stored references in
one read transaction. It follows revision chains from complete candidates.
If a check fails, the worker uses the reason and count from the same query.
After a write rollback, the worker checks the snapshot again.

Publication updates remote gallery metadata and preserves local archive
and feedback fields. It checks all affected revision components in the
same write transaction. `first` is supporting
consistency evidence, not a chain identifier; only a unique token-validated
terminal enters the shared `scoreable_revision_terminals` projection. Malformed,
incomplete, cyclic, branching, or multi-terminal components roll back the
publication and retry with bounded diagnostics; they do not become candidate
same-book reviews. Independently discovered in-scope matches still create
candidate reviews. A replaced gallery remains historical evidence but is
excluded from current canonical candidates and user-facing reviews. When a
current child is scoreable, discovery retargets current membership and queues
evaluation; while its archive is being acquired, `archive_source_galleries` may
retain the predecessor's exact archive as the effective fallback. Retryable
jobs preserve their cursor and backoff.
Matching-only migration work queues rediscovery but does not create a scoring
sweep. Scoring-policy activation still coalesces a revision-bound sweep in
batches of 100 groups. Action reconciliation reprojects current intent before
enforcing rating → favorite → H@H → cleanup order; only requests actually sent
consume the global 25-call budget. Rating `11` cleanup requires a regular
effective archive, while missing or unsafe paths remain visible without
falsely recording deletion. `yomiko_uploader_revision_publication_blocked{reason}`
always exports the fixed eight validation reasons, including zero-valued
samples.

### `yomiko list [gid ...] [--max-count <N>] [--format json] [--pending-feedback] [--artist-sorting] [--order-by <field>,<asc|desc>]`

Returns gallery rows from SQLite.

The fixed JSON projection and API archive-path lookup boundary are recorded in
[ADR-0014: Stable gallery list JSON projection](./adr/0014-stable-gallery-list-json-projection.md).

Current behavior:

- JSON format is implemented through `sqlite3 --json`.
- The stable metadata projection contains exactly `gid`, `title`, `title_jpn`,
  `file_count`, `expunged`, `tags`, `rating`, `uploader`, `posted`, `filesize`,
  `thumb`, `favorite_count`, and `rating_count`. `tags` remains SQLite's JSON
  text value. Local archive paths, gallery tokens, revision-chain relation
  fields, feedback state, H@H timestamps, and database timestamps are not part
  of this CLI payload.
- `--pending-feedback` returns downloaded galleries that have neither feedback
  nor a nonzero self-rating and have not already been deleted after rating.
- `--order-by` accepts only `gid` and `hath_requested_at` with an `asc` or `desc`
  direction.
- `--artist-sorting` sorts the flat rows by the first normalized `artist:` tag
  in ascending order, then applies `--order-by` within that ordering. Without
  `--order-by`, results use `gid,asc`; the internal artist sort key is not part
  of the returned row. It does not create nested groups.
- `--group-by` and `--sort-by` are unsupported and rejected as unknown options.
  API callers use `--artist-sorting`.
- JSON is the only supported output format. `--format table` is rejected.

API scripts that need the exact archive filename use the hidden
`yomiko internal archive-paths <gid...>` read command. It returns one
`{gid, archive_path}` object per requested GID, using `null` for unknown GIDs or
rows without an archive. It only selects `file_path` for the supplied GIDs.
`internal` marks an API-oriented narrow projection; it is not CLI access
control. Local users who can execute `yomiko` can invoke the command.

## ExHentai/E-Hentai Integration

Externally owned Web/API/H@H behavior relied on by this integration is recorded
separately in [ExHentai provider behavior](./exhentai.md). This section
describes Yomiko's implementation, not additional provider guarantees.

`lib/exh.sh` contains the network integration:

- Converts browser cookie strings to a Netscape cookie jar.
- Validates/refetches cookies by calling `https://exhentai.org/uconfig.php`.
- Checks current credentials by extracting authenticated API identity from `/mytags`.
- Parses gallery directory names for `gid`.
- Finds gallery tokens by searching ExHentai pages, with a second attempt including expunged galleries.
- Scrapes `apiuid` and `apikey` from `https://exhentai.org/mytags`.
- Calls:
  - `https://api.e-hentai.org/api.php` for gallery metadata.
  - `https://s.exhentai.org/api.php` for rating.
  - `https://exhentai.org/archiver.php` for Hath download requests.
  - `https://exhentai.org/gallerypopups.php` for favorites.

## Database

`lib/db.sh` enables SQLite foreign-key enforcement on every connection,
initializes WAL mode, and applies migrations from `migrations/*.sql` in version
order. Every SQLite CLI process receives a silent, bounded `.timeout`; the
default is 5,000 ms and `YOMIKO_SQLITE_BUSY_TIMEOUT_MS` can override it up to
the 60,000 ms maximum. This and `YOMIKO_DB_WRITER_GATE_TIMEOUT_MS` are optional
Compose environment settings for diagnosing contention; normal operation uses
the defaults. Before each pending migration of an existing database,
it creates a consistent SQLite backup beside the database named
`before-<version>.sqlite3`; for example, migration 011 creates
`data/before-11.sqlite3`. The backup is written to a temporary file and moved
into place only after SQLite completes it, and a backup failure prevents the
migration from starting. Brand-new databases skip these backups. Each
migration and its schema-version record then run in one `BEGIN IMMEDIATE`
transaction, so an error rolls back both before initialization fails.

The query helpers stream the foreign-key pragma, parameter commands, and SQL
through SQLite stdin, return SQLite's exit status directly, and support plain
and JSON output:

- `db_query`
- `db_query_json`

These helpers enable `PRAGMA query_only=ON` after any SQLite CLI parameter
commands, so accidental mutations fail deterministically and readers never
acquire the writer gate. All application mutations use `db_write`, including
bootstrap, migrations, finalizers, maintenance, runtime heartbeats, worker
transactions, scan/archive updates, and API/CLI writes. `db_write` acquires
the stable per-database `/tmp/yomiko-sqlite-writer-<sha256(DB_PATH)>.writer.lock`
inode with restrictive permissions and holds it only while one SQLite process
executes. Its short-lived matching `.owner` marker records only an allowlisted
component, PID, and start time for timeout diagnostics. These control files
live in the container's `/tmp`, not beside a bind-mounted database, and the
lock inode is never removed while the container is running.
`YOMIKO_DB_WRITER_GATE_TIMEOUT_MS` independently bounds the cooperative gate
wait (also capped at 60,000 ms). Thus a failed writer wait is bounded by the
gate timeout plus the SQLite busy timeout, excluding the transaction's own
execution time. The `/tmp` gate coordinates cooperating processes in one
container; if multiple containers share a database, SQLite's busy timeout is
the cross-container protection and only one Yomiko container should normally
own a database.

WAL still permits readers to run alongside a writer, but SQLite itself permits
only one writer. The gate coordinates cooperating Yomiko processes while the
SQLite busy timeout covers direct/non-cooperating connections and the small
race between gate acquisition and transaction start. Diagnostics use stable
contexts such as `startup`, `runtime:variant_worker`, `variant_worker`,
`archive`, `api:<command>`, and `cli:<command>`; they never include SQL,
tokens, paths, IDs, request payloads, or remote error text. A timed-out gate
returns status 75. The helper invokes SQLite exactly once and never blindly
replays a SQL stream. Domain locks remain responsible for scan, worker,
archive, and H@H command invariants; no command-level writer lock is held over
network, filesystem, conversion, compression, or rename work.

Arbitrary text parameters are converted to hexadecimal SQLite expressions by
`db_parameter_text`. This keeps quotes, backslashes, newlines, and other text
out of the SQLite CLI dot-command tokenizer while preserving the original
UTF-8 value.

### Schema State

`001_initial_schema.sql` creates `galleries` with:

- `gid`
- `token`
- `title`
- `title_jpn`
- `file_count`
- `expunged`
- `tags`
- `rating`
- `file_path`
- `self_rating`
- `is_synced`
- `created_at`
- `updated_at`
- `rated_then_deleted_at`

`002_rename_is_synced.sql` adds:

- `feedbacked_at`

Then it backfills `feedbacked_at` based on `is_synced` and drops `is_synced`.

`003_add_hath_requested_at.sql` adds:

- `hath_requested_at`

`004_validate_gallery_tags.sql` adds insert and targeted-update triggers that
reject null tags, malformed JSON, and JSON values that are not arrays. Existing
null values are left untouched; no supported tag-repair command is currently
provided for legacy rows.

After all current migrations, the effective `galleries` table uses
`feedbacked_at` instead of `is_synced`, includes `hath_requested_at` for the
latest successful H@H request, and includes nullable
`hath_last_attempted_at` for the latest authorized automatic or manual attempt,
including uncertain outcomes.

`005_gallery_variants.sql` adds normalized metadata needed by later matching
and scoring: `uploader`, `posted`, `filesize`, `thumb`, and the `first`,
`parent`, and `current` chain GID/gallery-token pairs (stored in the legacy
`*_key` columns). Migration 020 removes the
historical `category` column after enforcing exact gdata category `Manga` at
ingestion. Metadata refreshes preserve established feedback and archive
lifecycle columns.

Migration 005 also creates:

- immutable, independently hashed `variant_policy_revisions`, seeded with one
  active initial policy;
- `variant_groups` and `gallery_variants` for desired rating, lifecycle,
  membership, evidence, metadata snapshots, and canonical state;
- immutable `variant_evaluations`, plus `variant_reviews` for candidate and
  winner decisions (`ungroup` intentionally deletes affected candidate
  reviews);
- durable `variant_jobs` and `variant_actions` with status, retry, scheduling,
  lease, error, and audit fields.

Migration 006 adds nullable nonnegative favorite/rating counts and their detail-
page fetch timestamp. It preserves the legacy migration-005 policy revision for
audit and activates the canonical expanded form of the initial compact scoring
policy. A small native `utf8proc` helper supplies two-pass NFKC normalization
and full Unicode case folding; `jq` owns policy validation, matching, and local
score computation.

Migration 007 adds the fixed matching revision plus leased discovery runs and
candidate staging, allowing bounded discovery to resume without replacing the
last completed snapshot.

Migration 008 adds scoring targets to evaluation/sweep jobs, action leases and
error classifications, winner-review supersession evidence, and the indexes
and triggers used by operational claims, retries, and cursors. Pre-upgrade
in-flight actions become retryable with an uncertain outcome.

Migration 009 materializes every historical `self_rating` from `1` through
`11` as an identity-discovery group unless the gallery is already a confirmed
member. It creates only confirmed source memberships and queued
discovery jobs; normal actions are projected later, after discovery and any
required reviews and evaluation.

Migration 010 advances only the known default scoring policy with the canonical
page-count component while preserving customized active policies.

Migration 011 creates `gallery_identity_pairs`, keyed by normalized
`(low_gid, high_gid)` and pointing at the current resolved candidate review.
It backfills agreeing reviews deterministically and aborts after printing exact
GID pairs when historical decisions disagree or contradict active membership.
Active confirmed groups form the current same-book equivalence classes;
different-book edges are lifted across those classes. A reusable reconciliation
projection suppresses same-class, known-negative, and duplicate raw pending
rows while retaining their frozen evidence, leaving one actionable review for
each unknown unordered class pair. Discovery, resolution, evaluation routing,
worker scheduling, and ungroup consume that projection. Ungroup recomputes it,
so questions reopen when their former class inference no longer holds. The
lowest active group ID survives a merge independently of review direction.

Migration 012 compacts legacy variant evaluation snapshots to the authoritative
scoring fields and keeps `variant_evaluations.member_scores_json` as the sole
durable score breakdown. Winner-review output and list output derive compact
breakdowns by joining the referenced evaluation; `gallery_variants` no longer
stores a duplicate JSON breakdown. The migration queues a durable post-commit
`VACUUM`, and startup remains blocked until that maintenance succeeds.

Migration 013 updates the built-in scoring policy while preserving customized
active policies and queues the corresponding scoring sweep. Migration 014
installs the fixed official-chain matching policy and derives replacement
visibility from live `current_gid` chain metadata. It preserves the previous
policy revision and scoring/operations hashes, activates the new revision, and
queues matching-revision rediscovery without a scoring sweep. Review list/API
serialization, candidate projection, winner choices, and review resolution all
exclude definitely replaced galleries while retaining historical rows and
frozen evidence.

Migration 015 applies the current scoring weights to the active policy,
preserves unrelated operator-owned policy choices, and queues a scoring sweep
for existing variant groups.

Migration 016 adds the H@H attempt watermark and conservatively backfills it
from successful-request and possibly-sent action history. It normalizes the
known blocked rating-11 cleanup state by superseding cleanup retries, preserving
their diagnostics and attempt counts, and coalescing immediately runnable
reconciliation jobs. Filesystem truth is intentionally left to runtime
recovery under the per-GID archive lock.

Migration 017 adds the read-only `variant_job_diagnostics` view. It emits one
row per variant job and derives scheduling, lease, and job-error fields from
`variant_jobs`. For current queued or leased `reconcile_actions` jobs only, it
also aggregates active group actions, retry availability, action lease
expiries, and CLI-readable action summaries. Historical jobs and other job
types intentionally expose empty action diagnostics because actions do not have
durable parent-job ownership. The view does not infer worker, remote-write, or
filesystem health.

Migration 018 adds `variant_canonical_decisions`, the durable current projection
of manual canonical choices. Each active row is tied to its source
canonical-selection review,
policy revision, selected confirmed member, and sorted confirmed-member
fingerprint; a partial unique index permits at most one active choice per
group. The migration backfills only the latest unambiguous resolved winner that
still selects a confirmed member, accepts the historical
`resolved_at = superseded_at` resolver-ordering signature, and marks pending
duplicate canonical-selection reviews non-actionable. It also adds
`variant_jobs.expected_evaluation_id` and validation/fill triggers so queued
evaluation work is bound to the active evaluation generation. Runtime scoring
reuses a still-valid decision, explicitly supersedes decisions invalidated by
member removal or member-set changes, and preserves policy-change choices;
`ungroup` uses the `identity_reset` status and reason.

Migration 019 adds nullable `variant_evaluations.canonical_decision_id` with an
index and insert validation. Resolver-created and later evaluations that
project an active manual canonical link to that decision; automatic and
review-blocked evaluations remain unlinked. It normalizes only the mutable
legacy identity projection by subtracting the recorded integer `+9999` or
`-9999` once and removing that field, while preserving review provenance and
membership state. Unexpected adjustment types or values abort the migration.
Active groups whose current evaluation contains the historical manual-winner
component receive one coalesced local evaluate job; immutable historical
evaluations are not rewritten and no remote action is created by migration.

Migration 020 purges safe explicitly categorized non-Manga galleries and their
direct local variant history, aborting with GID diagnostics if a target has a
local archive, group source/canonical role, selected evaluation canonical, or
winner-review choice. It preserves NULL-category legacy rows and performs no
remote compensation. It removes category keys from surviving snapshots,
compacts resolved candidate-review snapshots to GID-only objects, and clears
completed discovery candidates/cursors while retaining failed and retryable
staging. The migration queues `vacuum_after_020`; startup remains blocked until
`VACUUM` succeeds. The automatic `before-20.sqlite3` backup remains in place
until an operator validates the upgrade and removes it manually.

Migration 024 adds `variant_job_outcome_counters` and its lifecycle trigger.
The table is initialized with all five supported job types crossed with the six
bounded outcomes at zero. It deliberately does not reconstruct events from
retained terminal rows. The trigger increments only recognized durable
transitions and runs inside the transaction that changes `variant_jobs`, so a
rollback cannot leave an event counter separated from job state. Metrics reads
expose the fixed matrix as
`yomiko_variant_job_outcomes_total{job_type,outcome}`.

Migration 025 adds the read-only `variant_review_product_lifecycle` projection
described above. It contains no visibility, class, group, timestamp, or
mutation state and does not change review retention or resolution behavior.

Migration 026 adds `variant_groups.identity_active` as the durable current
same-book authority, independent of operational `is_active` and rating intent.
It deterministically selects one owner for overlapping historical confirmed
groups, copies confirmed membership to that owner while retaining audit rows,
installs identity-ownership guards, and rebuilds the class/review views against
the new authority. It supersedes current winner/evaluation/H@H work below
rating 11, queues only rated identity discovery, and performs no remote,
archive, or userscript side effect.

Migration 027 makes provider uploader-revision chains first-class. It derives
the token-validated revision facts and archive handoff from
`first`/`parent`/`current` relations, normalizes current identity and action
consumers to one scoreable revision terminal, and removes the mutable
`gallery_variants.metadata_snapshot_json` copy. Migration 028 publishes the
canonical read-only `scoreable_revision_terminals` and
`archive_source_galleries` views and removes the old view objects; it does not
install compatibility aliases. Live gallery rows are the scoring authority;
immutable evaluation and review snapshots retain audit inputs. Publication
rolls back when a component is incomplete or malformed, and
`yomiko_uploader_revision_publication_blocked{reason}` exports the fixed eight
zero-filled validation reasons. The archive-source projection keeps an exact
predecessor archive until a replacement terminal archive is committed.

Migration 033 calculates the terminal GID, ordered member GIDs, and validation
results once per uploader revision component. The `revision_members` view
returns one row per gallery. The identity views use the component GID and
the scoreable terminal flag for each endpoint. A pending candidate review
affects its original owner and the active groups of both endpoints.

Each operation defines its initial GIDs in `revision_seed(gid)`. Keep the
selection rules with the operation. Status and list share the query that
reads `:requested_gids`. Publication and candidate decisions use their
existing scope tables.

`gallery-status` stores one row per revision in the temporary table
`status_revisions`. The identity and archive queries read this table in
the same transaction. The input list determines the output order and
preserves duplicate and unknown GIDs.

`variants_revision_projection_sql` follows matching GIDs and tokens in both
directions. Only `parent` and `current` connect revisions. The `chain` option
follows these links. The `identity` option also starts separate revision
chains for related pairs and confirmed members of active groups. Both
options use the same component checks. See
[ADR-0007](./adr/0007-read-only-review-and-bounded-variant-evaluation.md)
for the evaluation rules and the available output fields.

For operational inspection, the compact queue query is:

```sql
SELECT job_id, job_type, group_id, source_gid, status,
       job_attempt_count, diagnostic_state, active_action_count,
       next_action_available_at, wait_until, reason
  FROM variant_job_diagnostics
 WHERE status IN ('queued', 'leased')
 ORDER BY job_available_at ASC, priority DESC, job_id ASC;
```

Use structured columns such as `diagnostic_state`, action counts, and
timestamps for monitoring. `reason`, `active_actions`, and `action_errors` are
human-readable SQLite CLI summaries and must not be parsed by application code.

Constraints, partial indexes, and triggers enforce active policy uniqueness,
coalesced runnable jobs, one current identity group per gallery, valid review
shapes, valid canonical/evaluation relationships, revision-bound scoring work,
one active durable canonical decision per group, evaluation-generation guards,
and action lease/error consistency.

## HTTP/API Surface

`server/httpd.conf` configures BusyBox `httpd`:

- `/health` is rewritten to `/api/health.sh`.
- `/metrics` is rewritten to `/api/metrics.sh`.
- `/yomiko.user.js` is rewritten to `/api/install_userscript.sh`.
- `*.sh` files execute via `/bin/bash`.
- `.webp` is served as `image/webp`.

Implemented API scripts:

Mutation endpoints (`update_cookies.sh`, `hath_download.sh`, `feedback.sh`, and
`review_resolve.sh`)
require `Authorization: Bearer <YOMIKO_API_TOKEN>`. They return `503 Service
Unavailable` if no token reaches the API layer, and reject missing or incorrect
credentials with `401 Unauthorized`. On web-enabled container startup, the
entrypoint uses a configured token, reloads one from `data/api-token`, or
generates and persists a new one. CLI-only mode does not create or require a
token. Read-only endpoints do not require this token. The debug Compose service
binds to `127.0.0.1:62080` by default; use a trusted reverse proxy and preserve
the authentication boundary before changing `YOMIKO_BIND_ADDRESS` to expose it
remotely.

The shared query parser serves `hath_download.sh`, `galleries.sh`,
`pending_feedback_galleries.sh`, `feedback.sh`, `review_resolve.sh`, and
`archive_download.sh`. It decodes keys and values once. It changes `+` to a
space and rejects malformed percent escapes and raw or decoded ASCII control
bytes. A pair without `=` has an empty value. A missing key stays absent.
Recognized scalar parameters return `400` when they appear more than once
after decoding, including when the spellings differ. The galleries endpoint
accepts repeated `gids` and `gids[]` array values, but rejects `fields[]`.
Common JSON errors use a shared body. Some routes add fields such as
`max_bytes`. Each route sets its response status and route-specific headers.
The shared response helper sends the status first, then security and CORS
headers. Archive download keeps its text errors and binary download headers.

- `web/api/health.sh`
  - Returns `200 OK`.

- `web/api/metrics.sh`
  - Accepts only `GET` and returns `405 Method Not Allowed` plus `Allow: GET`
    for other methods.
  - Uses the file-backed `YOMIKO_METRICS_TOKEN_FILE` bearer credential and
    returns Prometheus text format with `Cache-Control: no-store`.
  - Calls `yomiko metrics` only after capturing its complete output, so a
    failed SQLite read cannot produce a successful partial response.

- `web/api/install_userscript.sh`
  - Serves `web/yomiko.user.js` as JavaScript.
  - Replaces placeholders:
    - `__YOMIKO_USERSCRIPT_NAME__`
    - `__YOMIKO_BUILD_VERSION__`
    - `__YOMIKO_CONNECT_HOST__`
    - `__YOMIKO_API_BASE__`
    - `__YOMIKO_API_TOKEN__` with the configured token.

- `web/api/update_cookies.sh`
  - Accepts only `POST`.
  - Requires the bearer token.
  - Requires a decimal `Content-Length` from 1 through 65,536 bytes and reads
    the complete raw request body as the browser cookie string without
    selecting a subset of cookies. Larger requests receive `413` before the
    body is read; missing, malformed, or truncated bodies receive `400`.
  - Bounds its read-only ExHentai cookie-validation request to a 10-second
    connection timeout and a 30-second total timeout.
  - Calls `yomiko login --cookie <cookie-string>`.
  - Returns JSON success or error.

- `web/api/hath_download.sh`
  - Accepts only `PUT`.
  - Requires the bearer token.
  - Reads `gid` from the query string, e.g. `/api/hath_download.sh?gid=123456`.
  - Calls `yomiko hath <gid>`.
  - Returns JSON success or error.

- `web/api/galleries.sh`
  - Accepts only `GET`.
  - Limits the query string to 4,096 bytes and accepts at most 50 GID values,
    counting duplicates and values expanded from every supported query form.
  - Reads `gids` from the query string and rejects the removed `fields` parameter.
  - Supports comma-separated values, bracketed comma-separated values, repeated `gids[]` keys, and repeated plain `gids` keys.
  - Raw square brackets must be URL-encoded or requested with `curl --globoff` when using `curl`.
  - Calls `yomiko gallery-status`.
  - Returns `{success, projection_version:2, galleries:[...]}`. Each known row
    includes exact `self_rating`, identity class, acquisition state,
    local-state relation,
    and evidence kind; unknown GIDs return `state:"unknown"` and no local
    authority. The result is read-only and never authorizes H@H.

- `web/api/pending_feedback_galleries.sh`
  - Accepts only `GET`.
  - Reads optional `max_count` and `order_by` from the query string.
  - `max_count` defaults to `50` and rejects values above `50`.
  - `order_by` accepts only `gid` or `hath_requested_at` with an `<asc|desc>`
    direction and defaults to `hath_requested_at,asc`.
  - The endpoint always calls `yomiko list` with `--artist-sorting`; this
    preserves the flat response while keeping artists in a stable order.
  - The feedback page has no sort selector and requests at most 20 galleries.
  - Calls `yomiko list --format json --pending-feedback --artist-sorting`, then
    resolves all returned archive filenames in one
    `yomiko internal archive-paths <gid...>` call when the list is nonempty.
  - Returns the pending-feedback fields used by the page: `gid`, `title`,
    `title_jpn`, `file_count`, and `file_path`. The HTTP `file_path` field is
    retained for compatibility even though it is omitted from general CLI list
    output.

- `web/api/feedback.sh`
  - Accepts only `PUT`.
  - Requires the bearer token.
  - Reads `gid` and `rating` from the query string. A supplied `favorite`
    parameter is rejected with `400 Bad Request`.
  - Calls `yomiko feedback <gid> --rating <rating>`.
  - Returns JSON success or error, including `variant_queued`. It is `true` for
    every accepted rated request (`1` through `11`).

- `web/api/pending_variant_reviews.sh`
  - Accepts only `GET` with no query parameters; any query returns `400`.
  - Calls `yomiko variants pending-reviews`, validates that every card is
    pending, the actionable count equals the number of cards, and the JSON
    omits relational group IDs and legacy schema aliases.
  - Is read-only and does not require the bearer token. The former
    `/api/reviews.sh` route has been removed and returns `404`.

- `web/api/review_resolve.sh`
  - Accepts only `PUT` and requires the bearer token.
  - Reads `review_id`, an allowlisted `same-book`, `different-book`, or `winner`
    decision, and a required `gid` only for winner decisions.
  - Calls `yomiko variants resolve`; stale or concurrently resolved reviews
    return `409 Conflict` so clients can refresh cleanly.
  - Validates and returns the canonical `canonical_gid` result field.

- `web/api/archive_download.sh`
  - Accepts only `GET`.
  - Reads and validates `gid`, then calls
    `yomiko internal archive-paths <gid>` to resolve the exact recorded archive
    filename.
  - Rejects unsafe recorded paths and serves only validated regular,
    non-symlink archives as `application/x-7z-compressed`.
  - Is read-only and does not require the bearer token.

- `debug/web/api/echo_inspector.sh`
  - Debug-only endpoint that returns request method, URI, query string, headers,
    full CGI environment, and body.
  - The Docker `debug` target copies it to `web/api/echo_inspector.sh`; the
    production `runtime` target does not contain it.

- `web/api/_middleware.sh`
  - Centralizes API-mode setup, command-failure logging, mutation bearer-token
    authentication, CORS handling, and the separate file-backed metrics bearer
    authentication helper. It also parses query strings and renders shared
    JSON error bodies.
  - Exports `YOMIKO_CLI_IN_API_MODE=1` so CLI commands called from API scripts
    suppress normal CLI logs.
  - Allows requests without an `Origin`, requests from
    `https://exhentai.org` or `https://e-hentai.org`, and same-host origins.
    Other origins receive `403 Forbidden`.
  - Handles `OPTIONS` preflight and advertises `GET`, `POST`, `PUT`, and
    `OPTIONS`.
  - `apply_middleware_cors` checks the origin and handles `OPTIONS`. It enables
    CORS headers for the route response.
  - The shared response helper sends `Status` first, then the security headers.
    It adds CORS headers when the route enabled CORS. The metrics route uses
    the security headers and does not use CORS.

BusyBox serves static files such as `feedback.html` directly, outside this CGI
middleware. The feedback page currently has inline styles and module code and
loads Petite Vue from `unpkg.com`, so any security headers added by the outer
Caddy/reverse-proxy layer must use a compatible policy. A read-only HTTPS
check through the Caddy debug host on 2026-10-02 found the CGI
`/api/health.sh` response includes all three headers, while `/feedback.html`
includes none of them. The production host's effective headers and feedback
page behavior still need browser verification through the deployed proxy and
domain; the debug-host check used `curl -k` and did not validate browser trust
or rendering.

## Web Frontend and Userscript

`web/index.html` is currently a minimal page showing `200 ok`.

`web/index.css` only removes default body/html margin.

The HTML pages and dynamically installed userscript use `web/favicon.webp`.

`web/yomiko.user.js` is a Tampermonkey/Greasemonkey-style userscript:

- Matches ExHentai and E-Hentai pages.
- Posts `document.cookie` to `${API_BASE}/api/update_cookies.sh`.
- Uses a `localStorage` timestamp to limit cookie refresh attempts to once every two hours across tabs on the same origin.
- Keeps the cookie refresh and gallery polling intervals as constants near the top of the script.
- Sends the injected bearer token with that mutation request.
- Requests derived gallery status from `galleries.sh` without a token because
  it is read-only. Projection version 2 returns the exact `self_rating`,
  `identity_class_gid`, `acquisition_state`, `local_state_relation`,
  `local_state_gid`, and `evidence_kind` alongside `hath_requested`, `downloaded_unrated`,
  `rated_non_11`, `rated_11_canonical`, `rated_11_alternate`,
  `no_local_state`, or `unknown`.
- Polls for unchecked gallery cards every 500 milliseconds and annotates cards
  from the returned state. Each status request contains no more than 40 distinct
  GIDs and no more than 4,096 query bytes. A failed read retries after 1 second.
  The wait doubles after each failure up to 30 seconds. It returns to 1 second
  after all failed GIDs recover. Numeric exact scores are shown for ratings `1`
  through `10`; `local_state_relation` distinguishes an exact archive/request
  from a committed archive on another confirmed member. H@H attempts and
  accepted requests are exact-only and never produce a same-book-requested
  marker.
- The status read never calls an H@H mutation and exposes no request decision;
  direct H@H requests remain possible and are left to the user.

`web/feedback.html` uses **Feedback** and **Variant reviews** tabs at one URL
with one API token. Every load defaults to **Feedback** and tab selection is
not persisted; the review tab retains a visible pending count. The page loads
pending galleries, pending candidate-identity/canonical-selection reviews, and
archive downloads
through read-only `GET` endpoints. Candidate cards show
the source/candidate cover thumbnails, metadata, evidence components,
separate Expunged/Not Expunged and Archived/Not Archived states,
contradictions, and manual same/different actions. Category is omitted because
variant discovery is scoped to Chinese tankoubon. Candidate reviews sharing a
feedback/source GID render as one batch: the source appears once and each
candidate tile keeps independent evidence and Same/Different controls. Winner
cards show each
scoreable choice's cover thumbnail, archive state, and full score breakdown with
an explicit canonical action. Successful review
mutations refresh the review list; stale conflicts surface an error and also
refresh it. Review and feedback `PUT` requests send the token entered in the
page's password field. Clicking "Use token" saves it to `localStorage` so it is
restored into the input on the next page load; clearing the field and clicking
the button removes the saved token. The page requests at most 20 pending
galleries, has no sort selector, and offers ratings `1` through `11`. Favorite
operations follow the rating-based policy documented above. Feedback success
removes only the requested GID from the current SPA state, closes the dialog,
and shows a success toast; it does
not reload, re-request the queue, or automatically fill the vacant slot.
High-rating feedback queues work. The page loads Petite Vue 0.4.1 from
`unpkg.com`.

The userscript is served dynamically through `/yomiko.user.js` so its name,
container build version, host, API base, and token placeholders can be filled
based on the image target and request. Production uses the stable `Yomiko`
identity and debug uses `Yomiko (Debug)`; the userscript's own numeric version
is independent of the container build version shown in its description.

## Container and Compose Setup

`docker/Dockerfile`:

- Uses Alpine `3.25.1` by default for the test, debug, and production images.
- Installs:
  - `7zip`
  - `bash`
  - `curl`
  - `fd`
  - `imagemagick`
  - `imagemagick-jpeg`
  - `imagemagick-webp`
  - `jq`
  - `ripgrep`
  - `utf8proc`
- Copies the `busybox-extras` executable from an Alpine `3.24.4` stage to
  `/usr/sbin/httpd`. BusyBox 1.38.0 rejects `OPTIONS` and `PUT` before CGI
  runs. Remove this stage when the default Alpine package passes both HTTP
  status tests.
- Builds the SQLite 3.53.7 CLI from source as a temporary workaround.
  The test, debug, and production images use the same executable.
  [ADR-0018](adr/0018-temporary-sqlite-version-pin.md) gives the conditions
  for an update to the latest stable SQLite release.
- Compiles `/usr/local/bin/utf8proc-nfkc` in a separate build stage using
  `build-base` and `utf8proc-dev`; compiler packages are absent from runtime
  images.
- Creates non-root user `yomiko` with UID/GID `1000`.
- Defines separate test, debug, and production runtime targets on shared base
  stages. The test and debug targets install `shellcheck`.
- Copies the complete Docker build context into the test target, adds debug-only
  web files to the debug target, and excludes them from the production runtime
  target.
- Exposes port `80`.
- Defines a mode-aware healthcheck: web mode requests
  `http://localhost/health`, while CLI-only mode checks that the initialized
  SQLite file exists.
- Runs `/home/yomiko/entrypoint.sh`.
- Does not set a container memory cap. Archive conversion defaults to four
  concurrent jobs.
- Each ImageMagick process defaults to a 1 GiB memory limit, a 1 GiB map limit,
  and one thread. Override `MAGICK_MEMORY_LIMIT`, `MAGICK_MAP_LIMIT`,
  `MAGICK_THREAD_LIMIT`, or `YOMIKO_CONVERSION_JOBS` to change these limits.
- 7z compression has no extra virtual-memory cap when `YOMIKO_7Z_MEMORY_LIMIT` is unset or empty. Set it to `KiB`, `MiB`, or `GiB` (for example, `512MiB`) to apply a per-process virtual-memory limit.

`docker/docker-compose.yaml`:

- Runs the published `ghcr.io/flandredaisuki/yomiko:latest` production image.
- Pulls the image whenever the service starts, initializes a minimal PID 1, and
  restarts unless explicitly stopped.
- Publishes `0.0.0.0:62080` to container port `80` by default.
- Requires non-empty `HOST_HATH_DOWNLOAD_DIR` and `HOST_ARCHIVED_DIR` values
  during Compose interpolation.
- Accepts an optional `YOMIKO_API_TOKEN`; web mode persists the configured value
  or generates and persists a token in `/home/yomiko/data/api-token`.
- Accepts `YOMIKO_METRICS_TOKEN_FILE` as the path to a separately mounted,
  file-backed metrics bearer secret; unlike the API token, Yomiko does not
  generate or persist this secret.
- Passes optional runtime and ImageMagick settings through only when their
  corresponding environment variables are configured. `YOMIKO_ENABLE_WEB`
  defaults to `true` inside the container; `false` disables `httpd` while
  leaving database initialization and the periodic CLI scanner running.
- Passes `YOMIKO_CANONICAL_FAVORITE_CATEGORY` and
  `YOMIKO_ALTERNATE_FAVORITE_CATEGORY` to the operational worker. Both must be
  distinct digits from `0` through `9`; invalid values pause only favorites.
- Mounts:
  - `${HOST_HATH_DOWNLOAD_DIR}` to `/home/yomiko/hath`
  - `${HOST_ARCHIVED_DIR}` to `/home/yomiko/archived`
  - `${HOST_DATA_DIR}` to `/home/yomiko/data` when configured
- Uses the Docker-managed `yomiko-data` volume for `/home/yomiko/data` when
  `HOST_DATA_DIR` is not configured.
- Uses the image's non-root `yomiko` user with UID/GID `1000`, so every mounted
  directory must be readable and writable by that user.
- Has no local build, source watch, or test service.

`docker/.env.example` documents the production Compose settings: required host
paths, optional API token override, network binding, optional persistent data
bind, conversion concurrency, ImageMagick limits, optional 7z memory limit, and
the two reserved variant favorite categories. It also exposes
`YOMIKO_ENABLE_WEB=true` as the default and documents `false` as the standalone
CLI scan/archive mode. `HOST_LOG_DIR` is deprecated for scheduler output. The
commented mount in `docker/docker-compose.yaml` can still persist the SQLite
writer diagnostic log, but scan and worker output stays in Docker's log stream.

Development and verification use the `yomiko-playground` skill. Its generated,
self-contained Compose file builds the current worktree, initializes and
migrates an isolated production snapshot, starts a loopback-only web service,
and exposes a one-shot test service. The repository intentionally has no
separate debug Compose file.

## Tests and Development Checks

`tests/run.sh` is a Bash test harness that uses temporary directories and
repository fixtures rather than an external test framework. The suite covers
shared logging and memory helpers, database query and migration failure
behavior, gallery parsing and metadata validation, cookie conversion, CLI
argument validation, archive failure recovery and locks, API
CORS/authentication/error isolation, userscript and feedback-page integration,
variant schema/policy/scoring/enqueue/list/worker/feedback behavior, queued
H@H retry recovery and cooldowns, guarded cleanup, and both entrypoint modes.

The harness runs selected tests in a bounded worker pool. It defaults to 16
workers; `YOMIKO_TEST_JOBS` accepts values from 1 through 64. Each worker gets
its own temporary root and SQLite writer-lock directory. The harness stores
worker output and status separately, then reports results in registration
order. Archive and scan tests that contend on fixed `/tmp` locks share a serial
lane, while unrelated tests continue running in the pool. Several long
revision-chain, action-budget, migration, publication-fault, and handoff tests
are registered near the start so their work overlaps the rest of the suite.

At startup the harness builds one fully migrated current-schema SQLite seed in
the background. Runtime and publication-fault fixtures copy it into distinct
per-test databases before adding their fixture rows. Migration tests still
create their intended older schema and invoke the real migrations, preserving
rollback and upgrade coverage.

Run it through the `yomiko-playground` skill from the repository root:

```bash
./.agents/skills/yomiko-playground/scripts/yomiko create --start
./.agents/skills/yomiko-playground/scripts/yomiko --playground PLAYGROUND_DIR test
YOMIKO_TEST_JOBS=24 ./.agents/skills/yomiko-playground/scripts/yomiko --playground PLAYGROUND_DIR test
./.agents/skills/yomiko-playground/scripts/yomiko --playground PLAYGROUND_DIR test --filter 'identity reconciliation'
```

The Dockerfile's `test` target copies the Docker build context and runs
`/home/yomiko/tests/run.sh`; the playground Compose file exposes the same
target as the one-shot `yomiko.test` service. The runtime images do not contain
the test tree. `create --start` applies migrations to the copied database;
use the same dispatcher with `--playground PLAYGROUND_DIR` for targeted
migration or CLI checks. `test --filter TEXT` selects tests whose registered
name contains `TEXT`; the dispatcher forwards `YOMIKO_TEST_JOBS` to the test
container.

An isolated playground comparison measured the original sequential suite at
191/191 tests in 516.85 seconds, then the current 195/195-test suite at 19.90
and 20.69 seconds with the default 16 workers (about 25× less elapsed time
using the slower current run). The baseline and current timings were measured
on the same host and playground workflow, but they are single-host measurements;
CPU, container load, filesystem cache, Docker build cache, and three new
harness checks plus one split registration affect wall time, so the ratio is
not a portable performance guarantee. The design and experiment history are
recorded in [ADR-0012: Parallel playground test harness](./adr/0012-parallel-playground-tests.md).

## Current Dependencies and Assumptions in Code

The runtime directly uses Bash, SQLite, jq, curl, ripgrep, fd, ImageMagick,
7-Zip, `utf8proc` through the compiled `utf8proc-nfkc` helper, `flock`, and
standard Alpine/BusyBox utilities. The image is expected to provide that
complete command set through the Dockerfile's build stages, package list,
and Alpine/BusyBox base environment. Python is not a runtime or test-image
dependency.

## Notable Current Gaps / Risks

- Legacy galleries whose `tags` value was null before migration 004 may remain
  unrepaired. `repair-tags` was retired without a replacement; see ADR-0013.
- Read-only API endpoints, including archive downloads, do not require the
  bearer token. Network exposure must therefore be limited to trusted clients.
- The feedback page depends on `unpkg.com` at runtime for Petite Vue.
- Remote rating/favorite failures are recorded and retried by durable variant
  actions after feedback returns; the API response confirms local enqueueing,
  not completed ExHentai state. Ratings `8` through `10` still delete the
  submitted source archive synchronously after enqueueing.
- `cmd_archive` passes `"${gallery_dir}/*.webp"` as one quoted argument and
  relies on 7-Zip, rather than the shell, to expand the wildcard.
- Migrations require SQLite support for `ALTER TABLE ... DROP COLUMN`, as noted in `002_rename_is_synced.sql`.
