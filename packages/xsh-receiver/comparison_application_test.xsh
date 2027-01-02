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

proc read_fixture(root: Path, service: Str, from_ms: Int, to_ms: Int) -> Result[comparison.ApplicationEvidence, Error] {
  let fixture = json.read(root)?.require(FixtureDoc)?
  fail f"reader service mismatch: {service}" unless service == fixture.input.service.name
  evidence_from_application(fixture.application, from_ms, to_ms)
}

proc fixture_reader(root: Path, service: Str, now_ms: Int, from_ms: Int, to_ms: Int) -> comparison.ApplicationEvidence {
  match read_fixture(root, service, from_ms, to_ms) {
    Ok(evidence) => evidence
    Err(_) => comparison.NoReader
  }
}

proc assert_fixture(name: Str, application: Bool) -> Result[Unit, Error] {
  let path = fp"packages/xsh-receiver/fixtures/comparison_application/{name}.json"
  let fixture = json.read(path)?.require(FixtureDoc)?
  var reader: comparison.ApplicationReader? = null
  if application { reader = comparison.ApplicationReader(root: path, read: fixture_reader) }
  with db = sqlite.memory()? {
    schema.initialize(db)?
    seed_fixture(db, fixture.input)?
    let deployments = fixture.input.deployments
    let deployment_id = deployments[deployments.len() - 1].id
    let target = f"/api/v1/services/{fixture.input.service.name}/deployments/{deployment_id}/comparison?window=1h"
    let request = transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
    let response = routes.handle(request, db, "user:synthetic", fixture_clock, null, null, reader)?
    assert response.status == 200, f"{name}: {response.body.decode_lossy()}"
    assert json.decode(response.body.decode_lossy())? == fixture.expected, name
  }
}

test application_comparisons_match_recorded_bodies {
  let recorded = ["legacy-events", "complete-frames-both-sides", "mixed-legacy-and-frames", "frame-gap", "frame-overflow", "truncated-read", "event-read-limit", "observe-store-failure", "fewer-producers-than-expected", "no-data"]
  for name in recorded { assert_fixture(name, true)? }
  assert_fixture("no-application-reader", false)?
}
