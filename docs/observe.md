# Observability product

`stats-observe` is the error-tracking and application-telemetry product in
`packages/xsh-observe`. Services send application events and interval frames
to `POST /ingest/observe/v1/:service/batches`; the store groups failures into
issues, totals application work, and judges incidents and producer coverage.
The service identity, event shapes, and limits are in the
[integration contract](integration.md#5-telemetry-protocol-version). This page
holds the store design, the data model, the limits, and the invariants.

## Design

| Area | Decision |
| --- | --- |
| Ingest | JSON batches of 0 to 128 events and optional interval frames, authenticated by the service ingest token |
| Storage | One SQLite store per registered service, `stats.sqlite.observe/<service>.sqlite` |
| Retention | 7 days, enforced on every read and by a bounded cleanup pass |
| Grouping | Fingerprints over the application identity, or over normalized diagnostic stacks |
| Core | Pure XSH modules with no host imports: model, codec, grouping, frames, SQL |
| UI | Server-rendered dashboard pages and the CLI, `packages/xsh-statsctl/statsctl.xsh` |
| Encoding | JSON in both directions; stored event payloads are canonical JSON text |

`packages/xsh-server` owns the process and the store directory: `dispatch.xsh`
parses and authenticates a request and calls `observe_routes.handle` in
`packages/xsh-observe` with the opened store and the service registration.
`observe_routes.xsh` owns the route shapes and responses; `observe_store.xsh`
owns ingest, issues and cleanup in one SQLite transaction per write.

## Data model

- **Occurrence and issue.** An `observe_occurrences` row per failure, and an
  `observe_issues` row per fingerprint that holds open or resolved state and
  when it last changed. The issue row also holds its lifetime count, first seen
  and last seen, updated in the ingest transaction, so evicting or expiring
  occurrence rows never lowers them. An issue is read with its count and the
  number of occurrences still retained. An issue that began before these
  counters existed starts from the occurrences retained at the upgrade and reads
  `countExact: false`; its count is a lower bound for as long as it lives. So
  does an issue that got its row after occurrences were stored while the issue
  table was full: it starts from those retained rows. The counters are written
  once per issue per ingest batch. The row expires 7 days after the issue's
  last occurrence, not when its occurrence rows go: an issue whose rows were
  all evicted still reads, with `retainedOccurrences: 0`, and keeps its count
  and onset if it recurs within the 7 days.
- **Grouping.** The fingerprint is SHA-256 over a version tag
  (`GROUPING_VERSION`), the published `operation`, the exception name, and up to
  5 in-app function names. A message, with digits and long hex runs
  normalized, is used only when there is no in-app frame.
  `observe_grouping.xsh` owns stack parsing, normalization and message
  redaction.
- **Application failures.** An application telemetry event whose outcome is
  not `ok` and that carries `error.code` (`docs/integration.md`, section 5)
  adds one occurrence with source `application`, from the service, the
  operation and the code. The event's `release` is the occurrence version and
  its trace id, when present, the occurrence trace. The occurrence is written
  in the same transaction as the event, so a duplicate event id adds none. A
  failure without a code is counted in the operation totals and never grouped.
  `observe_failures.xsh` derives the grouping record; a `diagnostics` object
  replaces the code fingerprint with the normalized stack fingerprint, and
  messages are stored only for names a service policy marks safe.
- **Retention.** `expires_at = min(event time, first receipt) + 7 days`. Every
  query filters to the retained window, so an expired row is unreadable before
  cleanup runs. Events already expired, or more than 5 minutes in the future,
  are rejected with a named reason. The retention cutoff is
  `observe_model.RETENTION_MS`.
- **Application event cap.** Raw application events keep the seven days and are
  also capped per service by `EXTERNAL_CAP_ROWS` (50,000 rows) and
  `EXTERNAL_CAP_PAYLOAD_BYTES` (96 MiB) in `observe_model.xsh`. The bytes are
  stored payload, not database pages, because one database can hold several
  services and other tables. Cleanup evicts failures beyond half the row cap
  (`EXTERNAL_CAP_FAILED_ROWS`, 25,000) first, then the oldest successes, then
  the remaining oldest failures, 250 rows (`CAP_EVICTIONS_PER_PASS`) a pass,
  and never a row received in the last 15 minutes (`CAP_PROTECTED_MS`).
  `observe_retention.xsh` owns the eviction order. Evictions appear in store
  health as `evicted` with the reason `external_events`.
- **Removal floor.** `observe_external_retention` holds one row per service:
  its raw rows and payload bytes, and `removed_through`, the newest event time
  whose raw row was removed by age or by the cap. Triggers keep it exact. An
  unknown event id at or below the floor is refused, so a replay of a removed
  event is never counted again. A retained id is still recognized as a
  duplicate.
- **Interval frames.** A batch may carry producer interval frames beside its
  events, identified by `(service, producer.id, sequence)`. Frames are stored
  in `observe_interval_frames` with the canonical frame payload; the same
  identity with the same canonical content is a duplicate and with different
  content is `event_conflict`, rejecting the whole batch and storing none of
  its events or frames. Events and frames of one batch commit in one
  transaction and count together in the response's `accepted` and
  `duplicate`. Frames expire after seven days by frame end time or receipt in
  the bounded cleanup pass (`CLEANUP_BATCH`, 1000 rows a pass, repeating while
  `more` is true) and are capped per service at `INTERVAL_CAP_ROWS` (50,000
  rows) and `INTERVAL_CAP_PAYLOAD_BYTES` (96 MiB) of stored payload, matching
  the raw-event cap. The pass evicts the oldest frames beyond the cap first,
  never one received in the last 15 minutes, in bounded passes; evictions
  appear in store health as `evicted` with reason `interval_frames`. The 96 MiB
  bound compares the sum of the stored payload sizes, and the pass picks its
  candidates from the `observe_interval_frames_eviction` index in eviction
  order. The aggregate read never parses a stored frame:
  `observe_frame_digests` keeps one narrow derived row per frame, in time order:
  the lifetime header that coverage compares and each operation's counts and
  durations merged by success. Triggers maintain it with the frame, and the
  store upgrade rebuilds it from the stored frames. Coverage reads and
  comparisons require contiguous sequences and
  time covering the window for every contributing producer lifetime, cumulative
  lifetime totals that reconcile with the sum of interval counts, and no count
  frame straddling the window or overflowing. Missing sequence runs are
  reported as `from..to` ranges per producer lifetime, a producer restart is a
  new lifetime at sequence 1, a missing final frame is incomplete after the
  lifetime's last frame, a backwards producer interval is a clock regression,
  and any incomplete window is reported as incomplete with unknown totals
  withheld, never as zero. `observe_frames.xsh` evaluates these rules.
- **Event evidence.** In the same transaction as an event batch, Stats upserts
  one small row per service and producer id in `observe_event_evidence` with
  whether any event carried `delivery.sampledOut` and the `event_at` and receipt
  range it covers. Operations reads check that row instead of opening raw event
  rows or payloads; the row expires after seven days with the same receipt or
  event time bound inside the bounded cleanup pass.
- **Rollups.** Minute rollups keep every accepted event and expire seven days
  after their minute ends. Second rollups and the per-event projection
  (`observe_application_projection`) go with their raw rows; they only split
  minutes that are still complete. Raw events cannot rebuild the minutes once
  rows are gone. Raw events are immutable: an `UPDATE` aborts.
- **Producer packages.** Each batch's optional `producer: { name, version }` is
  recorded per service with its last time seen, which moves at most every 5
  minutes. Records are kept for 7 days and at most 16 per service; versions
  last seen in the same window list the higher version first.

## Services

Each registered service has its own store named after it, so the core stays
single-service and nothing is shared between their rows. The API is
`/api/observe/<service>/*` and ingest is
`/ingest/observe/v1/<service>/batches`. A name that is not a registered
service answers `404`; the server checks the service row and the ingest token.

## Routes

`observe_routes.xsh` answers:

- `POST /ingest/observe/v1/batches`: batch ingest.
- `GET /issues`, `GET /issues/<fingerprint>`, `GET /issues/<fingerprint>/occurrences`:
  issue reads with cursor paging up to `MAX_PAGE_SIZE` (100).
- `POST /issues/<fingerprint>/state`: resolve or reopen an issue; same-origin
  only, at most 256 bytes (`observe_http.xsh`). A change answers `204`.
- `GET /external/telemetry/summary`: the compact application summary.
- `GET /external/telemetry`: the summary plus the newest 50 events.
- `GET /external/producers`: producer packages seen.
- `GET /external/incident`: incident state and producer coverage.
- `GET /external/operations`: operation totals and frame coverage.
- `GET /external/workloads`: workload grouping.
- `GET /external`: stored events and overlapping interval frames.

`statsctl observe application` and `statsctl service check` read these routes.
The response fields, incident states and producer-coverage rules are in the
[integration contract](integration.md#9-deployment-to-observation-correlation).

## Limits

| Limit | Value |
| --- | --- |
| Live retention | 7 days |
| Events and frames per batch | 128 events, 1 batch body of 64 KiB |
| Batches per service | 120 per 60-second window |
| Work measurements per event | 16 |
| Stack frames per error | 32 |
| Stack text | 4 KiB |
| Exception name | 128 bytes |
| Exception message | 512 bytes, stored only for error names the service policy marks safe |
| Occurrences retained | 20,000, oldest evicted first |
| Issues retained | 1,000 |
| Raw events and interval frames | 50,000 rows or 96 MiB of payload per service |
| Query page size | 100 |
| Cleanup batch | 1,000 rows per pass |

The constants are in `observe_model.xsh`.

## Invariants

- Viewing or polling the observability UI stores nothing.
- Headers, query strings, bodies, tokens, client IPs, and SQL parameters are
  never stored by the store. The store keeps only the decoded event and frame
  payloads.
- No row older than 7 days is readable, whether or not cleanup has run.
- Missing data is absent or unavailable, never zero. An interval-frame window
  with gaps, overflow or missing frames is shown as incomplete or insufficient
  data, never zero.
- `observe_codec.xsh` rejects duplicate JSON object keys and integers outside
  signed 64-bit range as `invalid_json`; response JSON keys are emitted sorted
  and integral floats are normalized to integer text.

## Non-goals

Sentry or OTLP compatibility, per-statement SQL spans, browser instrumentation,
source maps, log search, CPU sampling profilers, alert delivery, tenancy inside
one store, public ingestion, and trace detail views. The agent and `stuff` are
not instrumented.
