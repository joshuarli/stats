##! Application workload grouping and duration measures.
use observe_model
use observe_retention
use observe_store

## Rows read per workload slice.
export const WORKLOAD_SLICE_ROWS = 2000

## Filters applied before grouping workload rows.
export type WorkloadFilter = {host: Str?, release: Str?, backend: Str?, operation: Str?, outcome: Str?}
## A workload read request.
export type WorkloadQuery = {fromMs: Int?, toMs: Int?, by: Str, filter: WorkloadFilter}
## Counts for known and unknown durations.
export type WorkloadDurations = {known: Int, unknown: Int, medianMs: Int?, p95Ms: Int?, maxMs: Int?}
## Per-outcome event count.
export type WorkloadOutcome = {outcome: Str, events: Int}
## Measures computed for a set of workload rows.
export type WorkloadMeasures = {events: Int, ok: Int, outcomes: List[WorkloadOutcome], moreOutcomes: Bool, durations: WorkloadDurations, firstAtMs: Int, lastAtMs: Int, lastReceivedAtMs: Int}
## One grouped workload measure set.
export type WorkloadGroup = {key: Str?, events: Int, ok: Int, outcomes: List[WorkloadOutcome], moreOutcomes: Bool, durations: WorkloadDurations, firstAtMs: Int, lastAtMs: Int, lastReceivedAtMs: Int}
## Per-release event count.
export type WorkloadRelease = {release: Str, events: Int}
## Complete workload read result.
export type WorkloadRead = {provenance: Str, fromMs: Int, toMs: Int, requestedFromMs: Int, by: Str, sampled: Bool, totals: WorkloadMeasures?, groups: List[WorkloadGroup], groupCount: Int, releases: List[WorkloadRelease], releaseCount: Int}

type WorkloadRow = {at: Int, receivedAt: Int, id: Str, operation: Str?, outcome: Str?, durationMs: Int?, release: Str?, host: Str?, unknown: Int}
type RowsGroup = {key: Str?, rows: List[WorkloadRow]}
type CountEntry = {name: Str, count: Int}
type RemovedRow = {removed_through: Int?}
type ProbeRow = {one: Int}

const SLICE_SQL = "SELECT p.event_at AS at, e.received_at AS receivedAt, p.event_id AS id, p.operation, p.outcome, p.duration_ms AS durationMs, json_extract(e.payload, '$.release') AS release, json_extract(e.payload, '$.host') AS host, json_extract(e.payload, '$.work.duration_unknown') IS 1 AS unknown FROM observe_application_projection p CROSS JOIN observe_external_events e ON e.service = p.service AND e.event_id = p.event_id WHERE p.service = ? AND (p.event_at, p.event_id) > (?, ?) AND p.event_at < ? ORDER BY p.event_at, p.event_id LIMIT 2000"

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }
pure max_int(left: Int, right: Int) -> Int { if left > right { left } else { right } }

## Extracts the execution backend from a workload operation name.
export pure workload_backend(operation: Str) -> Str? {
  for backend in observe_model.WORKLOAD_BACKENDS {
    if operation.ends_with(f".job.{backend}") { return backend }
  }
  null
}

pure key_of(row: WorkloadRow, by: Str) -> Str? {
  if by == "backend" { return workload_backend(row.operation ?? "") }
  if by == "host" { return row.host }
  if by == "release" { return row.release }
  if by == "operation" { return row.operation }
  row.outcome
}

pure matches(row: WorkloadRow, filter: WorkloadFilter) -> Bool {
  if let value = filter.host { if row.host != value { return false } }
  if let value = filter.release { if row.release != value { return false } }
  if let value = filter.operation { if row.operation != value { return false } }
  if let value = filter.outcome { if row.outcome != value { return false } }
  guard let backend = filter.backend else { return true }
  let ran = workload_backend(row.operation ?? "")
  if backend == observe_model.ANY_BACKEND { return ran != null }
  ran == backend
}

pure sorted_counts(entries: List[CountEntry]) -> List[CountEntry] {
  var remaining = entries
  var ordered: List[CountEntry] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      let left = remaining[index]
      let right = remaining[best]
      if left.count > right.count or (left.count == right.count and left.name < right.name) { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  ordered
}

pure count_by_outcome(rows: List[WorkloadRow]) -> List[CountEntry] {
  var entries: List[CountEntry] = []
  for row in rows {
    let name = row.outcome ?? ""
    var found = false
    for index in range(entries.len()) {
      if entries[index].name == name {
        entries[index].count += 1
        found = true
        break
      }
    }
    if !found { entries += [CountEntry(name:, count: 1)] }
  }
  sorted_counts(entries)
}

pure count_by_release(rows: List[WorkloadRow]) -> List[CountEntry] {
  var entries: List[CountEntry] = []
  for row in rows {
    let name = row.release ?? ""
    var found = false
    for index in range(entries.len()) {
      if entries[index].name == name {
        entries[index].count += 1
        found = true
        break
      }
    }
    if !found { entries += [CountEntry(name:, count: 1)] }
  }
  sorted_counts(entries)
}

pure sort_ints(values: List[Int]) -> List[Int] {
  var remaining = values
  var ordered: List[Int] = []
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

pure nearest_rank(sorted: List[Int], share: Float) -> Int? {
  if sorted.is_empty() { return null }
  let target = (sorted.len().float() * share).ceil() ?? 1
  let index = max_int(0, min_int(sorted.len(), target) - 1)
  sorted[index]
}

pure measure(rows: List[WorkloadRow]) -> WorkloadMeasures {
  let outcomes = count_by_outcome(rows)
  var known_values: List[Int] = []
  for row in rows {
    if row.unknown == 0 { known_values += [row.durationMs ?? 0] }
  }
  let sorted = sort_ints(known_values)
  let ok = if outcomes.is_empty() { 0 } else {
    var value = 0
    for entry in outcomes {
      if entry.name == observe_model.SUCCESS_OUTCOME { value = entry.count }
    }
    value
  }
  var listed_outcomes: List[WorkloadOutcome] = []
  var count = 0
  for entry in outcomes {
    if count >= observe_model.MAX_WORKLOAD_OUTCOMES { break }
    listed_outcomes += [WorkloadOutcome(outcome: entry.name, events: entry.count)]
    count += 1
  }
  var last_received = 0
  for row in rows { last_received = max_int(last_received, row.receivedAt) }
  let maximum = if sorted.is_empty() { null } else { sorted[sorted.len() - 1] }
  WorkloadMeasures(events: rows.len(), ok:, outcomes: listed_outcomes, moreOutcomes: outcomes.len() > observe_model.MAX_WORKLOAD_OUTCOMES, durations: WorkloadDurations(known: sorted.len(), unknown: rows.len() - sorted.len(), medianMs: nearest_rank(sorted, 0.5), p95Ms: nearest_rank(sorted, 0.95), maxMs: maximum), firstAtMs: rows[0].at, lastAtMs: rows[rows.len() - 1].at, lastReceivedAtMs: last_received)
}

pure latest_at(group: RowsGroup) -> Int {
  group.rows[group.rows.len() - 1].at
}

pure order_groups(groups: List[RowsGroup], by: Str) -> List[RowsGroup] {
  var remaining = groups
  var ordered: List[RowsGroup] = []
  while !remaining.is_empty() {
    var best = 0
    for index in range(1, remaining.len()) {
      let left = remaining[index]
      let right = remaining[best]
      var better = false
      if by == "release" {
        let lv = latest_at(left)
        let rv = latest_at(right)
        if lv > rv { better = true } else if lv == rv and (left.key ?? "null") < (right.key ?? "null") { better = true }
      } else {
        if left.rows.len() > right.rows.len() { better = true } else if left.rows.len() == right.rows.len() and (left.key ?? "null") < (right.key ?? "null") { better = true }
      }
      if better { best = index }
    }
    ordered += [remaining[best]]
    remaining = remaining[0..best] + remaining[best + 1..]
  }
  ordered
}

## Reads grouped workloads for a service window.
export proc read_workloads(db: SqliteDb, service: Str, now_ms: Int, query: WorkloadQuery) -> Result[WorkloadRead, Error] {
  let requested = observe_store.event_window(now_ms, query.fromMs, query.toMs)?
  let removed_rows = sqlite.rows(db, observe_retention.REMOVED_THROUGH, [service])?.require(List[RemovedRow])?
  let floor = (if removed_rows.is_empty() { 0 } else { removed_rows[0].removed_through ?? 0 }) + 1
  let first_complete = max_int(requested.fromMs, floor)
  var found: List[WorkloadRow] = []
  var at = first_complete
  var id = ""
  while true {
    let slice = sqlite.rows(db, SLICE_SQL, [service, at, id, requested.toMs])?.require(List[WorkloadRow])?
    for row in slice {
      if matches(row, query.filter) { found += [row] }
    }
    if slice.is_empty() or slice.len() < WORKLOAD_SLICE_ROWS { break }
    let last = slice[slice.len() - 1]
    at = last.at
    id = last.id
  }
  let from_ms = min_int(requested.toMs, first_complete)
  var rows: List[WorkloadRow] = []
  for row in found {
    if row.at >= from_ms { rows += [row] }
  }
  var groups: List[RowsGroup] = []
  for row in rows {
    let key = key_of(row, query.by)
    var found_index = -1
    for index in range(groups.len()) {
      let existing = groups[index].key
      if (key == null and existing == null) or (key != null and existing != null and key == existing) {
        found_index = index
        break
      }
    }
    if found_index >= 0 {
      groups[found_index].rows += [row]
    } else {
      groups += [RowsGroup(key:, rows: [row])]
    }
  }
  let ordered = order_groups(groups, query.by)
  var listed: List[WorkloadGroup] = []
  var count = 0
  for group in ordered {
    if count >= observe_model.MAX_WORKLOAD_GROUPS { break }
    let measured = measure(group.rows)
    listed += [WorkloadGroup(key: group.key, events: measured.events, ok: measured.ok, outcomes: measured.outcomes, moreOutcomes: measured.moreOutcomes, durations: measured.durations, firstAtMs: measured.firstAtMs, lastAtMs: measured.lastAtMs, lastReceivedAtMs: measured.lastReceivedAtMs)]
    count += 1
  }
  let release_entries = count_by_release(rows)
  var releases: List[WorkloadRelease] = []
  var release_count = 0
  for entry in release_entries {
    if release_count >= observe_model.MAX_WORKLOAD_RELEASES { break }
    releases += [WorkloadRelease(release: entry.name, events: entry.count)]
    release_count += 1
  }
  let sampled = !sqlite.rows(db, "SELECT 1 FROM observe_event_evidence WHERE service = ? AND last_event_at >= ? AND first_event_at < ? AND sampled_out = 1 LIMIT 1", [service, from_ms, requested.toMs])?.is_empty()
  let totals = if rows.is_empty() { null } else { measure(rows) }
  Ok(WorkloadRead(provenance: observe_model.PROVENANCE, fromMs: from_ms, toMs: requested.toMs, requestedFromMs: requested.fromMs, by: query.by, sampled:, totals:, groups: listed, groupCount: groups.len(), releases:, releaseCount: release_entries.len()))
}
