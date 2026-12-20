# Stats integration contract

Stats owns this document. Tansu and Niceforge link here and document only their
concrete implementation. A change to any numbered section is a contract change:
surface it in the commit body with `!`.

The producer versions this contract targets are listed at the end.

## 1. Service identity

A service is the join key across deployment markers, application telemetry, and
operator reads. Its name is the path parameter in
`/ingest/observe/v1/:service/batches` and the `service` field of every event.

- A service name matches `^[a-z][a-z0-9-]{0,31}$`.
- Create a service with `POST /api/v1/admin/services` and
  `{ name, hostIds, healthUrl, unit? }`. The `201` response carries the
  service plus `deployToken` and `ingestToken` exactly once.
- `GET /api/v1/services` and `GET /api/v1/services/:name` return
  `{ name, hostIds, healthUrl, unit, createdAtMs }` and never a token.
  Both may also carry `latestDeployment`, the newest retained deployment
  summary with the same `{ status: "none" | "unavailable" | "available", ... }`
  shape as project lists. It is optional for compatibility; absence means the
  summary is not known, so render the row without a marker rather than "none
  recorded".
- The `service` field of an event must equal the path's service. A mismatch
  rejects the whole batch as `invalid_service`.
- A service is not a Stats host and not a Cloudflare project. It may share a
  name with either, but the identities are separate.

## 2. Host identity

A service's `hostIds` are registered agent hosts. Each is `h_` followed by 32
lowercase hex digits. They are stored sorted, contain 1 to 64 distinct ids, and
must be existing, non-revoked hosts when the service is created or a marker is
recorded.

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
- An optional `trace` is `{ traceId, spanId }`: a non-zero 32-character
  lowercase hex trace id and a non-zero 16-character lowercase hex span id.
- A retry reuses its `markerId` or `eventId`. A new attempt uses a new id.
  Elapsed time is never an attempt identity.

## 4. Health semantics

Every service registers `healthUrl`. It is an HTTPS URL, or HTTP on a `.ts.net`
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
service inspect and service check. Service check also requires a deployment
marker. Health requests carry no credentials.

## 5. Telemetry protocol version

Send one JSON object to `POST /ingest/observe/v1/:service/batches` with
`Content-Type: application/json` and `Authorization: Bearer <ingest token>`.
The route is versioned in the path; every event also carries
`schemaVersion: 1`.

The body is exactly `{ "events": [...] }` with 1 to 128 events. Each event has
exactly these fields; an unknown field rejects the whole batch:

| Field | Rule |
| `delivery` | Optional producer evidence: exactly `id`, `sequence`, `accepted`, `dropped`, `queued`, `startedAtMs`, `atMs`. Counters and times are non-negative safe integers. The sequence starts at 1 and does not exceed accepted. The producer ID identifies one process lifetime. |
| --- | --- |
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
| `trace` | Optional `{ traceId, spanId }`: a non-zero 32-character lowercase hex `traceId` and a non-zero 16-character lowercase hex `spanId`. |
| `error` | Optional `{ code }`, only when `outcome` is not `ok`. `code` matches `^[a-z][a-z0-9_.-]{0,63}$` and has no other fields. |

Caps and rejection:

- A body over 64 KiB is refused with `413 too_large` before JSON parsing.
- More than 128 events is `400 too_many_events`.
- Any malformed event rejects the whole batch; nothing from the batch is
  stored. The first problem's stable code is returned:
  `invalid_json`, `invalid_batch`, `too_many_events`, `invalid_event`,
  `invalid_schema_version`, `invalid_event_id`, `duplicate_event_id`,
  `invalid_time`, `expired_event`, `future_event`, `invalid_operation`,
  `invalid_outcome`, `invalid_duration`, `invalid_work`, `invalid_release`,
  `invalid_service`, `invalid_instance`, `invalid_host`, `invalid_trace`, or
  `invalid_error`. `invalid_error` covers an `error` that is not exactly
  `{ code }`, a code outside its pattern, and an `error` on an `ok` event.
- A service may send at most 120 batches in a fixed 60-second window; the next
  request is `429 rate_limited`.
- A successful new batch answers `202` with `{ "accepted": N, "duplicate": M }`.
  A batch whose event ids were all stored before answers `200` with
  `{ "accepted": 0, "duplicate": M }`.
- The same `(service, eventId)` with different content is `409 event_conflict`;
  nothing from that batch is stored. Identical content is a duplicate and is not
  stored twice.
- Events, and their event ids for deduplication, are retained for 7 days. A
  service above 50,000 events or 96 MiB of payload first loses its oldest
  failures beyond half of the 50,000-row cap, then its oldest successes, then
  its oldest failures, but never an event received in the last 15 minutes. An
  unknown event id no newer than the newest removed event is `400 expired_event`,
  and like any refusal it rejects the whole batch. Counts in the operations and
  summary reads keep removed events for the full 7 days.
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

The golden frame and the malformed corpus are in `fixtures/observe-ingest/`.
JSON object order is not significant; the golden file is the canonical encoder
output of the TypeScript and Rust producers.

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
another capability's route is `401`, indistinguishably from a wrong token.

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
  prints them. The file also holds `name`, `hostIds`, `healthUrl`, `unit`, and
  `createdAtMs`.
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
  `4xx` responses, including `413`, are not retried. A malformed `2xx` body is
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
  time and `startedAtMs` is process start. Retries reuse the same snapshot.
  Delivery metadata does not change event identity. Replayed event IDs can leave
  evidence unproven because the original stored snapshot wins.
  Stats reconciles contiguous sequences and accepted-count changes between
  checkpoints bracketing a comparison window. Both boundary queues must be
  empty and dropped must not increase. Missing evidence remains unproven.
  Completeness covers reported producers, not a producer that never reported.
  Truncated or failed reads still suppress every application metric.
- Deploy the compatible observation decoder before upgrading producers. Earlier
  decoders reject the additive `delivery` field. Existing events without that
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
- `GET /api/observe/:service/external?from=<ms>&to=<ms>&limit=<n>` returns
  `{ events: [{ eventId, service, receivedAtMs, provenance, event }],
  removedThroughMs }`, ordered by event time and then event id. It returns only
  retained events: those removed by the 7-day age limit or the per-service cap
  are absent. `removedThroughMs` is the newest event time removed, or `null`
  when none was; a window is complete only if it starts after it and holds fewer
  events than `limit`. The route is behind Access or the tailnet identity, never
  a service token. `limit` is 1 to 5000 (default 1000), so a busy service's day
  does not fit in one read.
- `GET /api/observe/:service/external/operations?from=<ms>&to=<ms>` totals the
  same events by operation in the store, over the half-open `[from, to)`
  clamped to retention, with no event cap and including events whose raw rows
  were removed: `{ fromMs, toMs, operations:
  [{ operation, events, failed, durationMsSum, durationMsMax, firstAtMs,
  lastAtMs }] }`, most events first. `failed` counts outcomes other than `ok`.
  It reads rollups, and widens a window that starts among removed events to
  whole minutes as the summary does.
  `statsctl observe application --service NAME --window 24h` reads it; unlike
  `observe operations`, it accepts any service that reports application
  telemetry, because it reads the service's own events, not Cloudflare tail
  observation.
- `statsctl service deployments --service NAME` and
  `statsctl verify --service NAME` use the marker history. Verification compares
  resource levels and per-work application ratios around a marker. The
  application metrics are `application.duration` (ms per successful event),
  `application.failure` (failure share), and, for a named work counter,
  `application.durationPerWork` (ms per unit), `application.cpuPerWork`
  (CPU-seconds per unit), and `application.ioPerWork` (bytes per unit). A
  policy names the `operation`, and the per-work kinds also name `work`.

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
| `stats-producer` | 0.2.0 | `https://crates.17166969.xyz` |

Both 0.2.0 packages are published. To publish a new version, use
`make publish-producer` and `make publish-producer-crate` with the native Stuff
CLI and protected publishing-service credentials. Pulls are public; publishing
uses the private tailnet endpoint. The versions above define this contract.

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
