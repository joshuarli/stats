use alarm_state
use routes
use schema
use transport

const NOW = 1793510460000
const HOUR = 1793509200000

type CreatedHost = {hostId: Str, token: Str}
type LimitCase = {query: Str, expected: Int}

proc clock() -> Int { NOW }

proc call(db: SqliteDb, method: Str, target: Str, body: Bytes = b"", content_type: Str? = null, identity: Str? = "user:synthetic") -> Result[transport.Response, Error] {
  let request = transport.Request(method:, target:, authorization: null, content_type:, encoding: null, gateway_secret: null, tailnet_identity: null, body:)
  routes.handle(request, db, identity, clock)
}

proc error_message(response: transport.Response) -> Result[Str, Error] {
  json.decode(response.body.decode_lossy())?.require(Map[Any])?.get("error")?.require(Map[Any])?.get("message")?.require(Str)
}

proc create_host(db: SqliteDb, name: Str) -> Result[CreatedHost, Error] {
  let response = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text(f"{{\"name\":{json.encode(name)?}}}"), "application/json")?
  assert response.status == 201, response.body.decode_lossy()
  let parsed = json.decode(response.body.decode_lossy())?.require(Map[Any])?
  Ok(CreatedHost(hostId: parsed.get("hostId")?.require(Str)?, token: parsed.get("token")?.require(Str)?))
}

test host_body_validation_and_invalid_utf8 {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let empty = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text("{}"), "application/json")?
    assert empty.status == 400 and error_message(empty)? == "name is required"

    let missing_post = call(db, "POST", "/api/v1/admin/hosts", bytes.from_text(r"""{"name":"x","collection":{}}"""), "application/json")?
    assert missing_post.status == 400
    assert "collection.profile" in error_message(missing_post)?
    let host = create_host(db, "patch-me")?
    let missing_patch = call(db, "PATCH", f"/api/v1/admin/hosts/{host.hostId}", bytes.from_text(r"""{"collection":{}}"""), "application/json")?
    assert missing_patch.status == 400
    assert "collection.profile" in error_message(missing_patch)?

    let bad_create = bytes.from_ints([123, 34, 110, 97, 109, 101, 34, 58, 34, 255, 34, 125])?
    let bad_patch = bytes.from_ints([123, 255, 125])?
    let bad_retire = bytes.from_ints([123, 34, 255, 34, 125])?
    let create = call(db, "POST", "/api/v1/admin/hosts", bad_create, "application/json")?
    assert create.status == 400
    let patch = call(db, "PATCH", f"/api/v1/admin/hosts/{host.hostId}", bad_patch, "application/json")?
    assert patch.status == 400
    let retire = call(db, "POST", f"/api/v1/admin/hosts/{host.hostId}/retire", bad_retire, "application/json")?
    assert retire.status == 400
  }
}

test bad_host_ids_are_not_found {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    for target in ["/api/v1/hosts/h_dead/latest", "/api/v1/hosts/h_dead/system", "/api/v1/hosts/h_dead"] {
      let response = call(db, "GET", target)?
      assert response.status == 404, target
    }
  }
}

test service_create_accepts_null_lifecycle {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = create_host(db, "life")?
    let body = f"{{\"name\":\"web\",\"hostIds\":[{json.encode(host.hostId)?}],\"healthUrl\":\"https://a.example/h\",\"lifecycle\":null}}"
    let response = call(db, "POST", "/api/v1/admin/services", bytes.from_text(body), "application/json")?
    assert response.status == 201, response.body.decode_lossy()
    let stored = sqlite.rows(db, "SELECT lifecycle FROM services WHERE name = 'web'")?.require(List[Map[Any]])?
    assert stored.len() == 1 and stored[0].get("lifecycle")?.require(Str)? == "continuous"
  }
}

test export_limit_and_alarm_time {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let state = dir / ".stats-server-state"
    let _ = state.write(bytes.zero(256)?, mode: 0o600)?
    with db = sqlite.open(dir / "stats.sqlite", mode: .Create)? {
      schema.initialize(db)?
      let _ = alarm_state.write(db, NOW + 600000)?
      for name in ["one", "two", "three"] { let _ = create_host(db, name)? }
      let fenced = call(db, "POST", "/api/v1/admin/objects/installation/maintenance", bytes.from_text(r"""{"fenced":true}"""), "application/json")?
      assert fenced.status == 200, fenced.body.decode_lossy()
      let cases: List[LimitCase] = [LimitCase(query: "limit=1.5", expected: 1), LimitCase(query: "limit=0", expected: 1), LimitCase(query: "limit=-3", expected: 1), LimitCase(query: "limit=", expected: 1), LimitCase(query: "limit=abc", expected: 3), LimitCase(query: "limit=1e1", expected: 3)]
      for item in cases {
        let response = call(db, "GET", f"/api/v1/admin/objects/installation/export/rows?table=hosts&{item.query}")?
        assert response.status == 200, item.query
        let body = json.decode(response.body.decode_lossy())?.require(Map[Any])?
        let rows = body.get("rows")?.require(List[Any])?
        assert rows.len() == item.expected, f"{item.query}: got {rows.len()}, expected {item.expected}"
      }
      let manifest = call(db, "GET", "/api/v1/admin/objects/installation/export/manifest")?
      assert manifest.status == 200
      let parsed = json.decode(manifest.body.decode_lossy())?.require(Map[Any])?
      assert parsed.get("alarmAtMs")?.require(Int)? == NOW + 600000
    }
  }
}

test huge_hour_rollup_does_not_fail_maintenance_fence {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = create_host(db, "mono")?
    let payload = r"""{"v":1,"bucketMs":1793509200000,"samples":4,"coverageMs":9007199254740991,"partial":false,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}"""
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 9007199254740991, 0, ?)", [host.hostId, HOUR, payload])?
    let second = r"""{"v":1,"bucketMs":1793509260000,"samples":1,"coverageMs":5000,"partial":true,"gauges":{},"psi":{},"disks":{},"nets":{},"filesystems":{}}"""
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1m', ?, 5000, 1, ?)", [host.hostId, HOUR + 60000, second])?
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES (?, ?)", [host.hostId, HOUR])?
    let fenced = call(db, "POST", "/api/v1/admin/objects/installation/maintenance", bytes.from_text(r"""{"fenced":true}"""), "application/json")?
    assert fenced.status == 200, fenced.body.decode_lossy()
    let hourly = sqlite.rows(db, "SELECT coverage_ms FROM rollups WHERE host_id = ? AND resolution = '1h'", [host.hostId])?.require(List[Map[Any]])?
    assert hourly.len() == 1 and hourly[0].get("coverage_ms")?.require(Int)? == 9007199254745992
  }
}

test huge_rollup_history_is_served {
  with db = sqlite.memory()? {
    schema.initialize(db)?
    let host = create_host(db, "history")?
    let payload = f"""{{"v":1,"bucketMs":{HOUR},"samples":4,"coverageMs":9007199254759992,"partial":false,"gauges":{{}},"psi":{{}},"disks":{{}},"nets":{{}},"filesystems":{{}}}}"""
    let _ = db.execute("INSERT INTO rollups (host_id, resolution, bucket_ms, coverage_ms, partial, payload) VALUES (?, '1h', ?, 9007199254755992, 0, ?)", [host.hostId, HOUR, payload])?
    for query in ["range=30d&kind=summary", "range=30d&kinds=summary,disks,nets,filesystems"] {
      let response = call(db, "GET", f"/api/v1/hosts/{host.hostId}/history?{query}")?
      assert response.status == 200, f"{query}: {response.status} {response.body.decode_lossy()}"
    }
  }
}

test alarm_state_roundtrip {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let state = dir / ".stats-server-state"
    let _ = state.write(bytes.zero(256)?, mode: 0o600)?
    with db = sqlite.open(dir / "stats.sqlite", mode: .Create)? {
      let _ = alarm_state.write(db, 1234567890123)?
      let reading = alarm_state.read(db)?
      assert reading.known and reading.at_ms == 1234567890123
      let _ = alarm_state.write(db, null)?
      let cleared = alarm_state.read(db)?
      assert cleared.known and cleared.at_ms == null
    }
  }
}
