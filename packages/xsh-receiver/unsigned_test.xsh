use fixture
use routes
use storage
use transport

proc clock_now() -> Int { fixture.NOW }

proc exchange(database: Path, request: transport.Request) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, null, clock_now)
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc post_ingest(database: Path, body: Bytes) -> Result[transport.Response, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body:)
  exchange(database, request)
}

proc get_history(database: Path) -> Result[transport.Response, Error] {
  let target = f"/api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary"
  let request = transport.Request(method: "GET", target:, authorization: null, content_type: null, encoding: null, gateway_secret: null, tailnet_identity: null, body: b"")
  exchange_identity(database, request)
}

proc exchange_identity(database: Path, request: transport.Request) -> Result[transport.Response, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let result = routes.handle(request, db, "user:synthetic", clock_now)
    match result {
      Ok(response) => response
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
  }
}

proc expected_snapshot(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/unsigned_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

test high_unsigned_cpu_and_uptime_survive_authenticated_ingest_and_replay {
  let frame = p"packages/xsh-receiver/fixtures/node/unsigned_test/frame.bin".read_bytes()?
  let initial_ack = p"packages/xsh-receiver/fixtures/node/unsigned_test/initial_ack.txt".read_bytes()?
  let replay_ack = p"packages/xsh-receiver/fixtures/node/unsigned_test/replay_ack.txt".read_bytes()?
  let replay2_ack = p"packages/xsh-receiver/fixtures/node/unsigned_test/replay2_ack.txt".read_bytes()?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let first = post_ingest(native, frame)?
      assert first.status == 200
      assert first.body == b"STA2\x02\x02\x00\x00"
      assert first.body == initial_ack
      let reference_first = post_ingest(reference, frame)?
      assert reference_first.status == 200 and reference_first.body == initial_ack
      let native_rows = storage.history(native, fixture.HOST)?
      assert native_rows.len() == 2
      assert native_rows[0].payload == "{\"atMs\":\"1793510400000\",\"cpu\":{\"idle\":\"18446744073709551614\",\"iowait\":\"9223372036854775808\",\"steal\":\"0\",\"system\":\"9223372036854775808\",\"total\":\"18446744073709551614\",\"user\":\"9223372036854775807\"},\"cpuCount\":8,\"mem\":{\"available\":\"4294967296\",\"swapFree\":\"2147483648\",\"swapIn\":\"4096000\",\"swapOut\":\"8192000\",\"swapTotal\":\"2147483648\",\"total\":\"8589934592\"},\"monoMs\":\"900000000\",\"seq\":\"900000\",\"uptimeMs\":\"9223372036854775808\"}"
      assert native_rows[1].payload == "{\"atMs\":\"1793510415000\",\"cpu\":{\"idle\":\"18446744073709551615\",\"iowait\":\"9223372036854775809\",\"steal\":\"1\",\"system\":\"9223372036854775809\",\"total\":\"18446744073709551615\",\"user\":\"9223372036854775808\"},\"cpuCount\":8,\"monoMs\":\"900015000\",\"seq\":\"900015\",\"uptimeMs\":\"18446744073709551615\"}"
      let snapshot = fixture.snapshot(native)?
      assert snapshot == expected_snapshot("initial.json")?
      assert fixture.snapshot(reference)? == expected_snapshot("initial.json")?
      let replay = post_ingest(native, frame)?
      assert replay.status == 200
      assert replay.body == b"STA2\x02\x00\x02\x00"
      assert replay.body == replay_ack
      let reference_replay = post_ingest(reference, frame)?
      assert reference_replay.status == 200 and reference_replay.body == replay_ack
      assert fixture.snapshot(native)? == expected_snapshot("replay.json")?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert fixture.snapshot(native)?.samples == snapshot.samples
      # Reopen the XSH-written database and replay through the production path.
      let reopened = post_ingest(native, frame)?
      assert reopened.status == 200 and reopened.body == replay2_ack
      # A second database seeded through the frozen Node frame replays the same way.
      let reverse = post_ingest(reference, frame)?
      assert reverse.status == 200
      assert reverse.body == replay2_ack
      assert fixture.snapshot(native)? == expected_snapshot("replay2.json")?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      let history = get_history(native)?
      assert history.status == 200
      assert history.body == p"packages/xsh-receiver/fixtures/node/unsigned_test/history.bin".read_bytes()?
    }
  }
}

test gpu_in_high_unsigned_frame_matches_node_and_truncation_is_atomic {
  let frame = p"packages/xsh-receiver/fixtures/node/unsigned_test/gpu_frame.bin".read_bytes()?
  let gpu_ack = p"packages/xsh-receiver/fixtures/node/unsigned_test/gpu_ack.txt".read_bytes()?
  with native_root = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(native_root)?
    let before = fixture.snapshot(native)?
    let refused = post_ingest(native, frame[..frame.len() - 1])?
    assert refused.status == 400
    assert fixture.snapshot(native)? == before
    let reply = post_ingest(native, frame)?
    assert reply.status == 200
    assert reply.body == b"STA2\x02\x02\x00\x00"
    assert reply.body == gpu_ack
    assert fixture.snapshot(native)? == expected_snapshot("gpu.json")?
  }
}
