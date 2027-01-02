##! Per-service SQLite store: ingest, issues, occurrences and bounded cleanup.
use observe_codec
use observe_failures
use observe_frames
use observe_grouping
use observe_model
use observe_retention
use observe_schema

## Result of a bounded cleanup pass.
export type CleanupResult = {deleted: Int, evicted: Int, more: Bool}
## Issue list or detail record.
export type IssueSummary = {
  fingerprint: Str,
  name: Str,
  operation: Str?,
  frame: Str?,
  state: Str,
  occurrences: Int,
  retainedOccurrences: Int,
  countExact: Bool,
  firstAtMs: Int,
  lastAtMs: Int,
  lastVersion: Str?,
  versions: Int,
  firstVersion: Str?,
}
## One issue page.
export type IssuePage = {items: List[IssueSummary], next: Str?}
## One occurrence record.
export type Occurrence = {id: Int, invocationKey: Str, traceId: Str?, atMs: Int, version: Str?, source: Str, operation: Str?, name: Str, message: Str?, frames: List[observe_model.StackFrame]}
## One occurrence page.
export type OccurrencePage = {items: List[Occurrence], next: Str?}
## One stored external event with its canonical payload.
export type ExternalEventRecord = {eventId: Str, service: Str, receivedAtMs: Int, provenance: Str, event: observe_model.ExternalEvent, payload: Str}
## One stored interval frame with its canonical payload.
export type IntervalFrameRecord = {service: Str, receivedAtMs: Int, provenance: Str, frame: observe_model.IntervalFrame, payload: Str}
## External event read result.
export type ExternalRead = {events: List[ExternalEventRecord], removedThroughMs: Int?, frames: List[IntervalFrameRecord]?}
## Producer packages seen for a service.
export type ExternalProducers = {producers: List[observe_model.ProducerPackageRecord]}
## Operation totals over a window.
export type ExternalOperationTotals = {operation: Str, events: Int?, failed: Int?, durationMsSum: Int?, durationMsMax: Int?, firstAtMs: Int?, lastAtMs: Int?}
## Outcome of an ingest attempt.
export type IngestOutcome = {ok: Bool, accepted: Int, duplicate: Int, code: Str?}
## A persisted window of external operations and optional frame coverage.
export type ExternalOperationsWindow = {fromMs: Int, toMs: Int, operations: List[ExternalOperationTotals], frames: observe_frames.FrameCoverageSummary?}
## Time window in epoch milliseconds.
export type Window = {fromMs: Int, toMs: Int}

const RETAINED = "FROM observe_occurrences o WHERE o.fingerprint = observe_issues.fingerprint AND o.propagated = 0"
const ISSUE_LIVE = "i.occurrence_total IS NOT 0 AND COALESCE(i.last_seen_at, (SELECT MAX(o.observed_at) FROM observe_occurrences o WHERE o.fingerprint = i.fingerprint AND o.propagated = 0), 0) > ?"
## Live open-issue count SQL taking the retention cutoff as its one parameter.
export pure open_issues_sql() -> Str {
  "SELECT COUNT(*) AS n FROM observe_issues i WHERE i.state = 'open' AND " + ISSUE_LIVE
}
pure retained_total() -> Str { "(SELECT COUNT(*) " + RETAINED + ")" }
pure retained_first() -> Str { "(SELECT MIN(o.observed_at) " + RETAINED + ")" }
pure retained_last() -> Str { "(SELECT MAX(o.observed_at) " + RETAINED + ")" }
type SqlParams = List[Union[Int, Float, Str, Bytes, Bool]?]
const ISSUE_LIST_SQL = r"""SELECT i.fingerprint, i.name, i.operation, i.frame, i.state, COALESCE(i.occurrence_total, COUNT(o.id)) AS occurrences, COUNT(o.id) AS retained, i.counts_exact AS exact,
       COALESCE(i.first_seen_at, MIN(o.observed_at)) AS first_at, COALESCE(i.last_seen_at, MAX(o.observed_at)) AS last_at,
       COUNT(DISTINCT o.version) AS versions,
       (SELECT l.version FROM observe_occurrences l WHERE l.fingerprint = i.fingerprint AND l.propagated = 0 AND l.observed_at > ? ORDER BY l.observed_at DESC, l.id DESC LIMIT 1) AS last_version,
       (SELECT f.version FROM observe_occurrences f WHERE f.fingerprint = i.fingerprint AND f.propagated = 0 AND f.observed_at > ? ORDER BY f.observed_at, f.id LIMIT 1) AS first_version
     FROM observe_issues i LEFT JOIN observe_occurrences o ON o.fingerprint = i.fingerprint AND o.propagated = 0 AND o.observed_at > ?
     WHERE (? IS NULL OR i.state = ?) AND (? IS NULL OR i.fingerprint = ?)
     GROUP BY i.fingerprint
     HAVING i.occurrence_total IS NOT 0 AND COALESCE(i.last_seen_at, MAX(o.observed_at), 0) > ? AND (? IS NULL OR first_version = ?) AND (? IS NULL OR last_at < ? OR (last_at = ? AND i.fingerprint < ?))
     ORDER BY last_at DESC, i.fingerprint DESC LIMIT ?"""

type CountRow = {n: Int}
type CountNull = {n: Int?}
type AtRow = {at: Int?}
type SqlRow = {sql: Str?}
type IssueRow = {fingerprint: Str, name: Str, operation: Str?, frame: Str?, state: Str, occurrences: Int, retained: Int, exact: Int?, first_at: Int?, last_at: Int?, last_version: Str?, versions: Int, first_version: Str?}
type OccurrenceRow = {id: Int, invocation_key: Str, trace_id: Str?, observed_at: Int, version: Str?, source: Str, operation: Str?, name: Str, message: Str?, frames: Str}
type EventRow = {event_id: Str, service: Str, received_at: Int, payload: Str}
type FrameRow = {service: Str, received_at: Int, payload: Str}
type FrameDigestRow = {producer_id: Str, sequence: Int, from_ms: Int, to_ms: Int, digest: Str}
type StoredEventRow = {event_id: Str, payload: Str}
type StoredFrameRow = {producer_id: Str, sequence: Int, payload: Str}
type ProducerRow = {name: Str, version: Str, last_seen_at: Int}
type IngestionAdmission = {count: Int?, removed_through: Int?}
type RemovedRow = {removed_through: Int?}
type IssueStateRow = {state: Str, state_at: Int}
type OneRow = {one: Int}
type RawFrame = {frame: observe_model.IntervalFrame, payload: Str}
type IssueGroup = {fingerprint: Str, name: Str, operation: Str, frame: Str?}
type IssueTallyEntry = {group: IssueGroup, created: Bool, openedAt: Int, count: Int, firstAt: Int, lastAt: Int, state: Str, stateAt: Int}
type IssueCountResult = {issues: Map[IssueTallyEntry], keep: Bool}
type Cursor = {at: Int, key: Str}
type VersionParts = {numbers: List[Int], prerelease: Str}
type FramesRow = {frames: Str}

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max_int(left: Int, right: Int) -> Int { if left > right { left } else { right } }

proc count_value(db: SqliteDb, query: Str, params: SqlParams) -> Result[Int, Error] {
  let rows = sqlite.rows(db, query, params)?.require(List[CountRow])?
  if rows.is_empty() { return Ok(0) }
  Ok(rows[0].n)
}

## Converts epoch milliseconds into half-open retention bounds.
export pure event_window(now_ms: Int, from_ms: Int?, to_ms: Int?) -> Result[Window, Error] {
  let floor = now_ms - observe_model.RETENTION_MS
  let from = if let supplied = from_ms { max_int(supplied, floor) } else { floor }
  let to = if let supplied = to_ms { min_int(supplied, now_ms) } else { now_ms }
  if from < -observe_model.MAX_SAFE_INTEGER or from > observe_model.MAX_SAFE_INTEGER or to < -observe_model.MAX_SAFE_INTEGER or to > observe_model.MAX_SAFE_INTEGER or from >= to {
    return Err(observe_model.StoreError.Invalid("invalid time window"))
  }
  Ok(Window(fromMs: from, toMs: to))
}

pure parse_int_prefix(text: Str) -> Int {
  let digits = "0123456789"
  var digits_text = ""
  for index in range(text.count_chars()) {
    let char = text[index..index + 1]
    break when !(char in digits)
    digits_text += char
  }
  if digits_text == "" { return 0 }
  digits_text.parse_int_decimal() ?? 0
}

pure version_parts(version: Str) -> VersionParts {
  let plus = version.split("+")
  let without_meta = plus[0]
  let sections = without_meta.split("-")
  let core = sections[0]
  var numbers: List[Int] = []
  for part in core.split(".") { numbers += [parse_int_prefix(part)] }
  var prerelease: List[Str] = []
  if sections.len() > 1 { prerelease = sections[1..] }
  VersionParts(numbers:, prerelease: prerelease.join("-"))
}

pure compare_versions(left: Str, right: Str) -> Int {
  let a = version_parts(left)
  let b = version_parts(right)
  let count = max_int(a.numbers.len(), b.numbers.len())
  for index in range(count) {
    let av = if index < a.numbers.len() { a.numbers[index] } else { 0 }
    let bv = if index < b.numbers.len() { b.numbers[index] } else { 0 }
    if av != bv { return av - bv }
  }
  if a.prerelease == b.prerelease { return 0 }
  if a.prerelease == "" { return 1 }
  if b.prerelease == "" { return -1 }
  if a.prerelease < b.prerelease { return -1 }
  1
}

pure producer_sort(rows: List[observe_model.ProducerPackageRecord]) -> List[observe_model.ProducerPackageRecord] {
  var remaining = rows
  var ordered: List[observe_model.ProducerPackageRecord] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      let left = remaining[index]
      let right = remaining[best]
      var better = false
      if left.lastSeenAtMs > right.lastSeenAtMs { better = true } else if left.lastSeenAtMs == right.lastSeenAtMs {
        let version_cmp = compare_versions(left.version, right.version)
        if version_cmp > 0 { better = true } else if version_cmp == 0 and observe_model.compare_text(left.name, right.name) < 0 { better = true }
      }
      if better { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  ordered
}

## Reads producer packages seen within retention, newest first.
export proc read_external_producers(db: SqliteDb, service: Str, now_ms: Int) -> Result[ExternalProducers, Error] {
  let rows = sqlite.rows(db, "SELECT name, version, last_seen_at FROM observe_external_producers WHERE service = ? AND last_seen_at > ?", [service, now_ms - observe_model.RETENTION_MS])?.require(List[ProducerRow])?
  var producers: List[observe_model.ProducerPackageRecord] = []
  for row in rows { producers += [observe_model.ProducerPackageRecord(name: row.name, version: row.version, lastSeenAtMs: row.last_seen_at)] }
  Ok(ExternalProducers(producers: producer_sort(producers)))
}

proc record_producer(db: SqliteDb, service: Str, producer: observe_model.ProducerPackage, now_ms: Int) -> Result[Unit, Error] {
  let _ = db.execute(
    "INSERT INTO observe_external_producers (service, name, version, last_seen_at) VALUES (?, ?, ?, ?) ON CONFLICT (service, name, version) DO UPDATE SET last_seen_at = excluded.last_seen_at WHERE excluded.last_seen_at - last_seen_at >= ?",
    [service, producer.name, producer.version, now_ms, 300000]
  )?
  let _ = db.execute(
    "DELETE FROM observe_external_producers WHERE service = ? AND (name, version) NOT IN (SELECT name, version FROM observe_external_producers WHERE service = ? ORDER BY last_seen_at DESC, version DESC, name LIMIT ?)",
    [service, service, 16]
  )?
  Ok(())
}

proc event_identity(event: observe_model.ExternalEvent) -> Result[Str, Error] {
  Ok(observe_codec.encode_event(observe_model.ExternalEvent(delivery: null, schemaVersion: event.schemaVersion, eventId: event.eventId, atMs: event.atMs, operation: event.operation, outcome: event.outcome, durationMs: event.durationMs, work: event.work, release: event.release, service: event.service, instance: event.instance, host: event.host, trace: event.trace, error: event.error, diagnostics: event.diagnostics)))
}

proc count_occurrence(db: SqliteDb, issues: Map[IssueTallyEntry], group: IssueGroup, observed_at: Int) -> Result[IssueCountResult, Error] {
  var next = issues
  if !(group.fingerprint in next) {
    let issue = sqlite.rows(db, "SELECT state, state_at FROM observe_issues WHERE fingerprint = ?", [group.fingerprint])?.require(List[IssueStateRow])?
    if issue.is_empty() {
      let stored = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_issues")?.require(List[CountRow])?[0].n
      var pending = 0
      for key in next.keys() {
        if next[key].created { pending += 1 }
      }
      if stored + pending >= observe_model.MAX_ISSUES { return Ok(IssueCountResult(issues: next, keep: false)) }
    }
    let existing = if issue.is_empty() { null } else { issue[0] }
    var state = "open"
    var state_at = observed_at
    var created = true
    if let found = existing {
      created = false
      state = found.state
      state_at = found.state_at
    }
    next[group.fingerprint] = IssueTallyEntry(group:, created:, openedAt: observed_at, count: 0, firstAt: observed_at, lastAt: observed_at, state:, stateAt: state_at)
  }
  var current = next[group.fingerprint]
  current.count += 1
  current.firstAt = min_int(current.firstAt, observed_at)
  current.lastAt = max_int(current.lastAt, observed_at)
  if !current.created and current.state == "resolved" and observed_at > current.stateAt {
    let _ = db.execute("UPDATE observe_issues SET state = 'open', state_at = ? WHERE fingerprint = ?", [observed_at, group.fingerprint])?
    current.state = "open"
    current.stateAt = observed_at
  }
  next[group.fingerprint] = current
  Ok(IssueCountResult(issues: next, keep: true))
}

proc flush_issues(db: SqliteDb, issues: Map[IssueTallyEntry]) -> Result[Unit, Error] {
  for key in issues.keys() {
    let entry = issues[key]
    if entry.created {
      let _ = db.execute(
        "INSERT INTO observe_issues (fingerprint, name, operation, frame, state, state_at, occurrence_total, first_seen_at, last_seen_at, counts_exact) SELECT ?, ?, ?, ?, 'open', ?, COUNT(*), MIN(observed_at), MAX(observed_at), COUNT(*) = ? FROM observe_occurrences WHERE fingerprint = ? AND propagated = 0",
        [entry.group.fingerprint, entry.group.name, entry.group.operation, entry.group.frame, entry.openedAt, entry.count, entry.group.fingerprint]
      )?
    } else if entry.count != 0 {
      let sql_text = "UPDATE observe_issues SET occurrence_total = CASE WHEN occurrence_total IS NULL THEN " + retained_total() + " ELSE MAX(occurrence_total + ?, 0) END, first_seen_at = MIN(COALESCE(first_seen_at, " + retained_first() + ", ?), ?), last_seen_at = MAX(COALESCE(last_seen_at, " + retained_last() + ", ?), ?) WHERE fingerprint = ?"
      let _ = db.execute(sql_text, [entry.count, entry.firstAt, entry.firstAt, entry.lastAt, entry.lastAt, entry.group.fingerprint])?
    }
  }
  Ok(())
}

proc insert_application_occurrence(db: SqliteDb, issues: Map[IssueTallyEntry], event: observe_model.ExternalEvent, failure: observe_failures.ApplicationFailure, observed_at: Int) -> Result[Map[IssueTallyEntry], Error] {
  var frames: List[observe_model.StackFrame] = []
  var name = failure.code
  var message: Str? = null
  if let prepared = failure.prepared {
    frames = prepared.frames
    name = prepared.name
    message = prepared.message
  }
  let trace_id = if let trace = event.trace { trace.traceId } else { null }
  let has_stack = if frames.is_empty() { 0 } else { 1 }
  let _ = db.execute(
    "INSERT INTO observe_occurrences (invocation_key, ordinal, fingerprint, observed_at, trace_id, version, has_stack, propagated, source, operation, name, message, frames) VALUES (?, 0, ?, ?, ?, ?, ?, 0, 'application', ?, ?, ?, ?)",
    [failure.invocationKey, failure.fingerprint, observed_at, trace_id, event.release, has_stack, event.operation, name, message, observe_grouping.format_frames(frames)]
  )?
  let group = IssueGroup(fingerprint: failure.fingerprint, name:, operation: event.operation, frame: observe_grouping.representative_frame(frames))
  let counted = count_occurrence(db, issues, group, observed_at)?
  Ok(counted.issues)
}

## Stores one decoded batch of events and interval frames in one transaction.
export proc ingest_external(db: SqliteDb, service: Str, received: List[observe_failures.ReceivedEvent], now_ms: Int, frames: List[observe_model.IntervalFrame], producer: observe_model.ProducerPackage?) -> Result[IngestOutcome, Error] {
  let window_start = now_ms - (now_ms % observe_model.RATE_LIMIT_WINDOW_MS)
  let _ = db.execute("BEGIN IMMEDIATE")?
  defer {
    match db.in_transaction() {
      Ok(active) => if active { let _ = db.rollback() }
      Err(_) => {}
    }
  }
  let admission = sqlite.rows(db, f"SELECT (SELECT count FROM observe_ingest_windows WHERE service = ? AND window_start = ?) AS count, ({observe_retention.REMOVED_THROUGH}) AS removed_through", [service, window_start, service])?.require(List[IngestionAdmission])?[0]
  if (admission.count ?? 0) >= observe_model.MAX_BATCHES_PER_WINDOW {
    let _ = db.execute("COMMIT")?
    return Ok(IngestOutcome(ok: false, accepted: 0, duplicate: 0, code: "rate_limited"))
  }
  let _ = db.execute("INSERT INTO observe_ingest_windows (service, window_start, count) VALUES (?, ?, 1) ON CONFLICT (service, window_start) DO UPDATE SET count = count + 1", [service, window_start])?
  var event_ids: List[Str] = []
  for item in received { event_ids += [item.event.eventId] }
  let stored = sqlite.rows(db, "SELECT event_id, payload FROM observe_external_events WHERE service = ? AND event_id IN (SELECT value FROM json_each(?))", [service, json.encode(event_ids) ?? "[]"])?.require(List[StoredEventRow])?
  var prior: Map[Str] = {}
  for row in stored { prior[row.event_id] = row.payload }
  for item in received {
    if item.event.eventId in prior {
      let previous = observe_codec.parse_stored_event(prior[item.event.eventId])?
      if event_identity(previous)? != event_identity(item.event)? {
        let _ = db.execute("COMMIT")?
        return Ok(IngestOutcome(ok: false, accepted: 0, duplicate: 0, code: "event_conflict"))
      }
    }
  }
  var prior_frames: Map[Str] = {}
  if !frames.is_empty() {
    var pairs: List[List[Any]] = []
    for frame in frames { pairs += [[frame.producer.id, frame.sequence]] }
    let stored_frames = sqlite.rows(db, "SELECT producer_id, sequence, payload FROM observe_interval_frames WHERE service = ? AND (producer_id, sequence) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?))", [service, json.encode(pairs) ?? "[]"])?.require(List[StoredFrameRow])?
    let nul = bytes.from_ints([0]).utf8() ?? ""
    for row in stored_frames { prior_frames[f"{row.producer_id}{nul}{row.sequence}"] = row.payload }
  }
  let nul = bytes.from_ints([0]).utf8() ?? ""
  var incoming_frames: List[RawFrame] = []
  var seen_frames: Map[Str] = {}
  var duplicate_frames = 0
  for frame in frames {
    let key = f"{frame.producer.id}{nul}{frame.sequence}"
    let payload = observe_codec.encode_interval_frame(frame)
    var previous: Str? = null
    if key in prior_frames { previous = prior_frames[key] } else if key in seen_frames { previous = seen_frames[key] }
    if let existing = previous {
      if existing != payload {
        let _ = db.execute("COMMIT")?
        return Ok(IngestOutcome(ok: false, accepted: 0, duplicate: 0, code: "event_conflict"))
      }
      duplicate_frames += 1
      continue
    }
    seen_frames[key] = payload
    incoming_frames += [RawFrame(frame:, payload:)]
  }
  var incoming: List[observe_failures.ReceivedEvent] = []
  for item in received {
    if !(item.event.eventId in prior) { incoming += [item] }
  }
  let removed_through = admission.removed_through ?? 0
  for item in incoming {
    if item.event.atMs <= removed_through {
      let _ = db.execute("COMMIT")?
      return Ok(IngestOutcome(ok: false, accepted: 0, duplicate: 0, code: "expired_event"))
    }
  }
  var accepted = 0
  let duplicate = received.len() - incoming.len() + duplicate_frames
  var issues: Map[IssueTallyEntry] = {}
  var offset = 0
  while offset < incoming.len() {
    let batch = incoming[offset..min_int(offset + 16, incoming.len())]
    var placeholders: List[Str] = []
    var params: SqlParams = []
    for item in batch {
      placeholders += ["(?, ?, ?, ?, ?, ?)"]
      params += [item.event.eventId, service, now_ms, item.event.atMs, observe_model.PROVENANCE, observe_codec.encode_event(item.event)]
    }
    let joiner = ", "
    let _ = db.execute(f"INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES {placeholders.join(joiner)}", params)?
    for item in batch {
      if let failure = item.failure {
        issues = insert_application_occurrence(db, issues, item.event, failure, min_int(item.event.atMs, now_ms))?
      }
      accepted += 1
    }
    offset += 16
  }
  flush_issues(db, issues)?
  offset = 0
  while offset < incoming_frames.len() {
    let batch = incoming_frames[offset..min_int(offset + 12, incoming_frames.len())]
    var placeholders: List[Str] = []
    var params: SqlParams = []
    for item in batch {
      placeholders += ["(?, ?, ?, ?, ?, ?, ?, ?)"]
      params += [service, item.frame.producer.id, item.frame.sequence, item.frame.fromMs, item.frame.toMs, now_ms, item.payload, item.payload.byte_len()]
    }
    let joiner = ", "
    let _ = db.execute(f"INSERT INTO observe_interval_frames (service, producer_id, sequence, from_ms, to_ms, received_at, payload, payload_bytes) VALUES {placeholders.join(joiner)}", params)?
    accepted += batch.len()
    offset += 12
  }
  if let package = producer { record_producer(db, service, package, now_ms)? } else {}
  let _ = db.execute("COMMIT")?
  Ok(IngestOutcome(ok: true, accepted:, duplicate:, code: null))
}

## Reads external events and optional overlapping interval frames.
export proc read_external_events(db: SqliteDb, service: Str, now_ms: Int, from_ms: Int?, to_ms: Int?, limit: Int?, include_frames: Bool) -> Result[ExternalRead, Error] {
  let window = event_window(now_ms, from_ms, to_ms)?
  let requested = limit ?? 1000
  let bounded = if requested < 1 { 1 } else if requested > 5000 { 5000 } else { requested }
  let rows = sqlite.rows(db, "SELECT event_id, service, received_at, payload FROM observe_external_events WHERE service = ? AND event_at >= ? AND event_at <= ? ORDER BY event_at, event_id LIMIT ?", [service, window.fromMs, window.toMs, bounded])?.require(List[EventRow])?
  var events: List[ExternalEventRecord] = []
  for row in rows {
    events += [ExternalEventRecord(eventId: row.event_id, service: row.service, receivedAtMs: row.received_at, provenance: observe_model.PROVENANCE, event: observe_codec.parse_stored_event(row.payload)?, payload: row.payload)]
  }
  var frames: List[IntervalFrameRecord] = []
  if include_frames { frames = read_interval_frames(db, service, window.fromMs, window.toMs, false)? }
  let removed_rows = sqlite.rows(db, observe_retention.REMOVED_THROUGH, [service])?.require(List[RemovedRow])?
  let removed = if removed_rows.is_empty() or (removed_rows[0].removed_through ?? 0) == 0 { null } else { removed_rows[0].removed_through }
  Ok(ExternalRead(events:, removedThroughMs: removed, frames: if frames.is_empty() { null } else { frames }))
}

## Reads canonical interval frames overlapping a window, optionally with a pre-window baseline.
export proc read_interval_frames(db: SqliteDb, service: Str, from_ms: Int, to_ms: Int, boundaries: Bool) -> Result[List[IntervalFrameRecord], Error] {
  let query = if boundaries {
    "SELECT service, received_at, payload FROM observe_interval_frames WHERE service = ? AND ((to_ms > ? AND from_ms < ?) OR (producer_id, sequence) IN (SELECT producer_id, MAX(sequence) FROM observe_interval_frames WHERE service = ? AND to_ms <= ? GROUP BY producer_id)) ORDER BY from_ms, producer_id, sequence"
  } else {
    "SELECT service, received_at, payload FROM observe_interval_frames WHERE service = ? AND to_ms > ? AND from_ms < ? ORDER BY from_ms, producer_id, sequence"
  }
  let rows = if boundaries {
    sqlite.rows(db, query, [service, from_ms, to_ms, service, from_ms])?.require(List[FrameRow])?
  } else {
    sqlite.rows(db, query, [service, from_ms, to_ms])?.require(List[FrameRow])?
  }
  var records: List[IntervalFrameRecord] = []
  for row in rows {
    records += [IntervalFrameRecord(service: row.service, receivedAtMs: row.received_at, provenance: observe_model.PROVENANCE, frame: observe_codec.parse_stored_frame(row.payload)?, payload: row.payload)]
  }
  Ok(records)
}

pure digest_series(operations: List[Any]) -> List[observe_model.FrameDigestSeries] {
  var series: List[observe_model.FrameDigestSeries] = []
  for entry in operations {
    guard let fields = observe_model.list_of(entry) else { continue }
    if fields.len() < 5 { continue }
    let operation = observe_model.text_of(fields[0]) ?? ""
    let success = (observe_model.safe_int(fields[1]) ?? 0) == 1
    let count = observe_model.safe_int(fields[2]) ?? 0
    let sum = observe_model.safe_int(fields[3]) ?? 0
    let maximum = observe_model.safe_int(fields[4]) ?? 0
    series += [observe_model.FrameDigestSeries(operation:, outcome: if success { "ok" } else { "failed" }, count:, durationMsSum: sum, durationMsMax: maximum)]
  }
  series
}

## Reads frame digests overlapping a window, optionally with a pre-window baseline.
export proc read_frame_digests(db: SqliteDb, service: Str, from_ms: Int, to_ms: Int, boundaries: Bool) -> Result[List[observe_model.FrameDigestRecord], Error] {
  let query = if boundaries {
    "SELECT producer_id, sequence, from_ms, to_ms, digest FROM observe_frame_digests WHERE service = ? AND ((to_ms > ? AND from_ms < ?) OR (producer_id, sequence) IN (SELECT producer_id, MAX(sequence) FROM observe_frame_digests WHERE service = ? AND to_ms <= ? GROUP BY producer_id)) ORDER BY from_ms, producer_id, sequence"
  } else {
    "SELECT producer_id, sequence, from_ms, to_ms, digest FROM observe_frame_digests WHERE service = ? AND to_ms > ? AND from_ms < ? ORDER BY from_ms, producer_id, sequence"
  }
  let rows = if boundaries {
    sqlite.rows(db, query, [service, from_ms, to_ms, service, from_ms])?.require(List[FrameDigestRow])?
  } else {
    sqlite.rows(db, query, [service, from_ms, to_ms])?.require(List[FrameDigestRow])?
  }
  var records: List[observe_model.FrameDigestRecord] = []
  for row in rows {
    guard let parsed = observe_model.list_of(json.decode(row.digest) ?? null) else { continue }
    if parsed.len() < 8 { continue }
    let started = observe_model.safe_int(parsed[0]) ?? 0
    let final = (observe_model.safe_int(parsed[1]) ?? 0) == 1
    let recorded = observe_model.safe_int(parsed[2]) ?? 0
    let failed = observe_model.safe_int(parsed[3]) ?? 0
    let overflow_series = observe_model.safe_int(parsed[4]) ?? 0
    let overflow_count = observe_model.safe_int(parsed[5]) ?? 0
    let overflow_failed = observe_model.safe_int(parsed[6]) ?? 0
    let raw_operations = observe_model.list_of(parsed[7]) ?? []
    let series = digest_series(raw_operations)
    let digest = observe_model.FrameDigest(
      producer: observe_model.FrameProducer(id: row.producer_id, startedAtMs: started),
      sequence: row.sequence, fromMs: row.from_ms, toMs: row.to_ms, final:,
      totals: observe_model.FrameDigestTotals(recorded:, failed:), series:,
      overflow: observe_model.FrameOverflow(series: overflow_series, count: overflow_count, failed: overflow_failed)
    )
    records += [observe_model.FrameDigestRecord(frame: digest)]
  }
  Ok(records)
}

pure parse_cursor(cursor: Str?) -> Result[Cursor?, Error] {
  guard let text = cursor else { return Ok(null) }
  if !observe_model.CURSOR.matches(text) { return Err(observe_model.StoreError.Invalid("invalid cursor")) }
  let dot = text.find(".") ?? 0
  let at = text[0..dot].parse_int_decimal() ?? 0
  Ok(Cursor(at:, key: text[dot + 1..]))
}

pure page_size(limit: Int?) -> Result[Int, Error] {
  guard let value = limit else { return Ok(observe_model.MAX_PAGE_SIZE) }
  if value < 1 { return Err(observe_model.StoreError.Invalid("invalid page size")) }
  Ok(min_int(value, observe_model.MAX_PAGE_SIZE))
}

pure hex_digit(value: Int) -> Str {
  let digits = "0123456789abcdef"
  digits[value..value + 1]
}

pure hex_int(value: Int) -> Str {
  if value == 0 { return "0" }
  var v = value
  var out: List[Str] = []
  while v > 0 {
    out = [hex_digit(v % 16)] + out
    v = v / 16
  }
  out.join("")
}

pure parse_hex_int(text: Str) -> Int? {
  var value = 0
  for index in range(text.count_chars()) {
    let char = text[index..index + 1]
    let digit = "0123456789abcdef".find(char)
    guard let found = digit else { return null }
    if value > (observe_model.MAX_SAFE_INTEGER - found) / 16 { return observe_model.MAX_SAFE_INTEGER }
    value = value * 16 + found
  }
  value
}

## Pages issue summaries matching the optional filters.
export proc list_issues(db: SqliteDb, now_ms: Int, state: Str?, introduced_in: Str?, fingerprint: Str?, cursor_text: Str?, limit: Int?) -> Result[IssuePage, Error] {
  let cutoff = now_ms - observe_model.RETENTION_MS
  let size = page_size(limit)?
  let cursor = parse_cursor(cursor_text)?
  let cursor_at = if cursor == null { null } else { (cursor ?? Cursor(at: 0, key: "")).at }
  let cursor_key = if cursor == null { null } else { (cursor ?? Cursor(at: 0, key: "")).key }
  let rows = sqlite.rows(db, ISSUE_LIST_SQL, [cutoff, cutoff, cutoff, state, state, fingerprint, fingerprint, cutoff, introduced_in, introduced_in, cursor_at, cursor_at, cursor_at, cursor_key, size + 1])?.require(List[IssueRow])?
  var issues: List[IssueSummary] = []
  for row in rows {
    issues += [IssueSummary(fingerprint: row.fingerprint, name: row.name, operation: row.operation, frame: row.frame, state: row.state, occurrences: row.occurrences, retainedOccurrences: row.retained, countExact: (row.exact ?? 0) == 1, firstAtMs: row.first_at ?? 0, lastAtMs: row.last_at ?? 0, lastVersion: row.last_version, versions: row.versions, firstVersion: row.first_version)]
  }
  let items = issues[0..min_int(size, issues.len())]
  let next = if issues.len() > size and !items.is_empty() {
    let last = items[items.len() - 1]
    f"{last.lastAtMs}.{last.fingerprint}"
  } else { null }
  Ok(IssuePage(items:, next:))
}

## Reads the newest retained stack frames of an issue.
export proc latest_frames(db: SqliteDb, now_ms: Int, fingerprint: Str) -> Result[List[observe_model.StackFrame], Error] {
  let rows = sqlite.rows(db, "SELECT frames FROM observe_occurrences WHERE fingerprint = ? AND propagated = 0 AND observed_at > ? ORDER BY observed_at DESC, id DESC LIMIT 1", [fingerprint, now_ms - observe_model.RETENTION_MS])?.require(List[FramesRow])?
  if rows.is_empty() { return Ok([]) }
  observe_grouping.read_frames(rows[0].frames)
}

## Reads one issue by fingerprint.
export proc read_issue(db: SqliteDb, now_ms: Int, fingerprint: Str) -> Result[IssueSummary?, Error] {
  let page = list_issues(db, now_ms, null, null, fingerprint, null, 1)?
  if page.items.is_empty() { return Ok(null) }
  Ok(page.items[0])
}

## Pages retained occurrences of an issue.
export proc issue_occurrences(db: SqliteDb, now_ms: Int, fingerprint: Str, cursor_text: Str?, limit: Int?) -> Result[OccurrencePage, Error] {
  let size = page_size(limit)?
  let cursor = parse_cursor(cursor_text)?
  let cursor_at = if cursor == null { null } else { (cursor ?? Cursor(at: 0, key: "")).at }
  let cursor_id = if cursor == null { null } else { parse_hex_int((cursor ?? Cursor(at: 0, key: "")).key) }
  let rows = sqlite.rows(db, "SELECT id, invocation_key, trace_id, observed_at, version, source, operation, name, message, frames FROM observe_occurrences WHERE fingerprint = ? AND propagated = 0 AND observed_at > ? AND (? IS NULL OR observed_at < ? OR (observed_at = ? AND id < ?)) ORDER BY observed_at DESC, id DESC LIMIT ?", [fingerprint, now_ms - observe_model.RETENTION_MS, cursor_at, cursor_at, cursor_at, cursor_id, size + 1])?.require(List[OccurrenceRow])?
  var occurrences: List[Occurrence] = []
  for row in rows {
    occurrences += [Occurrence(id: row.id, invocationKey: row.invocation_key, traceId: row.trace_id, atMs: row.observed_at, version: row.version, source: row.source, operation: row.operation, name: row.name, message: row.message, frames: observe_grouping.read_frames(row.frames)?)]
  }
  let items = occurrences[0..min_int(size, occurrences.len())]
  let next = if occurrences.len() > size and !items.is_empty() {
    let last = items[items.len() - 1]
    f"{last.atMs}.{hex_int(last.id)}"
  } else { null }
  Ok(OccurrencePage(items:, next:))
}

## Sets an issue's state when it is live.
export proc set_issue_state(db: SqliteDb, now_ms: Int, fingerprint: Str, state: Str) -> Result[Bool, Error] {
  let _ = db.execute("BEGIN IMMEDIATE")?
  defer {
    match db.in_transaction() {
      Ok(active) => if active { let _ = db.rollback() }
      Err(_) => {}
    }
  }
  let visible = sqlite.rows(db, f"SELECT 1 AS one FROM observe_issues i WHERE i.fingerprint = ? AND {ISSUE_LIVE}", [fingerprint, now_ms - observe_model.RETENTION_MS])?.require(List[OneRow])?
  if !visible.is_empty() {
    let _ = db.execute("UPDATE observe_issues SET state = ?, state_at = ?, resolved_at = CASE WHEN ? = 'resolved' THEN ? ELSE resolved_at END WHERE fingerprint = ?", [state, now_ms, state, now_ms, fingerprint])?
  }
  let _ = db.execute("COMMIT")?
  Ok(!visible.is_empty())
}

proc evict_occurrences(db: SqliteDb) -> Result[Int, Error] {
  let total = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_occurrences")?.require(List[CountRow])?[0].n
  let excess = min_int(total - observe_model.MAX_RETAINED_OCCURRENCES, observe_model.CLEANUP_BATCH)
  if excess > 0 {
    let _ = db.execute("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences ORDER BY observed_at LIMIT ?)", [excess])?
  }
  Ok(max_int(excess, 0))
}

## Deletes expired rows and evicts cap excess in one bounded transaction.
export proc cleanup(db: SqliteDb, now_ms: Int) -> Result[CleanupResult, Error] {
  let cutoff = now_ms - observe_model.RETENTION_MS
  let _ = db.execute("BEGIN IMMEDIATE")?
  defer {
    match db.in_transaction() {
      Ok(active) => if active { let _ = db.rollback() }
      Err(_) => {}
    }
  }
  let expired_occurrences = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_occurrences WHERE observed_at <= ?", [cutoff])?.require(List[CountRow])?[0].n
  let _ = db.execute("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences WHERE observed_at <= ? ORDER BY observed_at LIMIT ?)", [cutoff, observe_model.CLEANUP_BATCH])?
  let _ = db.execute("DELETE FROM observe_issues WHERE COALESCE(last_seen_at, " + retained_last() + ", 0) <= ?", [cutoff])?
  let expired_external = sqlite.rows(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_external_events WHERE received_at <= ? OR event_at <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH + 1])?.require(List[CountRow])?[0].n
  let _ = db.execute("DELETE FROM observe_external_events WHERE (service, event_id) IN (SELECT service, event_id FROM observe_external_events WHERE received_at <= ? OR event_at <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH])?
  let expired_frames = sqlite.rows(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_interval_frames WHERE received_at <= ? OR to_ms <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH + 1])?.require(List[CountRow])?[0].n
  let _ = db.execute("DELETE FROM observe_interval_frames WHERE (service, producer_id, sequence) IN (SELECT service, producer_id, sequence FROM observe_interval_frames WHERE received_at <= ? OR to_ms <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH])?
  let expired_evidence = sqlite.rows(db, "SELECT COUNT(*) AS n FROM (SELECT 1 FROM observe_event_evidence WHERE last_received_at <= ? OR last_event_at <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH + 1])?.require(List[CountRow])?[0].n
  let _ = db.execute("DELETE FROM observe_event_evidence WHERE (service, producer_id) IN (SELECT service, producer_id FROM observe_event_evidence WHERE last_received_at <= ? OR last_event_at <= ? LIMIT ?)", [cutoff, cutoff, observe_model.CLEANUP_BATCH])?
  let evicted_external = observe_retention.evict_external_events(db, now_ms)?
  let evicted_frames = observe_retention.evict_interval_frames(db, now_ms)?
  let expired_rollups = observe_retention.expire_minute_rollups(db, cutoff)?
  let _ = db.execute("DELETE FROM observe_ingest_windows WHERE window_start < ?", [now_ms - 2 * observe_model.RATE_LIMIT_WINDOW_MS])?
  let _ = db.execute("DELETE FROM observe_external_producers WHERE last_seen_at <= ?", [cutoff])?
  let evicted_occurrences = evict_occurrences(db)?
  let deleted = min_int(expired_occurrences, observe_model.CLEANUP_BATCH) + min_int(expired_external, observe_model.CLEANUP_BATCH) + min_int(expired_frames, observe_model.CLEANUP_BATCH) + min_int(expired_evidence, observe_model.CLEANUP_BATCH)
  let more = expired_occurrences > observe_model.CLEANUP_BATCH or expired_external > observe_model.CLEANUP_BATCH or expired_frames > observe_model.CLEANUP_BATCH or expired_evidence > observe_model.CLEANUP_BATCH or evicted_external.more or evicted_frames.more or expired_rollups.more
  let _ = db.execute("COMMIT")?
  Ok(CleanupResult(deleted:, evicted: evicted_occurrences + evicted_external.removed + evicted_frames.removed, more:))
}

## Earliest next cleanup time, or null when nothing remains to expire.
export proc next_cleanup_at(db: SqliteDb, now_ms: Int, cleaned: CleanupResult) -> Result[Int?, Error] {
  if cleaned.more { return Ok(now_ms) }
  let oldest = sqlite.rows(db, "SELECT MIN(at) AS at FROM (SELECT MIN(observed_at) AS at FROM observe_occurrences UNION ALL SELECT MIN(event_at) AS at FROM observe_external_events UNION ALL SELECT MIN(received_at) AS at FROM observe_external_events UNION ALL SELECT MIN(to_ms) AS at FROM observe_interval_frames UNION ALL SELECT MIN(received_at) AS at FROM observe_interval_frames UNION ALL SELECT MIN(last_event_at) AS at FROM observe_event_evidence UNION ALL SELECT MIN(last_received_at) AS at FROM observe_event_evidence)")?.require(List[AtRow])?[0].at
  let rollup_expiry = observe_retention.oldest_minute_rollup_expiry_ms(db)?
  var expiries: List[Int] = []
  if let value = oldest { expiries += [value + observe_model.RETENTION_MS] }
  if let value = rollup_expiry { expiries += [value] }
  if expiries.is_empty() { return Ok(null) }
  var expiry = expiries[0]
  for value in expiries { expiry = min_int(expiry, value) }
  if observe_retention.near_external_cap(db)? or observe_retention.near_interval_frame_cap(db)? {
    return Ok(now_ms + observe_model.CAP_PROTECTED_MS)
  }
  Ok(max_int(expiry, now_ms + observe_model.CLEANUP_INTERVAL_MS))
}
