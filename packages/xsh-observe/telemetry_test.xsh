use observe_codec
use observe_model
use observe_schema
use observe_store
use observe_telemetry
use test_support

const T0 = 1793707200000
const H = 3600000
const D = 86400000
const M = 60000

type N = {n: Int}
type Stats = {events: Int, failed: Int, requests: Int, status5xx: Int, duration_sum: Int, request_sum: Int, request_max: Int}

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }

proc make_app_event(index: Int, service: Str = "stats") -> observe_model.ExternalEvent {
  let outcome = if index % 2 == 0 { "ok" } else { "error" }
  let work: Map[Int] = if index % 3 == 0 { {http_status: 503} } else { {} }
  test_support.make_event(f"event-{index}", T0 - H + index, operation: f"operation-{index % 25}", outcome:, duration: 10, service:, release: "release-1", work:)
}

test summary_and_telemetry_aggregate_full_windows {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var batch: List[observe_model.ExternalEvent] = []
    for index in range(6000) { batch += [make_app_event(index)] }
    var offset = 0
    while offset < batch.len() {
      let stop = min_int(offset + 100, batch.len())
      let result = test_support.ingest_events(db, "stats", batch[offset..stop], T0)?
      assert result.ok
      offset += 100
    }
    assert (test_support.ingest_events(db, "other", [make_app_event(0, "other")], T0)?).ok
    let result = observe_telemetry.read_application_telemetry(db, "stats", T0, T0 - H, T0)?
    let totals = result.totals ?? observe_telemetry.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0, requestDurationMsMax: 0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: 0, lastAtMs: 0)
    assert totals.events == 6000 and totals.failed == 3000 and totals.requests == 2000 and totals.status5xx == 2000
    assert totals.durationMsSum == 60000 and totals.requestDurationMsSum == 20000 and totals.requestDurationMsMax == 10
    assert result.operations.len() == 20 and result.moreOperations
    assert result.recent.len() == 50 and result.moreRecent
    assert result.recent[0].eventId == "event-5999"
    var bucket_events = 0
    for bucket in result.buckets { bucket_events += bucket.events ?? 0 }
    assert bucket_events == 6000 and result.buckets.len() <= 121
    assert result.provenance == "application"
    let absent = observe_telemetry.read_application_telemetry(db, "absent", T0, null, null)?
    assert absent.totals == null and absent.buckets.is_empty()
  }
}

test summary_matches_telemetry_totals_and_half_open_window {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let e0 = test_support.make_event("private-request-id", T0 - H, operation: "op", outcome: "ok", duration: 20, service: "stats", work: {http_status: 200})
    let e1 = test_support.make_event("event-1", T0 - H + 1, operation: "op", outcome: "ok", duration: 120, service: "stats")
    let e2 = test_support.make_event("event-2", T0 - H + 2, operation: "op", outcome: "cancelled", duration: 10, service: "stats")
    assert (test_support.ingest_events(db, "stats", [e0, e1, e2], T0)?).ok
    let detail = observe_telemetry.read_application_telemetry(db, "stats", T0, null, null)?
    let summary = observe_telemetry.read_application_summary(db, "stats", T0, null, null)?
    assert summary.totals == detail.totals
    assert summary.buckets.len() == detail.buckets.len() and summary.operations.len() == detail.operations.len()
    let totals = summary.totals ?? observe_telemetry.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0, requestDurationMsMax: 0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: 0, lastAtMs: 0)
    assert totals.cancelled == 1 and totals.requestDurationMsSum == 20 and totals.durationMsSum == 150
    let boundary = observe_telemetry.read_application_telemetry(db, "stats", T0, T0 - H, T0 - H + 2)?
    assert boundary.totals != null and (boundary.totals ?? totals).events == 2
    let end = test_support.make_event("at-end", T0, operation: "op", outcome: "ok", duration: 5, service: "stats")
    assert (test_support.ingest_events(db, "stats", [end], T0)?).ok
    assert (observe_telemetry.read_application_telemetry(db, "stats", T0, T0 - H, T0)?.totals ?? totals).events == 3
  }
}

test summary_keeps_status_boundaries_and_distinct_durations {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let statuses = [99, 100, 199, 200, 299, 300, 399, 400, 499, 500, 599, 600]
    var batch: List[observe_model.ExternalEvent] = []
    for index in range(statuses.len()) {
      batch += [test_support.make_event(f"status-{index}", T0 - H + index, operation: "op", outcome: "ok", duration: index + 1, service: "stats", work: {http_status: statuses[index]})]
    }
    assert (test_support.ingest_events(db, "stats", batch, T0)?).ok
    let result = observe_telemetry.read_application_summary(db, "stats", T0, T0 - H, T0)?
    let totals = result.totals ?? observe_telemetry.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0, requestDurationMsMax: 0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: 0, lastAtMs: 0)
    assert totals.events == 12 and totals.requests == 10 and totals.failed == 0
    assert totals.requestDurationMsSum == 65 and totals.requestDurationMsMax == 11
    assert totals.durationMsSum == 78 and totals.durationMsMax == 12
    assert totals.status2xx == 2 and totals.status3xx == 2 and totals.status4xx == 2 and totals.status5xx == 2
  }
}

test exact_two_hour_window_buckets_and_step_sizes {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T0 - 3 * H
    let to_ms = from_ms + 2 * H
    let failing = [30, 31, 32, 33]
    let minutes = [-1, 0, 1, 2, 29, 30, 31, 32, 33, 34, 119, 120]
    var events: List[observe_model.ExternalEvent] = []
    for minute in minutes {
      for copy in range(2) {
        let at_ms = if minute == -1 { from_ms - 1 } else if minute == 120 { to_ms } else { from_ms + minute * M + 17000 + copy }
        let outcome = if minute in failing { "error" } else { "ok" }
        let work: Map[Int] = if minute in failing { {http_status: 503} } else { {} }
        events += [test_support.make_event(f"m{minute}-{copy}", at_ms, operation: "publish", outcome:, duration: 5, service: "stats", work:)]
      }
    }
    assert (test_support.ingest_events(db, "stats", events, T0)?).ok
    let summary = observe_telemetry.read_application_summary(db, "stats", T0, from_ms, to_ms)?
    assert summary.fromMs == from_ms and summary.toMs == to_ms and summary.stepMs == M
    let expected = [0, 1, 2, 29, 30, 31, 32, 33, 34, 119]
    assert summary.buckets.len() == expected.len()
    for index in range(expected.len()) {
      assert summary.buckets[index].atMs == from_ms + expected[index] * M
    }
    let totals = summary.totals ?? observe_telemetry.ApplicationTotals(events: 0, failed: 0, cancelled: 0, requests: 0, requestDurationMsSum: 0, requestDurationMsMax: 0, status2xx: 0, status3xx: 0, status4xx: 0, status5xx: 0, durationMsSum: 0, durationMsMax: 0, firstAtMs: 0, lastAtMs: 0)
    assert totals.events == 20 and totals.failed == 8
    let failing_buckets = summary.buckets |> where { (.failed ?? 0) > 0 }
    assert failing_buckets.len() == 4
    for bucket in failing_buckets {
      assert (bucket.events ?? 0) == 2 and (bucket.failed ?? 0) == 2 and (bucket.status5xx ?? 0) == 2
    }
    for pair in [[1, M], [2, M], [3, 90000], [6, 180000]] {
      let result = observe_telemetry.read_application_summary(db, "stats", T0, to_ms - pair[0] * H, to_ms)?
      assert result.stepMs == pair[1], f"{pair[0]}h step {result.stepMs}"
    }
  }
}

test application_issue_count_survives_occurrence_removal {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    for index in range(3) {
      let event = test_support.make_event(f"fail-{index}", T0 - H + index, operation: "note.save", outcome: "error", service: "stats", error: observe_model.ExternalError(code: "db.timeout"))
      assert (test_support.ingest_events(db, "stats", [event], T0 - H + index)?).ok
    }
    let _ = db.execute("DELETE FROM observe_occurrences WHERE id IN (SELECT id FROM observe_occurrences ORDER BY observed_at LIMIT 2)")?
    let page = observe_store.list_issues(db, T0, null, null, null, null, null)?
    assert page.items.len() == 1
    let issue = page.items[0]
    assert issue.occurrences == 3 and issue.retainedOccurrences == 1 and issue.countExact
    assert issue.firstAtMs == T0 - H and issue.lastAtMs == T0 - H + 2
  }
}
