##! Incident judgement and producer coverage over interval frames and rollups.
use observe_incident_sql as sql
use observe_model

## Silent producer record in an incident or coverage read.
export type SilentProducer = {id: Str, startedAtMs: Int, lastReportedMs: Int, silentMs: Int}
## Missing producers under an expected count.
export type MissingProducers = {count: Int, unidentified: Int, producers: List[SilentProducer]}
## Producer coverage verdict.
export type ProducerCoverage = {state: Str, reason: Str, fromMs: Int, toMs: Int, expected: Int?, basis: Str?, reported: Int, unframed: Int, missing: MissingProducers}
## Producer counts in an incident read.
export type IncidentProducers = {state: Str, reporting: Int, stopped: Int, silentCount: Int, expected: Int?, silent: List[SilentProducer]}
## Failure and cancellation shares for a window.
export type FailureShare = {events: Int, failed: Int, cancelled: Int, share: Float, cancelledShare: Float}
## Current incident evaluation window.
export type FailureWindow = {fromMs: Int, toMs: Int, events: Int, failed: Int, cancelled: Int, share: Float, cancelledShare: Float}
## Baseline failure shares with its covered hours.
export type FailureBaseline = {fromMs: Int, toMs: Int, events: Int, failed: Int, cancelled: Int, share: Float, cancelledShare: Float, hours: Int}
## Totals since an incident onset.
export type FailureOnset = {onsetMs: Int, durationMs: Int, badMinutes: Int, events: Int, failed: Int, cancelled: Int, share: Float, cancelledShare: Float}
## One operation's incident judgement.
export type OperationIncident = {operation: Str, state: Str, reason: Str, source: Str, current: FailureWindow, baseline: FailureBaseline?, threshold: Float?, sinceOnset: FailureOnset?, cancellationRise: Bool, cancellationBaseline: FailureBaseline?, cancellationThreshold: Float?}
## Incident rule thresholds repeated in each read.
export type IncidentRule = {lookbackMinutes: Int, maxHistoryFrames: Int, currentMinutes: Int, maxCurrentMinutes: Int, minEvents: Int, minFailed: Int, minBadMinutes: Int, minBaselineEvents: Int, minRise: Float, unprovenShare: Float, recoveryMinutes: Int, silentAfterMs: Int}
## Complete incident response.
export type IncidentRead = {state: Str, reason: Str, atMs: Int, fromMs: Int, toMs: Int, rule: IncidentRule, operations: List[OperationIncident], moreOperations: Bool, producers: IncidentProducers, coverage: ProducerCoverage?, gaps: List[Str], notDetected: Str}

## Producer lifetime used by incident coverage.
export type ProducerLifetime = {id: Str, startedAtMs: Int, lastReportedMs: Int, final: Bool}

type MinuteCount = {atMs: Int, events: Int, failed: Int, cancelled: Int}
type OperationMinutes = {operation: Str, frames: List[MinuteCount], rollups: List[MinuteCount], source: Str, minutes: List[MinuteCount]}
type Candidate = {operation: Str, failures: Int, cancelled: Int}
type OrderedIncident = {key: Int, item: OperationIncident}
type OperationCandidateRow = {operation: Str?, failures: Int?, cancelled: Int?}
type FrameHistoryRow = {fromMs: Int, digest: Str}
type RollupMinuteRow = {operation: Str, atMs: Int, events: Int, failed: Int?, cancelled: Int?}
type LifetimeRow = {id: Str, startedAtMs: Int?, final: Int?, lastReportedMs: Int}
type FromMsRow = {fromMs: Int}
type ActiveRow = {active: Int}
type AtMsRow = {atMs: Int?}
type SenderRow = {id: Str, sampled: Int}
type OverflowRow = {events: Int}
type CancellationEvidence = {cancellationRise: Bool, cancellationBaseline: FailureBaseline?, cancellationThreshold: Float?}

const INCIDENT_BLIND_SPOT = "A failure before the producer, such as at the edge, is never reported to Stats and cannot appear here; use an external probe."

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max_int(left: Int, right: Int) -> Int { if left > right { left } else { right } }
pure min_float(left: Float, right: Float) -> Float { if left < right { left } else { right } }
pure max_float(left: Float, right: Float) -> Float { if left > right { left } else { right } }

pure share_of(events: Int, cancelled: Int, failed: Int) -> Float {
  let completed = events - cancelled
  if completed <= 0 { return 0.0 }
  failed.float() / completed.float()
}

pure cancelled_share_of(events: Int, cancelled: Int) -> Float {
  if events == 0 { return 0.0 }
  cancelled.float() / events.float()
}

pure percent(value: Float) -> Str {
  f"{(value * 100.0).format(precision: 1)}%"
}

pure total_minutes(minutes: List[MinuteCount]) -> FailureShare {
  var events = 0
  var failed = 0
  var cancelled = 0
  for minute in minutes {
    events += minute.events
    failed += minute.failed
    cancelled += minute.cancelled
  }
  FailureShare(events:, failed:, cancelled:, share: share_of(events, cancelled, failed), cancelledShare: cancelled_share_of(events, cancelled))
}

pure sort_floats(values: List[Float]) -> List[Float] {
  var remaining = values
  var ordered: List[Float] = []
  while !remaining.is_empty() {
    var least = 0
    for index in range(1, remaining.len()) {
      if remaining[index] < remaining[least] { least = index }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  ordered
}

pure median(values: List[Float]) -> Float? {
  let ordered = sort_floats(values)
  if ordered.is_empty() { return null }
  ordered[(ordered.len() - 1) / 2]
}

## Threshold a current share must reach above a baseline share.
export pure failure_threshold(baseline: Float) -> Float {
  min_float(baseline + max_float(observe_model.MIN_RISE, 2.0 * baseline), (1.0 + baseline) / 2.0)
}

pure current_window(minutes: List[MinuteCount], to_ms: Int) -> FailureWindow {
  var width = observe_model.CURRENT_MINUTES
  while true {
    let from_ms = to_ms - width * 60000
    var selected: List[MinuteCount] = []
    for minute in minutes {
      if minute.atMs >= from_ms { selected += [minute] }
    }
    let counted = total_minutes(selected)
    if counted.events >= observe_model.MIN_EVENTS or width == observe_model.MAX_CURRENT_MINUTES {
      return FailureWindow(fromMs: from_ms, toMs: to_ms, events: counted.events, failed: counted.failed, cancelled: counted.cancelled, share: counted.share, cancelledShare: counted.cancelledShare)
    }
    width += 1
  }
  FailureWindow(fromMs: to_ms, toMs: to_ms, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0)
}

pure start_of_failing_stretch(minutes: List[MinuteCount], current_share: Float) -> Int? {
  var sum = 0.0
  var best = 0.0
  var onset: Int? = null
  var since_best = 0
  var index = minutes.len() - 1
  while index >= 0 {
    let minute = minutes[index]
    sum += minute.failed.float() - (minute.events - minute.cancelled).float() * current_share / 2.0
    if sum > best {
      best = sum
      onset = index
      since_best = 0
    } else {
      since_best += 1
      if since_best >= observe_model.RECOVERY_MINUTES { break }
    }
    index -= 1
  }
  onset
}

pure baseline_of(before: List[MinuteCount], onset_ms: Int) -> FailureBaseline? {
  let counted = total_minutes(before)
  if counted.events < observe_model.MIN_BASELINE_EVENTS { return null }
  var hours: Map[List[MinuteCount]] = {}
  for minute in before {
    let hour = observe_model.floor_div(onset_ms - minute.atMs - 1, 3600000)
    let key = f"{hour}"
    let group = if key in hours { hours[key] } else { [] }
    hours[key] = group + [minute]
  }
  var shares: List[Float] = []
  var cancelled_shares: List[Float] = []
  for key in hours.keys() {
    let hour_total = total_minutes(hours[key])
    if hour_total.events >= observe_model.MIN_EVENTS {
      shares += [hour_total.share]
      cancelled_shares += [hour_total.cancelledShare]
    }
  }
  let share = median(shares) ?? counted.share
  let cancelled_share = median(cancelled_shares) ?? counted.cancelledShare
  FailureBaseline(fromMs: before[0].atMs, toMs: onset_ms, events: counted.events, failed: counted.failed, cancelled: counted.cancelled, share:, cancelledShare: cancelled_share, hours: shares.len())
}

pure cancellation_evidence(counted: List[MinuteCount], current: FailureWindow) -> CancellationEvidence {
  var before: List[MinuteCount] = []
  for minute in counted {
    if minute.atMs < current.fromMs { before += [minute] }
  }
  let baseline = baseline_of(before, current.fromMs)
  if baseline == null {
    return CancellationEvidence(cancellationRise: false, cancellationBaseline: null, cancellationThreshold: null)
  }
  let found = baseline ?? FailureBaseline(fromMs: current.fromMs, toMs: current.fromMs, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)
  let threshold = failure_threshold(found.cancelledShare)
  let rising = current.cancelled >= observe_model.MIN_FAILED and current.cancelledShare > found.cancelledShare and current.cancelledShare >= threshold
  CancellationEvidence(cancellationRise: rising, cancellationBaseline: found, cancellationThreshold: threshold)
}

pure operation_result(operation: Str, state: Str, reason: Str, source: Str, current: FailureWindow, baseline: FailureBaseline?, threshold: Float?, since: FailureOnset?, cancellation: CancellationEvidence) -> OperationIncident {
  OperationIncident(operation:, state:, reason:, source:, current:, baseline:, threshold:, sinceOnset: since, cancellationRise: cancellation.cancellationRise, cancellationBaseline: cancellation.cancellationBaseline, cancellationThreshold: cancellation.cancellationThreshold)
}

pure clear_result(operation: Str, reason: Str, source: Str, current: FailureWindow, baseline: FailureBaseline?, threshold: Float?, since: FailureOnset?, cancellation: CancellationEvidence) -> OperationIncident {
  if cancellation.cancellationRise and cancellation.cancellationBaseline != null {
    let base = cancellation.cancellationBaseline ?? FailureBaseline(fromMs: current.fromMs, toMs: current.fromMs, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)
    return operation_result(operation, "cancelling", f"{percent(current.cancelledShare)} cancelled now against a baseline of {percent(base.cancelledShare)}", source, current, baseline, threshold, since, cancellation)
  }
  operation_result(operation, "clear", reason, source, current, baseline, threshold, since, cancellation)
}

## Judges one operation from its whole-minute counts, oldest first, up to to_ms.
export pure judge_operation(operation: Str, source: Str, minutes: List[MinuteCount], to_ms: Int) -> OperationIncident {
  var counted: List[MinuteCount] = []
  for minute in minutes {
    if minute.events > 0 and minute.atMs < to_ms { counted += [minute] }
  }
  let current = current_window(counted, to_ms)
  let cancellation = cancellation_evidence(counted, current)
  if current.events < observe_model.MIN_EVENTS {
    return operation_result(operation, "insufficient", f"{current.events} events in the last {observe_model.MAX_CURRENT_MINUTES} minutes; {observe_model.MIN_EVENTS} are needed", source, current, null, null, null, cancellation)
  }
  if current.share < observe_model.MIN_RISE {
    return clear_result(operation, f"{percent(current.share)} fail now, below the least rise of {percent(observe_model.MIN_RISE)}", source, current, null, null, null, cancellation)
  }
  var index = start_of_failing_stretch(counted, current.share)
  if index == null {
    return clear_result(operation, "failures stopped within the current window", source, current, null, null, null, cancellation)
  }
  var at = index ?? 0
  var early_list: List[MinuteCount] = []
  for position in range(at) { early_list += [counted[position]] }
  let early = baseline_of(early_list, counted[at].atMs)
  let early_threshold = if early == null { null } else { failure_threshold((early ?? FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).share) }
  while early_threshold != null and at > 0 and counted[at - 1].atMs == counted[at].atMs - 60000 and share_of(counted[at - 1].events, counted[at - 1].cancelled, counted[at - 1].failed) >= (early_threshold ?? 0.0) {
    at -= 1
  }
  let onset_ms = counted[at].atMs
  var since_minutes: List[MinuteCount] = []
  for position in range(at, counted.len()) { since_minutes += [counted[position]] }
  var before_list: List[MinuteCount] = []
  for position in range(at) { before_list += [counted[position]] }
  let baseline = baseline_of(before_list, onset_ms)
  let threshold = if baseline == null { null } else { failure_threshold((baseline ?? FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)).share) }
  let least = threshold ?? observe_model.UNPROVEN_SHARE
  var bad_minutes = 0
  for minute in since_minutes {
    if share_of(minute.events, minute.cancelled, minute.failed) >= least { bad_minutes += 1 }
  }
  let since_total = total_minutes(since_minutes)
  let since = FailureOnset(onsetMs: onset_ms, durationMs: to_ms - onset_ms, badMinutes: bad_minutes, events: since_total.events, failed: since_total.failed, cancelled: since_total.cancelled, share: since_total.share, cancelledShare: since_total.cancelledShare)
  if current.share < least or since.share < least {
    let reason = if baseline == null { f"{percent(current.share)} fail, with no healthier period before it to compare" } else { f"{percent(current.share)} fail now, below the threshold of {percent(least)}" }
    return clear_result(operation, reason, source, current, baseline, threshold, null, cancellation)
  }
  if since.badMinutes < observe_model.MIN_BAD_MINUTES or since.failed < observe_model.MIN_FAILED or since.events < observe_model.MIN_EVENTS {
    return clear_result(operation, f"not sustained: {since.badMinutes} bad minutes and {since.failed} failures of {since.events} events", source, current, baseline, threshold, null, cancellation)
  }
  if baseline == null {
    return operation_result(operation, "unproven", f"{percent(current.share)} fail, but fewer than {observe_model.MIN_BASELINE_EVENTS} events came before it, so there is no baseline", source, current, baseline, threshold, since, cancellation)
  }
  let base = baseline ?? FailureBaseline(fromMs: 0, toMs: 0, events: 0, failed: 0, cancelled: 0, share: 0.0, cancelledShare: 0.0, hours: 0)
  operation_result(operation, "failing", f"{percent(current.share)} fail now against a baseline of {percent(base.share)}", source, current, baseline, threshold, since, cancellation)
}

## Lifetimes overdue at now_ms without a final frame that no later start accounts for.
export pure silent_lifetimes(lifetimes: List[ProducerLifetime], now_ms: Int) -> List[SilentProducer] {
  var overdue: List[ProducerLifetime] = []
  for lifetime in lifetimes {
    if !lifetime.final and now_ms - lifetime.lastReportedMs > observe_model.SILENT_AFTER_MS { overdue += [lifetime] }
  }
  var remaining = overdue
  var ordered: List[ProducerLifetime] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      if remaining[index].lastReportedMs > remaining[best].lastReportedMs { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  var silent: List[SilentProducer] = []
  var replaced = 0
  for lifetime in ordered {
    var starts = 0
    var finals = 0
    for candidate in lifetimes {
      if candidate.startedAtMs > lifetime.lastReportedMs { starts += 1 }
      if candidate.final and candidate.lastReportedMs > lifetime.lastReportedMs { finals += 1 }
    }
    if starts - finals - replaced > 0 {
      replaced += 1
    } else {
      silent += [SilentProducer(id: lifetime.id, startedAtMs: lifetime.startedAtMs, lastReportedMs: lifetime.lastReportedMs, silentMs: now_ms - lifetime.lastReportedMs)]
    }
  }
  var reversed: List[SilentProducer] = []
  for index in range(silent.len()) { reversed += [silent[silent.len() - 1 - index]] }
  reversed
}

## Judges producer reporting, silence and stops.
export pure judge_producers(lifetimes: List[ProducerLifetime], now_ms: Int, expected_producers: Int?) -> IncidentProducers {
  var stopped = 0
  var reporting = 0
  for lifetime in lifetimes {
    if lifetime.final { stopped += 1 } else if now_ms - lifetime.lastReportedMs <= observe_model.SILENT_AFTER_MS { reporting += 1 }
  }
  let silent = silent_lifetimes(lifetimes, now_ms)
  let enough = expected_producers != null and reporting >= (expected_producers ?? 0)
  let state = if !silent.is_empty() and !enough { "silent" } else if reporting > 0 { "reporting" } else if stopped > 0 { "stopped" } else { "unknown" }
  IncidentProducers(state:, reporting:, stopped:, silentCount: silent.len(), expected: expected_producers, silent: silent[0..min_int(observe_model.MAX_SILENT_PRODUCERS, silent.len())])
}

## Judges expected producer coverage for a window.
export pure judge_producer_coverage(from_ms: Int, to_ms: Int, expected: Int?, basis: Str, reported: Int, unframed: Int, restarting: Int, silent: List[SilentProducer]) -> ProducerCoverage {
  let count = if expected == null { 0 } else { max_int((expected ?? 0) - reported - unframed, 0) }
  let identified = min_int(count, silent.len())
  var producers: List[SilentProducer] = []
  if identified > 0 {
    let take = min_int(identified, observe_model.MAX_SILENT_PRODUCERS)
    producers = silent[silent.len() - take..]
  }
  let base = ProducerCoverage(state: "unknown", reason: "", fromMs: from_ms, toMs: to_ms, expected:, basis: if expected == null { null } else { basis }, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
  if expected == null {
    return ProducerCoverage(state: "unknown", reason: "no expected producer count is declared, and no earlier producer with interval frames shows one", fromMs: from_ms, toMs: to_ms, expected:, basis: null, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
  }
  let seen = f"{reported + unframed} of {expected} expected producers reported"
  if count == 0 {
    return ProducerCoverage(state: "sufficient", reason: seen, fromMs: from_ms, toMs: to_ms, expected:, basis:, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
  }
  if unframed > 0 {
    return ProducerCoverage(state: "unknown", reason: f"{seen}, and an idle producer without interval frames looks the same as a missing one", fromMs: from_ms, toMs: to_ms, expected:, basis:, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
  }
  if restarting >= count {
    return ProducerCoverage(state: "unknown", reason: f"{seen}, and {restarting} that ended cleanly may not have been replaced yet", fromMs: from_ms, toMs: to_ms, expected:, basis:, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
  }
  ProducerCoverage(state: "insufficient", reason: seen, fromMs: from_ms, toMs: to_ms, expected:, basis:, reported:, unframed:, missing: MissingProducers(count:, unidentified: count - identified, producers:))
}

pure incident_coverage(lifetimes: List[ProducerLifetime], now_ms: Int, expected_producers: Int?, producers: IncidentProducers, unframed: Int) -> ProducerCoverage {
  let seen = producers.reporting + producers.silentCount
  let effective_expected = if expected_producers != null { expected_producers } else if seen == 0 { null } else { seen + unframed }
  var restarting = 0
  for lifetime in lifetimes {
    if lifetime.final and now_ms - lifetime.lastReportedMs <= observe_model.SILENT_AFTER_MS { restarting += 1 }
  }
  judge_producer_coverage(now_ms - observe_model.SILENT_AFTER_MS, now_ms, effective_expected, if expected_producers == null { "recent-lifetimes" } else { "declared" }, producers.reporting, unframed, restarting, silent_lifetimes(lifetimes, now_ms))
}

pure contains(items: List[Str], value: Str) -> Bool { value in items }

pure append_unique(items: List[Str], value: Str) -> List[Str] {
  return items when value in items
  items + [value]
}

pure find_group(groups: List[OperationMinutes], operation: Str) -> Int? {
  for index in range(groups.len()) {
    if groups[index].operation == operation { return index }
  }
  null
}

proc read_minutes(db: SqliteDb, service: Str, from_ms: Int, to_ms: Int, operations: List[Str], sampled_since: Int?) -> Result[List[OperationMinutes], Error] {
  var grouped: List[OperationMinutes] = []
  for operation in operations {
    grouped += [OperationMinutes(operation:, frames: [], rollups: [], source: "rollups", minutes: [])]
  }
  let frame_rows = sqlite.rows(db, sql.FRAME_HISTORY, [service, from_ms, to_ms])?.require(List[FrameHistoryRow])?
  for row in frame_rows {
    guard let digest = observe_model.list_of(json.decode(row.digest) ?? null) else { continue }
    if digest.len() < 8 { continue }
    guard let series = observe_model.list_of(digest[7]) else { continue }
    for entry in series {
      guard let fields = observe_model.list_of(entry) else { continue }
      if fields.len() < 3 { continue }
      let operation = observe_model.text_of(fields[0]) ?? ""
      let success = (observe_model.safe_int(fields[1]) ?? 0) == 1
      let count = observe_model.safe_int(fields[2]) ?? 0
      let raw_cancelled = if fields.len() > 5 { observe_model.safe_int(fields[5]) ?? 0 } else { 0 }
      let cancelled = if success { 0 } else { min_int(count, max_int(raw_cancelled, 0)) }
      let at_ms = observe_model.floor_div(row.fromMs, 60000) * 60000
      let failed = if success { 0 } else { max_int(count - cancelled, 0) }
      if let index = find_group(grouped, operation) {
        let frames = grouped[index].frames
        if !frames.is_empty() and frames[frames.len() - 1].atMs == at_ms {
          let last = frames[frames.len() - 1]
          grouped[index].frames[frames.len() - 1] = MinuteCount(atMs: at_ms, events: last.events + count, failed: last.failed + failed, cancelled: last.cancelled + cancelled)
        } else {
          grouped[index].frames += [MinuteCount(atMs: at_ms, events: count, failed:, cancelled:)]
        }
      }
    }
  }
  let rollup_rows = sqlite.rows(db, sql.ROLLUP_MINUTES, [service, from_ms, to_ms, json.encode(operations) ?? "[]"])?.require(List[RollupMinuteRow])?
  for row in rollup_rows {
    if let index = find_group(grouped, row.operation) {
      let cancelled = min_int(row.events, max_int(row.cancelled ?? 0, 0))
      let failed = max_int((row.failed ?? 0) - cancelled, 0)
      let minute = MinuteCount(atMs: row.atMs, events: row.events, failed:, cancelled:)
      let first_frame = if grouped[index].frames.is_empty() { 9007199254740992 } else { grouped[index].frames[0].atMs }
      let limit = min_int(first_frame, sampled_since ?? 9007199254740992)
      if minute.atMs + 60000 <= limit {
        grouped[index].rollups += [minute]
      }
    }
  }
  var result: List[OperationMinutes] = []
  for group in grouped {
    let source = if group.frames.is_empty() { "rollups" } else if group.rollups.is_empty() { "frames" } else { "mixed" }
    result += [OperationMinutes(operation: group.operation, frames: group.frames, rollups: group.rollups, source:, minutes: group.rollups + group.frames)]
  }
  Ok(result)
}

pure candidate_entries(rows: List[OperationCandidateRow], candidates: List[Candidate]) -> List[Candidate] {
  var result = candidates
  for row in rows {
    let operation = row.operation ?? ""
    let item = Candidate(operation:, failures: row.failures ?? 0, cancelled: row.cancelled ?? 0)
    var replaced = false
    for index in range(result.len()) {
      if result[index].operation == operation {
        result[index] = item
        replaced = true
        break
      }
    }
    if !replaced { result += [item] }
  }
  result
}

pure order_candidates(candidates: List[Candidate]) -> List[Candidate] {
  var remaining = candidates
  var ordered: List[Candidate] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      let left = remaining[index]
      let right = remaining[best]
      var better = false
      if left.failures > right.failures { better = true } else if left.failures == right.failures and left.cancelled > right.cancelled { better = true } else if left.failures == right.failures and left.cancelled == right.cancelled and left.operation < right.operation { better = true }
      if better { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  ordered
}

pure state_rank(state: Str) -> Int {
  let order = ["failing", "unproven", "cancelling", "insufficient", "clear"]
  for index in range(order.len()) {
    if order[index] == state { return index }
  }
  order.len()
}

pure order_operations(operations: List[OperationIncident]) -> List[OperationIncident] {
  var remaining = operations
  var ordered: List[OperationIncident] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      if state_rank(remaining[index].state) < state_rank(remaining[best].state) { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  ordered
}

proc unframed_senders(db: SqliteDb, service: Str, since_ms: Int, end_ms: Int, framed: List[Str]) -> Result[List[SenderRow], Error] {
  let rows = sqlite.rows(db, sql.RECENT_SENDERS, [service, since_ms, end_ms])?.require(List[SenderRow])?
  var result: List[SenderRow] = []
  for row in rows {
    if !(row.id in framed) { result += [row] }
  }
  Ok(result)
}

## Reads the incident judgement for a service at now_ms.
export proc read_incident(db: SqliteDb, service: Str, now_ms: Int, expected_producers: Int?, finite: Bool) -> Result[IncidentRead, Error] {
  let to_ms = observe_model.floor_div(now_ms, 60000) * 60000
  let lookback_ms = to_ms - observe_model.LOOKBACK_MINUTES * 60000
  let recent_ms = to_ms - observe_model.MAX_CURRENT_MINUTES * 60000
  let budget_rows = sqlite.rows(db, sql.FRAME_BUDGET, [service, to_ms])?.require(List[FromMsRow])?
  let budget_ms = if budget_rows.is_empty() { 0 } else { budget_rows[0].fromMs }
  let from_ms = max_int(lookback_ms, min_int(recent_ms, ((budget_ms + 1 + 59999) / 60000) * 60000))
  let current_ms = to_ms - observe_model.CURRENT_MINUTES * 60000
  let active_rows = sqlite.rows(db, sql.ACTIVITY, [service, current_ms, to_ms, service, current_ms, to_ms])?.require(List[ActiveRow])?
  let active = (!active_rows.is_empty() and active_rows[0].active == 1)
  var lifetime_rows = sqlite.rows(db, sql.LIFETIMES, [service, lookback_ms, service])?.require(List[LifetimeRow])?
  if lifetime_rows.is_empty() and !active {
    lifetime_rows = sqlite.rows(db, sql.NEWEST_FRAME, [service])?.require(List[LifetimeRow])?
  }
  var lifetimes: List[ProducerLifetime] = []
  for row in lifetime_rows {
    lifetimes += [ProducerLifetime(id: row.id, startedAtMs: row.startedAtMs ?? 0, lastReportedMs: row.lastReportedMs, final: (row.final ?? 0) == 1)]
  }
  let judged = judge_producers(lifetimes, now_ms, expected_producers)
  let producers = if finite {
    IncidentProducers(state: if judged.reporting > 0 { "reporting" } else if !lifetimes.is_empty() { "stopped" } else { "unknown" }, reporting: judged.reporting, stopped: judged.stopped + judged.silentCount, silentCount: 0, expected: expected_producers, silent: [])
  } else { judged }
  let sampled_rows = sqlite.rows(db, sql.SAMPLED_SINCE, [service, lookback_ms])?.require(List[AtMsRow])?
  let sampled_since: Int? = if sampled_rows.is_empty() or sampled_rows[0].atMs == null { null } else { sampled_rows[0].atMs }
  var framed: List[Str] = []
  for lifetime in lifetimes { framed = append_unique(framed, lifetime.id) }
  let unframed = unframed_senders(db, service, current_ms, to_ms - 120000, framed)?
  let coverage = if finite {
    let base = judge_producer_coverage(now_ms - observe_model.SILENT_AFTER_MS, now_ms, null, "recent-lifetimes", producers.reporting, unframed.len(), 0, [])
    ProducerCoverage(state: base.state, reason: "a finite service ends by design, so no producer counts as missing", fromMs: base.fromMs, toMs: base.toMs, expected: base.expected, basis: base.basis, reported: base.reported, unframed: base.unframed, missing: base.missing)
  } else {
    let unframed_count = if !framed.is_empty() { unframed.len() } else { unframed_senders(db, service, lookback_ms, to_ms - 120000, framed)?.len() ?? 0 }
    incident_coverage(lifetimes, now_ms, expected_producers, producers, unframed_count)
  }
  let overflow_rows = sqlite.rows(db, sql.OVERFLOW, [service, recent_ms, to_ms])?.require(List[OverflowRow])?
  let overflowed = if overflow_rows.is_empty() { 0 } else { overflow_rows[0].events }
  var gaps: List[Str] = []
  var any_sampled = false
  var any_unsampled = false
  for sender in unframed {
    if sender.sampled == 1 { any_sampled = true } else { any_unsampled = true }
  }
  if any_sampled { gaps += ["a producer sends sampled events and no interval frames, so its failure share is not known"] }
  if !framed.is_empty() and any_unsampled { gaps += ["a producer without interval frames sends events beside framed ones; its share of a framed operation is not counted"] }
  if overflowed > 0 { gaps += [f"{overflowed} operations in the last {observe_model.MAX_CURRENT_MINUTES} minutes overflowed their frames and name no operation"] }
  var candidates: List[Candidate] = []
  let rollup_candidates = sqlite.rows(db, sql.ROLLUP_CANDIDATES, [service, recent_ms, to_ms])?.require(List[OperationCandidateRow])?
  candidates = candidate_entries(rollup_candidates, candidates)
  let frame_candidates = sqlite.rows(db, sql.FRAME_CANDIDATES, [service, recent_ms, to_ms])?.require(List[OperationCandidateRow])?
  candidates = candidate_entries(frame_candidates, candidates)
  let ordered = order_candidates(candidates)
  let read_count = min_int(observe_model.MAX_INCIDENT_OPERATIONS, ordered.len())
  var read_operations: List[Str] = []
  for index in range(read_count) { read_operations += [ordered[index].operation] }
  var operations: List[OperationIncident] = []
  if !read_operations.is_empty() {
    let grouped = read_minutes(db, service, from_ms, to_ms, read_operations, sampled_since)?
    for group in grouped {
      operations += [judge_operation(group.operation, group.source, group.minutes, to_ms)]
    }
    operations = order_operations(operations)
  }
  let more_operations = ordered.len() > read_count
  var failing_count = 0
  var unproven_count = 0
  var cancelling_count = 0
  var insufficient_count = 0
  var failing_op: OperationIncident? = null
  var unproven_op: OperationIncident? = null
  var cancelling_op: OperationIncident? = null
  for operation in operations {
    if operation.state == "failing" { failing_count += 1; if failing_op == null { failing_op = operation } } else if operation.state == "unproven" { unproven_count += 1; if unproven_op == null { unproven_op = operation } } else if operation.state == "cancelling" { cancelling_count += 1; if cancelling_op == null { cancelling_op = operation } } else if operation.state == "insufficient" { insufficient_count += 1 }
  }
  var state = "unknown"
  var reason = ""
  if failing_op != null {
    let item = failing_op ?? operations[0]
    state = "incident"
    reason = f"{item.operation}: {item.reason}"
  } else if producers.state == "silent" {
    state = "silent"
    reason = f"{producers.silentCount} producer(s) stopped reporting without a final frame and nothing replaced them"
  } else if unproven_op != null {
    let item = unproven_op ?? operations[0]
    state = "unknown"
    reason = f"{item.operation}: {item.reason}"
  } else if coverage.state == "insufficient" {
    state = "insufficient-coverage"
    reason = coverage.reason
  } else if !gaps.is_empty() {
    state = "unknown"
    reason = gaps[0]
  } else if cancelling_op != null {
    let item = cancelling_op ?? operations[0]
    state = "cancelling"
    reason = f"{item.operation}: {item.reason}"
  } else if active {
    state = "ok"
    if insufficient_count == 0 {
      reason = "no operation meets the incident rule"
    } else {
      reason = f"no operation meets the incident rule; {insufficient_count} that failed had too few events to judge"
    }
  } else if finite {
    state = "idle"
    reason = f"no operation in the last 5 minutes; {observe_model.FINITE_COMPLETENESS}"
  } else if producers.state == "reporting" {
    state = "idle"
    reason = "producers send heartbeats and recorded no operation in the last 5 minutes"
  } else if producers.state == "stopped" {
    state = "stopped"
    reason = "every producer ended with a final frame; a new one first reports within 5 minutes"
  } else {
    state = "unknown"
    reason = "no event in the last 5 minutes and no producer sends interval frames, so idle and dead look the same"
  }
  let rule = IncidentRule(lookbackMinutes: observe_model.LOOKBACK_MINUTES, maxHistoryFrames: observe_model.MAX_HISTORY_FRAMES, currentMinutes: observe_model.CURRENT_MINUTES, maxCurrentMinutes: observe_model.MAX_CURRENT_MINUTES, minEvents: observe_model.MIN_EVENTS, minFailed: observe_model.MIN_FAILED, minBadMinutes: observe_model.MIN_BAD_MINUTES, minBaselineEvents: observe_model.MIN_BASELINE_EVENTS, minRise: observe_model.MIN_RISE, unprovenShare: observe_model.UNPROVEN_SHARE, recoveryMinutes: observe_model.RECOVERY_MINUTES, silentAfterMs: observe_model.SILENT_AFTER_MS)
  Ok(IncidentRead(state:, reason:, atMs: now_ms, fromMs: from_ms, toMs: to_ms, rule:, operations:, moreOperations: more_operations, producers:, coverage:, gaps:, notDetected: INCIDENT_BLIND_SPOT))
}

## One producer interval span used by coverage arithmetic.
export type ProducerSpan = {id: Str, fromMs: Int, toMs: Int}
type SpanGroup = {id: Str, spans: List[ProducerSpan]}
type SpanChange = {atMs: Int, delta: Int}

## Fewest producers reporting at any moment of a window; each frame counts for silentAfterMs.
export pure fewest_reporting(spans: List[ProducerSpan], from_ms: Int, to_ms: Int) -> Int {
  var groups: List[SpanGroup] = []
  for span in spans {
    var found: Int? = null
    for index in range(groups.len()) {
      if groups[index].id == span.id { found = index; break }
    }
    if let index = found {
      groups[index].spans += [span]
    } else {
      groups += [SpanGroup(id: span.id, spans: [span])]
    }
  }
  var changes: List[SpanChange] = [SpanChange(atMs: from_ms, delta: 0)]
  for group in groups {
    var ordered: List[ProducerSpan] = []
    var remaining = group.spans
    while !remaining.is_empty() {
      var least = 0
      for index in range(1, remaining.len()) {
        if remaining[index].fromMs < remaining[least].fromMs { least = index }
      }
      ordered += [remaining[least]]
      remaining = remaining[0..least] + remaining[least + 1..]
    }
    var end_ms = -9007199254740991
    for span in ordered {
      let start = max_int(max_int(span.fromMs, from_ms), end_ms)
      let end = min_int(span.toMs + observe_model.SILENT_AFTER_MS, to_ms)
      if end <= start { continue }
      changes += [SpanChange(atMs: start, delta: 1), SpanChange(atMs: end, delta: -1)]
      end_ms = end
    }
  }
  var remaining = changes
  var ordered: List[SpanChange] = []
  while !remaining.is_empty() {
    var least = 0
    for index in range(1, remaining.len()) {
      if remaining[index].atMs < remaining[least].atMs { least = index }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  var reporting = 0
  var fewest = 9007199254740991
  var saw = false
  var index = 0
  while index < ordered.len() {
    let at_ms = ordered[index].atMs
    var delta = 0
    while index < ordered.len() and ordered[index].atMs == at_ms {
      delta += ordered[index].delta
      index += 1
    }
    if at_ms >= to_ms { break }
    reporting += delta
    if reporting < fewest { fewest = reporting }
    saw = true
  }
  if saw { fewest } else { 0 }
}
