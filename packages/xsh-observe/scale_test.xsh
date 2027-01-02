use observe_codec
use observe_model
use observe_routes
use observe_schema
use test_support

const T0 = 1793707200000
const D = 86400000
const M = 60000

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

proc call(db: SqliteDb, target: Str, service: Str = "tansu") -> Result[observe_routes.RouteResponse, Error] {
  let request = observe_routes.ParsedRequest(method: "GET", path: path_of(target), query: query_of(target)?, content_type: null, content_length: null, body: "")
  let clock = observe_routes.RouteClock(nowMs: T0, monotonic: zero_monotonic)
  let registration = observe_routes.ServiceRegistration(name: service, expectedProducers: null, finite: false)
  observe_routes.handle(request, db, registration, clock)
}

test workload_read_ten_thousand_events_is_fast {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("BEGIN")?
    for index in range(10000) {
      let at_ms = T0 - D + 1 + index * 8
      let event_id = f"scale-workload-{observe_model.pad_number(index, 8)}"
      let outcome = if index % 7 == 0 { "error" } else { "ok" }
      let operation = if index % 2 == 0 { f"op{index % 130}" } else { "boxes.job.native" }
      let host = f"h_{observe_model.pad_number(index % 50, 8)}"
      let event = test_support.make_event(event_id, at_ms, operation: operation, outcome: outcome, duration: index, service: "boxes", release: f"r{index % 20}", host: host, work: {copies: 1})
      let payload = observe_codec.encode_event(event)
      let _ = db.execute("INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES (?, 'boxes', ?, ?, 'application', ?)", [event_id, at_ms + 5000, at_ms, payload])?
    }
    let _ = db.execute("COMMIT")?
    let target = f"/external/workloads?by=host&from={T0 - D}&to={T0}"
    let started = time.monotonic()?
    let response = call(db, target, "boxes")?
    let elapsed = time.monotonic()? - started
    assert response.status == 200, response.body ?? ""
    assert elapsed < 1000000000, f"workload read took {elapsed} ns"
  }
}

test external_response_half_megabyte_is_fast {
  with db = sqlite.memory()? {
    observe_schema.initialize_store(db)?
    let _ = db.execute("BEGIN")?
    for index in range(1000) {
      let at_ms = T0 - 600000 + index * 100
      let event_id = f"external-scale-{observe_model.pad_number(index, 8)}"
      let event = test_support.make_event(event_id, at_ms, operation: "observe.fetch.endpoint.operation.with.long.name", outcome: "ok", duration: 42, service: "tansu", release: "release-2026.11.06-build.0001", work: {bytes: 1200}, instance: ("i".repeat(128)) ?? "", host: ("h".repeat(128)) ?? "")
      let payload = observe_codec.encode_event(event)
      let _ = db.execute("INSERT INTO observe_external_events (event_id, service, received_at, event_at, provenance, payload) VALUES (?, 'tansu', ?, ?, 'application', ?)", [event_id, T0, at_ms, payload])?
    }
    let _ = db.execute("COMMIT")?
    let started = time.monotonic()?
    let response = call(db, "/external?limit=1000")?
    let elapsed = time.monotonic()? - started
    assert response.status == 200, response.body ?? ""
    let bytes = (response.body ?? "").byte_len()
    assert bytes > 500000, f"response was {bytes} bytes"
    assert elapsed < 2000000000, f"external response took {elapsed} ns"
  }
}
