use observe_codec
use observe_model
use observe_schema
use observe_store
use observe_workloads
use test_support

const T0 = 1793707200000
const D = 86400000
const H = 3600000
const M = 60000
const A = "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const B = "h_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

pure work_of(duration: Int?) -> Map[Int] {
  if duration == null { {duration_unknown: 1} } else { {copies: 1} }
}

proc insert_event(db: SqliteDb, index: Int, minutes_ago: Int, operation: Str = "boxes.job.native", outcome: Str = "ok", duration: Int? = null, release: Str = "0.5.0", host: Str? = A) -> Result[Unit, Error] {
  let event_id = f"xsh1:{observe_model.pad_number(index, 8)}"
  let at_ms = T0 - minutes_ago * M
  let event = test_support.make_event(event_id, at_ms, operation:, outcome:, duration: duration ?? 0, service: "boxes", release:, work: work_of(duration), host:)
  let payload = observe_codec.encode_event(event)
  let _ = db.execute("INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES (?, 'boxes', ?, ?, 'application', ?)", [event_id, at_ms + 5000, at_ms, payload])?
  Ok(())
}

pure empty_filter() -> observe_workloads.WorkloadFilter {
  observe_workloads.WorkloadFilter(host: null, release: null, backend: null, operation: null, outcome: null)
}

proc read(db: SqliteDb, from_ms: Int?, to_ms: Int?, by: Str, filter: observe_workloads.WorkloadFilter) -> Result[observe_workloads.WorkloadRead, Error] {
  observe_workloads.read_workloads(db, "boxes", T0, observe_workloads.WorkloadQuery(fromMs: from_ms, toMs: to_ms, by:, filter:))
}

test workloads_group_by_every_field_and_separate_unknown_durations {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("BEGIN")?
    for index in range(20) {
      insert_event(db, index + 1, 100 - index, operation: "boxes.job.native", outcome: "ok", duration: (index + 1) * 1000, release: "0.5.0", host: A)?
    }
    insert_event(db, 21, 70, operation: "boxes.job.container", outcome: "failed", duration: 500000, release: "0.4.0", host: B)?
    insert_event(db, 22, 60, operation: "boxes.job.container", outcome: "lost", duration: null, release: "0.5.0", host: B)?
    insert_event(db, 23, 50, operation: "boxes.job.detach", outcome: "lost", duration: null, release: "0.5.0", host: null)?
    insert_event(db, 24, 40, operation: "boxes.env.create", outcome: "ok", duration: 0, release: "0.5.0", host: B)?
    let _ = db.execute("COMMIT")?
    let by_host = read(db, T0 - D, T0, "host", empty_filter())?
    assert by_host.groups.len() == 3
    assert by_host.groups[0].key == A and by_host.groups[0].events == 20
    assert by_host.groups[1].key == B and by_host.groups[1].events == 3
    assert by_host.groups[2].key == null and by_host.groups[2].events == 1
    let d0 = by_host.groups[0].durations
    assert d0.known == 20 and d0.unknown == 0 and d0.medianMs == 10000 and d0.p95Ms == 19000 and d0.maxMs == 20000
    let d1 = by_host.groups[1].durations
    assert d1.known == 2 and d1.unknown == 1 and d1.medianMs == 0 and d1.p95Ms == 500000 and d1.maxMs == 500000
    let d2 = by_host.groups[2].durations
    assert d2.known == 0 and d2.unknown == 1 and d2.medianMs == null and d2.p95Ms == null and d2.maxMs == null
    assert by_host.groups[0].lastReceivedAtMs == T0 - 81 * M + 5000
    assert by_host.groups[1].lastReceivedAtMs == T0 - 40 * M + 5000
    assert by_host.groups[2].lastReceivedAtMs == T0 - 50 * M + 5000
    let totals = by_host.totals ?? observe_workloads.WorkloadMeasures(events: 0, ok: 0, outcomes: [], moreOutcomes: false, durations: d0, firstAtMs: 0, lastAtMs: 0, lastReceivedAtMs: 0)
    assert totals.outcomes.len() == 3
    assert totals.outcomes[0].outcome == "ok" and totals.outcomes[0].events == 21
    assert totals.outcomes[1].outcome == "lost" and totals.outcomes[1].events == 2
    assert totals.outcomes[2].outcome == "failed" and totals.outcomes[2].events == 1
    let backend = read(db, T0 - D, T0, "backend", empty_filter())?
    assert backend.groups.len() == 3 and backend.groups[0].key == "native" and backend.groups[0].events == 20
    assert backend.groups[1].key == "container" and backend.groups[1].events == 2 and backend.groups[2].key == null and backend.groups[2].events == 2
    let release = read(db, T0 - D, T0, "release", empty_filter())?
    assert release.groups.len() == 2 and release.groups[0].key == "0.5.0" and release.groups[0].events == 23
    let any_backend = read(db, T0 - D, T0, "outcome", observe_workloads.WorkloadFilter(host: null, release: null, backend: "any", operation: null, outcome: null))?
    assert any_backend.groups.len() == 3 and any_backend.groups[0].key == "ok" and any_backend.groups[0].events == 20
    let by_op = read(db, T0 - D, T0, "operation", observe_workloads.WorkloadFilter(host: B, release: null, backend: null, operation: null, outcome: "lost"))?
    assert by_op.groups.len() == 1 and by_op.groups[0].key == "boxes.job.container" and by_op.groups[0].events == 1
    let filtered = read(db, T0 - D, T0, "host", observe_workloads.WorkloadFilter(host: null, release: "0.4.0", backend: "container", operation: null, outcome: null))?
    assert filtered.groups.len() == 1 and filtered.groups[0].key == B and filtered.groups[0].events == 1
    let empty = read(db, T0 - D, T0, "host", observe_workloads.WorkloadFilter(host: null, release: "0.3.0", backend: null, operation: null, outcome: null))?
    assert empty.totals == null and empty.groups.is_empty() and empty.groupCount == 0
    let half = read(db, T0 - 50 * M, T0 - 40 * M, "host", empty_filter())?
    assert half.groups.len() == 1 and half.groups[0].key == null and half.groups[0].events == 1
  }
}

test workload_cut_group_list_keeps_totals_across_slices {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let total = observe_workloads.WORKLOAD_SLICE_ROWS * 2 + 7
    let _ = db.execute("BEGIN")?
    for index in range(total) {
      insert_event(db, index + 1, 1 + index / 9, operation: f"op{index % 130}", outcome: "ok", duration: index, release: "0.5.0", host: A)?
    }
    let _ = db.execute("COMMIT")?
    let result = read(db, T0 - D, T0, "operation", empty_filter())?
    assert result.groups.len() == 100 and result.groupCount == 130
    let totals = result.totals ?? observe_workloads.WorkloadMeasures(events: 0, ok: 0, outcomes: [], moreOutcomes: false, durations: result.groups[0].durations, firstAtMs: 0, lastAtMs: 0, lastReceivedAtMs: 0)
    assert totals.events == total and totals.durations.maxMs == total - 1
    assert totals.durations.medianMs == (total + 1) / 2 - 1
    var listed = 0
    for group in result.groups { listed += group.events }
    assert listed < total
  }
}

test workload_window_starts_after_newest_removed_event {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("BEGIN")?
    insert_event(db, 1, 90, duration: 1, host: A)?
    insert_event(db, 2, 60, duration: 2, host: B)?
    insert_event(db, 3, 30, duration: 3, host: A)?
    let _ = db.execute("COMMIT")?
    let _ = db.execute("DELETE FROM observe_external_events WHERE service = 'boxes' AND event_at = ?", [T0 - H])?
    let result = read(db, T0 - D, T0, "host", empty_filter())?
    assert result.requestedFromMs == T0 - D and result.fromMs == T0 - H + 1 and result.toMs == T0
    assert result.groups.len() == 1 and result.groups[0].key == A and result.groups[0].events == 1
  }
}

test workload_groups_sort_ties_preserve_contract_order {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("BEGIN")?
    insert_event(db, 1, 30, outcome: "b", release: "r-old", host: B)?
    insert_event(db, 2, 20, outcome: "b", release: "r-new", host: B)?
    insert_event(db, 3, 10, outcome: "a", release: "r-old", host: A)?
    insert_event(db, 4, 5, outcome: "a", release: "r-new", host: A)?
    let _ = db.execute("COMMIT")?
    let by_host = read(db, T0 - D, T0, "host", empty_filter())?
    assert by_host.groups.len() == 2 and by_host.groups[0].key == A and by_host.groups[1].key == B
    let by_release = read(db, T0 - D, T0, "release", empty_filter())?
    assert by_release.groups.len() == 2 and by_release.groups[0].key == "r-new" and by_release.groups[1].key == "r-old"
    let by_outcome = read(db, T0 - D, T0, "outcome", empty_filter())?
    assert by_outcome.groups.len() == 2 and by_outcome.groups[0].key == "a" and by_outcome.groups[1].key == "b"
    let totals = by_host.totals ?? observe_workloads.WorkloadMeasures(events: 0, ok: 0, outcomes: [], moreOutcomes: false, durations: by_host.groups[0].durations, firstAtMs: 0, lastAtMs: 0, lastReceivedAtMs: 0)
    assert totals.outcomes.len() == 2 and totals.outcomes[0].outcome == "a" and totals.outcomes[1].outcome == "b"
  }
}
