# stats-producer

Bounded application telemetry for Stats. The crate reuses the
agent's `h12tiny-client-sync` TLS stack and a dedicated std thread; it does not
add Tokio or a second HTTP stack. `record` validates, then enqueues under a mutex
without network I/O; `flush` waits for the queue to drain, and `shutdown` flushes
and joins the worker.

```rust
use stats_producer::{OperationEvent, Producer, ProducerConfig};

let mut config = ProducerConfig::new(
    "https://stats.17166969.xyz",
    "tansu",
    std::env::var("STATS_INGEST_TOKEN")?,
    std::env::var("RELEASE").unwrap_or_else(|_| "dev".to_owned()),
);
config.instance = std::env::var("HOSTNAME").ok();
config.host = Some("lisa".to_owned());

let producer = Producer::new(config)?;
let mut event = OperationEvent::new("note.save", "ok", 12);
event.work.insert("bytes".to_owned(), 512);
producer.record(event);
producer.shutdown()?;
```

A failing operation may set `error_code`, a fixed label from the application's
own closed set matching `^[a-z][a-z0-9_.-]{0,63}$`. Stats groups coded failures
into issues. Never put a message, stack, or input-derived text in it. An event
with an invalid code, or a code on outcome `ok`, is dropped and counted as
`invalid_event`.

```rust
let mut event = OperationEvent::new("note.save", "error", 30);
event.error_code = Some("db.timeout".to_owned());
producer.record(event);
```

A `ProducerConfig` with an empty endpoint, service, token, or release is
disabled: it opens no connection and `record` is a no-op.

## Delivery

- Success and failure detail events use separate bounded queues, each holding at
  most `queue_limit` events (default 256, capped at 256), so an error storm
  cannot evict successes or vice versa. When a class queue is full its oldest
  event is dropped and counted in `stats().dropped`; `stats().queued` is the
  sum of both queues.
- A batch holds at most 64 events by default and never exceeds 128 events or
  64 KiB.
- The receiver refuses a whole batch for one event outside its time window (7
  days back, 5 minutes ahead) or one event id that appears twice. Such an event
  is sent apart from the good ones, and a repeated one in a later batch.
- The automatic flush deadline starts when an empty queue receives an event.
  Later arrivals do not postpone it; a full batch or explicit flush wakes the
  sender sooner.
- Requests time out after 5 s. Retryable failures (network, timeout, 408, 425,
  429, 5xx, or a malformed success body) are retried 5 times with exponential
  backoff and jitter; 429 honours `Retry-After`. A success body whose counts do
  not add up to the events and frames sent is malformed.
- 400, 404, 413, 415 and other permanent 4xx responses are not retried.
- A 409 means that one event id or frame of the batch is already stored with
  other content. The batch goes out again in halves, so only that one is dropped.
- A 401 or 403 retries once when `replace_token` changed the token, so a rotated
  token is picked up without a restart.
- `flush()` and `shutdown()` return `Ok` even when the final batch was dropped;
  inspect `stats().last_error` and `stats().dropped`.
- `stats()` reports `queued`, `dropped`, `sent`, `duplicates`, `batches`,
  `retries`, and `last_error`.

`Producer` is `Send + Sync`; share it behind an `Arc` when several threads
record events.

Version 0.4.0. Every batch carries `producer: { name: "stats-producer", version }` so Stats can report which package version a service runs; deploy a receiver that accepts the field before upgrading a producer.

## Interval frames

Set `config.frames = true` to send aggregate interval frames beside events.
Frames are half-open clock-minute windows in producer order, `from_ms` is the
previous frame's `to_ms`, and `sequence` starts at 1 per producer lifetime.
Lifetime `totals` are cumulative. Shutdown sends a `final: true` frame, and an
idle producer sends an empty frame every five minutes. At most 15 unsent frames
are held; adding another drops the oldest and leaves a sequence gap. Series
beyond 32 entries or 48 KiB encoded move into `overflow` with their exact
counts. Frames are immutable once built and retries reuse the same batch bytes.

Frames default to off. With frames off and no sampling configured, the wire
body and events are unchanged from 0.2.0: no `intervals` or `delivery.sampledOut`
member is sent. `producer_id` optionally pins the producer identity and
`now_ms` injects a clock for deterministic fixture tests.

## Detail sampling

Set per-operation success rates in `config.sample` (for example
`config.sample.insert("note.save".to_owned(), 0.1)`); operations without a
configured rate keep all details. There is no universal default rate. Counts,
durations, outcomes, histograms and work are aggregated before sampling and
never depend on the rate. Success decisions hash the trace ID when present so
one trace shares a fate, otherwise every Nth event is kept. Failures ignore the
success rate: each operation and error code keeps its first 5 a minute and then
1 in 100. A configured sampling producer adds lifetime `delivery.sampledOut` to
sent events; `series.kept` is the retained detail count for that frame.

A downstream service honors the root's decision across services. The service that
starts a trace decides by its own configured rate and sends the result in the traceparent flags:
`format_traceparent(trace_id, span_id, sampled_trace_flags(producer.sampled(operation, trace_id)))`.
A service that receives it sets `Trace.sampled = Some(trace_flags_sampled(&parent.trace_flags))`;
for an operation with a configured rate the success detail is then kept or dropped as
the root decided, whatever the local rate, so a trace is whole at unequal rates.
Leave `sampled` as `None` where the service starts the trace (`Trace::new`). Operations without a
configured rate keep everything, failures follow the failure rule, and `sampled` is never sent.

Trust the flag only from an upstream producer you operate. A service that faces callers
it does not control is a root: it leaves `sampled` as `None` and ignores their flags, because an
external `-01` would force every trace to 100% retention (a cost amplification) and an
external `-00` would drop all success detail. A root that failed may still send `00`:
downstream keeps only failure detail for that trace. Stats' own server is such a root
(its browser client sends `-00`), so it never passes the incoming bit.

## Cargo registry

Version 0.4.0 uses the Laputa Deser crates. Consumers need the following
entries in their workspace's `.cargo/config.toml` because the published
Deser manifests resolve sibling crates through crates.io. Cargo also uses
these entries when verifying a packaged crate.

```toml
[registries.mycrates]
index = "sparse+https://crates.17166969.xyz/current/registry/"

[patch.crates-io]
laputa-deser-core = { version = "=0.10.3", registry = "mycrates" }
laputa-deser-derive = { version = "=0.10.3", registry = "mycrates" }
laputa-deser-json = { version = "=0.10.3", registry = "mycrates" }
```
