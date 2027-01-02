# @stats/producer

Bounded, non-blocking application telemetry for Stats. `record` never waits
for the network; `flush` and `shutdown` drain the queue.

Each registered service must implement the [health contract](../../docs/integration.md#4-health-semantics).

```ts
import { createProducer } from "@stats/producer";

const producer = createProducer({
  endpoint: "https://stats.17166969.xyz",
  service: "tansu",
  token: () => process.env.STATS_INGEST_TOKEN!,
  release: process.env.RELEASE ?? "dev",
  instance: process.env.HOSTNAME,
  host: "lisa",
});

producer.record({ operation: "note.save", outcome: "ok", durationMs: 12, work: { bytes: 512, revisions: 1 } });
await producer.flush();
```

A failing operation may carry `errorCode`, a fixed label from the
application's own closed set matching `^[a-z][a-z0-9_.-]{0,63}$`. Stats groups
coded failures into issues. Never put a message, stack, or input-derived text
in it. An event with an invalid code, or a code on outcome `ok`, is dropped and
counted as `invalid_event`.

```ts
producer.record({ operation: "note.save", outcome: "error", durationMs: 30, errorCode: "db.timeout" });
```

`createProducer()` with no config, or with an empty endpoint, service, release,
or static token, returns a no-op producer that opens no connections.

`createBindingProducer({ service, release, postBatch, ...limits })` uses the same
queue, encoding and acknowledgment checks through a private service binding.
`postBatch(body, signal)` must honor cancellation and return the ingestion
response. The binding owns authorization. No endpoint or bearer token is used.
The caller must keep `flush()` alive through its runtime's background-task API.

## Delivery

- Success and failure detail events use separate bounded queues, each holding at
  most `queueLimit` events (default 256, capped at 256), so an error storm
  cannot evict successes or vice versa. When a class queue is full its oldest
  event is dropped and counted in `stats().dropped`; `stats().queued` is the
  sum of both queues.
- A batch holds at most 64 events by default and never exceeds the protocol
  limits of 128 events or 64 KiB.
- The receiver refuses a whole batch for one event outside its time window (7
  days back, 5 minutes ahead) or one event id that appears twice. Such an event
  is sent apart from the good ones, and a repeated one in a later batch.
- Requests time out after 5 s. Retryable failures (network, timeout, 408, 425,
  429, 5xx, or a malformed success body) are retried 5 times with exponential
  backoff and jitter; 429 honours `Retry-After`. A success body whose counts do
  not add up to the events and frames sent is malformed.
- 400, 404, 413, 415 and other permanent 4xx responses are not retried. A
  malformed body is never retried after the final attempt.
- A 409 means that one event id or frame of the batch is already stored with
  other content. The batch goes out again in halves, so only that one is dropped.
- A 401 or 403 retries once when the token provider returns a different value,
  so a rotated token is picked up without a restart.
- `flush()` waits for attempts on events accepted before the call, including
  events queued during an earlier send. Later events wait for their own batch;
  overflow can drop queued events before they are attempted. `shutdown()`
  rejects new events and flushes those accepted before shutdown. Both resolve
  even when a batch was dropped; inspect `stats().lastError` and `stats().dropped`.
- `stats()` reports `queued`, `dropped`, `sent`, `duplicates`, `batches`,
  `retries`, and `lastError`.

Call `shutdown()` before process exit to flush the queue and stop the flush
timer.

Version 0.4.0. Every batch carries `producer: { name: "@stats/producer", version }` so Stats can report which package version a service runs; deploy a receiver that accepts the field before upgrading a producer.

## Interval frames

Set `frames: true` to send aggregate interval frames beside events. Frames are
half-open clock-minute windows in producer order, `fromMs` is the previous
frame's `toMs`, and `sequence` starts at 1 per producer lifetime. Lifetime
`totals` are cumulative. Shutdown sends a `final: true` frame, and an idle
producer sends an empty frame every five minutes. At most 15 unsent frames are
held; adding another drops the oldest and leaves a sequence gap. Series beyond
32 entries or 48 KiB encoded move into `overflow` with their exact counts.
Frames are immutable once built and retries reuse the same batch bytes.

Frames default to off. With frames off and no sampling configured, the wire
body and events are unchanged from 0.2.0: no `intervals` or `delivery.sampledOut`
member is sent. `producerId` optionally pins the producer identity for fixture
tests.

## Detail sampling

Set per-operation success rates with `sample: { "note.save": 0.1 }`; operations
without a configured rate keep all details. There is no universal default rate.
`traceSampled(traceId, rate)` returns the same decision for a trace ID, so a caller can give a related event the same fate. Counts, durations, outcomes, histograms and work are aggregated before sampling
and never depend on the rate. Success decisions hash the trace ID when present
so one trace shares a fate, otherwise every Nth event is kept. Failures ignore
the success rate: each operation and error code keeps its first 5 a minute and
then 1 in 100. A configured sampling producer adds lifetime `delivery.sampledOut`
to sent events; `series.kept` is the retained detail count for that frame.

A downstream service honors the root's decision across services. The service that
starts a trace decides by its own configured rate and sends the result in the traceparent flags:
`formatTraceparent(traceId, spanId, sampledTraceFlags(producer.sampled(operation, traceId)))`.
A service that receives it passes `trace: { ..., sampled: traceFlagsSampled(parent.traceFlags) }`;
for an operation with a configured rate the success detail is then kept or dropped as
the root decided, whatever the local rate, so a trace is whole at unequal rates.
Omit `sampled` where the service starts the trace. Operations without a configured rate
keep everything, failures follow the failure rule, and `sampled` is never sent.

Trust the flag only from an upstream producer you operate. A service that faces callers
it does not control is a root: it omits `sampled` and ignores their flags, because an
external `-01` would force every trace to 100% retention (a cost amplification) and an
external `-00` would drop all success detail. A root that failed may still send `00`:
downstream keeps only failure detail for that trace. Stats' own server is such a root
(its browser client sends `-00`), so it never passes the incoming bit.

## Forwarded releases

A forwarder may set `record({ release, ... })` to preserve the source release.
The override uses the same bounded release format as the configured release.
When omitted, the event uses the producer's configured release. Invalid release
labels are dropped and counted as invalid events. The stored event format is unchanged.
