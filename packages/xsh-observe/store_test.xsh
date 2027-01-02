use observe_codec
use observe_failures
use observe_frames
use observe_grouping
use observe_incident
use observe_model
use observe_schema
use observe_store
use observe_telemetry
use test_support

type CountRow = {n: Int}
type EvidenceRow = {producer_id: Str, sampled_out: Int, first_event_at: Int, last_event_at: Int, last_received_at: Int}
type PayloadRow = {payload: Str}
type TextRow = {event_id: Str}
type RemovedRow = {removed_through: Int}
type IssueRow = {fingerprint: Str, name: Str, state: Str, occurrences: Int, retained: Int, exact: Int, first_at: Int, last_at: Int}
type FrameRow = {sequence: Int}
type BytesRow = {bytes: Int}

proc count_table(db: SqliteDb, table: Str) -> Result[Int, Error] {
  let rows = sqlite.rows(db, f"SELECT COUNT(*) AS n FROM {table}")?.require(List[CountRow])?
  Ok(rows[0].n)
}

proc count_events(db: SqliteDb, service: Str = "tansu") -> Result[Int, Error] {
  let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_external_events WHERE service = ?", [service])?.require(List[CountRow])?
  Ok(rows[0].n)
}

pure test_frame(producer: Str, started: Int, sequence: Int, from_ms: Int, to_ms: Int, final: Bool, recorded: Int, failed: Int = 0, count: Int = 0) -> observe_model.IntervalFrame {
  let success = count - failed
  var series: List[observe_model.FrameSeries] = []
  if success > 0 {
    series += [observe_model.FrameSeries(release: "1.0.0", operation: "note.save", outcome: "ok", errorCode: null, count: success, kept: success, durationMsSum: success * 5, durationMsMax: 5, buckets: [[5, success]], work: {})]
  }
  if failed > 0 {
    series += [observe_model.FrameSeries(release: "1.0.0", operation: "note.save", outcome: "error", errorCode: null, count: failed, kept: failed, durationMsSum: failed * 5, durationMsMax: 5, buckets: [[5, failed]], work: {})]
  }
  observe_model.IntervalFrame(schemaVersion: 1, producer: observe_model.FrameProducer(id: producer, startedAtMs: started), sequence:, fromMs: from_ms, toMs: to_ms, final:, totals: observe_model.FrameTotals(recorded:, failed:, invalid: 0, sampledOut: 0, eventsDropped: 0), series:, overflow: observe_model.FrameOverflow(series: 0, count: 0, failed: 0))
}

test ingest_replays_deduplicate_and_conflicts_store_nothing {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let events = [test_support.make_event("event-1", 1793966340000, work: {bytes: 1}), test_support.make_event("event-2", 1793966370000)]
    let first = test_support.ingest_events(db, "tansu", events, 1793966400000)?
    assert first.ok and first.accepted == 2 and first.duplicate == 0
    let replay = test_support.ingest_events(db, "tansu", events, 1793966401000)?
    assert replay.ok and replay.accepted == 0 and replay.duplicate == 2
    let changed = [test_support.make_event("event-1", 1793966340000, duration: 43), events[1]]
    let conflict = test_support.ingest_events(db, "tansu", changed, 1793966402000)?
    assert !conflict.ok and conflict.code == "event_conflict"
    assert (count_events(db)?) == 2
    let read = observe_store.read_external_events(db, "tansu", 1793966401000, null, null, null, true)?
    assert read.events.len() == 2 and read.removedThroughMs == null
    assert read.events[0].provenance == observe_model.PROVENANCE
    assert read.events[0].receivedAtMs == 1793966400000
  }
}

test cleanup_expires_events_and_reopens_removed_ids {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let event = test_support.make_event("event-1", 1793966340000)
    assert (test_support.ingest_events(db, "tansu", [event], 1793966400000)?).ok
    let later = 1793966400000 + observe_model.RETENTION_MS + 1000
    let cleaned = observe_store.cleanup(db, later)?
    assert (count_events(db)?) == 0
    let read = observe_store.read_external_events(db, "tansu", later, null, null, null, true)?
    assert read.events.is_empty() and read.removedThroughMs == event.atMs
    let fresh = test_support.make_event("event-1", later)
    let result = test_support.ingest_events(db, "tansu", [fresh], later)?
    assert result.ok and result.accepted == 1 and result.duplicate == 0
    assert (count_events(db)?) == 1
    let unknown_old = test_support.make_event("unknown-old", event.atMs)
    let refused = test_support.ingest_events(db, "tansu", [unknown_old], later)?
    assert !refused.ok and refused.code == "expired_event"
  }
}

test cleanup_keeps_shared_event_id_for_unexpired_service {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let expired = test_support.make_event("shared-event-id", 1793966400000, service: "service-a")
    let fresh = test_support.make_event("shared-event-id", 1793966400000 + observe_model.RETENTION_MS, service: "service-b")
    assert (test_support.ingest_events(db, "service-a", [expired], 1793966400000)?).ok
    assert (test_support.ingest_events(db, "service-b", [fresh], 1793966400000 + observe_model.RETENTION_MS)?).ok
    let later = 1793966400000 + observe_model.RETENTION_MS + 1000
    let _ = observe_store.cleanup(db, later)?
    let a = observe_store.read_external_events(db, "service-a", later, null, null, null, true)?
    assert a.events.is_empty() and a.removedThroughMs == expired.atMs
    let b = observe_store.read_external_events(db, "service-b", later, null, null, null, true)?
    assert b.events.len() == 1 and b.removedThroughMs == null
  }
}

test application_failures_group_into_issues_and_occurrences {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let at = 1793966400000 - 60000
    let batch = [
      test_support.make_event("fail-1", at, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"), trace: observe_model.ExternalTrace(traceId: "0123456789abcdef0123456789abcdef", spanId: "0123456789abcdef", parentSpanId: null)),
      test_support.make_event("fail-2", at, outcome: "timeout", error: observe_model.ExternalError(code: "db.timeout"), release: "r2"),
      test_support.make_event("fail-3", at, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"), release: "r2"),
      test_support.make_event("fail-4", at, outcome: "error", error: observe_model.ExternalError(code: "quota_exceeded")),
      test_support.make_event("fail-5", at, operation: "note.search", outcome: "error", error: observe_model.ExternalError(code: "db.timeout")),
      test_support.make_event("fail-6", at, outcome: "error"),
      test_support.make_event("ok-1", at),
    ]
    let result = test_support.ingest_events(db, "tansu", batch, 1793966400000)?
    assert result.ok and result.accepted == 7 and result.duplicate == 0
    let replay = test_support.ingest_events(db, "tansu", batch, 1793966400000)?
    assert replay.ok and replay.accepted == 0 and replay.duplicate == 7
    let page = observe_store.list_issues(db, 1793966400000, null, null, null, null, null)?
    assert page.items.len() == 3
    let grouped = (page.items |> where .operation == "note.save" |> where .name == "db.timeout" |> first()) ?? page.items[0]
    assert grouped.occurrences == 3 and grouped.versions == 2 and grouped.firstAtMs == at
    let occurrences = observe_store.issue_occurrences(db, 1793966400000, grouped.fingerprint, null, null)?
    assert occurrences.items.len() == 3
    for occurrence in occurrences.items {
      assert occurrence.source == "application" and occurrence.name == "db.timeout" and occurrence.operation == "note.save"
      assert occurrence.message == null and occurrence.frames.is_empty() and occurrence.atMs == at
    }
    assert (count_table(db, "observe_occurrences")?) == 5
    let resumed = observe_store.set_issue_state(db, 1793966400000, grouped.fingerprint, "resolved")?
    assert resumed
    # A later failure reopens it.
    let later_now = 1793966401000
    let reopened = test_support.ingest_events(db, "tansu", [test_support.make_event("fail-7", later_now, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))], later_now)?
    assert reopened.ok
    let after = observe_store.read_issue(db, later_now, grouped.fingerprint)?
    assert after != null and (after ?? grouped).state == "open" and (after ?? grouped).occurrences == 4
  }
}

test cleanup_expires_occurrences_and_issues {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let at = 1793966400000 - 60000
    let event = test_support.make_event("expiring", at, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
    assert (test_support.ingest_events(db, "tansu", [event], 1793966400000)?).ok
    assert (count_table(db, "observe_issues")?) == 1
    let _ = observe_store.cleanup(db, at + observe_model.RETENTION_MS)?
    assert (count_table(db, "observe_occurrences")?) == 0
    assert (count_table(db, "observe_issues")?) == 0
    assert (count_events(db)?) == 0
  }
}

test diagnostics_are_bounded_and_redacted {
  var long_frames: List[Str] = []
  for _ in range(40) { long_frames += ["    at run (https://example.test/index.js?token=secret:3:5)"] }
  let repeated_name = ("E".repeat(200))?
  let repeated_message = ("secret".repeat(200))?
  let event = test_support.make_event("diag-1", 1793966400000 - 60000, outcome: "error", error: observe_model.ExternalError(code: "note.save"), diagnostics: observe_model.ExternalDiagnostics(version: 1, name: repeated_name, message: repeated_message, frames: long_frames))
  let text = "{\"events\":[" + observe_codec.encode_event(event) + "]}"
  let decoded = observe_codec.decode_batch(text, "tansu", 1793966400000)?
  let diag = decoded.events[0].diagnostics ?? observe_model.ExternalDiagnostics(version: 1, name: "", message: "", frames: [])
  assert diag.name.count_chars() == 128
  assert diag.message == ""
  assert diag.frames.len() == 32
  for frame in diag.frames {
    assert frame.count_chars() <= 512 and !("secret" in frame)
  }
  let bad_event = test_support.make_event("diag-2", 1793966400000 - 60000, diagnostics: observe_model.ExternalDiagnostics(version: 2, name: "E", message: "", frames: []))
  for bad_text in ["{\"events\":[" + observe_codec.encode_event(bad_event) + "]}", "{\"events\":[{\"schemaVersion\":1,\"eventId\":\"x\",\"atMs\":1793966340000,\"operation\":\"note.save\",\"outcome\":\"ok\",\"durationMs\":1,\"work\":{},\"release\":\"r\",\"service\":\"tansu\",\"diagnostics\":null}]}"] {
    let result = observe_codec.decode_batch(bad_text, "tansu", 1793966400000)
    assert result is Err(_)
  }
}

test producer_packages_record_and_cap {
  let t0 = 1793966400000
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let manifest = json.decode(p"fixtures/observe-ingest/manifest.json".read_text()?)?.require(Map[Any])?
    let base = observe_model.map_of(manifest.get("base") ?? null) ?? {}
    var event_map: Map[Any] = {}
    for key in base.keys() { event_map[key] = base.get(key) ?? null }
    event_map["eventId"] = "producer-event-1"
    let golden = p"fixtures/observe-ingest/golden.json".read_text()?
    let batch_text = golden.trim()
    # Append a producer while keeping the golden events.
    let body = batch_text[0..batch_text.count_chars() - 1] + ",\"producer\":{\"name\":\"stats-producer\",\"version\":\"0.4.0\"}}"
    let result = test_support.ingest_batch_text(db, "tansu", body, t0)?
    assert result.ok and result.accepted == 2
    let read = observe_store.read_external_producers(db, "tansu", t0)?
    assert read.producers.len() == 1 and read.producers[0].name == "stats-producer" and read.producers[0].version == "0.4.0" and read.producers[0].lastSeenAtMs == t0
    let older = observe_store.read_external_producers(db, "other", t0)?
    assert older.producers.is_empty()
    # Replaying inside five minutes does not move lastSeenAtMs.
    let again = test_support.ingest_batch_text(db, "tansu", body, t0 + 60000)?
    assert again.ok and again.duplicate == 2
    let after = observe_store.read_external_producers(db, "tansu", t0 + 60000)?
    assert after.producers[0].lastSeenAtMs == t0
    let later = test_support.ingest_batch_text(db, "tansu", body, t0 + 360000)?
    assert later.ok
    let moved = observe_store.read_external_producers(db, "tansu", t0 + 360000)?
    assert moved.producers[0].lastSeenAtMs == t0 + 360000
  }
}

test producer_package_validation_versions_cap_and_expiry {
  let now = 1793966400000
  for bad in [
    "{\"events\":[EVENT],\"producer\":\"stats-producer\"}",
    "{\"events\":[EVENT],\"producer\":[]}",
    "{\"events\":[EVENT],\"producer\":null}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats-producer\"}}",
    "{\"events\":[EVENT],\"producer\":{\"version\":\"0.4.0\"}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats-producer\",\"version\":\"0.4.0\",\"build\":\"x\"}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats producer\",\"version\":\"0.4.0\"}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"\",\"version\":\"0.4.0\"}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats-producer\",\"version\":\"v0.4.0\"}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats-producer\",\"version\":4}}",
    "{\"events\":[EVENT],\"producer\":{\"name\":\"stats-producer\",\"version\":\"1.00000000000000000000000000000000000000000000000000000000000000000\"}}",
  ] {
    let event_text = observe_codec.encode_event(test_support.make_event("bad-1", now - 60000))
    let text = bad.replace("EVENT", with: event_text)
    let result = observe_codec.decode_batch(text, "tansu", now)
    assert result is Err(_), bad
    match result {
      Err(observe_model.DecodeError.Refused {code, ..}) => assert code == "invalid_producer", f"{bad}: {code}"
      Err(_) => assert false, "unexpected refusal"
      Ok(_) => assert false, "unexpected ok"
    }
  }
  let scoped_text = "{\"events\":[" + observe_codec.encode_event(test_support.make_event("scoped-1", now - 60000)) + "],\"producer\":{\"name\":\"@stats/producer\",\"version\":\"0.4.0-rc.1+build.5\"}}"
  let scoped = observe_codec.decode_batch(scoped_text, "tansu", now)?
  assert scoped.producer != null
  let package = scoped.producer ?? observe_model.ProducerPackage(name: "", version: "")
  assert package.name == "@stats/producer" and package.version == "0.4.0-rc.1+build.5"
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    for version in ["0.10.0", "0.9.0", "0.10.0-rc.1", "0.9.10"] {
      let event = test_support.make_event(f"tie-{version}", now - 60000)
      let result = test_support.ingest_events(db, "tansu", [event], now, [], observe_model.ProducerPackage(name: "stats-producer", version: version))?
      assert result.ok
    }
    let read = observe_store.read_external_producers(db, "tansu", now)?
    var versions: List[Str] = []
    for item in read.producers { versions += [item.version] }
    assert versions.len() == 4
    assert versions[0] == "0.10.0" and versions[1] == "0.10.0-rc.1" and versions[2] == "0.9.10" and versions[3] == "0.9.0"
    var later = now
    for index in range(20) {
      later = now + (index + 1) * 1000
      let event = test_support.make_event(f"cap-{index}", later - 60000)
      let result = test_support.ingest_events(db, "tansu", [event], later, [], observe_model.ProducerPackage(name: "stats-producer", version: f"1.0.{index}"))?
      assert result.ok
    }
    let capped = observe_store.read_external_producers(db, "tansu", later)?
    assert capped.producers.len() == 16
    assert capped.producers[0].version == "1.0.19" and capped.producers[15].version == "1.0.4"
    let expired = later + observe_model.RETENTION_MS + 1000
    assert (observe_store.read_external_producers(db, "tansu", expired)?).producers.is_empty()
    let _ = observe_store.cleanup(db, expired)?
    assert (count_table(db, "observe_external_producers")?) == 0
  }
}

test service_stores_isolate_state_and_issues {
  with alpha = sqlite.memory()? {
    with beta = sqlite.memory()? {
      observe_schema.initialize_store(alpha)?
      observe_schema.initialize_store(beta)?
      let event_alpha = test_support.make_event("same", 1793966400000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"), service: "alpha")
      let event_beta = test_support.make_event("same", 1793966400000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"), service: "beta")
      assert (test_support.ingest_events(alpha, "alpha", [event_alpha], 1793966400000 + 1000)?).ok
      assert (test_support.ingest_events(beta, "beta", [event_beta], 1793966400000 + 1000)?).ok
      let alpha_issue = (observe_store.list_issues(alpha, 1793966400000 + 1000, null, null, null, null, null)?).items[0]
      let beta_issue = (observe_store.list_issues(beta, 1793966400000 + 1000, null, null, null, null, null)?).items[0]
      assert alpha_issue.fingerprint != beta_issue.fingerprint
      assert (observe_store.set_issue_state(alpha, 1793966400000 + 2000, alpha_issue.fingerprint, "resolved")?)
      let resolved = observe_store.read_issue(alpha, 1793966400000 + 2000, alpha_issue.fingerprint)?
      assert resolved != null and (resolved ?? alpha_issue).state == "resolved"
      assert !(observe_store.set_issue_state(beta, 1793966400000 + 2000, alpha_issue.fingerprint, "resolved")?)
      assert (observe_store.read_external_events(alpha, "alpha", 1793966400000 + 2000, null, null, null, true)?).events.len() == 1
      assert (observe_store.read_external_events(beta, "beta", 1793966400000 + 2000, null, null, null, true)?).events.len() == 1
      assert (observe_store.read_external_producers(alpha, "alpha", 1793966400000 + 2000)?).producers.is_empty()
      let p_alpha = test_support.ingest_events(alpha, "alpha", [], 1793966400000 + 3000, [], observe_model.ProducerPackage(name: "stats-producer", version: "0.4.0"))?
      assert p_alpha.ok
      assert (observe_store.read_external_producers(alpha, "alpha", 1793966400000 + 3000)?).producers.len() == 1
      assert (observe_store.read_external_producers(beta, "beta", 1793966400000 + 3000)?).producers.is_empty()
      assert (observe_store.list_issues(beta, 1793966400000 + 1000, null, null, null, null, null)?).items.len() == 1
      let _ = observe_store.cleanup(alpha, 1793966400000 + observe_model.RETENTION_MS + 10000)?
      assert (count_table(alpha, "observe_issues")?) == 0
      assert (count_table(beta, "observe_issues")?) == 1
    }
  }
}

test producer_packages_sort_ties_keep_exact_order {
  let now_ms = 1793966400000
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("INSERT INTO observe_external_producers (service, name, version, last_seen_at) VALUES ('tansu', 'beta', '2.0.0', ?)", [now_ms - 1000])?
    let _ = db.execute("INSERT INTO observe_external_producers (service, name, version, last_seen_at) VALUES ('tansu', 'alpha', '2.0.0', ?)", [now_ms - 1000])?
    let _ = db.execute("INSERT INTO observe_external_producers (service, name, version, last_seen_at) VALUES ('tansu', 'aaa', '2.0.0-rc.1', ?)", [now_ms - 1000])?
    let producers = (observe_store.read_external_producers(db, "tansu", now_ms)?).producers
    assert producers.len() == 3
    assert producers[0].name == "alpha" and producers[1].name == "beta" and producers[2].name == "aaa"
  }
}
