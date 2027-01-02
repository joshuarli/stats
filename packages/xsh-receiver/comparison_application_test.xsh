##! Application comparison parity against response bodies recorded from the TypeScript receiver.
use comparison
use observe_codec
use observe_model
use observe_store
use routes
use schema
use transport

const FIXTURE_NOW = 1793515500000

type FixtureService = {name: Str, token_hash: Str, ingest_token_hash: Str?, host_ids: Str, health_url: Str?, unit: Str?, expected_producers: Int?, lifecycle: Str, created_at_ms: Int}
type FixtureDeployment = {service: Str, marker_id: Str, id: Str, at_ms: Int, host_ids: Str, payload: Str}
type FixtureRollup = {host_id: Str, resolution: Str, bucket_ms: Int, coverage_ms: Int, partial: Int, payload: Str}
type FixtureProjectSample = {project: Str, metric: Str, bucket_ms: Int, value: Any}
type FixtureInput = {nowMs: Int, probesServices: Bool, service: FixtureService, deployments: List[FixtureDeployment], rollups: List[FixtureRollup], project_samples: List[FixtureProjectSample]}
type FixtureDoc = {name: Str, input: FixtureInput, application: Any, expected: Any}
type FixtureWindow = {fromMs: Int, toMs: Int}

proc fixture_clock() -> Int { FIXTURE_NOW }

proc seed_fixture(db: SqliteDb, input: FixtureInput) -> Result[Unit, Error] {
  let service = input.service
  let _ = db.execute("INSERT INTO services (name, token_hash, ingest_token_hash, host_ids, health_url, unit, expected_producers, lifecycle, created_at_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", [service.name, service.token_hash, service.ingest_token_hash, service.host_ids, service.health_url, service.unit, service.expected_producers, service.lifecycle, service.created_at_ms])?
  for row in input.deployments {
    let _ = db.execute("INSERT INTO service_deployments (service, marker_id, id, at_ms, host_ids, payload) VALUES (?, ?, ?, ?, ?, ?)", [row.service, row.marker_id, row.id, row.at_ms, row.host_ids, row.payload])?
  }
  for row in input.rollups {
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, ?, ?, ?, ?, ?)", [row.host_id, row.resolution, row.bucket_ms, row.coverage_ms, row.partial, row.payload])?
  }
  Ok(())
}

proc evidence_from_application(application: Any, expected_from: Int, expected_to: Int) -> Result[comparison.ApplicationEvidence, Error] {
  let app_map = application.require(Map[Any])?
  let window = app_map.get("window")?.require(FixtureWindow)?
  if window.fromMs != expected_from or window.toMs != expected_to {
    fail f"reader window mismatch: expected {expected_from}..{expected_to}, got {window.fromMs}..{window.toMs}"
  }
  let mode = app_map.get("mode")?.require(Str)?
  if mode == "no-reader" { return Ok(comparison.NoReader) }
  if mode == "failed" { return Ok(comparison.Failed) }
  if mode != "read" { fail f"unknown application mode {mode}" }
  let read_map = app_map.get("read")?.require(Map[Any])?
  var events: List[observe_store.ExternalEventRecord] = []
  let raw_events = read_map.get("events")?.require(List[Any])?
  for item in raw_events {
    let obj = item.require(Map[Any])?
    let event_id = obj.get("eventId")?.require(Str)?
    let service = obj.get("service")?.require(Str)?
    let received = obj.get("receivedAtMs")?.require(Int)?
    let provenance = obj.get("provenance")?.require(Str)?
    let event_text = json.encode(obj.get("event")?)?
    let event = observe_codec.parse_stored_event(event_text)?
    events += [observe_store.ExternalEventRecord(eventId: event_id, service:, receivedAtMs: received, provenance:, event:, payload: event_text)]
  }
  var frames: List[observe_store.IntervalFrameRecord] = []
  if "frames" in read_map {
    let raw_frames = read_map.get("frames")?.require(List[Any])?
    for item in raw_frames {
      let obj = item.require(Map[Any])?
      let service = obj.get("service")?.require(Str)?
      let received = obj.get("receivedAtMs")?.require(Int)?
      let provenance = obj.get("provenance")?.require(Str)?
      let frame_text = json.encode(obj.get("frame")?)?
      let frame = observe_codec.parse_stored_frame(frame_text)?
      frames += [observe_store.IntervalFrameRecord(service:, receivedAtMs: received, provenance:, frame:, payload: frame_text)]
    }
  }
  var removed: Int? = null
  if "removedThroughMs" in read_map {
    match read_map.get("removedThroughMs")?.require(Int) {
      Ok(value) => { removed = value }
      Err(_) => {}
    }
  }
  let frames_value: List[observe_store.IntervalFrameRecord]? = if frames.is_empty() { null } else { frames }
  let read = observe_store.ExternalRead(events:, removedThroughMs: removed, frames: frames_value)
  Ok(comparison.Read(read))
}

proc read_active_evidence(service: Str, from_ms: Int, to_ms: Int) -> Result[comparison.ApplicationEvidence, Error] {
  let path = p".work/tmp/comparison_application_active.json"
  let raw = json.decode(path.read_text()?)?
  let doc = raw.require(Map[Any])?
  let expected_service = doc.get("service")?.require(Str)?
  if expected_service != service { fail f"reader service mismatch: expected {expected_service}, got {service}" }
  let evidence = evidence_from_application(doc.get("application")?, from_ms, to_ms)?
  let _ = path.write_atomic("{\"service\":\"\",\"application\":{\"mode\":\"no-reader\",\"window\":{\"fromMs\":0,\"toMs\":0}}}")
  Ok(evidence)
}

proc reader_from_active(service: Str, from_ms: Int, to_ms: Int) -> comparison.ApplicationEvidence {
  match read_active_evidence(service, from_ms, to_ms) {
    Ok(evidence) => evidence
    Err(_) => comparison.NoReader
  }
}

proc run_fixture(name: Str, reader: comparison.ApplicationReader?) -> Result[Unit, Error] {
  let path = fp"packages/xsh-receiver/fixtures/comparison_application/{name}.json"
  let fixture = json.decode(path.read_text()?)?.require(FixtureDoc)?
  if reader != null {
    let active_map: Map[Any] = {service: fixture.input.service.name, application: fixture.application}
    let active_text = json.encode(active_map)?
    p".work/tmp/comparison_application_active.json".write_atomic(active_text)?
  }
  with db = sqlite.memory()? {
    schema.initialize(db)?
    seed_fixture(db, fixture.input)?
    let deployments = fixture.input.deployments
    let deployment_id = deployments[deployments.len() - 1].id
    let response = comparison.compare_route(db, fixture.input.service.name, deployment_id, "?window=1h", fixture.input.nowMs, fixture.input.probesServices, reader)?
    if response.status != 200 {
      fail f"{name}: status {response.status}: {response.body.decode_lossy()}"
    }
    let actual = json.decode(response.body.decode_lossy())?
    let actual_text = json.encode(actual)?
    let expected_text = json.encode(fixture.expected)?
    if actual_text != expected_text {
      fail f"{name}: response body mismatch\nactual   {actual_text}\nexpected {expected_text}"
    }
  }
  Ok(())
}

proc run_handle_fixture(name: Str, reader: comparison.ApplicationReader?) -> Result[Unit, Error] {
  let path = fp"packages/xsh-receiver/fixtures/comparison_application/{name}.json"
  let fixture = json.decode(path.read_text()?)?.require(FixtureDoc)?
  if reader != null {
    let active_map: Map[Any] = {service: fixture.input.service.name, application: fixture.application}
    let active_text = json.encode(active_map)?
    p".work/tmp/comparison_application_active.json".write_atomic(active_text)?
  }
  with db = sqlite.memory()? {
    schema.initialize(db)?
    seed_fixture(db, fixture.input)?
    let deployments = fixture.input.deployments
    let deployment_id = deployments[deployments.len() - 1].id
    let target = f"/api/v1/services/{fixture.input.service.name}/deployments/{deployment_id}/comparison?window=1h"
    let request = transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
    let response = routes.handle(request, db, "user:synthetic", fixture_clock, null, null, reader)?
    if response.status != 200 {
      fail f"handle {name}: status {response.status}: {response.body.decode_lossy()}"
    }
    let actual = json.decode(response.body.decode_lossy())?
    let actual_text = json.encode(actual)?
    let expected_text = json.encode(fixture.expected)?
    if actual_text != expected_text {
      fail f"handle {name}: response body mismatch\nactual   {actual_text}\nexpected {expected_text}"
    }
  }
  Ok(())
}

test comparison_application_matches_typescript_bodies {
  run_fixture("legacy-events", reader_from_active)?
  run_fixture("complete-frames-both-sides", reader_from_active)?
  run_fixture("mixed-legacy-and-frames", reader_from_active)?
  run_fixture("frame-gap", reader_from_active)?
  run_fixture("frame-overflow", reader_from_active)?
  run_fixture("truncated-read", reader_from_active)?
  run_fixture("event-read-limit", reader_from_active)?
  run_fixture("observe-store-failure", reader_from_active)?
  run_fixture("fewer-producers-than-expected", reader_from_active)?
  run_fixture("no-data", reader_from_active)?
  run_fixture("no-application-reader", null)?
}

test comparison_route_forwards_application_reader {
  run_handle_fixture("legacy-events", reader_from_active)?
  run_handle_fixture("no-application-reader", null)?
}
