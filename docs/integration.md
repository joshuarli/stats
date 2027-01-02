# Stats integration contract

Stats owns this document. Tansu and Niceforge link here and document only their
concrete implementation. A change to any numbered section is a contract change:
surface it in the commit body with `!`.

The producer versions this contract targets are listed at the end.

To onboard a service or investigate one from this evidence, follow the `stats` agent skill
([`.agents/skills/stats/SKILL.md`](../.agents/skills/stats/SKILL.md)). `statsctl init --service NAME
--language typescript|rust|xsh` prints its onboarding steps, and the skill records the local verification loop.

## 1. Service identity

A service is the join key across deployment markers, application telemetry, and
operator reads. Its name is the path parameter in
`/ingest/observe/v1/:service/batches` and the `service` field of every event.

- A service name matches `^[a-z][a-z0-9-]{0,31}$`.
- Create a service with `POST /api/v1/admin/services` and
  `{ name, hostIds, healthUrl, unit?, expectedProducers?, lifecycle? }`. The `201` response carries the
  service plus `deployToken` and `ingestToken` exactly once. Optional
  `expectedProducers` is an integer from 1 to 256, the number of producer
  instances that should be reporting. Fewer is [insufficient coverage](#producer-coverage),
  and at least that many suppresses silence; `statsctl service create` and
  `service update` set it with `--expected-producers N`, and `none` or `null` clears it.
- `GET /api/v1/services` and `GET /api/v1/services/:name` return
  `{ name, hostIds, healthUrl, unit, expectedProducers?, lifecycle?, createdAtMs }` and never a token.
  `lifecycle` appears only as `finite`. `expectedProducers` is omitted when unset, so behavior stays as before.
  Both may also carry `latestDeployment`, the newest retained deployment
  summary with the same `{ status: "none" | "unavailable" | "available", ... }`
  shape as project lists. It is optional for compatibility; absence means the
  summary is not known, so render the row without a marker rather than "none
  recorded".
- The `service` field of an event must equal the path's service. A mismatch
  rejects the whole batch as `invalid_service`.
- A service is not a Stats host and not a Cloudflare project. It may share a
  name with either, but the identities are separate.

### Finite services

A service is `continuous` unless its registration says `lifecycle: "finite"`
(`statsctl service create` or `service update --lifecycle finite`). Use `finite` for work that
runs to an end, such as a command or a job.

- It needs no `healthUrl`. Without one it is not probed and its health reads `unprobed`.
  `service update --health-url none` clears the URL. Going back to `continuous` needs one.
- It cannot have `expectedProducers`, and its incident state is never `silent` or
  `insufficient-coverage`. An incident in what it did send still counts.
- `statsctl service check` needs no probe result or marker for it and exits 0 unless there is an
  incident or a down probe. Its `payload.completeness` says that Stats sees only what
  was sent: whether every run finished must come from the run's own receipts.

The Cloudflare and OpenOrange adapters do not pass the registration to the incident read, so its
state can still say `silent` there; `service check` does not fail a finite service for it.

## 2. Host identity

A service's `hostIds` are registered agent hosts. Each is `h_` followed by 32
lowercase hex digits. They are stored sorted, contain 1 to 64 distinct ids, and
must be existing hosts, neither revoked nor retired, when the service is created or a marker is
recorded. A service keeps a host that is
[retired](architecture.md#host-retirement) later, so past events still join its history. Retired
hosts do not count towards the 64, and the whole list holds at most 200.

- A deploy marker's `hostIds` is a non-empty subset of the service's hosts.
- The deploy credential file's `hostIds` is the default marker host set.
- The optional event fields `host` and `instance` are bounded application
  labels, not registered host ids. `host` matches
  `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`; `instance` matches the same pattern.
  An absent label is absent, never `0` or `""`.
- The agent's host telemetry is separate. It posts binary frames to
  `/ingest/v2/batches` with its own host token; nothing in this contract
  authenticates or selects an agent host.

## 3. Release and attempt identity

`release` in an event and `version` in a deploy marker name the running
software. Use the same string for both.

- `release` matches `^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$` (1 to 64
  characters).
- Marker `version` matches `^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$` (1 to 128
  characters). A marker version longer than 64 characters cannot be correlated
  with application telemetry, because it cannot appear in `release`.
- Marker `markerId` matches `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`. It is the
  deploy attempt's idempotency key. The CLI defaults it to `v-VERSION`.
- Event `eventId` matches `^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$`. It is the
  telemetry attempt's idempotency key, unique within the service.
- `deployment.id` is a UUID derived from SHA-256 of the service name and
  `markerId`, so the same marker always names the same deployment.
- An optional `trace` is `{ traceId, spanId, parentSpanId? }`: a non-zero
  32-character lowercase hex trace id, a non-zero 16-character lowercase hex
  span id, and an optional non-zero 16-character lowercase hex parent span id
  that must differ from `spanId`. An absent `parentSpanId` means a root or
  unknown parent; older producers that omit it keep working.
- A retry reuses its `markerId` or `eventId`. A new attempt uses a new id.
  Elapsed time is never an attempt identity.

## 4. Health semantics

Every continuous service registers `healthUrl`; a [finite](#finite-services) one may. It is an HTTPS URL, or HTTP on a `.ts.net`
host or loopback address. It has no credentials or fragment and is at most
2048 characters. Existing services without a URL report `missing`.

The endpoint accepts unauthenticated `GET` requests. It returns
`Content-Type: application/json`, `Cache-Control: no-store`, and at most
4096 bytes in this shape:

```json
{"status":"ok","service":"example","release":"v1","checks":{"database":{"status":"ok","ms":3}}}
```

`status` is `ok`, `degraded`, or `down`. `service` equals the registered name.
`release` is an optional string. Each named check has a status and optional non-negative integer `ms` and
`detail` of at most 256 characters. Other fields, at the top level or in a
check, are ignored, so a producer may add context such as a role. The response
must never include secrets.
Use HTTP 200 for `ok` or `degraded` and HTTP 503 for `down`.

Answer within one second. Compute the result no more than once per second and
share a concurrent computation among requests. Bound each dependency check to
500 milliseconds or less.

Stats probes every 60 seconds with a two-second timeout and does not follow
redirects. HTTP 200 with a valid body and matching service is `ok` or `degraded`
according to its status. Every other response, malformed or oversized body,
timeout, and connection failure is `down`. Rounds do not overlap. The latest
result includes its HTTP status, latency, time, non-ok checks, and bounded reason.
The service list, service inspect, service check, and dashboard expose it.

Each five-minute bucket stores `probe.health.up` as 1 only if all probes were
ok or degraded, `probe.health.ms` as the maximum latency, and
`probe.health.degraded` as 1 if any probe was degraded. A missing URL fails
service inspect and service check of a continuous service. Service check also requires a deployment
marker, and exits 7 for an ongoing incident and 5 for a silent producer, an
unknown state caused by an unproven operation, or a pending probe or marker
([incident state](#9-deployment-to-observation-correlation)). Health requests carry no credentials.

## 5. Telemetry protocol version

Send one JSON object to `POST /ingest/observe/v1/:service/batches` with
`Content-Type: application/json` and `Authorization: Bearer <ingest token>`.
The route is versioned in the path; every event also carries
`schemaVersion: 1`.

The body is `{ "events": [...], "producer": {...}, "intervals": [...] }`. `events` is required and
holds 0 to 128 events; it may be empty only when `intervals` is present.
`producer` is optional and is exactly `{ name, version }`: the producer package that built
the batch. `name` matches `^[A-Za-z@][A-Za-z0-9@._/-]{0,63}$` and `version` matches
`^[0-9][A-Za-z0-9._+-]{0,63}$`. The shipped producers send it with their own package name:
`@stats/producer` and `stats-producer` from version 0.4.0, and `stats-xsh` from its first. A frame's `producer` (5a) is
a different thing: it identifies a process lifetime, not a package. The receiver keeps, per service,
each distinct package name and version with its last time seen (the time moves at most
every 5 minutes, so a steady producer adds no write to most batches), for 7 days and at most 16
versions. Versions last seen in the same window list the higher version first. A producer that omits the field is accepted unchanged and reads as unknown. `statsctl
service inspect` prints the newest package and any other version seen, and `GET
/api/observe/<service>/external/producers` returns them newest first. A malformed `producer` rejects
the whole batch as `invalid_producer`.
`intervals`, when present, is a non-empty array of frames (section 5a). Events
and frames of one batch commit in one transaction and count together in the
response. Each event has exactly these fields; an unknown field rejects the
whole batch:

| Field | Rule |
| --- | --- |
| `delivery` | Optional producer evidence: exactly `id`, `sequence`, `accepted`, `dropped`, `queued`, `startedAtMs`, `atMs`, plus optional `sampledOut`. Counters and times are non-negative safe integers; `sampledOut` is a non-negative safe integer marking a sampled producer whose events cannot pass for a full population. The sequence starts at 1 and does not exceed accepted. The producer ID identifies one process lifetime. |
| `schemaVersion` | The integer `1`. |
| `eventId` | `^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$`, unique within the batch and the service. |
| `atMs` | Positive integer epoch milliseconds. Must be within the 7-day retention, newer than any event already removed from the service unless its id is still stored, and no more than 5 minutes in the future. |
| `operation` | Low-cardinality operation name, `^[a-z][A-Za-z0-9_.-]{0,63}$`. |
| `outcome` | Low-cardinality outcome, `^[a-z][a-z0-9_-]{0,31}$`. |
| `durationMs` | Integer from 0 to 86,400,000. Application-reported duration. |
| `work` | Object of at most 16 measurements. Each key matches `^[a-z][a-z0-9_]{0,31}$`; each value is an integer from 0 to 1,000,000,000,000. `{}` is valid. |
| `release` | `^[A-Za-z0-9][A-Za-z0-9._:+-]{0,63}$`. |
| `service` | The path's service, `^[a-z][a-z0-9-]{0,31}$`. |
| `instance` | Optional, `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`. |
| `host` | Optional, `^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`. |
| `trace` | Optional `{ traceId, spanId, parentSpanId? }`: a non-zero 32-character lowercase hex `traceId`, a non-zero 16-character lowercase hex `spanId`, and an optional non-zero 16-character lowercase hex `parentSpanId` distinct from `spanId`. Unknown fields and invalid values reject the batch as `invalid_trace`. |
| `error` | Optional `{ code }`, only when `outcome` is not `ok`. `code` matches `^[a-z][a-z0-9_.-]{0,63}$` and has no other fields. |

### 5a. Interval frames

A frame is strict and carries its own `schemaVersion: 1`; an unknown or missing
field rejects the whole batch. Fields:

| Field | Rule |
| --- | --- |
| `schemaVersion` | The integer `1`. |
| `producer` | Exactly `{ id, startedAtMs }`: `id` matches the event-id pattern and identifies one process lifetime; `startedAtMs` is a positive integer within 5 minutes of now and no later than `fromMs`. |
| `sequence` | Positive integer, 1, 2, 3... within the lifetime. `(service, producer.id, sequence)` is the frame identity. |
| `fromMs`, `toMs` | Positive integers with `toMs > fromMs`. `toMs` must be newer than the 7-day retention and no more than 5 minutes in the future. A frame holding counts or overflow must lie within one clock minute: `floor(fromMs/60000) === floor((toMs-1)/60000)`. An empty frame lasts at most 5 minutes. |
| `final` | Boolean; true on the frame sent at shutdown. |
| `totals` | Exactly `{ recorded, failed, invalid, sampledOut, eventsDropped }`, all non-negative integers; lifetime counters. |
| `series` | At most 32 entries, unique on `(release, operation, outcome, errorCode)`, and at most 48 KiB canonical encoded. Each entry has exactly `release`, `operation`, `outcome`, optional `errorCode` (only when outcome is not `ok`, matching the error-code pattern), `count` (positive), `kept` (`0..count`), `durationMsSum`, `durationMsMax` (`durationMsMax <= durationMsSum <= 86,400,000`), sparse `buckets` of unique `[bucket, count]` pairs with `bucket` 0-103 summing to `count`, and `work` of at most 16 keys mapping to `[present, total]` with `present <= count`. |
| `overflow` | Exactly `{ series, count, failed }`, non-negative integers; series beyond 32 or 48 KiB. If `series` is 0, `count` and `failed` are 0; otherwise `count >= series` and `failed <= count`. |

The frame's listed series counts plus overflow must not exceed lifetime `totals.recorded`
and `totals.failed`. Histograms use 104 `log4/1` buckets over integer
milliseconds: exact below 8 ms, then four equal buckets per power of two; a
percentile is the bucket upper bound and is never an average. Frames merge by
adding bucket counts. The canonical wire shape and the log4/1 edges are fixed
by `fixtures/observe-ingest/intervals.json` and `fixtures/observe-ingest/intervals/`.
A restart starts a new producer id and lifetime at sequence 1.

### Trace context

- The TypeScript `@stats/producer` and Rust `stats-producer` packages expose a
  minimal W3C trace-context helper. Parsing accepts version `00` only and
  returns `traceId`, parent span id and trace flags; formatting writes a new
  child span with the flags unchanged. All-zero ids, uppercase or malformed
  input, version `01` or `ff`, and extra fields are rejected. `tracestate` is
  ignored. Neither package installs automatic HTTP or fetch instrumentation or
  depends on OpenTelemetry. The shared vectors are in
  `fixtures/observe-ingest/trace-context.json`.
- The receiver keeps the parent span id inside each stored application event
  and exposes application spans, including each span's service, release, span id
  and parent span id, in the trace detail read and CLI trace view. A span whose
  parent id is not present in the trace is reported as missing a parent; it is
  never dropped or re-parented. A span without a parent id is a root or unknown
  parent, not a missing parent.
- Both producers make the same success sampling decision for the same trace id
  and rate; failures remain retained. The shared vectors are in
  `fixtures/observe-ingest/sampling.json`.
- A service that starts a trace decides by its own rate and sends that decision
  as the `sampled` bit of the traceparent flags (`producer.sampled(operation, traceId)`
  with `sampledTraceFlags`, or `Producer::sampled` with `sampled_trace_flags`). A
  downstream service reads the bit with `traceFlagsSampled` (`trace_flags_sampled`)
  and passes it as `trace.sampled`; for an operation with a configured rate the
  producer then keeps or drops the success detail by the root's decision, whatever
  its own rate, so a trace is kept whole at unequal rates. An operation with no
  configured rate keeps everything, a failure follows the failure rule, and the
  decision is never sent. The shared vectors are in
  `fixtures/observe-ingest/root-sampling.json`. Honor the bit only from an upstream
  producer you operate: a service that faces untrusted callers is a root and omits
  `sampled`, since an external `-01` would force 100% retention (cost amplification)
  and `-00` would drop all success detail. A failed root may still send `00`, and
  downstream then keeps failure detail only. Stats' own server is such a root, and
  its browser client sends flags `00` on every read.

Idempotency and storage:

- The same frame identity with the same canonical content is a duplicate and
  is not stored twice; the same identity with different content is `409
  event_conflict`. Within one batch the first occurrence is stored and a
  repeated identical frame counts as a duplicate.
- Frames and events of one batch are validated and stored in one transaction;
  a conflict or refusal stores nothing from the batch.
- Frames are retained for 7 days by frame end time or receipt. They are removed
  by the bounded cleanup pass and capped per service at 50,000 rows or 96 MiB
  of stored payload, the same bounds as the raw-event cap. Cleanup evicts the
  oldest frames beyond the cap first, never one received in the last 15
  minutes, in bounded passes; evictions are recorded in store health as
  `evicted` with reason `interval_frames`. The cap bounds storage under a flood
  of tiny frames to the cap plus what ingest admits during the protected
  window.
- The same transaction upserts one small `observe_event_evidence` row per
  service and producer id with whether any stored event carried
  `delivery.sampledOut` and the `event_at` and receipt range it covers. That
  row is read for frame coverage instead of raw event payloads, and expires
  after 7 days by its last event time or receipt in the same bounded cleanup.

Caps and rejection:

- A body over 64 KiB is refused with `413 too_large` before JSON parsing.
- More than 128 events is `400 too_many_events`.
- Any malformed event rejects the whole batch; nothing from the batch is
  stored. The first problem's stable code is returned:
  `invalid_json`, `invalid_batch`, `too_many_events`, `invalid_event`,
  `invalid_schema_version`, `invalid_event_id`, `duplicate_event_id`,
  `invalid_time`, `expired_event`, `future_event`, `invalid_operation`,
  `invalid_outcome`, `invalid_duration`, `invalid_work`, `invalid_release`,
  `invalid_service`, `invalid_instance`, `invalid_host`, `invalid_trace`,
  `invalid_error`, `invalid_intervals`, `invalid_interval`, `invalid_producer`,
  `invalid_sequence`, `invalid_totals`, `invalid_series`, `invalid_histogram`,
  `invalid_overflow`, or `interval_too_large`. `invalid_producer` also covers a malformed batch-level `producer`. `invalid_error` covers an `error`
  that is not exactly `{ code }`, a code outside its pattern, and an `error` on
  an `ok` event. `invalid_batch` covers body keys other than `events`, `intervals` and `producer`, a missing `events`
  array and an empty `events` without `intervals`; `invalid_intervals` covers a
  present but empty or non-array `intervals`.
- A service may send at most 120 batches in a fixed 60-second window; the next
  request is `429 rate_limited`.
- A successful new batch answers `202` with `{ "accepted": N, "duplicate": M }`,
  counting events and frames together. A batch whose events and frames were all
  stored before answers `200` with `{ "accepted": 0, "duplicate": M }`.
- The same `(service, eventId)` with different content, or the same
  `(service, producer.id, sequence)` with different canonical frame content, is
  `409 event_conflict`; nothing from that batch is stored. Identical content is
  a duplicate and is not stored twice.
- Events, and their event ids for deduplication, are retained for 7 days. A
  service above 50,000 events or 96 MiB of payload first loses its oldest
  failures beyond half of the 50,000-row cap, then its oldest successes, then
  its oldest failures, but never an event received in the last 15 minutes. An
  unknown event id no newer than the newest removed event is `400 expired_event`,
  and like any refusal it rejects the whole batch. Counts in the operations and
  summary reads keep removed events for the full 7 days. Interval frames keep
  their own 7-day retention and have no row or byte cap.
  Stored observations carry `provenance: "application"`. A reader must not
  confuse an application-reported `durationMs` with Cloudflare's `wallMs` or
  `cpuMs`, or with a host counter.
- Optional fields that are absent stay absent. Required counts may be a real
  `0`; an absent measurement never becomes `0`.

Grouping:

- A failing event with `error.code` is grouped as an issue. Stats derives the
  issue's fingerprint, a 64-character lowercase hex SHA-256 over the service,
  the operation, and the code, so events with the same operation and code share
  one issue and a different operation or code is a separate issue when no
  diagnostics are present. A producer never supplies a fingerprint.
- An optional `diagnostics` object has `version: 1`, `name`, `message`, and
  `frames` (stack lines). The name is limited to 128 characters, the message
  to 512, and frames to 32 lines of 512 characters each; longer values are
  truncated. Invalid shapes or versions reject the batch as `invalid_event`.
  The TypeScript producer accepts it as `diagnostics`. The receiver applies
  the tail policy: messages are suppressed and stack lines are parsed and
  normalized before storage, including removal of URL queries and fragments.
  Send only diagnostic data safe for the observation service.
- With diagnostics, grouping uses the same name, operation, and parsed frames
  as caught tail errors; uploaded source maps resolve the retained frames.
- Each new event adds one occurrence with source `application`, the event's
  `release` as its version and its trace id when present. Without diagnostics,
  it has no message or stack frames and the issue is named by the code. With
  diagnostics, the issue uses the error name and normalized frames. The issue
  opens or reopens like any other.
  A duplicate event id adds no occurrence. Occurrences expire with the 7-day
  retention.
- A failure without `error` is counted, not grouped: it appears in the
  operation's `failed` total and the `application.failure` share, and never in
  `/api/observe/:service/issues`.
- `GET /api/observe/:service/issues` and
  `GET /api/observe/:service/issues/:fingerprint/occurrences` read these issues
  behind Access or the tailnet identity, and the dashboard's service page lists
  the open ones.
- The `@stats/producer` and `stats-producer` 0.1.x packages have no `error`
  field. From 0.2.0 a producer sets it with `errorCode` (TypeScript) or
  `error_code` (Rust) and drops an event whose code is invalid or whose outcome
  is `ok`. `fixtures/observe-ingest/golden-error.json` is the canonical frame
  both producers reproduce byte for byte.

The parent-span frame is in `fixtures/observe-ingest/golden-parent.json`; the
original golden frames stay byte-identical for events without `parentSpanId`.
The golden frame and the malformed corpus are in `fixtures/observe-ingest/`.
JSON object order is not significant for event frames; the golden file is the
canonical encoder output of the TypeScript and Rust producers. The
interval-frame manifest `fixtures/observe-ingest/intervals.json` and its
`intervals/` scenarios fix canonical interval-frame bytes, log4/1 histogram
edges, expected coverage statuses and malformed frame cases.

### Reading application telemetry

Authenticated clients read `GET /api/observe/:service/external/telemetry/summary`
with optional epoch-millisecond `from` and `to` parameters. The window is
half-open and bounded by the seven-day retention. The response contains
`provenance: "application"`, the effective window, whole-window `totals`,
sparse time `buckets`, the busiest 20 `operations`, `moreOperations`, and the
service's current retained `openIssues` count. The issue count is current state,
not a count restricted to the selected window. When the window starts where
events were already removed, its edges widen to whole minutes and `stepMs` is a
whole number of minutes, because only minute totals remain there; `fromMs` and
`toMs` state the window the totals cover exactly. Missing activity gives
`totals: null` and no buckets. This endpoint returns no individual event payloads.

`GET /api/observe/:service/external/telemetry` adds the newest 50 `recent`
events and `moreRecent`. Its aggregates cover the entire window, including
events outside that detail limit. `failed` includes every non-`ok` outcome;
`cancelled` identifies cancellations within that count. HTTP request counts and
`requestDurationMsSum`/`requestDurationMsMax` use only events with a valid
integer `work.http_status`; background event duration stays separate. Durations
are application-reported elapsed milliseconds, with no CPU or billing claim.

`GET /api/v1/capabilities` declares `projectSource: "services" | "cloudflare"`.
Production Node uses the service catalog. The retained Cloudflare adapter
uses its configured project catalog, including stored history when provider
collection is unavailable. Clients must use this explicit source rather than
infer it from the collection flags.

## 6. Credential scope

Each credential authenticates exactly one capability. A credential presented on
another capability's route is `401`, indistinguishably from a wrong token. A
token that cannot be checked at the moment, such as during a restore, is `503`.

| Credential | Route | Cannot |
| --- | --- | --- |
| Service deploy token | `POST /ingest/services/:name/deployments` | ingest telemetry or manage the service |
| Service ingest token | `POST /ingest/observe/v1/:name/batches` | record a marker or manage the service |
| Host token | `POST /ingest/v2/batches` | any service route |
| Cloudflare Access or tailnet identity | `/api/v1/*` management and reads, `/api/observe/*` reads | write either service route |

- `POST /api/v1/admin/services` returns `deployToken` and `ingestToken` once.
  The service stores only their SHA-256 verifiers. Neither token can be read
  back.
- `statsctl service create` writes both to a new mode-0600 JSON file and never
  prints them. The file also holds `name`, `hostIds`, `healthUrl`, `unit`,
  `expectedProducers` when set, and `createdAtMs`.
- `POST /api/v1/admin/services/:name/rotate` replaces the deploy verifier and
  returns `{ name, deployToken }`.
- `POST /api/v1/admin/services/:name/token/rotate` replaces the ingest verifier
  and returns `{ name, ingestToken }`.
- `DELETE /api/v1/admin/services/:name` removes the service, both verifiers, and
  its markers. Rotation or deletion invalidates the old credential immediately.
- A token never appears in argv, a URL, a log, telemetry, or a built asset. Send
  it only in the `Authorization` header to the configured origin.

## 7. Telemetry failure semantics

Telemetry must never fail or block the application operation that produced it.

- Producers enqueue synchronously and send from a worker. A full queue drops
  the oldest event and increments a bounded `dropped` count.
- The producer queue defaults to 256 events and cannot be configured above 256;
  a batch defaults to 64 events and
  never exceeds the 128-event or 64 KiB protocol cap.
- Requests time out after 5 seconds. Retryable failures are retried 5 times
  with exponential backoff and jitter; `429` honours `Retry-After`. Permanent
  `4xx` responses, including `413`, are not retried; after a `409` the batch is
  sent again in halves, so that only the conflicting event is lost. A malformed `2xx` body is
  retried a bounded number of times and then dropped.
- A `401` or `403` is retried once when the token provider or `replace_token`
  returns a different token, so rotation needs no restart.
- An unconfigured producer is a no-op with no network activity.
- When Stats is unreachable or slow, events are dropped after the bounded
  retries. There is no disk spool in this version, and the application
  continues. Inspect `dropped`, `sent`, `duplicates`, `batches`, `retries`, and
  `lastError` from the producer's `stats()`. Each sent event now carries a
  `delivery` snapshot. `accepted` counts valid records enqueued in this process
  lifetime. `sequence` identifies that event within accepted records. `dropped`
  includes invalid records, queue evictions and exhausted sends. `queued` counts
  events still waiting after this batch was removed. `atMs` is the batch snapshot
  time and `startedAtMs` is process start, or `atMs` while the clock is set back
  to before it. Retries reuse the same snapshot.
  Delivery metadata does not change event identity. Replayed event IDs can leave
  evidence unproven because the original stored snapshot wins.
  Stats reconciles contiguous sequences and accepted-count changes between
  checkpoints bracketing a comparison window. Both boundary queues must be
  empty and dropped must not increase. Missing evidence remains unproven.
  Completeness covers reported producers, not a producer that never reported.
  Truncated or failed reads still suppress every application metric; so does an
  incomplete, overflowed or unframed sampled frame side.
- This receiver accepts the additive `intervals` array and optional
  `delivery.sampledOut`; version 0.2 producers keep sending events only. Frames
  are immutable once built and a retry resends the same bytes. Missing
  sequences, uncovered intervals, a missing final frame, count-bearing frames
  straddling a window or overflow make coverage incomplete; overflow keeps the
  exact total and withholds per-operation metrics. A producer whose events
  carry `sampledOut` cannot pass for a full population and is insufficient data
  without covering frames. Earlier receivers reject a batch carrying
  `intervals` whole, so deploy the receiver before enabling frames and turn
  frames off before rolling the receiver back. Frames keep seven days.
- Deploy the compatible observation decoder before upgrading producers. Earlier
  decoders reject the additive `delivery` field, and a receiver older than the
  producer-package field rejects every batch of a 0.4.0 producer whole, so deploy the
  receiver first and do not roll it back below that release while 0.4.0 producers run. Existing events without that
  field remain readable with unproven coverage. The shared
  `fixtures/observe-ingest/golden-delivery.json` fixes the wire representation.
- `flush()` and `shutdown()` drain within their bounds and do not throw for a
  dropped batch. Call `shutdown()` before process exit.

## 8. Rollback semantics

A rollback is a new activation of an older release, not a rewrite of history.

- Record a marker only after the candidate passes its readiness check and is
  serving. A failed candidate records no marker.
- Give a rollback its own `markerId`; the default `v-VERSION` is idempotent, so
  rolling back to a version whose default marker already exists records nothing
  and leaves the newer marker latest. Use `statsctl deploy mark --marker-id`.
- The rollback marker's `version` is the restored release and its `atMs` is the
  rollback time. Application events after it carry that `release`.
- Pass `--at-ms` with the recorded rollback time so a delayed retry keeps it.
  The time must fall within the 30-day marker retention and no more than
  5 minutes in the future; a repeat carrying `--at-ms` must match the stored
  marker's `atMs`, or the server answers `409 conflict`.
- A marker id recorded with a different version, message, or host set is
  `409 conflict`; a repeat with identical content answers `200` and creates
  nothing.
- Markers are retained for 30 days. A rollback older than that has no marker to
  correlate with.
- `service check` before and after a rollback follows section 4. This contract
  does not claim zero-downtime replacement; a singleton stateful service may
  pause.

## 9. Deployment-to-observation correlation

Join application events to a deployment on `service` and `release`, then on time:

- `event.service` equals the marker's service name.
- `event.release` equals the marker's `version`. The release rules in section 3
  make this exact-string join safe.
- `event.atMs` falls in the comparison window around `deployment.atMs`. The
  marker's `atMs` is the activation time the marker request carried
  (`statsctl deploy mark --at-ms`), or the server receive time when the
  request carried none; event time is application time. Use a window, not
  exact equality.
- `deployment.id` and `markerId` identify the attempt; `eventId` identifies a
  telemetry attempt. Neither substitutes for a timestamp.

Reads:

- `GET /api/v1/services/:name/deployments` returns the marker history and
  `{ deploymentId, markerId, hostIds }` for each marker.
- `GET /api/observe/:service/external?from=<ms>&to=<ms>&limit=<n>&frames=0` returns
  `{ events: [{ eventId, service, receivedAtMs, provenance, event }],
  removedThroughMs, frames? }`, ordered by event time and then event id. When
  interval frames overlap the half-open window they are returned in `frames`
  as `[{ service, receivedAtMs, provenance, frame }]`, ordered by `fromMs`,
  producer id and sequence; there is no frame limit and the event `limit`
  applies only to `events`. `frames=0` leaves them out, and a reader that pages
  through events should send it: each page otherwise repeats every frame in
  what remains of the window. It returns only retained data: events removed by
  the 7-day age limit or the per-service cap and frames older than 7 days are
  absent. `removedThroughMs` is the newest event time removed, or `null` when
  none was; a window is complete only if it starts after it and holds fewer
  events than `limit`. The route is behind Access or the tailnet identity, never
  a service token. `limit` is 1 to 5000 (default 1000), so a busy service's day
  does not fit in one read.
- `GET /api/observe/:service/external/incident` says whether the service has an
  incident now. It takes no parameters. `state` is one of:

  | State | Meaning |
  | --- | --- |
  | `incident` | an operation's failure share is far above its baseline and has stayed there |
  | `silent` | a producer stopped sending frames without a final one, and nothing replaced it, or fewer than the configured expected producers report |
  | `insufficient-coverage` | fewer producers report than expected and none is known to have gone silent, so `ok` cannot be claimed; see `coverage` |
  | `unknown` | coverage cannot tell, or an operation is failing at 50% or more with no baseline; `reason` and `gaps` say why |
  | `cancelling` | an operation's cancellation share jumped above its baseline; never counted as an incident |
  | `stopped` | every producer ended with a final frame |
  | `idle` | producers send heartbeats and recorded no operation in the last 5 minutes |
  | `ok` | operations ran and none meets the rule |

  The first that applies in that order wins, except that an `unproven` operation is
  `unknown` ahead of `insufficient-coverage`. `producers` and `coverage`
  ([producer coverage](#producer-coverage)) are reported whatever the state, `producers` including `expected` (the configured count or `null`). **Counts** are
  exact: an operation is counted from interval frames from its first framed minute,
  and before that from minute rollups, but only from before the first sampled event.
  A share reports `events` (all operations), `failed` (outcomes other than `ok` and
  `cancelled`), `cancelled`, `share` (failures divided by completed events,
  `events - cancelled`, and 0 when every event was cancelled) and `cancelledShare`
  (`cancelled / events`). Cancellations are not failures and are reported beside the
  failure share. Minute rollups carry an exact `cancelled` count, so they separate
  cancellations the same way (`failed - cancelled`); a rollup row without one cannot
  separate outcomes and counts every non-ok outcome as a failure. Frame overflow
  names no operation and remains a gap. It never uses issues or raw events, which
  are sampled.

  **The rule**, returned as `rule`, works on whole minutes. The *current* share
  covers the last 5 minutes, widened up to 30 until it holds 20 events. The
  *onset* is the start of the failing stretch that reaches the present: walking
  back, the point that maximizes failures in excess of half the current share,
  ended by 15 counted minutes that add nothing, then extended over adjacent
  minutes already above the threshold. The *baseline* is the median hourly share
  before the onset and needs 100 events. The *threshold* is the baseline plus
  the larger of 10 points and twice the baseline, but at most halfway from the
  baseline to 100%. An operation is `failing` when the current share and the share
  since the onset reach the threshold, with at least 3 minutes above it, 20
  events and 10 failures since the onset. One that fails at 50% or more with no
  baseline is `unproven`, and the state is `unknown`. Under 20 events in 30 minutes
  is `insufficient`. A full outage of a busy operation reads as an incident after its third
  whole minute, and clears about 5 minutes after recovery.

  **Cancellations** are compared with their own median hourly baseline before the
  current window using the same threshold arithmetic. When the current cancelled
  share rises above that baseline and threshold, with at least 10 cancellations,
  the operation is `cancelling` and the state is `cancelling`; it never becomes an
  incident, and `cancellationRise`, `cancellationBaseline` and
  `cancellationThreshold` show the arithmetic. A long-lived stream that is always
  cancelled has a 100% cancellation baseline and reads `ok`, not `cancelling`.

  **Silence** applies to [continuous](#finite-services) services and needs interval frames: a lifetime is overdue 7 minutes after the
  end of its last frame, which is one 5-minute heartbeat and 2 minutes for
  delivery. It counts as replaced when a later start accounts for it. A
  producer killed without a final frame while its replacement was already
  running therefore reads as silent, for up to 24 hours. A service may set
  `expectedProducers` to the expected number of producer lifetimes; when at least
  that many lifetimes are reporting, a lost lifetime stays listed in `producers.silent`
  but does not make the state silent. When fewer report, or when the setting is
  absent, it does. After Stats itself was down for longer than that, producers read
  as silent until their next frame.

  **Not detected**: a failure before the producer, such as at the edge, never
  reaches Stats. `notDetected` says so in every result; use an external probe.

  **Cost**: a service with no recent failure costs a 30-minute read and one row
  per producer lifetime. Otherwise the read adds up to 24 hours of minutes for
  at most 20 operations that failed or were cancelled in them, over a shorter history (`fromMs`) when 24 hours hold
  more than 15,000 frames.
  `statsctl service check` exits 7 for an incident or down probe, 5 for a silent
  producer, insufficient coverage, pending marker, or an `unknown` state whose operation is `unproven`,
  and 0 otherwise. When the state is `unknown` only because a quiet service has
  no interval-frame coverage, it exits 0 and prints that incidents were not checked.
- `GET /api/observe/:service/external/operations?from=<ms>&to=<ms>` totals the
  same events by operation in the store, over the half-open `[from, to)`
  clamped to retention, with no event cap and including events whose raw rows
  were removed: `{ fromMs, toMs, operations:
  [{ operation, events, failed, durationMsSum, durationMsMax, firstAtMs,
  lastAtMs }] }`, most events first. `failed` counts outcomes other than `ok`.
  It reads rollups, and widens a window that starts among removed events to
  whole minutes as the summary does. When interval-frame evidence overlaps the
  window, the response also carries `frames`: `{ status, complete, gaps,
  frames, lifetimes, totals, overflow, operations, firstAtMs, lastToMs }`.
  When interval-frame evidence overlaps or remains open at the window, the
  effective `[from, to)` is aligned inward to whole clock minutes for both
  rollup operation totals and frame coverage, so both sides cover the same
  intervals and partial edge minutes are excluded rather than read as complete.
  `status` is `complete`, `incomplete`, `overflow`, `sampled-unframed` or
  `mixed`. Complete means every contributing producer lifetime has contiguous
  sequences and covering time, its cumulative lifetime totals reconcile with
  the sum of its interval counts, count-bearing frames lie within the window
  and none overflowed. `gaps` names each missing sequence range (`from..to`),
  uncovered interval, clock regression, missing final frame, straddling frame,
  lifetime totals mismatch or overflow; totals are withheld from per-operation
  rows when frames overflow (`operations` is empty and `overflow` holds
  `{ series, count, failed }`, while `totals` keeps the exact total), and an
  incomplete window with no observed counts reports `totals: null`, never zero.
  `sampledOut` events with no covering frames are `sampled-unframed` and
  insufficient data, not zero. Legacy event-only windows omit `frames`.
  Operation totals come from rollups; checking frame evidence reads the small
  per-producer `observe_event_evidence` row written at ingest, never raw event
  rows or payloads.
  `statsctl observe application --service NAME --window 24h` reads it and
  renders interval-frame coverage, gaps, exact totals and per-operation rows
  explicitly. `--from`/`--to` (epoch milliseconds or ISO 8601 UTC) read an exact
  window inside the 7-day retention instead, narrowed to whole minutes (`--from`
  rounds up, `--to` rounds down) so totals and buckets cover the same minutes, and
  `payload.buckets` carries its non-empty rollup buckets (at most 120, one minute
  each for two hours or less, otherwise wider with `stepMs` saying how much); unlike `observe operations`, it accepts any service that reports
  application telemetry, because it reads the service's own events, not
  Cloudflare tail observation.
- <a id="workloads"></a>`GET /api/observe/:service/external/workloads?by=<field>&from=<ms>&to=<ms>` groups
  the stored events of the half-open window by `host`, `release`, `backend`,
  `operation` or `outcome`. `host`, `release`, `backend`, `operation` and `outcome` also
  filter. Stats reads every matching event, so `totals` stays whole when `groups` is cut
  at 100 (`groupCount` says how many there are). Each group has its outcomes, the time of its
  first and last event, when Stats last received one, and the median, p95 and longest duration.
  - **Received is not run.** Every figure covers events that arrived. Work that was not
    delivered is not included, and Stats cannot count it; the producer's own record can.
  - An event with `work.duration_unknown` 1 counts in `durations.unknown` and in no duration
    figure. A percentile is a measured value (nearest rank).
  - The backend comes from the operation name: `NAME.job.native` and `NAME.job.container` are
    jobs, and any other operation has none. `backend=any` keeps every job.
  - Raw events are kept for 7 days and at most 50,000 per service. `fromMs` moves to just after the
    newest removed event, and `requestedFromMs` keeps what was asked. `sampled: true` means that
    a producer sent only part of its events, so counts are lower bounds.

  `statsctl observe application --service NAME --by host` reads it. It joins a host ID with its
  registration only if the service lists that host, and says that the ID is the producer's claim.
- <a id="producer-coverage"></a>**Producer coverage** says whether enough producers
  reported to judge a service. The incident read carries it as `coverage`, and a
  service comparison as `producerCoverage: { before, after, observed }`, `null` when
  the application read failed. Each is `{ state, reason, fromMs, toMs, expected, basis,
  reported, unframed, missing: { count, unidentified, producers } }`.
  - `state` is `sufficient`, `insufficient` or `unknown`. It is `unknown` when nothing
    gives an expectation, when a sender without interval frames may be idle rather than
    missing, or while a cleanly stopped producer has had under 7 minutes to be replaced.
  - `expected` is the service's `expectedProducers` (`basis` `declared`). Without it the
    after window is held to the before window (`previous-window`), and the incident read
    to the lifetimes of the last 24 hours (`recent-lifetimes`). Only a declared count can
    reveal a producer that has never reported at all. After a deliberate scale-down,
    declare the new count.
  - `reported` counts producers with interval frames. In a comparison it is the fewest
    reporting at any moment, counting a producer for 7 minutes after each frame, so a
    restart is not a gap and an old and a new lifetime do not hide a missing instance.
    The incident read counts what has reported in the last 7 minutes, so a crashed
    lifetime and its replacement can both count for that long.
  - `missing.producers` lists the random producer IDs that stopped without a final frame
    and were not replaced. `unidentified` counts the rest.

  `verify --service` answers `insufficient-coverage` (exit 5) in place of `improved`,
  `unchanged` and `insufficient-data`, for every metric. A regression still wins: when
  application metrics are withheld, `observed` carries those from the frames that did
  arrive, and only a regression in them counts. CPU and I/O per work are not judged,
  because the cgroup includes the missing producers' work.
- `statsctl service deployments --service NAME` and
  `statsctl verify --service NAME` use the marker history. Verification compares
  resource levels and per-work application ratios around a marker. The
  application metrics are `application.duration` (ms per successful event),
  `application.failure` (failure share), and, for a named work counter,
  `application.durationPerWork` (ms per unit), `application.cpuPerWork`
  (CPU-seconds per unit), and `application.ioPerWork` (bytes per unit). A
  policy names the `operation`, and the per-work kinds also name `work`.
- Comparison and `verify` take counts, failures, duration sums and work totals
  for a frame side from interval frames before detail sampling, with no
  5,000-event limit. A frame side is complete only when every contributing
  lifetime's frames are contiguous and cover the window without overflow,
  lifetime totals reconcile with interval counts, and count-bearing frames do
  not straddle it; restarts start a new lifetime at sequence 1, a missing final
  frame is incomplete after the last frame, a backwards producer interval is a
  clock regression, and incomplete windows never read as zero. A side with
  neither frames nor `sampledOut` uses the legacy event path unchanged. A side with `sampledOut` events but no covering frames is
  `insufficient-data`. Changing a frame producer's sampling rate cannot move a
  frame-derived metric. Comparing a legacy side with a frame side needs both
  complete; otherwise application-derived metrics and work are withheld and the
  suppression detail names the gap. Overflow keeps the exact operation and
  failure totals but withholds per-operation metrics. Nothing incomplete reads
  as zero. Frames count an operation when recorded while events may carry a
  start time, so the replay test compares a known population of operations
  shorter than a five-minute bucket through both paths.

Provenance and privacy:

- Application events carry `provenance: "application"`. Host counters and
  Cloudflare tail observations keep their own provenance; never mix them in one
  ratio.
- `work` counts are the application's own measurements. A per-work ratio is
  valid only when the resource is attributable and the counter is complete;
  otherwise report `unavailable`. The counter is complete only when every
  successful (`outcome: "ok"`) event of that operation in the window reports
  it. A service cgroup resource is divided by work only when exactly one
  operation owned the service's successful events in that window; otherwise
  the ratio is unavailable with the reason. An unset, missing, or truncated
  event window is unavailable, never zero.
- Never send note titles or bodies, repository contents, filenames, paths,
  credentials, headers, environment values, or raw job output. Only bounded
  operation/outcome labels, error codes, counters, and optional instance/host
  labels belong in telemetry.
- An error code is a fixed label the application chooses from its own closed
  set, such as `db.timeout`, never an exception message, a stack, or text
  derived from input. The pattern admits no spaces or uppercase, which keeps
  out messages, but it cannot tell a fixed code from an embedded identifier.

## Producer versions

| Package | Version | Registry |
| --- | --- | --- |
| `@stats/producer` | 0.2.0 | `https://npm.17166969.xyz` |
| `stats-producer` | 0.4.0 | `https://crates.17166969.xyz` |

Rust 0.4.0 adds the batch `producer` package field (section 5). Keep the
receiver on a compatible revision while any 0.4.0 producer runs. Rust
consumers need the [Cargo registry configuration](../packages/stats-producer/README.md#cargo-registry)
for the owned Deser dependencies. The TypeScript source also has the new
field, but its published version remains 0.2.0.

To publish a new version, use
`make publish-producer` and `make publish-producer-crate` with the native Stuff
CLI and protected publishing-service credentials. Pulls are public; publishing
uses the private tailnet endpoint. The versions above define this contract.

The XSH producer `stats-xsh` is at 0.1.0 and is in no registry: a consumer copies its one file and pins the
commit and digest ([copy step](../packages/xsh-producer/README.md#copy-it-into-a-consumer)). It sends events only,
without interval frames or trace context.

## Infrastructure metrics

The private native-host collector uses a reserved `stats-infra` credential.
Configure its `INFRA_COLLECTOR_CONFIG` environment variable with the path to a
JSON file containing `name`, `targets` (loopback URLs with Worker or Engine
IDs), `releaseFile`, `tokenFile`, and the Stats ingest `endpoint`. The release
file contains `runtime` and `app` identifiers. The token can instead be provided
as `INFRA_METRICS_TOKEN`. The receiver takes the SHA-256 verifier in
`INFRA_METRICS_TOKEN_SHA256`. Tokens do not belong in command arguments.

The collector posts typed batches to `/ingest/metrics/v1/batches`. Authorized
readers query `/api/observe/stats-infra/metrics/sources` with `from`, `to`, and
`release=runtime` or `release=app`. Metrics have a separate store and are not
included in logical backups. Scrape failures and queue drops remain visible in
the source evidence.


## Local agent awareness (STA-167)

Agent harnesses and the menu bar use the same local agent socket described in
[awareness.md](awareness.md). They do not add fields to the ingest contract.
Launchers should register the live run root with `stats register --start` after
spawn or before exec. Use bounded run/agent/repo/worktree/branch/campaign/lane/
coordinator labels. For workload reporting, register the same identity with
`--state running`, an optional `--timeout-seconds` and `--output-bytes`.
Report `completed` or `timed-out` before exit. Keep that registration for
surviving children. Use unregister to withdraw attribution. Never pass argv,
environment or token data. Registration is accepted only for a PID owned by the
peer UID and either equal to the peer PID or verified as its ancestor in a fresh
scan; unregister uses the same authority. Unregistered processes remain
`unknown` and never receive guessed ownership.

Supervisors and hooks read active warnings and `warnings --follow --after N`.
Deliver owner detail only for the verified root and host critical summaries to
affected sessions; coalesce recovery/gap events by episode and sequence, keep
delivery off tool results and model context for healthy states, and never wake
idle sessions. A stale or lost observation is not recovery. The harness
integration must be tested against a running tool with upload disabled; see
[awareness](awareness.md) for the Mac milestone and soak gates.

### Linux lane qualification, 2026-12-31

Stats `b8ea1cdf`, usr transport `ce5654e0` pinned at `5f5a937b`, and a
Mac supervisor using `runner.check_resources` passed the following checks.

1. On Threadripper, register the SSH shell and inspect it with
   `stats explain --pid $$`. The same UID saw fresh, verified attribution
   even while host pressure was unknown and stale. A shell reporting PID 1
   inside a new user and PID namespace could neither claim nor inspect the
   host init process. This checks denial, not namespace translation.
2. Boot a disposable Alpine guest with two CPUs, 4 GiB, `psi=1`, no cgroup
   entries and an unreachable upload endpoint. Run the collector as UID 1003
   with a shared socket. As UID 1001 register a shell, start the contention
   example's growth worker and query the shell's warnings. Its verified child
   read 134,901,760 resident bytes against 32,975 pages of 4096 bytes from
   `/proc/PID/statm` 175 ms apart. UID 1002 could neither inspect, claim nor
   unregister it and received no private alert.
3. Disconnect the SSH transport before the growth opening and reconnect while
   the child is live. The supervisor returned 5 once with the guest name,
   PID 532 and growth of 669 MiB/min. The next poll returned 0. Replaying the
   same JSON under a second host label delivered once for that label.
4. In that guest, leave a bounded 1,100 MiB child touching pages for 125 s
   then sleeping 20 s. Report completion at 10 s with 42 output bytes and
   exit the root. The reparented child retained verified ownership. At
   monotonic 311,354 ms the combined alert opened with stable RSS of
   1,153,769,472 bytes. The `94c49c47` formatter returned 5 then 0 on repeat.
   The alert ended at 363,354 ms when CPU dropped while RSS stayed high.
   Stats took no action against the child.

The SSH exercise used isolated hook installs. Production hook adoption,
Threadripper PSI and the seven-day soaks are separate rollout checks.
