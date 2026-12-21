# Stats runtime observations

Stats translates selected native Rivet spans into the existing application-event
pipeline. The private bridge observes Stats' Installation actor and the
ObservationStore actor for Stats' own events. The shared Engine and the other
application containers are outside this collection scope.

## Native coverage

OpenOrange 1.0.2 and pinned RivetKit 3.1.2-rc.1 export actor `onRequest` and SQLite
execute and transaction spans over OTLP HTTP/JSON. The native resource reports
3.1.1. Observation releases retain the application image tag, OpenOrange pin,
RivetKit package pin and native self-report separately.

Orange routes several logical methods through the same native `onRequest`
handler. These spans do not identify methods such as `applicationSummary`.
The validated Orange path supplies no separate outbound actor-RPC spans.
A separate native-host collector reads allowlisted Worker and Engine metrics and
writes successful samples to the independent MetricStore. Worker ports are
consecutive from `RIVETKIT_METRICS_PORT`. The source read reports identity,
delivery and restart gaps. The dashboard does not yet display these metrics.
Scrapes over 4 MiB are recorded as `too_large` drops.

The Engine persists actor data in its filesystem tier. The separate S3-compatible
store is not that persistence path. This feature changes neither storage backend.

Stats batches its own HTTP and Installation events through the existing private
observation binding. Each producer queues at most 128 events and sends at most
64 per batch. Background tasks retain a shared flush for one second. Requests
do not wait for telemetry delivery. Transport timeouts are five seconds, with
one retry. Overflow drops the oldest event and increments delivery metadata.
An abrupt runtime exit can lose queued events. Telemetry ingestion remains
excluded from HTTP capture, preventing recursive observations.

## Privacy and authentication

The overview emits bounded `stats:project-journey` browser events for navigation,
range selection and refresh. They contain cache status, outcome, a generated
trace identity and numeric phase durations. They contain no project names,
raw URLs, request bodies or user identity. The frontend retains no event history.
When the summary response advertises browser observation support, the browser
posts these measurements to `/api/v1/ui-journeys`. This route uses the normal
tailnet authentication and cross-origin write checks. It accepts at most 4 KiB,
only the fixed phase fields, valid trace IDs and a bounded asset basename. The
server supplies the Stats service and deployed release; the asset basename is
retained separately as the browser instance. Client-supplied release, service,
URLs and arbitrary attributes are rejected.

The browser allows two in-flight posts, no queue and no retries, with a
three-second timeout. Unavailable delivery, overflow and failed admissions
increment a bounded cumulative `transport_dropped` counter on later events.
This counter is local to one document; it cannot establish fleet completeness.
HTTP 202 means best-effort admission, not durable ingestion. The existing server
producer supplies batching and bounded retries. Neither browser transport nor
its server handler generates another HTTP observation. Abrupt page or runtime
exit can lose observations. Older assets continue to work during deployments;
clients without an advertised receiver keep measurements local.

The read sends a W3C trace identity that the native HTTP event validates and
retains. Browser durations separate bootstrap, response headers, body reading,
JSON decoding and rendering. Rendering includes lazy overview-module loading
and all three current chart draws through the next animation frame. Nested
server timings overlap those phases and must not be added to them.
Failed reads report only phases they reached. Cancelled journeys can lack
pending request measurements; these remain coverage gaps.

`app-dispatch` measures the Stats Worker's complete observation-binding fetch.
The existing HTTP event stores it as `dispatch_us`. Its difference from
`app-store` includes observation-worker routing, transport and waits before
or after the timed actor call. It does not isolate queueing or CPU time.

The [browser measurement record](../bench/results/2026-11-14-project-journey/README.md)
describes the actual draw boundary, regressions and overhead comparison.

The receiver requires a dedicated bearer credential and an exact resource,
actor-name and actor-key allowlist. It emits role-based operation names,
checked durations, valid trace and span IDs, fixed failure codes and source
releases. It discards arbitrary attributes, actor identifiers, SQL, bindings,
bodies, headers and raw error messages.

The container uses the internal Docker bridge without published ports or an
ingress route. It runs without root on a read-only filesystem. Its memory limit
is 128 MiB. The receiver admits at most four bodies concurrently, caps each body
at 1 MiB and caps a batch at 256 spans. The producer queue holds 128 events plus
a bounded batch in flight. Full queues drop old events and report those drops.
Private delivery allows five seconds per attempt and one retry. A thirteen-second
shutdown deadline fits the container's fifteen-second stop budget.

The reserved `stats-platform` sink uses the existing event protocol and a
separate credential. The Worker stores its SHA-256 verifier. This credential is
owned by protected platform configuration, so the ordinary service registry
cannot create a competing credential for that name.

Verifying bridge ingestion does not call Installation. Its destination is a
separate ObservationStore actor that the receiver excludes. The existing HTTP
capture also excludes observation ingestion. A native test proves the resulting
stream settles. Disabling or losing the receiver does not fail actor work.

## Counts, distributions and delivery

The Stats project's Platform tab reads the private, read-only endpoint
`GET /api/observe/stats-platform/platform?from=<ms>&to=<ms>`.
The normal gateway and tailnet identity adapter authorize the request.
The endpoint is unavailable when platform configuration is disabled.

Counts describe received samples. They are not estimated request totals.
Actor duration includes nested SQLite work, so those categories must not be
summed. Durations are checked as integer nanoseconds, rounded to microseconds
for event work and to milliseconds for the existing event envelope.

The histogram uses fixed microsecond bounds. The displayed p50 and p95 values
are bin upper bounds, not exact percentiles. Responses keep at most 80 complete
operation/release groups and expose truncation explicitly.

Bridge delivery reports show process-lifetime received, admitted, filtered,
invalid, dropped, queued and sent counts, plus the configured root sampling rate.
A missing or stale report stays unavailable. Restarting the bridge resets its
counters. Native exporter loss remains unknown because the pinned OTLP payload
does not report it. Sampling and export failures can omit observations.

## Verification

The native rehearsal exercises both real actors, SQLite spans, a real actor
failure, authenticated translation, source releases and downstream ingestion.
It checks feedback exclusion and continued actor reads with the collector down.
The [overhead record](../bench/results/2026-11-14-platform-runtime/README.md)
contains the controlled native comparison and its limits.

Upstream references: [OpenOrange monitoring](https://openorange.dev/docs/operations/monitoring/),
[Rivet tracing](https://rivet.dev/docs/tracing/) and
[pinned native instrumentation](https://github.com/rivet-dev/rivet/blob/e5ed3911ebff8ddc35c08b3f6c6eb3f795d042f9/rivetkit-rust/packages/rivetkit-core/src/telemetry.rs).

## Dashboard range-read diagnosis

Application-summary reads expose nested elapsed times through `Server-Timing`
and the existing `http.get.application-summary` observation: aggregate query,
issue count, complete actor read, actor call and response encoding. The event
also records `requested_window_ms`. The JSON summary and ingest format remain
unchanged. These measurements share a request, while native actor samples need
not identify the logical method. SQL elapsed time includes the synchronous
binding call and result materialization; it is not database CPU time. See the
[range-refresh record](../bench/results/2026-11-14-range-refresh/README.md).

## Node runtime

Node application operation events share a trace ID with their request invocation
and have distinct span IDs. The HTTP request event always gets a fresh span ID
and records the incoming W3C `traceparent` parent id as `parentSpanId`; invalid
or absent incoming trace context starts a fresh trace with no parent. Stats'
own operation and response-body events carry the request span as
`parentSpanId` when the request span is at hand, and otherwise remain roots.
The trace detail read and CLI trace view expose application spans with their
service, release, span id and nullable parent span id; a span whose parent is
not present in the trace is reported as missing a parent, never dropped or
re-parented. Both producer packages provide a minimal W3C trace-context
version-00 parse/format helper with flags passed through unchanged, without
automatic fetch instrumentation, OpenTelemetry, or `tracestate` handling.
Node SQLite cannot measure rows read, so Node operation
events omit that work field.

With `APPLICATION_EVENTS_RELEASE` configured, Node records response-header
latency and a separate response-body completion or cancellation event. A
successful read that runs no described operation, such as the `/api/v1/hosts`
poll, stores only its `http.<method>.<route>` event: no `installation.request`
and no completed `http.response.body`. A health-probe round that does nothing
stores no event. Failures, cancelled bodies and described operations such as
`host.history` keep their `installation.request` and body events. Browser
journeys use the same bounded, authenticated admission as the Worker.

The Node receiver's own producer (`SELF_TELEMETRY` in `cloudflare/src/node/application.ts`)
sends producer 0.3.0 interval frames and keeps 2% of successful detail for its
repetitive operations: `installation.request`, the
polled reads `http.get.hosts`, `.services`, `.service-deployments` and
`.application-summary`, and the `OPERATION_IDS` (`host.history`,
`cleanup.retention`, `deployments.poll` and the rest). They share one rate because
a trace shares one decision, so a kept trace is whole. Frames hold the exact
counts, latency and work. A response body is not sampled by name: it is
recorded when its request span was kept (the same trace decision, `traceSampled`
in the producer), always for a failed request, a cancelled body and an operator
request, so it follows its parent. A body that is not recorded is counted in no
frame, as a quiet polled read's body never was. Operator requests (admin, observe
reads) keep their request span, but their operations and `installation.request`
follow the group rate. Failures keep the producer's per-minute cap (5 a minute
per operation and code, then 1 in 100). Telemetry ingest is still not
observed. Worker isolates send no frames: the Worker adapter has no
self-producer, and an isolate is a separate producer lifetime. The producer and
the receiver that stores its frames are one release, so a rollback never leaves
one sending frames to a receiver that rejects them.

Node samples process CPU, memory, event-loop delay and utilization, garbage
collection, request and stream activity, response bytes, application delivery,
and SQLite timings every 10 seconds. MetricStore retains samples for up to 24
hours and 8,640 records. MetricStore provides individual native family series.
The authenticated `GET /api/v1/runtime` route remains
available if sample storage fails. File descriptor counts are unavailable
outside Linux. SQLite rows read are unavailable. Database sizes, lock failures,
statement and transaction elapsed time, retention lateness, and checkpoint
results are reported separately. Durations are elapsed time, not per-request CPU.
