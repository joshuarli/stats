##! Application rollup windowing, summary reads, telemetry and external operation totals.
use observe_codec
use observe_frames
use observe_model
use observe_retention
use observe_store
use observe_telemetry_sql as sql

## Application totals over a set of events.
export type ApplicationTotals = {
  events: Int?,
  failed: Int?,
  cancelled: Int?,
  requests: Int?,
  requestDurationMsSum: Int?,
  requestDurationMsMax: Int?,
  status2xx: Int?,
  status3xx: Int?,
  status4xx: Int?,
  status5xx: Int?,
  durationMsSum: Int?,
  durationMsMax: Int?,
  firstAtMs: Int?,
  lastAtMs: Int?,
}
## One non-empty summary bucket.
export type ApplicationBucket = {
  atMs: Int,
  events: Int?,
  failed: Int?,
  cancelled: Int?,
  requests: Int?,
  requestDurationMsSum: Int?,
  requestDurationMsMax: Int?,
  status2xx: Int?,
  status3xx: Int?,
  status4xx: Int?,
  status5xx: Int?,
  durationMsSum: Int?,
  durationMsMax: Int?,
  firstAtMs: Int?,
  lastAtMs: Int?,
}
## One operation total in a summary.
export type ApplicationOperation = {
  operation: Str?,
  events: Int?,
  failed: Int?,
  cancelled: Int?,
  requests: Int?,
  requestDurationMsSum: Int?,
  requestDurationMsMax: Int?,
  status2xx: Int?,
  status3xx: Int?,
  status4xx: Int?,
  status5xx: Int?,
  durationMsSum: Int?,
  durationMsMax: Int?,
  firstAtMs: Int?,
  lastAtMs: Int?,
}
## Summary response body.
export type ApplicationSummary = {
  provenance: Str,
  fromMs: Int,
  toMs: Int,
  stepMs: Int,
  totals: ApplicationTotals?,
  openIssues: Int,
  buckets: List[ApplicationBucket],
  operations: List[ApplicationOperation],
  moreOperations: Bool,
}
## Detailed telemetry response body.
export type ApplicationTelemetry = {
  provenance: Str,
  fromMs: Int,
  toMs: Int,
  stepMs: Int,
  totals: ApplicationTotals?,
  openIssues: Int,
  buckets: List[ApplicationBucket],
  operations: List[ApplicationOperation],
  moreOperations: Bool,
  recent: List[observe_store.ExternalEventRecord],
  moreRecent: Bool,
}
## Summary read with its measured query, issues and total times.
export type ApplicationSummaryRead = {data: ApplicationSummary, queryMs: Int, issuesMs: Int, readMs: Int}
## Resolved rollup window resolution and bounds.
export type RollupWindow = {fromMs: Int, toMs: Int, unitMs: Int}
## One rollup interval handed to SQL as a JSON array.
export type SummaryInterval = {resolution: Int, fromMs: Int, toMs: Int, bucketAtMs: Int}
## Everything an operations read took from the store before frame evaluation.
export type ExternalOperationsRead = {nowMs: Int, fromMs: Int, toMs: Int, operations: List[observe_store.ExternalOperationTotals], frames: List[observe_model.FrameDigestRecord], evidence: List[observe_model.FrameEventEvidenceItem]}

type StateRow = {openIssues: Int?, removedThrough: Int?}
type SummaryRow = {
  kind: Int,
  atMs: Int?,
  operation: Str?,
  events: Int?,
  failed: Int?,
  cancelled: Int?,
  requests: Int?,
  requestDurationMsSum: Int?,
  requestDurationMsMax: Int?,
  status2xx: Int?,
  status3xx: Int?,
  status4xx: Int?,
  status5xx: Int?,
  durationMsSum: Int?,
  durationMsMax: Int?,
  firstAtMs: Int?,
  lastAtMs: Int?,
}
type RemovedRow = {removed_through: Int?}
type EvidenceRow = {producer: Str, sampled: Int}
type OperationRow = {operation: Str?, events: Int?, failed: Int?, durationMsSum: Int?, durationMsMax: Int?, firstAtMs: Int?, lastAtMs: Int?}
type ProbeRow = {one: Int}
type RecentRow = {event_id: Str, service: Str, received_at: Int, payload: Str}

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max_int(left: Int, right: Int) -> Int { if left > right { left } else { right } }

pure ceil_div(value: Int, divisor: Int) -> Int {
  let quotient = value / divisor
  let remainder = value % divisor
  if remainder > 0 { quotient + 1 } else { quotient }
}

proc zero_monotonic() -> Int { 0 }

## Monotonic clock in milliseconds for read timing.
export proc monotonic_ms() -> Int {
  time.monotonic() ?? 0
}

## Resolves a rollup window, widening to whole minutes once removal begins.
export pure rollup_window(now_ms: Int, from_ms: Int?, to_ms: Int?, removed_through: Int) -> Result[RollupWindow, Error] {
  let window = observe_store.event_window(now_ms, from_ms, to_ms)?
  if window.fromMs > removed_through { return Ok(RollupWindow(fromMs: window.fromMs, toMs: window.toMs, unitMs: 1000)) }
  let from_minute = observe_model.floor_div(window.fromMs, 60000) * 60000
  let to_minute = observe_model.floor_div(window.toMs, 60000) * 60000
  let to = if to_minute > removed_through { window.toMs } else { ceil_div(window.toMs, 60000) * 60000 }
  Ok(RollupWindow(fromMs: from_minute, toMs: to, unitMs: 60000))
}

pure split_intervals(lo: Int, hi: Int, level: Int, at_ms: Int, out: List[SummaryInterval]) -> List[SummaryInterval] {
  if lo >= hi { return out }
  if level >= 2 { return out + [SummaryInterval(resolution: 0, fromMs: lo, toMs: hi, bucketAtMs: at_ms)] }
  let unit = if level == 0 { 60000 } else { 1000 }
  let first = ceil_div(lo, unit) * unit
  let last = observe_model.floor_div(hi, unit) * unit
  if first < last {
    var result = split_intervals(lo, first, level + 1, at_ms, out)
    result += [SummaryInterval(resolution: unit, fromMs: first, toMs: last, bucketAtMs: at_ms)]
    return split_intervals(last, hi, level + 1, at_ms, result)
  }
  split_intervals(lo, hi, level + 1, at_ms, out)
}

## Splits a rollup window into second, minute and raw intervals aligned to stepMs.
export pure rollup_intervals(window: RollupWindow, step_ms: Int) -> List[SummaryInterval] {
  var intervals: List[SummaryInterval] = []
  var at_ms = window.fromMs
  while at_ms < window.toMs {
    intervals = split_intervals(at_ms, min_int(window.toMs, at_ms + step_ms), 0, at_ms, intervals)
    at_ms += step_ms
  }
  intervals
}

pure intervals_json(intervals: List[SummaryInterval]) -> Str {
  var parts: List[Str] = []
  for interval in intervals {
    parts += [f"[{interval.resolution},{interval.fromMs},{interval.toMs},{interval.bucketAtMs}]"]
  }
  f"[{parts.join(",")}]"
}

pure checked(row: SummaryRow) -> Result[Unit, Error] {
  var values: List[Int?] = [row.events, row.failed, row.cancelled, row.requests, row.requestDurationMsSum, row.requestDurationMsMax, row.status2xx, row.status3xx, row.status4xx, row.status5xx, row.durationMsSum, row.durationMsMax, row.firstAtMs, row.lastAtMs]
  for item in values {
    if let value = item {
      if value < 0 or value > observe_model.MAX_SAFE_INTEGER {
        return Err(observe_model.StoreError.Invalid("application telemetry exceeds exact numeric bounds"))
      }
    }
  }
  Ok(())
}

pure totals_of(row: SummaryRow) -> ApplicationTotals {
  ApplicationTotals(events: row.events, failed: row.failed, cancelled: row.cancelled, requests: row.requests, requestDurationMsSum: row.requestDurationMsSum, requestDurationMsMax: row.requestDurationMsMax, status2xx: row.status2xx, status3xx: row.status3xx, status4xx: row.status4xx, status5xx: row.status5xx, durationMsSum: row.durationMsSum, durationMsMax: row.durationMsMax, firstAtMs: row.firstAtMs, lastAtMs: row.lastAtMs)
}

pure bucket_of(row: SummaryRow) -> ApplicationBucket {
  ApplicationBucket(atMs: row.atMs ?? 0, events: row.events, failed: row.failed, cancelled: row.cancelled, requests: row.requests, requestDurationMsSum: row.requestDurationMsSum, requestDurationMsMax: row.requestDurationMsMax, status2xx: row.status2xx, status3xx: row.status3xx, status4xx: row.status4xx, status5xx: row.status5xx, durationMsSum: row.durationMsSum, durationMsMax: row.durationMsMax, firstAtMs: row.firstAtMs, lastAtMs: row.lastAtMs)
}

pure operation_of(row: SummaryRow) -> ApplicationOperation {
  ApplicationOperation(operation: row.operation, events: row.events, failed: row.failed, cancelled: row.cancelled, requests: row.requests, requestDurationMsSum: row.requestDurationMsSum, requestDurationMsMax: row.requestDurationMsMax, status2xx: row.status2xx, status3xx: row.status3xx, status4xx: row.status4xx, status5xx: row.status5xx, durationMsSum: row.durationMsSum, durationMsMax: row.durationMsMax, firstAtMs: row.firstAtMs, lastAtMs: row.lastAtMs)
}

pure window_totals(buckets: List[ApplicationBucket]) -> Result[ApplicationTotals?, Error] {
  if buckets.is_empty() { return Ok(null) }
  var events = 0
  var failed = 0
  var cancelled = 0
  var requests = 0
  var request_sum = 0
  var request_max = 0
  var status2xx = 0
  var status3xx = 0
  var status4xx = 0
  var status5xx = 0
  var duration_sum = 0
  var duration_max = 0
  var first_at: Int? = buckets[0].firstAtMs
  var last_at: Int? = buckets[0].lastAtMs
  for bucket in buckets {
    events += bucket.events ?? 0
    failed += bucket.failed ?? 0
    cancelled += bucket.cancelled ?? 0
    requests += bucket.requests ?? 0
    request_sum += bucket.requestDurationMsSum ?? 0
    request_max = max_int(request_max, bucket.requestDurationMsMax ?? 0)
    status2xx += bucket.status2xx ?? 0
    status3xx += bucket.status3xx ?? 0
    status4xx += bucket.status4xx ?? 0
    status5xx += bucket.status5xx ?? 0
    duration_sum += bucket.durationMsSum ?? 0
    duration_max = max_int(duration_max, bucket.durationMsMax ?? 0)
    if let value = bucket.firstAtMs { first_at = if first_at == null { value } else { min_int(first_at ?? value, value) } }
    if let value = bucket.lastAtMs { last_at = if last_at == null { value } else { max_int(last_at ?? value, value) } }
  }
  let totals = ApplicationTotals(events:, failed:, cancelled:, requests:, requestDurationMsSum: request_sum, requestDurationMsMax: request_max, status2xx:, status3xx:, status4xx:, status5xx:, durationMsSum: duration_sum, durationMsMax: duration_max, firstAtMs: first_at, lastAtMs: last_at)
  for item in [events, failed, cancelled, requests, request_sum, request_max, status2xx, status3xx, status4xx, status5xx, duration_sum, duration_max] {
    if item < 0 or item > observe_model.MAX_SAFE_INTEGER {
      return Err(observe_model.StoreError.Invalid("application telemetry exceeds exact numeric bounds"))
    }
  }
  Ok(totals)
}

proc summarize(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?, monotonic: proc() -> Int) -> Result[ApplicationSummaryRead, Error] {
  let started = monotonic()
  let issues_started = monotonic()
  let cutoff = now_ms - observe_model.RETENTION_MS
  let state_rows = sqlite.rows(db, sql.SUMMARY_STATE_SQL, [cutoff, service])?.require(List[StateRow])?
  let state = if state_rows.is_empty() { null } else { state_rows[0] }
  let issues_ms = monotonic() - issues_started
  let removed_through = state?.removedThrough ?? 0
  let window = rollup_window(now_ms, from_ms, to_ms, removed_through)?
  let span = max_int(1, ceil_div(window.toMs - window.fromMs, observe_model.MAX_SUMMARY_BUCKETS * window.unitMs)) * window.unitMs
  let step_ms = max_int(60000, span)
  let query_started = monotonic()
  let intervals = rollup_intervals(window, step_ms)
  let rows = sqlite.rows(db, sql.SUMMARY_SQL, [intervals_json(intervals), service, service])?.require(List[SummaryRow])?
  let query_ms = monotonic() - query_started
  var buckets: List[ApplicationBucket] = []
  var operations: List[ApplicationOperation] = []
  for row in rows {
    checked(row)?
    if row.kind == 0 { buckets += [bucket_of(row)] } else { operations += [operation_of(row)] }
  }
  let all_operations = operations
  let listed = all_operations[0..min_int(20, all_operations.len())]
  let totals = window_totals(buckets)?
  let data = ApplicationSummary(provenance: observe_model.PROVENANCE, fromMs: window.fromMs, toMs: window.toMs, stepMs: step_ms, totals:, openIssues: state?.openIssues ?? 0, buckets:, operations: listed, moreOperations: all_operations.len() > 20)
  Ok(ApplicationSummaryRead(data:, queryMs: query_ms, issuesMs: issues_ms, readMs: monotonic() - started))
}

## Reads the compact application summary for a service window.
export proc read_application_summary(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?) -> Result[ApplicationSummary, Error] {
  let read = summarize(db, service, now_ms, from_ms, to_ms, zero_monotonic)?
  Ok(read.data)
}

## Reads the compact application summary with measured phase timings.
export proc read_application_summary_timed(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?, monotonic: proc() -> Int) -> Result[ApplicationSummaryRead, Error] {
  summarize(db, service, now_ms, from_ms, to_ms, monotonic)
}

## Reads the summary with bounded recent event details.
export proc read_application_telemetry(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?) -> Result[ApplicationTelemetry, Error] {
  let summary = read_application_summary(db, service, now_ms, from_ms, to_ms)?
  let rows = sqlite.rows(db, "SELECT event_id, service, received_at, payload FROM observe_external_events WHERE service = ? AND event_at >= ? AND event_at < ? ORDER BY event_at DESC, event_id DESC LIMIT 51", [service, summary.fromMs, summary.toMs])?.require(List[RecentRow])?
  var recent: List[observe_store.ExternalEventRecord] = []
  var count = 0
  for row in rows {
    if count >= 50 { break }
    recent += [observe_store.ExternalEventRecord(eventId: row.event_id, service: row.service, receivedAtMs: row.received_at, provenance: observe_model.PROVENANCE, event: observe_codec.parse_stored_event(row.payload)?, payload: row.payload)]
    count += 1
  }
  ApplicationTelemetry(provenance: summary.provenance, fromMs: summary.fromMs, toMs: summary.toMs, stepMs: summary.stepMs, totals: summary.totals, openIssues: summary.openIssues, buckets: summary.buckets, operations: summary.operations, moreOperations: summary.moreOperations, recent:, moreRecent: rows.len() > 50)
}

## Reads operation totals and frame evaluation inputs from the store.
export proc read_external_operations(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?) -> Result[ExternalOperationsRead, Error] {
  let removed_rows = sqlite.rows(db, observe_retention.REMOVED_THROUGH, [service])?.require(List[RemovedRow])?
  let removed_through = if removed_rows.is_empty() { 0 } else { removed_rows[0].removed_through ?? 0 }
  let requested = observe_store.event_window(now_ms, from_ms, to_ms)?
  var window = rollup_window(now_ms, from_ms, to_ms, removed_through)?
  let aligned_from = ceil_div(requested.fromMs, 60000) * 60000
  let aligned_to = observe_model.floor_div(requested.toMs, 60000) * 60000
  let overlaps = sqlite.rows(db, sql.FRAME_OVERLAP_SQL, [service, requested.fromMs, requested.toMs])?
  if !overlaps.is_empty() and aligned_to > aligned_from {
    window = RollupWindow(fromMs: aligned_from, toMs: aligned_to, unitMs: 60000)
  }
  let frames = observe_store.read_frame_digests(db, service, window.fromMs, window.toMs, true)?
  let intervals = rollup_intervals(window, window.toMs - window.fromMs)
  let operation_rows = sqlite.rows(db, sql.OPERATIONS_SQL, [intervals_json(intervals), service, service])?.require(List[OperationRow])?
  var operations: List[observe_store.ExternalOperationTotals] = []
  for row in operation_rows {
    operations += [observe_store.ExternalOperationTotals(operation: row.operation ?? "", events: row.events, failed: row.failed, durationMsSum: row.durationMsSum, durationMsMax: row.durationMsMax, firstAtMs: row.firstAtMs, lastAtMs: row.lastAtMs)]
  }
  let evidence_rows = sqlite.rows(db, sql.FRAME_EVENT_EVIDENCE_SQL, [service, window.fromMs, window.toMs])?.require(List[EvidenceRow])?
  var evidence: List[observe_model.FrameEventEvidenceItem] = []
  for row in evidence_rows {
    evidence += [observe_model.FrameEventEvidenceItem(producerId: if row.producer == "" { null } else { row.producer }, sampledOut: row.sampled == 1)]
  }
  Ok(ExternalOperationsRead(nowMs: now_ms, fromMs: window.fromMs, toMs: window.toMs, operations:, frames:, evidence:))
}

## Evaluates frame coverage over an operation read.
export pure evaluate_external_operations(read: ExternalOperationsRead) -> observe_store.ExternalOperationsWindow {
  let evaluation = observe_frames.evaluate_frame_side(read.frames, read.evidence, read.fromMs, read.toMs, read.fromMs, read.nowMs)
  let frames = if evaluation.status == "legacy" { null } else { observe_frames.frame_coverage_summary(evaluation) }
  observe_store.ExternalOperationsWindow(fromMs: read.fromMs, toMs: read.toMs, operations: read.operations, frames:)
}

## Reads operation totals and coverage for a service window.
export proc summarize_external_operations(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?) -> Result[observe_store.ExternalOperationsWindow, Error] {
  Ok(evaluate_external_operations(read_external_operations(db, service, now_ms, from_ms, to_ms)?))
}
