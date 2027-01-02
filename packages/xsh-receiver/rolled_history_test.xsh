use fixture
use history_window
use routes
use storage
use transport
use wire

type Seed = {bucket: Int, payload: Str, resolution: Str}
type SeedTable = {templates: List[Str], rows: List[List[Any]]}

proc clock_now() -> Int { fixture.NOW }
proc clock_next() -> Int { fixture.NOW + 1 }
proc clock_shift() -> Int { fixture.NOW + 1234 }

proc expected_frame(name: Str) -> Result[Bytes, Error] {
  let raw = fp"packages/xsh-receiver/fixtures/node/rolled_history_test/{name}.bin.gz".read_bytes()?
  compression.decompress(raw, .Gzip, max_bytes: 4000000)
}

proc exchange(database: Path, target: Str, clock_name: Str, authenticated = true) -> Result[transport.Response, Error] {
  let identity: Str? = if authenticated { "user:synthetic" } else { null }
  let request = transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = if clock_name == "now" { routes.handle(request, db, identity, clock_now) } else if clock_name == "next" { routes.handle(request, db, identity, clock_next) } else { routes.handle(request, db, identity, clock_shift) }
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc seeds() -> Result[List[Seed], Error] {
  let table = json.decode(p"packages/xsh-receiver/fixtures/node/rolled_history_test/seeds.json".read_text()?)?.require(SeedTable)?
  Ok(collect {
    for item in table.rows {
      fail "invalid seed row" unless item.len() == 3
      let resolution = item[0].require(Str)?
      let bucket = item[1].require(Int)?
      let index = item[2].require(Int)?
      fail "invalid seed template" if index < 0 or index >= table.templates.len()
      let payload = table.templates[index].replace("\"bucketMs\":0", with: f"\"bucketMs\":{bucket}")
      yield Seed(resolution:, bucket:, payload:)
    }
  })
}

proc seed(database: Path, values: List[Seed], cadence: Int?) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    if let interval = cadence {
      let profile = f"""{{"profile":"persistent","sampleIntervalMs":{interval},"uploadIntervalMs":300000,"requestTimeoutMs":10000,"maxQueueSamples":120,"families":["cpu"]}}"""
      let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [profile, fixture.HOST])?
    }
    let _ = db.execute("BEGIN")?
    for value in values {
      let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?,?,?,0,1,?)", [fixture.HOST, value.resolution, value.bucket, value.payload])?
    }
    let hour = fixture.NOW / 3600000 * 3600000
    let _ = db.execute("INSERT INTO rollup_pending_hours (host_id,hour_ms) VALUES (?,?)", [fixture.HOST, hour])?
    let _ = db.execute("COMMIT")?
  }
}

proc dense_range(range: history_window.Range) {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(root)?
    let values = seeds()?
    seed(native, values, null)
    let expected = expected_frame(if range == .Day { "dense_day" } else { "dense_month" })?
    let actual = fixture.read_history(native, fixture.HOST, fixture.NOW, range:, with_devices: true)?
    assert actual == expected, f"dashboard frame differs for {range}"
  }
}

test dense_day_dashboard_history_matches_node_after_hour_finalization {
  let range: history_window.Range = .Day
  dense_range(range)
}
test dense_month_dashboard_history_matches_node_after_hour_finalization {
  let range: history_window.Range = .Month
  dense_range(range)
}

proc rolled_case(range: history_window.Range, cadence: Bool) {
  let values = seeds()?
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(root)?
    let interval = if cadence { 120000 } else { null }
    seed(native, values, interval)
    for tag in ["now", "shift"] {
      let label = if range == .Day { "24h" } else if range == .Week { "7d" } else { "30d" }
      let name = if range == .Day { "day" } else if range == .Week { "week" } else { "month" }
      let mode = if cadence { "cadence" } else { "plain" }
      let expected = expected_frame(f"{name}_{mode}_{tag}")?
      let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
      let actual = exchange(native, target, tag)?
      assert actual.status == 200 and actual.media == "application/vnd.stats.history.v1"
      assert actual.body == expected, f"frame differs: range={label}, clock={tag}, cadence={cadence}"
    }
  }
}

test rolled_day_matches_real_node_through_receiver {
  let range: history_window.Range = .Day
  rolled_case(range, false)
}
test rolled_week_matches_real_node_through_receiver {
  let range: history_window.Range = .Week
  rolled_case(range, false)
}
test rolled_month_matches_real_node_through_receiver {
  let range: history_window.Range = .Month
  rolled_case(range, false)
}
test rolled_day_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Day
  rolled_case(range, true)
}
test rolled_week_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Week
  rolled_case(range, true)
}
test rolled_month_cadence_matches_real_node_through_receiver {
  let range: history_window.Range = .Month
  rolled_case(range, true)
}

test empty_unknown_malformed_and_hour_failure {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(root)?
    let ranges: List[history_window.Range] = [.Day, .Week, .Month]
    for range in ranges {
      let label = if range == .Day { "24h" } else if range == .Week { "7d" } else { "30d" }
      let name = if range == .Day { "day" } else if range == .Week { "week" } else { "month" }
      let expected = expected_frame(f"empty_{name}")?
      let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
      let actual = exchange(native, target, "next")?
      assert actual.status == 200 and actual.body == expected
      assert exchange(native, target, "now", authenticated: false)?.status == 401
    }
    let unknown = "h_ffffffffffffffffffffffffffffffff"
    let expected = expected_frame("missing")?
    let actual = exchange(native, f"/api/v1/hosts/{unknown}/history?range=24h&kind=summary", "now")?
    assert actual.status == 404 and actual.body == expected
    assert exchange(native, f"/api/v1/hosts/{fixture.HOST}/history?range=31d&kind=summary", "now")?.status == 400
    let extra = exchange(native, f"/api/v1/hosts/{fixture.HOST}/history?range=24h&kind=summary&extra=1", "now")?
    assert extra.status == 200 and extra.body == expected_frame("extra")?
    let wrong_path = f"/api/v1/hosts/{fixture.HOST}/other/history?range=7d&kind=summary"
    assert exchange(native, wrong_path, "now")?.status == 404
    let minute = fixture.NOW / 60000 * 60000
    let invalid = f"""{{"v":1,"bucketMs":{minute},"samples":1,"coverageMs":0,"partial":true,"cpu":{{"user":"bad","system":"0","idle":"0","total":"1"}},"gauges":{{}},"psi":{{}},"disks":{{}},"nets":{{}},"filesystems":{{}}}}"""
    with db = sqlite.open(native, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO rollups (host_id,resolution,bucket_ms,coverage_ms,partial,payload) VALUES (?, '1m', ?, 0, 1, ?)", [fixture.HOST, minute, invalid])?
    }
    let bad_target = f"/api/v1/hosts/{fixture.HOST}/history?range=24h&kind=summary"
    assert exchange(native, bad_target, "now")?.status == 500
    with db = sqlite.open(native, mode: .ReadWrite)? {
      let _ = db.execute("DELETE FROM rollups WHERE host_id = ?", [fixture.HOST])?
    }
    let hour = fixture.NOW / 3600000 * 3600000
    with db = sqlite.open(native, mode: .ReadWrite)? {
      let _ = db.execute("INSERT INTO rollup_pending_hours (host_id,hour_ms) VALUES (?,?)", [fixture.HOST, hour])?
      let _ = db.execute("CREATE TRIGGER reject_hour BEFORE DELETE ON rollup_pending_hours BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")?
    }
    let target = f"/api/v1/hosts/{fixture.HOST}/history?range=30d&kind=summary"
    let actual_error = exchange(native, target, "now")?
    assert actual_error.status == 500
    assert actual_error.body == expected_frame("failed")?
    with db = sqlite.open(native, mode: .ReadOnly)? {
      assert sqlite.rows(db, "SELECT hour_ms FROM rollup_pending_hours WHERE host_id = ?", [fixture.HOST])?.len() == 1
    }
  }
}

test maximum_u64_uptime_ingest_to_long_history {
  with root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(root)?
    let now = fixture.NOW
    let frame = p"packages/xsh-receiver/fixtures/node/rolled_history_test/max_frame.bin".read_bytes()?
    let expected_ack = p"packages/xsh-receiver/fixtures/node/rolled_history_test/max_ack.bin".read_bytes()?
    let outcome = storage.ingest(native, fixture.TOKEN, wire.decode(frame)?, now)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == expected_ack
    let ranges: List[history_window.Range] = [.Day, .Month]
    for range in ranges {
      let label = if range == .Day { "24h" } else { "30d" }
      let name = if range == .Day { "max_day" } else { "max_month" }
      let target = f"/api/v1/hosts/{fixture.HOST}/history?range={label}&kind=summary"
      let actual = exchange(native, target, "now")?
      assert actual.status == 200 and actual.body == expected_frame(name)?
    }
  }
}
