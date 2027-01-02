##! Log4/1 histograms and interval-frame coverage evaluation.
use observe_model

const FRAME_BUCKET_MS = 300000
type ProducerGroup = {producer: Str, ordered: List[observe_model.FrameDigestRecord], relevant: Bool}
type Interval = {fromMs: Int, toMs: Int, key: Str}
## Frame operation count summary in a coverage response.
export type FrameOperationSummary = {operation: Str, events: Int, failed: Int, durationMsSum: Int, durationMsMax: Int, firstAtMs: Int, lastAtMs: Int}
## Window totals in a coverage response.
export type FrameWindowSummary = {operations: Int, successes: Int, failures: Int}
type OpEntry = {name: Str, successes: Int, failures: Int, durationMsSum: Int, durationMsMax: Int, firstAtMs: Int, lastToMs: Int}
type EvaluationTotals = {operations: Int, successes: Int, failures: Int, durationMsSum: Int, durationMsMax: Int}
## Coverage response for a frame-evaluated window.
export type FrameCoverageSummary = {status: Str, complete: Bool, gaps: List[Str], frames: Int, lifetimes: Int, totals: FrameWindowSummary?, overflow: observe_model.FrameOverflow?, operations: List[FrameOperationSummary], firstAtMs: Int?, lastToMs: Int?}
## Full evaluation used by frame coverage summaries.
export type FrameSideEvaluation = {status: Str, frameSide: Bool, complete: Bool, gaps: List[Str], overlappingFrames: Int, containedFrames: Int, lifetimes: Int, overflow: Bool, overflowTotals: observe_model.FrameOverflow?, operations: List[OpEntry], totals: EvaluationTotals, firstAtMs: Int?, lastToMs: Int?}
type SummaryEntry = {key: Str, item: FrameOperationSummary}

pure smaller(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure larger(left: Int, right: Int) -> Int { if left > right { left } else { right } }

pure pow2(exp: Int) -> Int {
  var value = 1
  for _ in range(exp) { value *= 2 }
  value
}

## `log4/1` bucket index for an integer millisecond duration.
export pure histogram_bucket(ms: Int) -> Result[Int, Error] {
  if ms < 0 or ms > observe_model.MAX_DURATION_MS { return Err(observe_model.StoreError.Invalid("durationMs must be an integer from 0 to 86400000")) }
  if ms < 8 { return Ok(ms) }
  var power = 0
  var value = 1
  while value * 2 <= ms {
    value *= 2
    power += 1
  }
  let width = pow2(power - 2)
  Ok(8 + 4 * (power - 3) + (ms - value) / width)
}

## Upper bound in integer milliseconds of a log4/1 bucket.
export pure histogram_upper_bound(bucket: Int) -> Result[Int, Error] {
  if bucket < 0 or bucket > observe_model.MAX_HISTOGRAM_BUCKET { return Err(observe_model.StoreError.Invalid("bucket must be an integer from 0 to 103")) }
  if bucket < 8 { return Ok(bucket) }
  let relative = bucket - 8
  let power = 3 + relative / 4
  Ok(pow2(power) + ((relative % 4) + 1) * pow2(power - 2))
}

## Merges sparse histogram buckets keyed by decimal bucket string into a new map.
export pure merge_histogram(target: Map[Int], source: List[List[Int]]) -> Result[Map[Int], Error] {
  var merged: Map[Int] = {}
  for key in target.keys() {
    merged[key] = target.get(key) ?? 0
  }
  for entry in source {
    if entry.len() != 2 { return Err(observe_model.StoreError.Invalid("histogram entries must be [bucket, count]")) }
    let key = f"{entry[0]}"
    merged[key] = (merged.get(key) ?? 0) + entry[1]
  }
  Ok(merged)
}

## Reports the upper bound of the bucket holding a quantile.
export pure histogram_percentile(buckets: Map[Int], fraction: Float) -> Result[Int?, Error] {
  if !(fraction > 0.0 and fraction <= 1.0) { return Err(observe_model.StoreError.Invalid("fraction must be in (0, 1]")) }
  var ordered: List[List[Int]] = []
  for key in buckets.keys() {
    let count = buckets.get(key) ?? 0
    if count > 0 { ordered += [[key.parse_int_decimal() ?? 0, count]] }
  }
  ordered = sort_pairs(ordered)
  var total = 0
  for pair in ordered { total += pair[1] }
  if total == 0 { return Ok(null) }
  let target = (total.float() * fraction).ceil()?
  var seen = 0
  for pair in ordered {
    seen += pair[1]
    if seen >= target { return Ok(histogram_upper_bound(pair[0])?) }
  }
  Ok(histogram_upper_bound(ordered[ordered.len() - 1][0])?)
}

pure sort_pairs(pairs: List[List[Int]]) -> List[List[Int]] {
  var remaining = pairs
  var ordered: List[List[Int]] = []
  while !remaining.is_empty() {
    var least = 0
    for index in range(remaining.len()) {
      if remaining[index][0] < remaining[least][0] { least = index }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  ordered
}

pure overlap(frame: observe_model.FrameDigest, from_ms: Int, to_ms: Int) -> Bool {
  frame.toMs > from_ms and frame.fromMs < to_ms
}

pure format_gap(from_ms: Int, to_ms: Int) -> Str {
  f"{observe_model.iso_ms(from_ms)}..{observe_model.iso_ms(to_ms)}"
}

pure frame_interval_counts(frame: observe_model.FrameDigest) -> List[Int] {
  var recorded = frame.overflow.count
  var failed = frame.overflow.failed
  for series in frame.series {
    recorded += series.count
    if series.outcome != observe_model.SUCCESS_OUTCOME { failed += series.count }
  }
  [recorded, failed]
}

pure reconcile_lifetime_totals(producer: Str, ordered: List[observe_model.FrameDigestRecord], gaps: List[Str]) -> List[Str] {
  if ordered.is_empty() { return gaps }
  var result = gaps
  let first = ordered[0].frame
  let first_counts = frame_interval_counts(first)
  if first.sequence == 1 {
    var recorded = 0
    var failed = 0
    for record in ordered {
      let counts = frame_interval_counts(record.frame)
      recorded += counts[0]
      failed += counts[1]
      if record.frame.totals.recorded != recorded or record.frame.totals.failed != failed {
        result += [f"producer {producer} lifetime totals do not reconcile with interval counts at sequence {record.frame.sequence}: totals recorded {record.frame.totals.recorded} vs interval counts {recorded}, totals failed {record.frame.totals.failed} vs interval counts {failed}"]
        return result
      }
    }
    return result
  }
  if first.totals.recorded < first_counts[0] or first.totals.failed < first_counts[1] {
    result += [f"producer {producer} lifetime totals do not reconcile with interval counts at sequence {first.sequence}: totals recorded {first.totals.recorded} vs interval counts {first_counts[0]}, totals failed {first.totals.failed} vs interval counts {first_counts[1]}"]
    return result
  }
  for index in range(1, ordered.len()) {
    let previous = ordered[index - 1].frame
    let next = ordered[index].frame
    let counts = frame_interval_counts(next)
    if next.sequence == previous.sequence + 1 {
      let delta_recorded = next.totals.recorded - previous.totals.recorded
      let delta_failed = next.totals.failed - previous.totals.failed
      if delta_recorded != counts[0] or delta_failed != counts[1] {
        result += [f"producer {producer} lifetime totals do not reconcile with interval counts at sequence {next.sequence}: totals delta recorded {delta_recorded} vs interval counts {counts[0]}, totals delta failed {delta_failed} vs interval counts {counts[1]}"]
        return result
      }
    } else if next.sequence > previous.sequence and (next.totals.recorded < previous.totals.recorded + counts[0] or next.totals.failed < previous.totals.failed + counts[1]) {
      result += [f"producer {producer} lifetime totals do not reconcile with interval counts at sequence {next.sequence}: totals recorded {next.totals.recorded} vs interval counts {counts[0]}, totals failed {next.totals.failed} vs interval counts {counts[1]}"]
      return result
    }
  }
  result
}

pure add_temporal_gap(producer: Str, previous: observe_model.FrameDigest, next: observe_model.FrameDigest, location: Str, gaps: List[Str]) -> List[Str] {
  if next.fromMs < previous.toMs {
    return gaps + [f"producer {producer} has a clock regression (toMs backwards) from {observe_model.iso_ms(previous.toMs)} to {observe_model.iso_ms(next.fromMs)} {location}"]
  }
  if next.fromMs > previous.toMs {
    return gaps + [f"producer {producer} has an uncovered interval {format_gap(previous.toMs, next.fromMs)} {location}"]
  }
  gaps
}

pure contains(items: List[Str], value: Str) -> Bool {
  value in items
}

pure append_unique(items: List[Str], value: Str) -> List[Str] {
  return items when value in items
  items + [value]
}

pure first_index_for(groups: List[ProducerGroup], producer: Str) -> Int? {
  for index in range(groups.len()) {
    if groups[index].producer == producer { return index }
  }
  null
}

pure inserted_frame(groups: List[ProducerGroup], producer: Str, record: observe_model.FrameDigestRecord) -> List[ProducerGroup] {
  if let index = first_index_for(groups, producer) {
    var copy = groups
    copy[index].ordered += [record]
    return copy
  }
  groups + [ProducerGroup(producer:, ordered: [record], relevant: false)]
}

pure sort_frames_by_sequence(records: List[observe_model.FrameDigestRecord]) -> List[observe_model.FrameDigestRecord] {
  var remaining = records
  var ordered: List[observe_model.FrameDigestRecord] = []
  while !remaining.is_empty() {
    var least = 0
    for index in range(remaining.len()) {
      if remaining[index].frame.sequence < remaining[least].frame.sequence { least = index }
    }
    ordered += [remaining[least]]
    remaining = remaining[0..least] + remaining[least + 1..]
  }
  ordered
}

## Evaluates frame coverage and operation totals for one read window.
export pure evaluate_frame_side(frames: List[observe_model.FrameDigestRecord], events: List[observe_model.FrameEventEvidenceItem], bounds_from: Int, bounds_to: Int, read_from: Int, now_ms: Int) -> FrameSideEvaluation {
  var overlapping: List[observe_model.FrameDigestRecord] = []
  for record in frames {
    if overlap(record.frame, bounds_from, bounds_to) { overlapping += [record] }
  }
  var groups: List[ProducerGroup] = []
  var producer_ids: List[Str] = []
  for record in frames {
    groups = inserted_frame(groups, record.frame.producer.id, record)
    producer_ids = append_unique(producer_ids, record.frame.producer.id)
  }
  var has_sampled_out = false
  var legacy_events = false
  var frame_event_producers: List[Str] = []
  for event in events {
    if event.sampledOut { has_sampled_out = true }
    if event.producerId == null or !contains(producer_ids, event.producerId ?? "") {
      legacy_events = true
    } else {
      frame_event_producers = append_unique(frame_event_producers, event.producerId ?? "")
    }
  }
  var prepared_groups: List[ProducerGroup] = []
  for entry in groups {
    let ordered = sort_frames_by_sequence(entry.ordered)
    let first = ordered[0].frame
    let last = ordered[ordered.len() - 1].frame
    var overlaps = false
    for record in ordered {
      if overlap(record.frame, bounds_from, bounds_to) { overlaps = true }
    }
    let ended_before = last.final and last.toMs <= bounds_from
    let relevant = overlaps or contains(frame_event_producers, entry.producer) or (first.fromMs < bounds_to and !ended_before)
    prepared_groups += [ProducerGroup(producer: entry.producer, ordered:, relevant:)]
  }
  var relevant_groups: List[ProducerGroup] = []
  for entry in prepared_groups {
    if entry.relevant { relevant_groups += [entry] }
  }
  let frame_side = !overlapping.is_empty() or !frame_event_producers.is_empty() or !relevant_groups.is_empty()
  let empty_totals = {operations: 0, successes: 0, failures: 0, durationMsSum: 0, durationMsMax: 0}
  if !frame_side {
    if has_sampled_out {
      return FrameSideEvaluation(status: "sampled-unframed", frameSide: false, complete: false, gaps: ["sampledOut events have no interval frames in this window; a sampled population cannot pass for a full one"], overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null, operations: [], totals: empty_totals, firstAtMs: null, lastToMs: null)
    }
    return FrameSideEvaluation(status: "legacy", frameSide: false, complete: false, gaps: [], overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null, operations: [], totals: empty_totals, firstAtMs: null, lastToMs: null)
  }
  var gaps: List[Str] = []
  if observe_model.floor_div(bounds_from, observe_model.FRAME_MINUTE_MS) * observe_model.FRAME_MINUTE_MS != bounds_from or observe_model.floor_div(bounds_to, observe_model.FRAME_MINUTE_MS) * observe_model.FRAME_MINUTE_MS != bounds_to {
    gaps += ["window boundaries are not aligned to clock minutes; partial edge minutes cannot be read as complete"]
  }
  if legacy_events { gaps += ["events from producers without interval frames are mixed with frame producers"] }
  for producer in frame_event_producers {
    var covered = false
    for record in frames {
      if record.frame.producer.id == producer and overlap(record.frame, bounds_from, bounds_to) { covered = true; break }
    }
    if !covered { gaps += [f"producer {producer} sent events in this window but no frame covers it"] }
  }
  if has_sampled_out and overlapping.is_empty() {
    return FrameSideEvaluation(status: "sampled-unframed", frameSide: true, complete: false, gaps: gaps + ["sampledOut events have no interval frames covering this window"], overlappingFrames: 0, containedFrames: 0, lifetimes: 0, overflow: false, overflowTotals: null, operations: [], totals: empty_totals, firstAtMs: null, lastToMs: null)
  }
  var overflow = false
  var overflow_series = 0
  var overflow_count = 0
  var overflow_failed = 0
  for group in relevant_groups {
    let ordered = group.ordered
    let producer = group.producer
    var baseline_index: Int? = null
    var scan = ordered.len()
    while scan > 0 {
      scan -= 1
      if ordered[scan].frame.toMs <= bounds_from { baseline_index = scan; break }
    }
    var selected: List[observe_model.FrameDigestRecord] = []
    for index in range(ordered.len()) {
      if baseline_index != null and index == (baseline_index ?? -1) { selected += [ordered[index]] } else if overlap(ordered[index].frame, bounds_from, bounds_to) { selected += [ordered[index]] }
    }
    let started_at = ordered[0].frame.producer.startedAtMs
    for record in ordered {
      if record.frame.producer.startedAtMs != started_at {
        gaps += [f"producer {producer} reused its id with a different startedAtMs"]
        break
      }
    }
    for index in range(1, selected.len()) {
      let previous = selected[index - 1].frame
      let next = selected[index].frame
      if next.sequence == previous.sequence + 1 {
        gaps = add_temporal_gap(producer, previous, next, f"between sequences {previous.sequence} and {next.sequence}", gaps)
      } else if next.sequence > previous.sequence {
        let from = previous.sequence + 1
        let to = next.sequence - 1
        gaps += [if from == to { f"producer {producer} is missing sequence {from}" } else { f"producer {producer} is missing sequences {from}..{to}" }]
        gaps = add_temporal_gap(producer, previous, next, f"before sequence {next.sequence}", gaps)
      } else {
        gaps += [f"producer {producer} has out-of-order sequences {previous.sequence} and {next.sequence}"]
      }
    }
    let first = ordered[0].frame
    if first.sequence != 1 and first.fromMs > read_from and started_at >= now_ms - observe_model.RETENTION_MS {
      gaps += [f"producer {producer} starts at sequence {first.sequence} without sequence 1"]
    }
    let last = ordered[ordered.len() - 1].frame
    if last.toMs < bounds_to and !last.final {
      gaps += [f"producer {producer} has no final frame after sequence {last.sequence} at {observe_model.iso_ms(last.toMs)}"]
    }
    gaps = reconcile_lifetime_totals(producer, selected, gaps)
    for record in selected {
      let frame = record.frame
      if !overlap(frame, bounds_from, bounds_to) { continue }
      let frame_overflow = frame.overflow.series > 0 or frame.overflow.count > 0 or frame.overflow.failed > 0
      if frame_overflow {
        overflow = true
        overflow_series += frame.overflow.series
        overflow_count += frame.overflow.count
        overflow_failed += frame.overflow.failed
        gaps += [f"producer {producer} sequence {frame.sequence} overflowed {frame.overflow.series} series, {frame.overflow.count} operations, {frame.overflow.failed} failed"]
      }
      let holds_counts = !frame.series.is_empty() or frame_overflow
      if holds_counts and (frame.fromMs < bounds_from or frame.toMs > bounds_to) {
        gaps += [f"producer {producer} sequence {frame.sequence} straddles the window boundary and cannot be split"]
      }
    }
  }
  var intervals: List[Interval] = []
  for record in overlapping {
    let from = larger(record.frame.fromMs, bounds_from)
    let to = smaller(record.frame.toMs, bounds_to)
    if to > from {
      intervals += [Interval(fromMs: from, toMs: to, key: observe_model.pad_number(from, 16) + observe_model.pad_number(to, 16))]
    }
  }
  var sorted_intervals: List[Interval] = []
  for entry in intervals |> sort-by .key { sorted_intervals += [entry] }
  var cursor = bounds_from
  for interval in sorted_intervals {
    if interval.toMs <= cursor { continue }
    if interval.fromMs > cursor { gaps += [f"no interval frame covers {format_gap(cursor, interval.fromMs)}"] }
    cursor = larger(cursor, interval.toMs)
    if cursor >= bounds_to { break }
  }
  if cursor < bounds_to { gaps += [f"no interval frame covers {format_gap(cursor, bounds_to)}"] }

  var operations: Map[OpEntry] = {}
  var contained_frames = 0
  var total_operations = 0
  var total_successes = 0
  var total_failures = 0
  var duration_sum = 0
  var duration_max = 0
  var first_at: Int? = null
  var last_to: Int? = null
  for record in overlapping {
    let frame = record.frame
    if frame.fromMs < bounds_from or frame.toMs > bounds_to { continue }
    let frame_overflow = frame.overflow.series > 0 or frame.overflow.count > 0 or frame.overflow.failed > 0
    if !frame.series.is_empty() or (frame.series.is_empty() and frame_overflow) { contained_frames += 1 }
    first_at = if first_at == null { frame.fromMs } else { smaller(first_at ?? frame.fromMs, frame.fromMs) }
    last_to = if last_to == null { frame.toMs } else { larger(last_to ?? frame.toMs, frame.toMs) }
    var frame_operations = 0
    var frame_successes = 0
    var frame_failures = 0
    for series in frame.series {
      let success = series.outcome == observe_model.SUCCESS_OUTCOME
      var operation = if series.operation in operations { operations[series.operation] } else { OpEntry(name: series.operation, successes: 0, failures: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: frame.fromMs, lastToMs: frame.toMs) }
      operation.firstAtMs = smaller(operation.firstAtMs, frame.fromMs)
      operation.lastToMs = larger(operation.lastToMs, frame.toMs)
      operation.durationMsSum += series.durationMsSum
      operation.durationMsMax = larger(operation.durationMsMax, series.durationMsMax)
      if success {
        operation.successes += series.count
        frame_successes += series.count
      } else {
        operation.failures += series.count
        frame_failures += series.count
      }
      operations[series.operation] = operation
      frame_operations += series.count
      duration_sum += series.durationMsSum
      duration_max = larger(duration_max, series.durationMsMax)
    }
    frame_operations += frame.overflow.count
    frame_successes += frame.overflow.count - frame.overflow.failed
    frame_failures += frame.overflow.failed
    total_operations += frame_operations
    total_successes += frame_successes
    total_failures += frame_failures
  }
  let complete = gaps.is_empty() and !overflow
  let status = if legacy_events { "mixed" } else if overflow { "overflow" } else if complete { "complete" } else { "incomplete" }
  var op_list: List[OpEntry] = []
  for key in operations.keys() { op_list += [operations[key]] }
  let overflow_totals = if overflow { observe_model.FrameOverflow(series: overflow_series, count: overflow_count, failed: overflow_failed) } else { null }
  FrameSideEvaluation(status:, frameSide: true, complete:, gaps:, overlappingFrames: overlapping.len(), containedFrames: contained_frames, lifetimes: relevant_groups.len(), overflow:, overflowTotals: overflow_totals, operations: op_list, totals: {operations: total_operations, successes: total_successes, failures: total_failures, durationMsSum: duration_sum, durationMsMax: duration_max}, firstAtMs: first_at, lastToMs: last_to)
}

## Reduces a frame evaluation to the public coverage summary.
export pure frame_coverage_summary(evaluation: FrameSideEvaluation) -> FrameCoverageSummary {
  var summaries: List[SummaryEntry] = []
  if evaluation.status != "overflow" {
    for operation in evaluation.operations {
      let events = operation.successes + operation.failures
      summaries += [SummaryEntry(key: observe_model.pad_number(observe_model.MAX_SAFE_INTEGER - events, 16) + operation.name, item: FrameOperationSummary(operation: operation.name, events:, failed: operation.failures, durationMsSum: operation.durationMsSum, durationMsMax: operation.durationMsMax, firstAtMs: operation.firstAtMs, lastAtMs: operation.lastToMs))]
    }
  }
  var operations: List[FrameOperationSummary] = []
  for entry in summaries |> sort-by .key { operations += [entry.item] }
  let totals = if evaluation.overlappingFrames == 0 or (!evaluation.complete and evaluation.totals.operations == 0 and evaluation.containedFrames == 0) {
    null
  } else {
    FrameWindowSummary(operations: evaluation.totals.operations, successes: evaluation.totals.successes, failures: evaluation.totals.failures)
  }
  FrameCoverageSummary(status: evaluation.status, complete: evaluation.complete, gaps: evaluation.gaps, frames: evaluation.overlappingFrames, lifetimes: evaluation.lifetimes, totals:, overflow: evaluation.overflowTotals, operations:, firstAtMs: evaluation.firstAtMs, lastToMs: evaluation.lastToMs)
}
