use observe_model
use observe_schema
use observe_store
use observe_telemetry
use test_support

const T0 = 1793707200000
const H = 3600000
const D = 86400000
type N = {n: Int}

pure min_int(left: Int, right: Int) -> Int { if left < right { left } else { right } }

proc make_rollup_event(index: Int) -> observe_model.ExternalEvent {
  let at_ms = T0 - H + (index / 3) * 6731 + (index % 3) * 231 + (index / 3) % 17
  let outcome = if index % 3 == 0 { "cancelled" } else if index % 2 == 0 { "ok" } else { "error" }
  let work: Map[Int] = if index % 4 == 0 { {http_status: 200 + index % 400} } else { {} }
  test_support.make_event(f"e{index}", at_ms, operation: f"op{(index / 3) % 24}", outcome:, duration: index, service: "stats", release: "r", work:)
}

proc operations_value_text(window: observe_store.ExternalOperationsWindow) -> Result[Str, Error] {
  var root: Map[Any] = {fromMs: window.fromMs, toMs: window.toMs, operations: window.operations}
  if let frames = window.frames { root["frames"] = frames }
  Ok(json.encode(root)?)
}

proc check_phase(db: SqliteDb, phase: List[Any], label: Str) -> Result[Unit, Error] {
  for raw in phase {
    let entry = observe_model.map_of(raw) ?? {}
    let from_ms = observe_model.int_of(entry.get("fromMs") ?? null) ?? 0
    let to_ms = observe_model.int_of(entry.get("toMs") ?? null) ?? 0
    let actual_summary = observe_telemetry.read_application_summary(db, "stats", T0, from_ms, to_ms)?
    let expected_summary = entry.get("summary") ?? null
    assert json.encode(json.decode(json.encode(actual_summary)?)?)? == json.encode(expected_summary)?, f"{label} summary {from_ms} {to_ms}"
    let actual_ops = observe_telemetry.summarize_external_operations(db, "stats", T0, from_ms, to_ms)?
    let expected_ops = entry.get("operations") ?? null
    assert json.encode(json.decode(operations_value_text(actual_ops)?)?)? == json.encode(expected_ops)?, f"{label} operations {from_ms} {to_ms}"
  }
  Ok(())
}

## Goldens in fixtures/application-goldens.json were recorded once from the reference
## TypeScript implementation using this exact 540-event scenario, three legacy rows and deletions.
test rollup_summary_and_operations_match_reference_across_deletions {
  let golden = json.decode(p"packages/xsh-observe/fixtures/application-goldens.json".read_text()?)?.require(Map[Any])?
  let before = observe_model.list_of(golden.get("before") ?? null) ?? []
  let after = observe_model.list_of(golden.get("after") ?? null) ?? []
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    for block in range(9) {
      let start = block * 60
      var batch: List[observe_model.ExternalEvent] = []
      for index in range(start, min_int(start + 60, 540)) { batch += [make_rollup_event(index)] }
      assert (test_support.ingest_events(db, "stats", batch, T0)?).ok
    }
    let _ = db.execute("INSERT INTO observe_external_events VALUES ('stats', ?, ?, ?, 'application', ?)", ["legacy-missing-first", T0, T0 - H + 931, "{\"operation\":\"nullable\"}"])?
    let _ = db.execute("INSERT INTO observe_external_events VALUES ('stats', ?, ?, ?, 'application', ?)", ["legacy-known", T0, T0 - H + 731, "{\"operation\":\"nullable\",\"outcome\":\"ok\",\"durationMs\":7,\"work\":{\"http_status\":200}}"])?
    let _ = db.execute("INSERT INTO observe_external_events VALUES ('stats', ?, ?, ?, 'application', ?)", ["legacy-missing-next-second", T0, T0 - H + 2030, "{\"operation\":\"nullable\"}"])?
    check_phase(db, before, "before")?
    let _ = db.execute("CREATE TABLE accepted_events AS SELECT * FROM observe_application_projection")?
    let _ = db.execute("DELETE FROM observe_external_events WHERE event_id IN ('e2', 'e3', 'e5', 'legacy-known')")?
    check_phase(db, after, "after")?
    let summary = observe_telemetry.read_application_summary(db, "stats", T0, T0 - H, T0)?
    assert summary.totals != null
  }
}

test raw_external_events_are_immutable {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    assert (test_support.ingest_events(db, "stats", [make_rollup_event(0)], T0)?).ok
    let result = db.execute("UPDATE observe_external_events SET payload = '{}' WHERE event_id = 'e0'")
    assert result is Err(_)
  }
}

test rollback_of_external_deletion_leaves_projection_and_rollups {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    assert (test_support.ingest_events(db, "stats", [make_rollup_event(0), make_rollup_event(1)], T0)?).ok
    let before = observe_telemetry.read_application_summary(db, "stats", T0, null, null)?
    let _ = db.execute("BEGIN")?
    let _ = db.execute("DELETE FROM observe_external_events")?
    let _ = db.execute("ROLLBACK")?
    let after = observe_telemetry.read_application_summary(db, "stats", T0, null, null)?
    assert json.encode(after)? == json.encode(before)?
  }
}
