##! Application telemetry evaluation for deployment comparison.
use linux_rollup
use observe_frames
use observe_incident
use observe_model
use observe_store

const DEPLOYMENT_BUCKET_MS = 300000
const APPLICATION_EVENT_READ_LIMIT = 5000
const SUCCESS_OUTCOME = "ok"
const NO_DATA_TEXT = "No source reported enough data in both windows; missing data is not zero."
const TRUNCATION_READ_LIMIT = "Application telemetry for these windows exceeded the 5000-event read limit; partial events are withheld."
const TRUNCATION_REMOVED = "Application telemetry for these windows reaches back to events already removed by age or by the service's cap; partial events are withheld."
const UNRECORDED_EVIDENCE = ["producer-drops", "rejected-batches", "sequence-gaps"]

type Bounds = {fromMs: Int, toMs: Int}
type WindowCoverage = {buckets: Int, bucketsWithEvents: Int, emptyBucketsWhileUp: Int, completeness: Str, unrecorded: List[Str]}
type ApplicationCoverage = {before: WindowCoverage, after: WindowCoverage}
type WorkBucket = {atMs: Int, successes: Int, failures: Int}
type WorkMeasurement = {key: Str, total: Int, complete: Bool, durationPerUnitMs: Float?, cpuPerUnit: Float?, ioPerUnit: Float?, reason: Str?}
type WorkSide = {successes: Int, failures: Int, failureRate: Float?, meanDurationMs: Float?, throughputPerMinute: Float?, work: List[WorkMeasurement], buckets: List[WorkBucket]}
type WorkSummary = {operation: Str, before: WorkSide, after: WorkSide}
type Suppression = {code: Str, detail: Str}
type WorkCount = {present: Int, total: Int}
type WorkBucketAcc = {successes: Int, failures: Int}
type WorkOpAcc = {successes: Int, failures: Int, durationMs: Int, work: Map[Any], buckets: Map[Any]}
type FrameOpAcc = {successes: Int, failures: Int, successDurationMsSum: Int, work: Map[Any], buckets: Map[Any]}
type ProducerResult = {before: observe_incident.ProducerCoverage, after: observe_incident.ProducerCoverage}
type JudgeValues = {delta: Float?, deltaPercent: Float?, verdict: Str}
type NewestLifetime = {id: Str, startedAtMs: Int, lastReportedMs: Int, final: Bool, sequence: Int}

## Inputs for one application comparison.
export type ApplicationInput = {
  nowMs: Int,
  expectedProducers: Int?,
  beforeFromMs: Int,
  beforeToMs: Int,
  afterFromMs: Int,
  afterToMs: Int,
  readFromMs: Int,
  serviceUp: List[Int],
  cpuBefore: Float?,
  cpuAfter: Float?,
  ioBefore: Float?,
  ioAfter: Float?,
  gateReasons: List[Str],
  usableCount: Int,
  events: List[observe_store.ExternalEventRecord],
  frames: List[observe_store.IntervalFrameRecord],
  removedThroughMs: Int?,
  applicationProblem: Str?,
}

## One application work metric before verdict judgment.
export type ApplicationWorkMetric = {
  metric: Str,
  label: Str,
  unit: Str,
  before: Float?,
  after: Float?,
  floor: Float,
  reason: Str?,
  reasonCode: Str?,
  basis: Str?,
}

## The application source status entry.
export type ApplicationSource = {source: Str, status: Str, detail: Str}

## Evaluated application comparison values and rendered JSON fragments.
export type ApplicationResult = {
  noData: Bool,
  blocked: Bool,
  workMetrics: List[ApplicationWorkMetric],
  producerWarnings: List[Str],
  frameSides: Bool,
  applicationSource: ApplicationSource,
  workJson: Str,
  suppressionJson: Str,
  coverageJson: Str,
  producerCoverageJson: Str,
}

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max_int(left: Int, right: Int) -> Int { if left > right { left } else { right } }

pure quote(text: Str) -> Str { json.encode(text) ?? "\"\"" }

pure render_float(value: Float?) -> Str {
  if let item = value {
    if item != item or item > 1e308 or item < -1e308 { return "null" }
    return linux_rollup.number_json(item)
  }
  "null"
}

pure render_bool(value: Bool) -> Str { if value { "true" } else { "false" } }

pure render_optional_str(value: Str?) -> Str {
  if let item = value { quote(item) } else { "null" }
}

pure empty_work_side() -> WorkSide {
  WorkSide(successes: 0, failures: 0, failureRate: null, meanDurationMs: null, throughputPerMinute: null, work: [], buckets: [])
}

pure truncation_detail(code: Str) -> Str {
  if code == "read-limit" { TRUNCATION_READ_LIMIT } else { TRUNCATION_REMOVED }
}

pure work_key_rank(char: Str) -> Int {
  let code = char.ord() ?? 0
  if code == 95 { return 0 }
  if code >= 48 and code <= 57 { return 1 + code - 48 }
  11 + code - 97
}

pure compare_work_keys(left: Str, right: Str) -> Int {
  let left_len = left.count_chars()
  let right_len = right.count_chars()
  let limit = min_int(left_len, right_len)
  var index = 0
  while index < limit {
    let difference = work_key_rank(left[index..index + 1]) - work_key_rank(right[index..index + 1])
    if difference != 0 { return if difference < 0 { -1 } else { 1 } }
    index += 1
  }
  if left_len < right_len { -1 } else if left_len > right_len { 1 } else { 0 }
}

pure sort_work_keys(keys: List[Str]) -> List[Str] {
  var remaining = keys
  var ordered: List[Str] = []
  while !remaining.is_empty() {
    var least = 0
    for index in range(1, remaining.len()) {
      if compare_work_keys(remaining[index], remaining[least]) < 0 { least = index }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  ordered
}

pure work_measurements(keys: List[Str], work: Map[Any], successes: Int, duration_total: Int, coverage: WindowCoverage, cpu_cores: Float?, io_bytes: Float?, seconds: Float, successful_operations: Int) -> Result[List[WorkMeasurement], Error] {
  var items: List[WorkMeasurement] = []
  for key in keys {
    guard let count = work.get(key)?.require(WorkCount) else { fail "invalid work count" }
    let complete = successes > 0 and count.present == successes and count.total > 0
    var reasons: List[Str] = []
    if successes == 0 {
      reasons += ["no successful events"]
    } else if count.present != successes {
      reasons += [f"the work counter is incomplete: {count.present} of {successes} successful events reported {key}"]
    } else if count.total == 0 {
      reasons += [f"no {key} work units were reported"]
    }
    if successful_operations != 1 {
      reasons += [f"the service cgroup covers {successful_operations} operations"]
    }
    let gapped = coverage.completeness == "gaps-observed"
    if gapped {
      reasons += [f"{coverage.emptyBucketsWhileUp} of {coverage.buckets} five-minute buckets had no application events while the service was up"]
    }
    if cpu_cores == null { reasons += ["the service cgroup reported no CPU level in this window"] }
    if io_bytes == null { reasons += ["the service cgroup reported no I/O level in this window"] }
    var duration_per_unit: Float? = null
    var cpu_per_unit: Float? = null
    var io_per_unit: Float? = null
    if complete { duration_per_unit = duration_total.float() / count.total.float() }
    if complete and !gapped and successful_operations == 1 and cpu_cores != null {
      cpu_per_unit = (cpu_cores ?? 0.0) * seconds / count.total.float()
    }
    if complete and !gapped and successful_operations == 1 and io_bytes != null {
      io_per_unit = (io_bytes ?? 0.0) * seconds / count.total.float()
    }
    let reason: Str? = if reasons.is_empty() { null } else { reasons.join("; ") }
    items += [WorkMeasurement(key:, total: count.total, complete:, durationPerUnitMs: duration_per_unit, cpuPerUnit: cpu_per_unit, ioPerUnit: io_per_unit, reason:)]
  }
  Ok(items)
}

pure summarize_work_side(events: List[observe_store.ExternalEventRecord], from_ms: Int, to_ms: Int, cpu_cores: Float?, io_bytes: Float?, coverage: WindowCoverage) -> Result[Map[Any], Error] {
  var by_op: Map[Any] = {}
  for record in events {
    let event = record.event
    if event.atMs < from_ms or event.atMs >= to_ms { continue }
    var acc = WorkOpAcc(successes: 0, failures: 0, durationMs: 0, work: {}, buckets: {})
    if event.operation in by_op {
      guard let existing = by_op.get(event.operation)?.require(WorkOpAcc) else { fail "invalid work accumulator" }
      acc = existing
    }
    let bucket_at = observe_model.floor_div(event.atMs, DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS
    let bucket_key = f"{bucket_at}"
    var bucket = WorkBucketAcc(successes: 0, failures: 0)
    if bucket_key in acc.buckets {
      guard let existing = acc.buckets.get(bucket_key)?.require(WorkBucketAcc) else { fail "invalid work bucket" }
      bucket = existing
    }
    if event.outcome == SUCCESS_OUTCOME {
      acc.successes += 1
      acc.durationMs += event.durationMs
      bucket.successes += 1
      for {key: work_key, value: work_value} in event.work {
        var count = WorkCount(present: 0, total: 0)
        if work_key in acc.work {
          guard let existing = acc.work.get(work_key)?.require(WorkCount) else { fail "invalid work count" }
          count = existing
        }
        count.present += 1
        count.total += work_value
        acc.work = acc.work.set(work_key, count)
      }
    } else {
      acc.failures += 1
      bucket.failures += 1
    }
    acc.buckets = acc.buckets.set(bucket_key, bucket)
    by_op = by_op.set(event.operation, acc)
  }
  var successful_operations = 0
  for operation in by_op.keys() {
    guard let acc = by_op.get(operation)?.require(WorkOpAcc) else { fail "invalid work accumulator" }
    if acc.successes > 0 { successful_operations += 1 }
  }
  let seconds = (to_ms - from_ms).float() / 1000.0
  let minimum_minutes = (to_ms - from_ms).float() / 60000.0
  var result: Map[Any] = {}
  for operation in by_op.keys() {
    guard let acc = by_op.get(operation)?.require(WorkOpAcc) else { fail "invalid work accumulator" }
    let keys = sort_work_keys(acc.work.keys())
    let items = work_measurements(keys, acc.work, acc.successes, acc.durationMs, coverage, cpu_cores, io_bytes, seconds, successful_operations)?
    let total = acc.successes + acc.failures
    let failure_rate: Float? = if total == 0 { null } else { acc.failures.float() / total.float() * 100.0 }
    let mean_duration: Float? = if acc.successes == 0 { null } else { acc.durationMs.float() / acc.successes.float() }
    let throughput: Float? = if minimum_minutes == 0.0 { null } else { total.float() / minimum_minutes }
    var buckets: List[WorkBucket] = []
    for bucket_key in acc.buckets.keys() {
      guard let bucket = acc.buckets.get(bucket_key)?.require(WorkBucketAcc) else { fail "invalid work bucket" }
      buckets += [WorkBucket(atMs: bucket_key as Int, successes: bucket.successes, failures: bucket.failures)]
    }
    buckets = buckets |> sort-by .atMs
    result = result.set(operation, WorkSide(successes: acc.successes, failures: acc.failures, failureRate: failure_rate, meanDurationMs: mean_duration, throughputPerMinute: throughput, work: items, buckets:))
  }
  Ok(result)
}

pure frame_operations(frames: List[observe_store.IntervalFrameRecord], from_ms: Int, to_ms: Int) -> Result[Map[Any], Error] {
  var by_op: Map[Any] = {}
  for record in frames {
    let frame = record.frame
    if frame.fromMs < from_ms or frame.toMs > to_ms { continue }
    let bucket_at = observe_model.floor_div(frame.fromMs, DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS
    let bucket_key = f"{bucket_at}"
    for item in frame.series {
      let success = item.outcome == SUCCESS_OUTCOME
      var acc = FrameOpAcc(successes: 0, failures: 0, successDurationMsSum: 0, work: {}, buckets: {})
      if item.operation in by_op {
        guard let existing = by_op.get(item.operation)?.require(FrameOpAcc) else { fail "invalid frame operation" }
        acc = existing
      }
      var bucket = WorkBucketAcc(successes: 0, failures: 0)
      if bucket_key in acc.buckets {
        guard let existing = acc.buckets.get(bucket_key)?.require(WorkBucketAcc) else { fail "invalid work bucket" }
        bucket = existing
      }
      if success {
        acc.successes += item.count
        acc.successDurationMsSum += item.durationMsSum
        bucket.successes += item.count
        for {key: work_key, value: pair} in item.work {
          var count = WorkCount(present: 0, total: 0)
          if work_key in acc.work {
            guard let existing = acc.work.get(work_key)?.require(WorkCount) else { fail "invalid work count" }
            count = existing
          }
          count.present += pair[0]
          count.total += pair[1]
          acc.work = acc.work.set(work_key, count)
        }
      } else {
        acc.failures += item.count
        bucket.failures += item.count
      }
      acc.buckets = acc.buckets.set(bucket_key, bucket)
      by_op = by_op.set(item.operation, acc)
    }
  }
  Ok(by_op)
}

pure summarize_frame_work_side(operations: Map[Any], from_ms: Int, to_ms: Int, cpu_cores: Float?, io_bytes: Float?, coverage: WindowCoverage) -> Result[Map[Any], Error] {
  var successful_operations = 0
  for operation in operations.keys() {
    guard let acc = operations.get(operation)?.require(FrameOpAcc) else { fail "invalid frame operation" }
    if acc.successes > 0 { successful_operations += 1 }
  }
  let seconds = (to_ms - from_ms).float() / 1000.0
  let minimum_minutes = (to_ms - from_ms).float() / 60000.0
  var result: Map[Any] = {}
  for operation in operations.keys() {
    guard let acc = operations.get(operation)?.require(FrameOpAcc) else { fail "invalid frame operation" }
    let keys = sort_work_keys(acc.work.keys())
    let items = work_measurements(keys, acc.work, acc.successes, acc.successDurationMsSum, coverage, cpu_cores, io_bytes, seconds, successful_operations)?
    let total = acc.successes + acc.failures
    let failure_rate: Float? = if total == 0 { null } else { acc.failures.float() / total.float() * 100.0 }
    let mean_duration: Float? = if acc.successes == 0 { null } else { acc.successDurationMsSum.float() / acc.successes.float() }
    let throughput: Float? = if minimum_minutes == 0.0 { null } else { total.float() / minimum_minutes }
    var buckets: List[WorkBucket] = []
    for bucket_key in acc.buckets.keys() {
      guard let bucket = acc.buckets.get(bucket_key)?.require(WorkBucketAcc) else { fail "invalid work bucket" }
      buckets += [WorkBucket(atMs: bucket_key as Int, successes: bucket.successes, failures: bucket.failures)]
    }
    buckets = buckets |> sort-by .atMs
    result = result.set(operation, WorkSide(successes: acc.successes, failures: acc.failures, failureRate: failure_rate, meanDurationMs: mean_duration, throughputPerMinute: throughput, work: items, buckets:))
  }
  Ok(result)
}

pure sort_deliveries(records: List[observe_store.ExternalEventRecord]) -> Result[List[observe_store.ExternalEventRecord], Error] {
  var remaining = records
  var ordered: List[observe_store.ExternalEventRecord] = []
  while !remaining.is_empty() {
    var least = 0
    guard let least_delivery = remaining[0].event.delivery else { fail "missing producer delivery" }
    var least_sequence = least_delivery.sequence
    for index in range(remaining.len()) {
      guard let delivery = remaining[index].event.delivery else { fail "missing producer delivery" }
      if delivery.sequence < least_sequence {
        least = index
        least_sequence = delivery.sequence
      }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  Ok(ordered)
}

pure reconciled_delivery(events: List[observe_store.ExternalEventRecord], from_ms: Int, to_ms: Int) -> Result[Bool, Error] {
  if events.is_empty() { return Ok(false) }
  var producers: Map[Any] = {}
  for record in events {
    guard let delivery = record.event.delivery else { return Ok(false) }
    var group: List[observe_store.ExternalEventRecord] = []
    if delivery.id in producers {
      guard let existing = producers.get(delivery.id)?.require(List[observe_store.ExternalEventRecord]) else { fail "invalid producer deliveries" }
      group = existing
    }
    group += [record]
    producers = producers.set(delivery.id, group)
  }
  for producer in producers.keys() {
    guard let records = producers.get(producer)?.require(List[observe_store.ExternalEventRecord]) else { fail "invalid producer deliveries" }
    let deliveries = sort_deliveries(records)?
    guard let first = deliveries[0].event.delivery else { fail "missing producer delivery" }
    for index in range(deliveries.len()) {
      guard let delivery = deliveries[index].event.delivery else { fail "missing producer delivery" }
      if delivery.startedAtMs != first.startedAtMs { return Ok(false) }
      if index > 0 {
        guard let previous = deliveries[index - 1].event.delivery else { fail "missing producer delivery" }
        if delivery.accepted < previous.accepted or delivery.dropped < previous.dropped or delivery.atMs < previous.atMs { return Ok(false) }
      }
    }
    var found_start = false
    var start_accepted = 0
    var start_dropped = 0
    var start_started = 0
    for record in deliveries {
      guard let delivery = record.event.delivery else { fail "missing producer delivery" }
      if delivery.atMs < from_ms and delivery.queued == 0 {
        found_start = true
        start_accepted = delivery.accepted
        start_dropped = delivery.dropped
        start_started = delivery.startedAtMs
      }
    }
    if !found_start {
      if first.sequence == 1 and first.startedAtMs <= from_ms {
        found_start = true
        start_accepted = 0
        start_dropped = 0
        start_started = first.startedAtMs
      }
    }
    if !found_start { return Ok(false) }
    var end_record: observe_store.ExternalEventRecord? = null
    for record in deliveries {
      guard let delivery = record.event.delivery else { fail "missing producer delivery" }
      if delivery.atMs >= to_ms and delivery.queued == 0 { end_record = record }
    }
    guard let chosen_end = end_record else { return Ok(false) }
    guard let end_delivery = chosen_end.event.delivery else { fail "missing producer delivery" }
    if end_delivery.startedAtMs != start_started or end_delivery.dropped != start_dropped { return Ok(false) }
    var covered: List[Int] = []
    for record in deliveries {
      guard let delivery = record.event.delivery else { fail "missing producer delivery" }
      if delivery.sequence > start_accepted and delivery.sequence <= end_delivery.accepted {
        covered += [delivery.sequence]
      }
    }
    if covered.len() != end_delivery.accepted - start_accepted { return Ok(false) }
    for index in range(covered.len()) {
      if covered[index] != start_accepted + index + 1 { return Ok(false) }
    }
    for record in deliveries {
      guard let delivery = record.event.delivery else { fail "missing producer delivery" }
      if record.event.atMs < delivery.startedAtMs or record.event.atMs > delivery.atMs { return Ok(false) }
    }
  }
  Ok(true)
}

pure window_coverage(events: List[observe_store.ExternalEventRecord], from_ms: Int, to_ms: Int, service_up: List[Int]) -> Result[WindowCoverage, Error] {
  var with_events: Map[Any] = {}
  for record in events {
    let at = record.event.atMs
    if at >= from_ms and at < to_ms {
      let bucket_at = observe_model.floor_div(at, DEPLOYMENT_BUCKET_MS) * DEPLOYMENT_BUCKET_MS
      with_events = with_events.set(f"{bucket_at}", 1)
    }
  }
  var total = 0
  var empty = 0
  var at = from_ms
  while at < to_ms {
    total += 1
    if !(f"{at}" in with_events) and (at in service_up) { empty += 1 }
    at += DEPLOYMENT_BUCKET_MS
  }
  let complete = reconciled_delivery(events, from_ms, to_ms)?
  let completeness = if complete { "complete" } else if empty > 0 { "gaps-observed" } else { "unproven" }
  let unrecorded = if complete { [] } else { UNRECORDED_EVIDENCE }
  Ok(WindowCoverage(buckets: total, bucketsWithEvents: with_events.keys().len(), emptyBucketsWhileUp: empty, completeness:, unrecorded:))
}

pure frame_coverage_for(operations: Map[Any], from_ms: Int, to_ms: Int) -> Result[WindowCoverage, Error] {
  var with_events: Map[Any] = {}
  for operation in operations.keys() {
    guard let acc = operations.get(operation)?.require(FrameOpAcc) else { fail "invalid frame operation" }
    for bucket_key in acc.buckets.keys() {
      guard let bucket = acc.buckets.get(bucket_key)?.require(WorkBucketAcc) else { fail "invalid work bucket" }
      if bucket.successes + bucket.failures > 0 { with_events = with_events.set(bucket_key, 1) }
    }
  }
  var total = 0
  var at = from_ms
  while at < to_ms {
    total += 1
    at += DEPLOYMENT_BUCKET_MS
  }
  Ok(WindowCoverage(buckets: total, bucketsWithEvents: with_events.keys().len(), emptyBucketsWhileUp: 0, completeness: "complete", unrecorded: []))
}

pure describe_side(label: Str, evaluation: observe_frames.FrameSideEvaluation, legacy: WindowCoverage) -> Str? {
  if evaluation.complete { return null }
  if evaluation.status == "legacy" {
    return f"{label} legacy delivery coverage is not complete ({legacy.completeness})"
  }
  let status = if evaluation.status == "sampled-unframed" { "sampledOut events without interval frames" } else { evaluation.status }
  if evaluation.overflow {
    if let totals = evaluation.overflowTotals {
      return f"{label} {status}: overflowed {totals.series} series, {totals.count} operations, {totals.failed} failed; exact total {evaluation.totals.operations} operations, {evaluation.totals.failures} failed; per-operation metrics withheld"
    }
  }
  let first = if evaluation.gaps.is_empty() { "interval frame coverage is not complete" } else { evaluation.gaps[0] }
  let more = if evaluation.gaps.len() > 1 { f" (+{evaluation.gaps.len() - 1} more)" } else { "" }
  f"{label} {status}: {first}{more}"
}

pure frame_suppression_detail(before_eval: observe_frames.FrameSideEvaluation, after_eval: observe_frames.FrameSideEvaluation, legacy_before: WindowCoverage, legacy_after: WindowCoverage) -> Str {
  var parts: List[Str] = []
  if let part = describe_side("before", before_eval, legacy_before) { parts += [part] }
  if let part = describe_side("after", after_eval, legacy_after) { parts += [part] }
  let separator = "; "
  let detail = f"Application telemetry is insufficient data: {parts.join(separator)}"
  if detail.count_chars() <= 200 { detail } else { detail[0..197] + "..." }
}

pure digest_of(record: observe_store.IntervalFrameRecord) -> observe_model.FrameDigestRecord {
  let frame = record.frame
  var series: List[observe_model.FrameDigestSeries] = []
  for item in frame.series {
    series += [observe_model.FrameDigestSeries(operation: item.operation, outcome: item.outcome, count: item.count, durationMsSum: item.durationMsSum, durationMsMax: item.durationMsMax)]
  }
  observe_model.FrameDigestRecord(frame: observe_model.FrameDigest(producer: frame.producer, sequence: frame.sequence, fromMs: frame.fromMs, toMs: frame.toMs, final: frame.final, totals: observe_model.FrameDigestTotals(recorded: frame.totals.recorded, failed: frame.totals.failed), series:, overflow: frame.overflow))
}

pure side_evidence(events: List[observe_store.ExternalEventRecord], from_ms: Int, to_ms: Int) -> List[observe_model.FrameEventEvidenceItem] {
  var items: List[observe_model.FrameEventEvidenceItem] = []
  for record in events {
    let event = record.event
    if event.atMs < from_ms or event.atMs >= to_ms { continue }
    var producer_id: Str? = null
    var sampled_out = false
    if let delivery = event.delivery {
      producer_id = delivery.id
      sampled_out = delivery.sampledOut != null
    }
    items += [observe_model.FrameEventEvidenceItem(producerId: producer_id, sampledOut: sampled_out)]
  }
  items
}

pure sorted_unique_strings(items: List[Str]) -> List[Str] {
  var unique: List[Str] = []
  for item in items {
    if !(item in unique) { unique += [item] }
  }
  unique |> sort()
}

pure pair_work(before: Map[Any], after: Map[Any]) -> Result[List[WorkSummary], Error] {
  var all_operations: List[Str] = []
  for operation in before.keys() { all_operations += [operation] }
  for operation in after.keys() { all_operations += [operation] }
  let operations = sorted_unique_strings(all_operations)
  var result: List[WorkSummary] = []
  for operation in operations {
    var before_side = empty_work_side()
    if operation in before {
      guard let existing = before.get(operation)?.require(WorkSide) else { fail "invalid work side" }
      before_side = existing
    }
    var after_side = empty_work_side()
    if operation in after {
      guard let existing = after.get(operation)?.require(WorkSide) else { fail "invalid work side" }
      after_side = existing
    }
    result += [WorkSummary(operation:, before: before_side, after: after_side)]
  }
  Ok(result)
}

pure comparison_reason(before: WorkMeasurement?, after: WorkMeasurement?) -> Str? {
  var reasons: List[Str] = []
  if let item = before {
    if let reason = item.reason {
      if !(reason in reasons) { reasons += [reason] }
    }
  }
  if let item = after {
    if let reason = item.reason {
      if !(reason in reasons) { reasons += [reason] }
    }
  }
  let separator = "; "
  if reasons.is_empty() { null } else { reasons.join(separator) }
}

pure make_work_item(metric: Str, label: Str, unit: Str, before: Float?, after: Float?, floor: Float, reason: Str?, per_observed: Bool, gapped: Bool, unavailable_reason: Str?) -> ApplicationWorkMetric {
  let unavailable: Str? = if let text = unavailable_reason { f"comparison windows are not comparable: {text}" } else { null }
  let effective_before: Float? = if unavailable == null { before } else { null }
  let effective_after: Float? = if unavailable == null { after } else { null }
  let detail: Str? = if let text = unavailable { text } else { reason }
  let reason_code: Str? = if per_observed and gapped and unavailable == null { "application-gap" } else { null }
  let basis: Str? = if per_observed { "observed-work" } else { null }
  ApplicationWorkMetric(metric:, label:, unit:, before: effective_before, after: effective_after, floor:, reason: detail, reasonCode: reason_code, basis:)
}

pure work_metrics(work: List[WorkSummary], blocked: Bool, coverage: ApplicationCoverage, unavailable_reason: Str?) -> List[ApplicationWorkMetric] {
  let _ = blocked
  let gapped = coverage.before.completeness == "gaps-observed" or coverage.after.completeness == "gaps-observed"
  var metrics: List[ApplicationWorkMetric] = []
  for summary in work {
    let operation = summary.operation
    metrics += [make_work_item(f"application.{operation}.duration", f"{operation} duration per successful event", "ms", summary.before.meanDurationMs, summary.after.meanDurationMs, 1.0, null, false, gapped, unavailable_reason)]
    metrics += [make_work_item(f"application.{operation}.failure", f"{operation} failure share", "%", summary.before.failureRate, summary.after.failureRate, 1.0, null, false, gapped, unavailable_reason)]
    var key_values: List[Str] = []
    for item in summary.before.work { key_values += [item.key] }
    for item in summary.after.work { key_values += [item.key] }
    let keys = sorted_unique_strings(key_values)
    for key in keys {
      var before_item: WorkMeasurement? = null
      var after_item: WorkMeasurement? = null
      for item in summary.before.work { if item.key == key { before_item = item } }
      for item in summary.after.work { if item.key == key { after_item = item } }
      let reason = comparison_reason(before_item, after_item)
      let before_duration: Float? = if let item = before_item { item.durationPerUnitMs } else { null }
      let after_duration: Float? = if let item = after_item { item.durationPerUnitMs } else { null }
      let before_cpu: Float? = if let item = before_item { item.cpuPerUnit } else { null }
      let after_cpu: Float? = if let item = after_item { item.cpuPerUnit } else { null }
      let before_io: Float? = if let item = before_item { item.ioPerUnit } else { null }
      let after_io: Float? = if let item = after_item { item.ioPerUnit } else { null }
      metrics += [make_work_item(f"application.{operation}.{key}.duration", f"{operation} duration per {key}", f"ms/{key}", before_duration, after_duration, 0.01, reason, false, gapped, unavailable_reason)]
      metrics += [make_work_item(f"application.{operation}.{key}.cpu", f"{operation} service CPU per observed {key}", f"CPU-s/{key}", before_cpu, after_cpu, 0.0001, reason, true, gapped, unavailable_reason)]
      metrics += [make_work_item(f"application.{operation}.{key}.io", f"{operation} service I/O per observed {key}", f"B/{key}", before_io, after_io, 1.0, reason, true, gapped, unavailable_reason)]
    }
  }
  metrics
}

pure sender_count(events: List[observe_store.ExternalEventRecord], framed: Map[Any]) -> Int {
  var senders: Map[Any] = {}
  for record in events {
    var id = ""
    if let delivery = record.event.delivery { id = delivery.id }
    if !(id in framed) { senders = senders.set(id, 1) }
  }
  senders.keys().len()
}

pure judge_producer_window(frames: List[observe_store.IntervalFrameRecord], spans: List[observe_incident.ProducerSpan], events: List[observe_store.ExternalEventRecord], framed: Map[Any], bounds_from: Int, bounds_to: Int, basis: Str, expected: Int?, now_ms: Int) -> observe_incident.ProducerCoverage {
  let to_ms = max_int(bounds_from, min_int(bounds_to, now_ms))
  var newest: Map[Any] = {}
  var newest_order: List[Str] = []
  for record in frames {
    let frame = record.frame
    if frame.fromMs < to_ms {
      var current_sequence = 0
      if frame.producer.id in newest {
        if let current = newest.get(frame.producer.id)?.require(NewestLifetime) ?? null {
          current_sequence = current.sequence
        }
      }
      if frame.sequence > current_sequence {
        if !(frame.producer.id in newest) { newest_order += [frame.producer.id] }
        newest = newest.set(frame.producer.id, NewestLifetime(id: frame.producer.id, startedAtMs: frame.producer.startedAtMs, lastReportedMs: frame.toMs, final: frame.final, sequence: frame.sequence))
      }
    }
  }
  var lifetimes: List[observe_incident.ProducerLifetime] = []
  for id in newest_order {
    if let item = newest.get(id)?.require(NewestLifetime) ?? null {
      lifetimes += [observe_incident.ProducerLifetime(id: item.id, startedAtMs: item.startedAtMs, lastReportedMs: item.lastReportedMs, final: item.final)]
    }
  }
  let silent = observe_incident.silent_lifetimes(lifetimes, to_ms)
  let reported = observe_incident.fewest_reporting(spans, bounds_from, to_ms)
  var unframed = 0
  if framed.keys().is_empty() {
    unframed = sender_count(events, framed)
  } else {
    var filtered: List[observe_store.ExternalEventRecord] = []
    for record in events {
      if record.event.atMs >= bounds_from and record.event.atMs < to_ms { filtered += [record] }
    }
    unframed = sender_count(filtered, framed)
  }
  let effective_expected: Int? = if to_ms == bounds_from { null } else { expected }
  observe_incident.judge_producer_coverage(bounds_from, to_ms, effective_expected, basis, reported, unframed, 0, silent)
}

pure producer_coverage(frames: List[observe_store.IntervalFrameRecord], events: List[observe_store.ExternalEventRecord], before_from: Int, before_to: Int, after_from: Int, after_to: Int, expected: Int?, now_ms: Int) -> Result[ProducerResult, Error] {
  var framed: Map[Any] = {}
  var spans: List[observe_incident.ProducerSpan] = []
  for record in frames {
    let frame = record.frame
    framed = framed.set(frame.producer.id, 1)
    spans += [observe_incident.ProducerSpan(id: frame.producer.id, fromMs: frame.fromMs, toMs: frame.toMs)]
  }
  let baseline = judge_producer_window(frames, spans, events, framed, before_from, before_to, "declared", expected, now_ms)
  let previous: Int? = if baseline.unframed > 0 or baseline.reported == 0 { null } else { baseline.reported }
  let after = if expected == null {
    judge_producer_window(frames, spans, events, framed, after_from, after_to, "previous-window", previous, now_ms)
  } else {
    judge_producer_window(frames, spans, events, framed, after_from, after_to, "declared", expected, now_ms)
  }
  Ok(ProducerResult(before: baseline, after:))
}

pure observed_side_map(frames: List[observe_store.IntervalFrameRecord], events: List[observe_store.ExternalEventRecord], evaluation: observe_frames.FrameSideEvaluation, from_ms: Int, to_ms: Int, legacy: WindowCoverage, frame_coverage: WindowCoverage) -> Result[Map[Any], Error] {
  if evaluation.overflow { return Ok({}) }
  if evaluation.status != "legacy" {
    let operations = frame_operations(frames, from_ms, to_ms)?
    return summarize_frame_work_side(operations, from_ms, to_ms, null, null, frame_coverage)
  }
  if legacy.completeness == "complete" {
    return summarize_work_side(events, from_ms, to_ms, null, null, legacy)
  }
  Ok({})
}

pure judge_values(before: Float?, after: Float?, floor: Float, blocked: Bool) -> JudgeValues {
  var delta: Float? = null
  var delta_percent: Float? = null
  if let left = before {
    if let right = after {
      delta = right - left
      if left != 0.0 { delta_percent = (right - left) / left * 100.0 }
    }
  }
  let changed = if let value = delta {
    let magnitude = if value < 0.0 { -value } else { value }
    var pass = magnitude >= floor
    if let percent = delta_percent {
      let percent_magnitude = if percent < 0.0 { -percent } else { percent }
      if percent_magnitude < 10.0 { pass = false }
    }
    pass
  } else { false }
  let verdict = if delta == null {
    "insufficient-data"
  } else if blocked {
    "confounded"
  } else if changed {
    if (delta ?? 0.0) > 0.0 { "regressed" } else { "improved" }
  } else {
    "unchanged"
  }
  JudgeValues(delta:, deltaPercent: delta_percent, verdict:)
}

pure render_work_measurement(item: WorkMeasurement) -> Str {
  f"{{\"key\":{quote(item.key)},\"total\":{item.total},\"complete\":{render_bool(item.complete)},\"durationPerUnitMs\":{render_float(item.durationPerUnitMs)},\"cpuPerUnit\":{render_float(item.cpuPerUnit)},\"ioPerUnit\":{render_float(item.ioPerUnit)},\"reason\":{render_optional_str(item.reason)}}}"
}

pure render_work_bucket(bucket: WorkBucket) -> Str {
  f"{{\"atMs\":{bucket.atMs},\"successes\":{bucket.successes},\"failures\":{bucket.failures}}}"
}

pure render_work_side(side: WorkSide) -> Str {
  var work_items: List[Str] = []
  for item in side.work { work_items += [render_work_measurement(item)] }
  var buckets: List[Str] = []
  for bucket in side.buckets { buckets += [render_work_bucket(bucket)] }
  let joiner = ","
  let work_text = work_items.join(joiner)
  let bucket_text = buckets.join(joiner)
  f"{{\"successes\":{side.successes},\"failures\":{side.failures},\"failureRate\":{render_float(side.failureRate)},\"meanDurationMs\":{render_float(side.meanDurationMs)},\"throughputPerMinute\":{render_float(side.throughputPerMinute)},\"work\":[{work_text}],\"buckets\":[{bucket_text}]}}"
}

pure render_work_summary(summary: WorkSummary) -> Str {
  f"{{\"operation\":{quote(summary.operation)},\"before\":{render_work_side(summary.before)},\"after\":{render_work_side(summary.after)}}}"
}

pure render_work(work: List[WorkSummary]) -> Str {
  var parts: List[Str] = []
  for summary in work { parts += [render_work_summary(summary)] }
  let joiner = ","
  "[" + parts.join(joiner) + "]"
}

pure render_coverage_window(window: WindowCoverage) -> Str {
  var unrecorded: List[Str] = []
  for item in window.unrecorded { unrecorded += [quote(item)] }
  let joiner = ","
  let unrecorded_text = unrecorded.join(joiner)
  f"{{\"buckets\":{window.buckets},\"bucketsWithEvents\":{window.bucketsWithEvents},\"emptyBucketsWhileUp\":{window.emptyBucketsWhileUp},\"completeness\":{quote(window.completeness)},\"unrecorded\":[{unrecorded_text}]}}"
}

pure render_coverage(coverage: ApplicationCoverage) -> Str {
  f"{{\"before\":{render_coverage_window(coverage.before)},\"after\":{render_coverage_window(coverage.after)}}}"
}

pure render_suppression(suppression: Suppression?) -> Str {
  if let item = suppression {
    f"{{\"code\":{quote(item.code)},\"detail\":{quote(item.detail)}}}"
  } else {
    "null"
  }
}

pure render_silent_producer(producer: observe_incident.SilentProducer) -> Str {
  f"{{\"id\":{quote(producer.id)},\"startedAtMs\":{producer.startedAtMs},\"lastReportedMs\":{producer.lastReportedMs},\"silentMs\":{producer.silentMs}}}"
}

pure render_producer_coverage(value: observe_incident.ProducerCoverage) -> Str {
  var producers: List[Str] = []
  for item in value.missing.producers { producers += [render_silent_producer(item)] }
  let expected = if let item = value.expected { f"{item}" } else { "null" }
  let basis = if let item = value.basis { quote(item) } else { "null" }
  let joiner = ","
  let producers_text = producers.join(joiner)
  f"{{\"state\":{quote(value.state)},\"reason\":{quote(value.reason)},\"fromMs\":{value.fromMs},\"toMs\":{value.toMs},\"expected\":{expected},\"basis\":{basis},\"reported\":{value.reported},\"unframed\":{value.unframed},\"missing\":{{\"count\":{value.missing.count},\"unidentified\":{value.missing.unidentified},\"producers\":[{producers_text}]}}}}"
}

pure render_metric_comparison(item: ApplicationWorkMetric, blocked: Bool) -> Str {
  let judged = judge_values(item.before, item.after, item.floor, blocked)
  var extra = ""
  if let reason = item.reason { extra += ",\"reason\":" + quote(reason) }
  if let basis = item.basis { extra += ",\"basis\":" + quote(basis) }
  if let code = item.reasonCode { extra += ",\"reasonCode\":" + quote(code) }
  f"{{\"metric\":{quote(item.metric)},\"label\":{quote(item.label)},\"unit\":{quote(item.unit)},\"before\":{render_float(item.before)},\"after\":{render_float(item.after)},\"delta\":{render_float(judged.delta)},\"deltaPercent\":{render_float(judged.deltaPercent)},\"verdict\":{quote(judged.verdict)}{extra}}}"
}

pure render_producer_comparison(before: observe_incident.ProducerCoverage, after: observe_incident.ProducerCoverage, observed: List[ApplicationWorkMetric], blocked: Bool) -> Str {
  var items: List[Str] = []
  for item in observed { items += [render_metric_comparison(item, blocked)] }
  let joiner = ","
  let items_text = items.join(joiner)
  f"{{\"before\":{render_producer_coverage(before)},\"after\":{render_producer_coverage(after)},\"observed\":[{items_text}]}}"
}

pure application_source_status(suppression: Suppression?, work: List[WorkSummary], metrics: List[ApplicationWorkMetric], coverage: ApplicationCoverage, frame_sides: Bool) -> ApplicationSource {
  if let item = suppression {
    return ApplicationSource(source: "application", status: "unavailable", detail: item.detail)
  }
  var successes = 0
  for summary in work { successes += summary.before.successes + summary.after.successes }
  var application_measured = false
  for metric in metrics {
    if metric.metric.starts_with("application.") and metric.before != null and metric.after != null { application_measured = true }
  }
  if work.is_empty() {
    return ApplicationSource(source: "application", status: "unavailable", detail: "No application events were reported in either window.")
  }
  if !application_measured {
    return ApplicationSource(source: "application", status: "unavailable", detail: "Per-work ratios are unavailable because the comparison windows are not comparable.")
  }
  let gaps = coverage.before.completeness == "gaps-observed" or coverage.after.completeness == "gaps-observed"
  let delivery_complete = coverage.before.completeness == "complete" and coverage.after.completeness == "complete"
  let event_word = if frame_sides { "operations" } else { "events" }
  let operation_word = if work.len() == 1 { "operation" } else { "operations" }
  let completeness = if delivery_complete {
    if frame_sides { "interval frame coverage complete for both windows" } else { "delivery reconciled for reported producers" }
  } else if gaps {
    "gaps seen"
  } else {
    "delivery completeness unproven"
  }
  ApplicationSource(source: "application", status: "available", detail: f"{successes} successful {event_word} across {work.len()} {operation_word}; per observed work, {completeness}")
}

pure producer_warnings(producers: ProducerResult?) -> List[Str] {
  if let items = producers {
    var warnings: List[Str] = []
    if items.before.state == "insufficient" {
      warnings += [f"Insufficient producer coverage before the deployment: {items.before.reason}. The comparison cannot show that nothing regressed."]
    }
    if items.after.state == "insufficient" {
      warnings += [f"Insufficient producer coverage after the deployment: {items.after.reason}. The comparison cannot show that nothing regressed."]
    }
    return warnings
  }
  []
}

## Compares application telemetry for both windows and renders its response pieces.
export proc compare_application(input: ApplicationInput) -> Result[ApplicationResult, Error] {
  let before_from = input.beforeFromMs
  let before_to = input.beforeToMs
  let after_from = input.afterFromMs
  let after_to = input.afterToMs
  let before_bounds = Bounds(fromMs: before_from, toMs: before_to)
  let after_bounds = Bounds(fromMs: after_from, toMs: after_to)
  let before_evidence = side_evidence(input.events, before_from, before_to)
  let after_evidence = side_evidence(input.events, after_from, after_to)
  var digest_frames: List[observe_model.FrameDigestRecord] = []
  for record in input.frames { digest_frames += [digest_of(record)] }
  let before_eval = observe_frames.evaluate_frame_side(digest_frames, before_evidence, before_from, before_to, input.readFromMs, input.nowMs)
  let after_eval = observe_frames.evaluate_frame_side(digest_frames, after_evidence, after_from, after_to, input.readFromMs, input.nowMs)
  let legacy_before = window_coverage(input.events, before_from, before_to, input.serviceUp)?
  let legacy_after = window_coverage(input.events, after_from, after_to, input.serviceUp)?
  var truncation: Str? = null
  if let removed = input.removedThroughMs {
    if input.readFromMs <= removed { truncation = "removed-events" }
  }
  if truncation == null and input.events.len() >= APPLICATION_EVENT_READ_LIMIT { truncation = "read-limit" }
  var suppression: Suppression? = null
  var mode = "none"
  let both_legacy = before_eval.status == "legacy" and after_eval.status == "legacy"
  if let problem = input.applicationProblem {
    suppression = Suppression(code: "application-unavailable", detail: f"Application telemetry unavailable: {problem}")
  } else if both_legacy {
    if let code = truncation {
      suppression = Suppression(code: "application-truncated", detail: truncation_detail(code))
    } else {
      mode = "legacy"
    }
  } else if before_eval.complete and after_eval.complete {
    mode = "frames"
  } else if before_eval.status == "legacy" and after_eval.complete {
    if let code = truncation {
      suppression = Suppression(code: "application-truncated", detail: truncation_detail(code))
    } else if legacy_before.completeness != "complete" {
      suppression = Suppression(code: "application-unavailable", detail: frame_suppression_detail(before_eval, after_eval, legacy_before, legacy_after))
    } else {
      mode = "mixed"
    }
  } else if after_eval.status == "legacy" and before_eval.complete {
    if let code = truncation {
      suppression = Suppression(code: "application-truncated", detail: truncation_detail(code))
    } else if legacy_after.completeness != "complete" {
      suppression = Suppression(code: "application-unavailable", detail: frame_suppression_detail(before_eval, after_eval, legacy_before, legacy_after))
    } else {
      mode = "mixed"
    }
  } else {
    suppression = Suppression(code: "application-unavailable", detail: frame_suppression_detail(before_eval, after_eval, legacy_before, legacy_after))
  }

  var coverage = ApplicationCoverage(before: legacy_before, after: legacy_after)
  var before_work: Map[Any] = {}
  var after_work: Map[Any] = {}
  if mode == "legacy" {
    coverage = ApplicationCoverage(before: legacy_before, after: legacy_after)
    before_work = summarize_work_side(input.events, before_from, before_to, input.cpuBefore, input.ioBefore, coverage.before)?
    after_work = summarize_work_side(input.events, after_from, after_to, input.cpuAfter, input.ioAfter, coverage.after)?
  } else if mode == "frames" {
    let before_operations = frame_operations(input.frames, before_from, before_to)?
    let after_operations = frame_operations(input.frames, after_from, after_to)?
    let before_coverage = frame_coverage_for(before_operations, before_from, before_to)?
    let after_coverage = frame_coverage_for(after_operations, after_from, after_to)?
    coverage = ApplicationCoverage(before: before_coverage, after: after_coverage)
    before_work = summarize_frame_work_side(before_operations, before_from, before_to, input.cpuBefore, input.ioBefore, coverage.before)?
    after_work = summarize_frame_work_side(after_operations, after_from, after_to, input.cpuAfter, input.ioAfter, coverage.after)?
  } else if mode == "mixed" {
    var before_coverage = legacy_before
    var after_coverage = legacy_after
    var before_operations: Map[Any] = {}
    var after_operations: Map[Any] = {}
    if before_eval.status != "legacy" {
      before_operations = frame_operations(input.frames, before_from, before_to)?
      before_coverage = frame_coverage_for(before_operations, before_from, before_to)?
    }
    if after_eval.status != "legacy" {
      after_operations = frame_operations(input.frames, after_from, after_to)?
      after_coverage = frame_coverage_for(after_operations, after_from, after_to)?
    }
    coverage = ApplicationCoverage(before: before_coverage, after: after_coverage)
    if before_eval.status == "legacy" {
      before_work = summarize_work_side(input.events, before_from, before_to, input.cpuBefore, input.ioBefore, before_coverage)?
    } else {
      before_work = summarize_frame_work_side(before_operations, before_from, before_to, input.cpuBefore, input.ioBefore, before_coverage)?
    }
    if after_eval.status == "legacy" {
      after_work = summarize_work_side(input.events, after_from, after_to, input.cpuAfter, input.ioAfter, after_coverage)?
    } else {
      after_work = summarize_frame_work_side(after_operations, after_from, after_to, input.cpuAfter, input.ioAfter, after_coverage)?
    }
  } else {
    let before_coverage = window_coverage([], before_from, before_to, input.serviceUp)?
    let after_coverage = window_coverage([], after_from, after_to, input.serviceUp)?
    coverage = ApplicationCoverage(before: before_coverage, after: after_coverage)
    before_work = {}
    after_work = {}
  }
  let frame_sides = mode == "frames" or mode == "mixed"
  let work = pair_work(before_work, after_work)?
  var work_has_data = false
  for summary in work {
    if summary.before.meanDurationMs != null and summary.after.meanDurationMs != null { work_has_data = true }
  }
  let no_data = input.usableCount == 0 and !work_has_data
  var reasons: List[Str] = []
  for reason in input.gateReasons { reasons += [reason] }
  if no_data { reasons += [NO_DATA_TEXT] }
  let blocked = !reasons.is_empty()
  let separator = "; "
  let blocked_reason: Str? = if blocked { reasons.join(separator) } else { null }
  let metrics = work_metrics(work, blocked, coverage, blocked_reason)
  var producers: ProducerResult? = null
  if input.applicationProblem == null {
    producers = producer_coverage(input.frames, input.events, before_from, before_to, after_from, after_to, input.expectedProducers, input.nowMs)?
  }
  var short = false
  if let items = producers {
    if items.before.state == "insufficient" or items.after.state == "insufficient" { short = true }
  }
  var observed: List[ApplicationWorkMetric] = []
  if short and suppression != null {
    let before_observed = observed_side_map(input.frames, input.events, before_eval, before_from, before_to, legacy_before, coverage.before)?
    let after_observed = observed_side_map(input.frames, input.events, after_eval, after_from, after_to, legacy_after, coverage.before)?
    let observed_work = pair_work(before_observed, after_observed)?
    let all_observed = work_metrics(observed_work, blocked, coverage, blocked_reason)
    for item in all_observed {
      if item.basis != "observed-work" { observed += [item] }
    }
  }
  let application_source = application_source_status(suppression, work, metrics, coverage, frame_sides)
  let work_json = render_work(work)
  let suppression_json = render_suppression(suppression)
  let coverage_json = if suppression == null { render_coverage(coverage) } else { "null" }
  var producer_coverage_json = "null"
  if let items = producers {
    producer_coverage_json = render_producer_comparison(items.before, items.after, observed, blocked)
  }
  Ok(ApplicationResult(noData: no_data, blocked:, workMetrics: metrics, producerWarnings: producer_warnings(producers), frameSides: frame_sides, applicationSource: application_source, workJson: work_json, suppressionJson: suppression_json, coverageJson: coverage_json, producerCoverageJson: producer_coverage_json))
}
