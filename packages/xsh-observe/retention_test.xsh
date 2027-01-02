use observe_codec
use observe_model
use observe_retention
use observe_schema
use observe_store
use observe_telemetry
use test_support

const T0 = 1793707200000
const M = 60000
const H = 3600000
const RET = 604800000
const CLEAN = 1000
const CAP = 50000

type N = {n: Int}
type EventId = {event_id: Str}
type Seq = {sequence: Int}

proc insert_event(db: SqliteDb, id: Str, received_at: Int, event_at: Int, payload: Str = "{}", service: Str = "service") -> Result[Unit, Error] {
  let _ = db.execute("INSERT INTO observe_external_events VALUES (?, ?, ?, ?, ?, ?)", [service, id, received_at, event_at, "application", payload])?
  Ok(())
}

test external_expiry_uses_either_timestamp_and_bounds_backlog {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let now_ms = T0 + RET
    let cutoff = T0
    insert_event(db, "received", cutoff, cutoff + 1)?
    insert_event(db, "event", cutoff + 1, cutoff)?
    insert_event(db, "both", cutoff - 1, cutoff - 1)?
    insert_event(db, "retained", cutoff + 1, cutoff + 1)?
    let first = observe_store.cleanup(db, now_ms)?
    assert first.deleted == 3 and first.evicted == 0 and !first.more
    let rows = sqlite.rows(db, "SELECT event_id FROM observe_external_events")?.require(List[EventId])?
    assert rows.len() == 1 and rows[0].event_id == "retained"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let now_ms = T0 + RET
    let cutoff = T0
    let _ = db.execute("BEGIN")?
    for index in range(CLEAN + 1) { insert_event(db, f"{index}", cutoff, cutoff + 1)? }
    let _ = db.execute("COMMIT")?
    let first = observe_store.cleanup(db, now_ms)?
    assert first.deleted == CLEAN + 1 and first.evicted == 0 and first.more
    assert (observe_store.next_cleanup_at(db, now_ms, first)?) == now_ms
    let count_after = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_external_events")?.require(List[N])?
    assert count_after[0].n == 1
    let second = observe_store.cleanup(db, now_ms)?
    assert second.deleted == 1 and !second.more
    assert (observe_store.next_cleanup_at(db, now_ms, second)?) == now_ms + 3600000
    let last = observe_store.cleanup(db, now_ms + 3600000)?
    let rollups = sqlite.rows(db, "SELECT 1 FROM observe_application_rollups")?
    assert rollups.is_empty()
    assert (observe_store.next_cleanup_at(db, now_ms + 3600000, last)?) == null
  }
}

test next_expiry_considers_both_timestamps_and_interval_floor {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let cutoff = T0
    insert_event(db, "event", cutoff + 10, cutoff + 2)?
    insert_event(db, "received", cutoff + 1, cutoff + 20)?
    let cleaned = observe_store.CleanupResult(deleted: 0, evicted: 0, more: false)
    assert (observe_store.next_cleanup_at(db, T0, cleaned)?) == cutoff + 1 + RET
    assert (observe_store.next_cleanup_at(db, T0 + RET, cleaned)?) == T0 + RET + 3600000
    assert (observe_store.next_cleanup_at(db, T0 + RET + 10, cleaned)?) == T0 + RET + 10 + 3600000
  }
}

test frame_byte_cap_evicts_oldest_frames {
  let sizes = [30 * 1048576, 30 * 1048576, 30 * 1048576, 30 * 1048576]
  let received = T0
  let later = received + 900000 + 1
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    var frames: List[observe_model.IntervalFrame] = []
    for index in range(sizes.len()) {
      frames += [test_support.make_frame("producer", T0 - H, index + 1, T0 + index * 30000, T0 + (index + 1) * 30000, false, 0)]
    }
    let result = observe_store.ingest_external(db, "stuff", [], received, frames, null)?
    assert result.ok
    for index in range(sizes.len()) {
      let _ = db.execute("UPDATE observe_interval_frames SET payload_bytes = ? WHERE sequence = ?", [sizes[index], index + 1])?
    }
    let removed = observe_retention.evict_interval_frames(db, later)?
    assert removed.removed == 1 and !removed.more
    let rows = sqlite.rows(db, "SELECT sequence FROM observe_interval_frames ORDER BY sequence")?.require(List[Seq])?
    assert rows.len() == 3 and rows[0].sequence == 2 and rows[2].sequence == 4
    let again = observe_retention.evict_interval_frames(db, later)?
    assert again.removed == 0 and !again.more
  }
}

test minute_rollups_outlive_raw_rows_and_expire_by_age {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let now_ms = T0 + RET
    let _ = db.execute("WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < ?) INSERT INTO observe_external_events SELECT 'stats', 'e' || i, ?, ?, 'application', json_object('operation', 'op' || i, 'outcome', 'ok', 'durationMs', 1) FROM n", [CLEAN + 1, T0, T0 + 1])?
    assert (observe_store.cleanup(db, now_ms)?).more
    let second = observe_store.cleanup(db, now_ms)?
    assert second.deleted == 1 and !second.more
    let minute_count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 60000")?.require(List[N])?[0].n
    let second_count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 1000")?.require(List[N])?[0].n
    assert minute_count == CLEAN + 1 and second_count == 0
    assert !(observe_store.cleanup(db, now_ms + M)?).more
    assert sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 60000")?.require(List[N])?[0].n == CLEAN + 1
    assert (observe_store.cleanup(db, now_ms + M + 1)?).more
    assert sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 60000")?.require(List[N])?[0].n == 1
    assert !(observe_store.cleanup(db, now_ms + M + 1)?).more
    assert sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_application_rollups WHERE resolution = 60000")?.require(List[N])?[0].n == 0
  }
}

test replay_at_removal_floor_is_refused_whole {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let event = test_support.make_event("first", T0 - RET, operation: "save", service: "stats")
    let second = test_support.make_event("second", T0 - RET + 1, operation: "save", service: "stats")
    let retained = test_support.make_event("retained", T0 - RET - 1, operation: "save", service: "stats")
    let first_ingest = test_support.ingest_events(db, "stats", [event, second, retained], T0 - RET)?
    assert first_ingest.ok
    let _ = db.execute("DELETE FROM observe_external_events WHERE event_id IN ('first', 'second')")?
    let unknown = test_support.make_event("unknown", T0 - RET + 1, operation: "save", service: "stats")
    let newer = test_support.make_event("newer", T0 - RET + 2, operation: "save", service: "stats")
    for batch in [[event], [second], [unknown], [newer, event]] {
      let result = test_support.ingest_events(db, "stats", batch, T0)?
      assert !result.ok and result.code == "expired_event"
    }
    let duplicate = test_support.ingest_events(db, "stats", [retained], T0)?
    assert duplicate.ok and duplicate.accepted == 0 and duplicate.duplicate == 1
    let accepted = test_support.ingest_events(db, "stats", [newer], T0)?
    assert accepted.ok and accepted.accepted == 1 and accepted.duplicate == 0
  }
}

type IdRow = {event_id: Str}
type DrainReport = {evicted: Int, passes: Int}

proc seed_rows(db: SqliteDb, prefix: Str, count: Int, outcome: Str, from_ms: Int, step_ms: Int, received_ms: Int? = null, padding: Int = 0) -> Result[Unit, Error] {
  let query = "WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i + 1 < ?) INSERT INTO observe_external_events SELECT 'stats', ? || '-' || i, COALESCE(?, ? + i * ?), ? + i * ?, 'application', json_object('schemaVersion', 1, 'eventId', ? || '-' || i, 'atMs', ? + i * ?, 'operation', ?, 'outcome', ?, 'durationMs', i % 100, 'work', json_object(), 'release', substr(hex(zeroblob(?)), 1, ?), 'service', 'stats') FROM n"
  let _ = db.execute(query, [count, prefix, received_ms, from_ms, step_ms, from_ms, step_ms, prefix, from_ms, step_ms, prefix, outcome, padding, padding])?
  Ok(())
}

proc remaining_ids(db: SqliteDb, operation: Str) -> Result[List[Int], Error] {
  let rows = sqlite.rows(db, "SELECT event_id FROM observe_application_projection WHERE operation = ? ORDER BY event_at, event_id", [operation])?.require(List[IdRow])?
  var ids: List[Int] = []
  for row in rows {
    let parts = row.event_id.split("-")
    ids += [parts[parts.len() - 1].parse_int_decimal() ?? -1]
  }
  Ok(ids)
}

proc drain_cleanup(db: SqliteDb, now_ms: Int) -> Result[DrainReport, Error] {
  var passes = 1
  var evicted = 0
  while true {
    let result = observe_store.cleanup(db, now_ms)?
    assert result.evicted <= observe_model.CAP_EVICTIONS_PER_PASS
    evicted += result.evicted
    if !result.more { return Ok(DrainReport(evicted:, passes:)) }
    assert (observe_store.next_cleanup_at(db, now_ms, result)?) == now_ms
    passes += 1
  }
  DrainReport(evicted:, passes:)
}

test row_cap_evicts_failures_beyond_half_then_successes_and_keeps_counts {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = T0 - 24 * H
    seed_rows(db, "failure", 48600, "error", start, 1000)?
    seed_rows(db, "success", 2500, "ok", start + 500, 1000)?
    let before = observe_telemetry.summarize_external_operations(db, "stats", T0, start, T0)?
    assert before.operations.len() == 2
    assert (before.operations[0].events ?? 0) == 48600 and (before.operations[1].events ?? 0) == 2500
    let first = drain_cleanup(db, T0)?
    assert first.evicted == 1100 and first.passes == 5
    let failures = remaining_ids(db, "failure")?
    let successes = remaining_ids(db, "success")?
    assert failures.len() == 47500 and failures[0] == 1100
    assert successes.len() == 2500 and successes[0] == 0
    let after = observe_telemetry.summarize_external_operations(db, "stats", T0, start, T0)?
    assert (after.operations[0].events ?? 0) == 48600 and (after.operations[1].events ?? 0) == 2500
    seed_rows(db, "later", 3000, "error", T0 - 4 * H, 1000)?
    let second = drain_cleanup(db, T0)?
    assert second.evicted == 3000 and second.passes == 12
    let failure2 = remaining_ids(db, "failure")?
    let success2 = remaining_ids(db, "success")?
    let later2 = remaining_ids(db, "later")?
    assert success2.len() == 2500 and success2[0] == 0
    assert failure2.len() == 44500 and failure2[0] == 4100
    assert later2.len() == 3000
    let final = observe_telemetry.summarize_external_operations(db, "stats", T0, start, T0)?
    assert final.operations.len() == 3 and (final.operations[0].events ?? 0) == 48600
  }
}

test byte_cap_evicts_by_payload_size_and_protects_recent_receipts {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let start = T0 - 24 * H
    let padding = 1048576
    seed_rows(db, "old", 4, "ok", start, M, null, padding)?
    seed_rows(db, "late", 60, "ok", start - H, M, T0 - 900000 + 1, padding)?
    seed_rows(db, "fresh", 40, "ok", T0 - M, 1, null, padding)?
    let cleaned = observe_store.cleanup(db, T0)?
    assert cleaned.deleted == 0 and cleaned.evicted == 4 and !cleaned.more
    assert (remaining_ids(db, "old")?).is_empty()
    assert (remaining_ids(db, "late")?).len() == 60
    assert (remaining_ids(db, "fresh")?).len() == 40
    let due = observe_store.next_cleanup_at(db, T0, cleaned)?
    assert due == T0 + 900000
    let second = observe_store.cleanup(db, due ?? T0)?
    assert second.evicted == 5
    let late = remaining_ids(db, "late")?
    assert late.len() == 55 and late[0] == 5
  }
}
