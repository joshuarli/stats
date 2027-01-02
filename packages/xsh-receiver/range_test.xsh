use fixture
use history_window
use routes
use transport

proc clock_shift() -> Int { fixture.NOW + 1234 }

proc exchange(database: Path, target: Str, authenticated = true, method = "GET") -> Result[transport.Response, Error] {
  let identity: Str? = if authenticated { "user:synthetic" } else { null }
  let request = transport.Request(method:, target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, identity, clock_shift)
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc populate(database: Path, count: Int, cadence: Int?) {
  let end = fixture.NOW / 15000 * 15000
  let start = end - 21600000
  with db = sqlite.open(database, mode: .ReadWrite)? {
    if let interval = cadence {
      let settings = f"""{{"profile":"persistent","sampleIntervalMs":{interval},"uploadIntervalMs":300000,"requestTimeoutMs":10000,"maxQueueSamples":120,"families":["cpu"]}}"""
      let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [settings, fixture.HOST])?
    }
    if count > 0 {
      let _ = db.execute("BEGIN")?
      # Include both endpoints and two rows just outside the requested window.
      for i in range(count + 2) {
        let at = if i == 0 { start - 1 } else if i == count + 1 { end + 1 } else if count == 1 { start } else { start + (i - 1) * 21600000 / (count - 1) }
        let sample = f"""{{"atMs":"{at}","cpuCount":8,"uptimeMs":"{at}"}}"""
        let delta = if i % 2 == 0 { r"""{"intervalMs":70000,"cpu":{"user":"1","system":"1","idle":"1","total":"3"},"disks":{},"nets":{}}""" } else { r"""{"intervalMs":0,"disks":{},"nets":{}}""" }
        let seq = f"{i}"
        let _ = db.execute("INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) VALUES (?,?,?,?,?,?,?,?,?)", [fixture.HOST, "synthetic", seq, at, fixture.NOW, i, 70000, delta, sample])?
      }
      let _ = db.execute("COMMIT")?
    }
  }
}

test six_hour_history_matches_node_for_empty_sparse_and_dense {
  let cadences: List[Int?] = [null, 60000]
  for count in [0, 1, 3, 900, 901, 1801] {
    for cadence in cadences {
      let tag = if cadence == null { "none" } else { f"{cadence}" }
      with root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        populate(database, count, cadence)
        let reference = fp"packages/xsh-receiver/fixtures/node/range_test/six_{count}_{tag}.bin".read_bytes()?
        assert reference.starts_with(b"STC1")
        let actual = fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours)?
        assert actual == reference
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
        let reply = exchange(database, target)?
        assert reply.status == 200 and reply.media == "application/vnd.stats.history.v1"
        assert reply.body == actual
      }
    }
  }
}

test six_hour_rejects_bad_paths_methods_and_unauthorized {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let valid = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, valid, authenticated: false)?.status == 401
    assert exchange(database, valid, method: "POST")?.status == 404
    assert exchange(database, f"/api/v1/hosts/{fixture.HOST}/history?range=12h&kind=summary")?.status == 400
    assert exchange(database, f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=disks")?.status == 200
    let extra = exchange(database, f"{valid}&extra=1")?
    assert extra.status == 200 and extra.body == exchange(database, valid)?.body
    for target in [f"/api/v1/hosts/{fixture.HOST}/extra/history?range=6h&kind=summary", "/api/v1/hosts/invalid/history?range=6h&kind=summary"] {
      assert exchange(database, target)?.status == 404
    }
    let near_epoch = p"packages/xsh-receiver/fixtures/node/range_test/near_epoch.bin".read_bytes()?
    assert near_epoch.starts_with(b"STC1")
    let frame = fixture.read_history(database, fixture.HOST, 21599999, range: .SixHours)?
    assert frame == near_epoch
    assert frame.find(b"\"fromMs\":-15000,\"toMs\":21585000") != null
    assert fixture.read_history(database, fixture.HOST, -1, range: .SixHours) is Err(_)
    assert fixture.read_history(database, "missing", fixture.NOW, range: .SixHours) is Err(_)
  }
}

test six_hour_linux_metrics_and_existing_hour_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    database.write(p"packages/xsh-receiver/fixtures/node/linux-ingested.sqlite".read_bytes()?)
    let ranges: List[history_window.Range] = [.Hour, .SixHours]
    for range in ranges {
      let name = if range == .Hour { "hour" } else { "six" }
      let reference = fp"packages/xsh-receiver/fixtures/node/range_test/linux_{name}.bin".read_bytes()?
      assert reference.starts_with(b"STC1")
      let actual = fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range:)?
      assert actual == reference
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ?", ["{\"gpu\":null}", fixture.HOST])?
    }
    assert fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours) is Err(_)
    let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, target)?.status == 500
  }
}
