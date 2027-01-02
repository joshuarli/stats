use observe_codec
use observe_model
use observe_schema
use observe_store
use observe_routes
use test_support

const T0 = 1793966400000

type N = {n: Int}
type ErrorBody = {error: ErrorDetail}
type ErrorDetail = {code: Str, message: Str}

proc zero_monotonic() -> Int { 0 }

proc query_of(target: Str) -> Result[List[observe_routes.QueryParam], Error] {
  let parts = target.split("?")
  if parts.len() < 2 { return Ok([]) }
  var params: List[observe_routes.QueryParam] = []
  for item in parts[1].split("&") {
    if item == "" { continue }
    let kv = item.split("=")
    let key = kv[0].percent_decode(plus_as_space: true) ?? kv[0]
    let value = if kv.len() > 1 { kv[1..].join("=").percent_decode(plus_as_space: true) ?? kv[1..].join("=") } else { "" }
    params += [observe_routes.QueryParam(key:, value:)]
  }
  Ok(params)
}

proc path_of(target: Str) -> Str { target.split("?")[0] }

proc call(db: SqliteDb, target: Str, method: Str = "GET", body: Str = "", content_type: Str? = null, content_length: Int? = null, service: Str = "tansu", expected: Int? = null, finite: Bool = false) -> Result[observe_routes.RouteResponse, Error] {
  let request = observe_routes.ParsedRequest(method:, path: path_of(target), query: query_of(target)?, content_type:, content_length:, body:)
  let clock = observe_routes.RouteClock(nowMs: T0, monotonic: zero_monotonic)
  let registration = observe_routes.ServiceRegistration(name: service, expectedProducers: expected, finite:)
  observe_routes.handle(request, db, registration, clock)
}

proc error_of(response: observe_routes.RouteResponse) -> Result[ErrorDetail, Error] {
  let body = json.decode(response.body ?? "")?.require(ErrorBody)?
  Ok(body.error)
}

test ingest_route_caps_media_query_and_rate_limits {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let golden = p"fixtures/observe-ingest/golden.json".read_text()?
    let wrong_method = call(db, "/ingest/observe/v1/batches", "GET", golden, "application/json")?
    assert wrong_method.status == 405
    let query = call(db, "/ingest/observe/v1/batches?extra=1", "POST", golden, "application/json")?
    assert query.status == 400 and (error_of(query)?).message == "unexpected query parameter extra"
    let media = call(db, "/ingest/observe/v1/batches", "POST", golden, "text/plain")?
    assert media.status == 415 and (error_of(media)?).code == "unsupported_media_type" and (error_of(media)?).message == "application/json required"
    let declared = call(db, "/ingest/observe/v1/batches", "POST", golden, "application/json", observe_model.MAX_BATCH_BYTES + 1)?
    assert declared.status == 413 and (error_of(declared)?).code == "too_large" and (error_of(declared)?).message == "batch exceeds 65536 bytes"
    let oversized = call(db, "/ingest/observe/v1/batches", "POST", "x".repeat(observe_model.MAX_BATCH_BYTES + 1)?, "application/json")?
    assert oversized.status == 413 and (error_of(oversized)?).code == "too_large"
    let malformed = call(db, "/ingest/observe/v1/batches", "POST", "{", "application/json")?
    assert malformed.status == 400 and (error_of(malformed)?).code == "invalid_json"
    let empty = call(db, "/ingest/observe/v1/batches", "POST", "{\"events\":[]}", "application/json")?
    assert empty.status == 400 and (error_of(empty)?).code == "invalid_batch"
    let first = call(db, "/ingest/observe/v1/batches", "POST", golden, "application/json")?
    assert first.status == 202
    let replay = call(db, "/ingest/observe/v1/batches", "POST", golden, "application/json")?
    assert replay.status == 200
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let event = test_support.make_event("rate-event-000000000001", T0 - 1000, service: "tansu")
    let body = "{\"events\":[" + observe_codec.encode_event(event) + "]}"
    for index in range(observe_model.MAX_BATCHES_PER_WINDOW) {
      let response = call(db, "/ingest/observe/v1/batches", "POST", body, "application/json")?
      assert response.status == 202 or response.status == 200, f"{index}: {response.status}"
    }
    let limited = call(db, "/ingest/observe/v1/batches", "POST", body, "application/json")?
    assert limited.status == 429 and (error_of(limited)?).code == "rate_limited" and (error_of(limited)?).message == "too many batches in this minute"
    let other_event = test_support.make_event("rate-other-00000000001", T0 - 1000, service: "usr-memories")
    let other_body = "{\"events\":[" + observe_codec.encode_event(other_event) + "]}"
    let other = call(db, "/ingest/observe/v1/batches", "POST", other_body, "application/json", null, "usr-memories")?
    assert other.status == 202 and other.body == "{\"accepted\":1,\"duplicate\":0}"
  }
}

test frame_conflict_rejects_the_whole_batch {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let frame_text = p"fixtures/observe-ingest/intervals/duplicate-frame.json".read_text()?
    let event = observe_codec.encode_event(test_support.make_event("txn-event-00000000001", T0 - 60000))
    # Build bodies directly from the fixture frame payload.
    let open = "\"events\":[" + event + "]"
    let first_body = frame_text.trim().replace("\"events\":[]", with: open)
    let response = call(db, "/ingest/observe/v1/batches", "POST", first_body, "application/json")?
    assert response.status == 202, response.body ?? ""
    let event2 = observe_codec.encode_event(test_support.make_event("txn-event-00000000002", T0 - 30000))
    let changed = "\"events\":[" + event2 + "]"
    let conflict_body = frame_text.trim().replace("\"events\":[]", with: changed).replace("\"final\":true", with: "\"final\":false")
    let conflict = call(db, "/ingest/observe/v1/batches", "POST", conflict_body, "application/json")?
    assert conflict.status == 409 and (error_of(conflict)?).code == "event_conflict"
    let events = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_external_events")?.require(List[N])?
    let frames = sqlite.rows(db, "SELECT COUNT(*) AS n FROM observe_interval_frames")?.require(List[N])?
    assert events[0].n == 1 and frames[0].n == 1
  }
}

test issue_state_and_query_validation {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let fingerprint = "0d0e4a9e338c4f53ae2f8aad08edcd07c1a2f228f296d2168b1b1b159e4e2f6c"
    let no_media = call(db, f"/issues/{fingerprint}/state", "POST", "{}", null)?
    assert no_media.status == 400 and (error_of(no_media)?).message == "application/json required"
    let big = call(db, f"/issues/{fingerprint}/state", "POST", "x".repeat(257)?, "application/json")?
    assert big.status == 400 and (error_of(big)?).message == "body too large"
    let invalid_json = call(db, f"/issues/{fingerprint}/state", "POST", "{", "application/json")?
    assert invalid_json.status == 400 and (error_of(invalid_json)?).message == "body must be valid JSON"
    let extra = call(db, f"/issues/{fingerprint}/state", "POST", "{\"state\":\"open\",\"x\":1}", "application/json")?
    assert extra.status == 400 and (error_of(extra)?).message == "body must be {\"state\": ...}"
    let missing = call(db, f"/issues/{fingerprint}/state", "POST", "{}", "application/json")?
    assert missing.status == 400 and (error_of(missing)?).message == "state must be open or resolved"
    let bad_state = call(db, f"/issues/{fingerprint}/state", "POST", "{\"state\":\"maybe\"}", "application/json")?
    assert bad_state.status == 400 and (error_of(bad_state)?).message == "state must be open or resolved"
    let unknown = call(db, f"/issues/{fingerprint}/state", "POST", "{\"state\":\"resolved\"}", "application/json")?
    assert unknown.status == 404 and (error_of(unknown)?).code == "not_found" and (error_of(unknown)?).message == "issue not found"
    let state_query = call(db, f"/issues/{fingerprint}/state?x=1", "POST", "{\"state\":\"resolved\"}", "application/json")?
    assert state_query.status == 400 and (error_of(state_query)?).message == "unexpected query parameter x"
    let bad_path = call(db, "/issues/nothex/state", "POST", "{\"state\":\"resolved\"}", "application/json")?
    assert bad_path.status == 405 and (error_of(bad_path)?).message == "method not allowed"
    let post_external = call(db, "/external", "POST")?
    assert post_external.status == 405 and (error_of(post_external)?).message == "method not allowed"
    for target in ["/issues?bad=1", "/issues?limit=0", "/issues?limit=101", "/issues?cursor=bad", "/issues?state=bad", "/issues?introducedIn=bad%20version", "/issues?state=open&state=open"] {
      let response = call(db, target)?
      assert response.status == 400, target
    }
    let bad_issue = call(db, "/issues/bad")?
    assert bad_issue.status == 400 and (error_of(bad_issue)?).message == "invalid issue id"
    let missing_issue = call(db, f"/issues/{fingerprint}")?
    assert missing_issue.status == 404 and (error_of(missing_issue)?).message == "issue not found or expired"
    let bad_occ = call(db, f"/issues/{fingerprint}/occurrences?limit=0")?
    assert bad_occ.status == 400 and (error_of(bad_occ)?).message == "invalid limit"
    let no_route = call(db, "/nope")?
    assert no_route.status == 404 and (error_of(no_route)?).code == "not_found" and (error_of(no_route)?).message == "unknown observe route"
  }
}

test external_filters_validate_queries_and_time_windows {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    for target in [
      "/external?from=bad",
      "/external?from=1&to=1",
      "/external?frames=1",
      "/external?limit=0",
      "/external?limit=5001",
      "/external?limit=10000",
      "/external?extra=1",
      "/external/telemetry?from=bad",
      "/external/telemetry?from=1&from=2",
      "/external/telemetry/summary?to=bad",
      "/external/producers?x=1",
      "/external/incident?from=1",
      "/external/operations?from=bad",
      "/external/operations?limit=5",
      "/external/workloads",
      "/external/workloads?by=trace",
      "/external/workloads?by=host&by=host",
      "/external/workloads?by=host&backend=detach",
      "/external/workloads?by=host&outcome=NOT%20OK",
      "/external/workloads?by=host&instance=x",
      "/external/workloads?by=host&from=soon",
    ] {
      let response = call(db, target)?
      let body_text = response.body ?? ""
      assert response.status == 400, f"{target}: {response.status} {body_text}"
    }
    let summary = call(db, "/external/telemetry/summary")?
    assert summary.status == 200
    let timing = summary.headers.get("Server-Timing") ?? ""
    assert "app-store;dur=" in timing and "app-query;dur=" in timing and "app-issues;dur=" in timing and "app-read;dur=" in timing and "app-encode;dur=" in timing
    let incident = call(db, "/external/incident", "GET", "", null, null, "tansu", 2)?
    let incident_body = json.decode(incident.body ?? "")?.require(Map[Any])?
    assert (incident_body.get("state")?.require(Str)?) == "insufficient-coverage"
    let finite = call(db, "/external/incident", "GET", "", null, null, "tansu", null, true)?
    let finite_body = json.decode(finite.body ?? "")?.require(Map[Any])?
    assert (finite_body.get("state")?.require(Str)?) == "idle"
    let workload_event = test_support.make_event("w1", T0 - 60000, operation: "boxes.job.native", service: "tansu", host: "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    assert (test_support.ingest_events(db, "tansu", [workload_event], T0)?).ok
    let workloads = call(db, f"/external/workloads?by=host&from={T0 - 60000}&to={T0}")?
    assert workloads.status == 200
    let workloads_body = json.decode(workloads.body ?? "")?.require(Map[Any])?
    let groups = observe_model.list_of(workloads_body.get("groups") ?? null) ?? []
    assert groups.len() == 1
    let group = observe_model.map_of(groups[0]) ?? {}
    assert (group.get("key")?.require(Str)?) == "h_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    assert (group.get("events")?.require(Int)?) == 1
  }
}

test duplicate_resend_with_tricky_frames_is_not_conflict {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let raw_frames = [
      "    at Object.Object.keys (/app/src/index.ts:1:2)",
      "    at Foo.bar [as baz] [as q] (/app/src/index.ts:3:4)",
      "    at async async foo (/app/src/index.ts:5:6)",
      "    at Object.async foo (/app/src/index.ts:7:8)",
    ]
    var events: List[observe_model.ExternalEvent] = []
    for index in range(raw_frames.len()) {
      events += [test_support.make_event(f"tricky-frame-{index}", T0 - 60000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"), diagnostics: observe_model.ExternalDiagnostics(version: 1, name: "E", message: "", frames: [raw_frames[index]]))]
    }
    let body = "{\"events\":[" + [observe_codec.encode_event(event) for event in events].join(",") + "]}"
    let first = call(db, "/ingest/observe/v1/batches", "POST", body, "application/json")?
    assert first.status == 202, first.body ?? ""
    let replay = call(db, "/ingest/observe/v1/batches", "POST", body, "application/json")?
    assert replay.status == 200, replay.body ?? ""
    assert replay.body == "{\"accepted\":0,\"duplicate\":4}", replay.body ?? ""
  }
}

test stored_lone_surrogate_reads_and_resend_tolerantly {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let payload = r"""{"schemaVersion":1,"eventId":"surrogate-stored","atMs":1793966340000,"operation":"note.save","outcome":"error","durationMs":42,"work":{"bytes":1},"release":"r1","service":"tansu","error":{"code":"db.timeout"},"diagnostics":{"version":1,"name":"E\ud800","message":"","frames":[]}}"""
    let _ = db.execute("INSERT INTO observe_external_events (service, event_id, received_at, event_at, provenance, payload) VALUES ('tansu', 'surrogate-stored', ?, ?, 'application', ?)", [T0, T0 - 60000, payload])?
    let external = call(db, "/external")?
    assert external.status == 200, external.body ?? ""
    assert "\u{fffd}" in (external.body ?? "")
    let telemetry = call(db, "/external/telemetry")?
    assert telemetry.status == 200, telemetry.body ?? ""
    assert "\u{fffd}" in (telemetry.body ?? "")
    let resend_body = "{\"events\":[" + payload + "]}"
    let resend = call(db, "/ingest/observe/v1/batches", "POST", resend_body, "application/json")?
    assert resend.status == 200, resend.body ?? ""
    assert resend.body == "{\"accepted\":0,\"duplicate\":1}", resend.body ?? ""
  }
}

test stored_occurrence_wide_line_is_accepted {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let event = test_support.make_event("wide-line", T0 - 60000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
    assert (test_support.ingest_events(db, "tansu", [event], T0)?).ok
    let _ = db.execute("UPDATE observe_occurrences SET frames = ?", ["foo\tsrc/a.ts\t10000000000000000000\t10000000000000000000"])?
    let issues = call(db, "/issues")?
    assert issues.status == 200, issues.body ?? ""
    assert "9223372036854775807" in (issues.body ?? "")
  }
}

test internal_failure_returns_err_for_the_server_to_log {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let event = test_support.make_event("bad-frame-internal", T0 - 60000, outcome: "error", error: observe_model.ExternalError(code: "db.timeout"))
    assert (test_support.ingest_events(db, "tansu", [event], T0)?).ok
    let _ = db.execute("UPDATE observe_occurrences SET frames = ?", ["bad"])?
    match call(db, "/issues") {
      Ok(response) => assert false, f"internal failure should be Err, got status {response.status}"
      Err(_) => assert true
    }
  }
}

test incoming_lone_surrogate_batch_is_accepted_route {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let surrogate_body = r"""{"events":[{"schemaVersion":1,"eventId":"surrogate-route","atMs":1793966340000,"operation":"note.save","outcome":"ok","durationMs":1,"work":{},"release":"r1","service":"tansu","diagnostics":{"version":1,"name":"E\ud800\ud83d\ude00\\ud800","message":"","frames":[]}}]}"""
    let accepted = call(db, "/ingest/observe/v1/batches", "POST", surrogate_body, "application/json")?
    assert accepted.status == 202, accepted.body ?? ""
    let read = observe_store.read_external_events(db, "tansu", T0, null, null, null, false)?
    let diagnostics = read.events[0].event.diagnostics ?? observe_model.ExternalDiagnostics(version: 1, name: "", message: "", frames: [])
    assert diagnostics.name == "E\u{fffd}\u{1f600}\\ud800"
  }
}

test bom_prefixed_ingest_body_is_accepted {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let golden = p"fixtures/observe-ingest/golden.json".read_text()?
    let bom = call(db, "/ingest/observe/v1/batches", "POST", "\u{feff}" + golden, "application/json")?
    assert bom.status == 202, bom.body ?? ""
  }
}

test non_string_frame_past_32_returns_400_route {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let frames: List[Any] = [f"    at f{index} (src/a.ts:1:2)" for index in range(32)]
    let bad_frames: List[Any] = frames + [123]
    let diagnostics: Map[Any] = {version: 1, name: "E", message: "", frames: bad_frames}
    let event: Map[Any] = {schemaVersion: 1, eventId: "bad-frame-route", atMs: 1793966340000, operation: "note.save", outcome: "ok", durationMs: 1, work: {}, release: "r1", service: "tansu", diagnostics: diagnostics}
    let body = json.encode({events: [event]})?
    let rejected = call(db, "/ingest/observe/v1/batches", "POST", body, "application/json")?
    assert rejected.status == 400, rejected.body ?? ""
    let detail = error_of(rejected)?
    assert detail.code == "invalid_event"
  }
}

test external_operations_keep_large_frame_duration_sum {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let from_ms = T0 - 120000
    let max = 9007199254740991
    let first = test_support.make_series(release: "r1", operation: "note.save", outcome: "ok", count: 1, kept: 1, duration_sum: max, duration_max: 5, buckets: [[5, 1]])
    let second = test_support.make_series(release: "r2", operation: "note.save", outcome: "ok", count: 1, kept: 1, duration_sum: max, duration_max: 5, buckets: [[5, 1]])
    let frame = test_support.make_frame("p1", from_ms, 1, from_ms, from_ms + 60000, false, recorded: 2, failed: 0, series: [first, second])
    assert (test_support.ingest_events(db, "tansu", [], T0, [frame])?).ok
    let response = call(db, f"/external/operations?from={from_ms}&to={T0}")?
    assert response.status == 200, response.body ?? ""
    let body = observe_model.map_of(json.decode(response.body ?? "") ?? null) ?? {}
    let frames = observe_model.map_of(body.get("frames") ?? null) ?? {}
    let operations = observe_model.list_of(frames.get("operations") ?? null) ?? []
    assert operations.len() == 1
    let operation = observe_model.map_of(operations[0]) ?? {}
    assert (operation.get("durationMsSum")?.require(Int)? ?? 0) == 18014398509481982
  }
}

proc ingest_largest_frames(db: SqliteDb, from_ms: Int, series: List[observe_model.FrameSeries], overflow: observe_model.FrameOverflow) -> Result[Unit, Error] {
  for batch in range(11) {
    let frames: List[observe_model.IntervalFrame] = collect {
      for index in range(100) {
        let max = observe_model.MAX_SAFE_INTEGER
        yield {...test_support.make_frame(f"p{batch}-{index}", from_ms, 1, from_ms, from_ms + 60000, false, recorded: max, failed: max, series:), overflow: overflow}
      }
    }
    let outcome = test_support.ingest_events(db, "tansu", [], T0, frames)?
    assert outcome.ok, outcome.code ?? ""
  }
}

test frame_counts_past_the_exact_range_are_refused_not_fatal {
  let max = observe_model.MAX_SAFE_INTEGER
  let from_ms = T0 - 1200000
  let target = f"/external/operations?from={from_ms}&to={T0}"
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    ingest_largest_frames(db, from_ms, [], observe_model.FrameOverflow(series: 1, count: max, failed: max))?
    let operations = call(db, target)?
    assert operations.status == 400 and error_of(operations)?.message == "application telemetry exceeds exact numeric bounds"
  }
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let series = test_support.make_series(release: "r1", operation: "note.save", outcome: "failed", count: max, kept: 0, duration_sum: max, duration_max: 5, buckets: [[5, max]])
    ingest_largest_frames(db, from_ms, [series], observe_model.FrameOverflow(series: 0, count: 0, failed: 0))?
    for path in [target, "/external/incident"] {
      match call(db, path) {
        Ok(response) => { assert response.status == 400 and error_of(response)?.message == "application telemetry exceeds exact numeric bounds", path }
        Err(problem) => { assert "integer overflow" in problem.message, problem.message }
      }
    }
  }
}
