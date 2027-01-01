use fixture
use receiver

const GATEWAY = "synthetic-gateway"

type Reply = {head: Bytes, body: Bytes}

proc exchange(database: Path, request: Bytes) -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  client.send(request, timeout: 2s)
  receiver.serve(server, database, GATEWAY, fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  guard let end = output.find(b"\r\n\r\n") else { fail "missing HTTP response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
}

pure post(body: Bytes, token: Str, media: Str) -> Bytes {
  let length = body.len()
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: {media}\r\nContent-Length: {length}\r\n\r\n"
  bytes.concat([bytes.from_text(header), body])
}

pure history_request(extra: Str) -> Bytes {
  bytes.from_text(f"GET /api/v1/hosts/{fixture.HOST}/history?range=1h&kind=summary HTTP/1.1\r\nHost: localhost\r\n{extra}\r\n")
}

test linux_metrics_match_node_through_replay_rollups_and_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let frame = fixture.oracle("linux-frame", reference)?
      let request = post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
      let first = exchange(native, request)?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == fixture.oracle("linux-ingest", reference)?
      let snapshot = fixture.snapshot(native)?
      assert snapshot == fixture.snapshot(reference)?
      assert "900000000" in snapshot.samples and "900015000" in snapshot.samples
      assert "uptimeMs" in snapshot.rollups and "cpuCount" in snapshot.rollups
      assert "load" in snapshot.samples and "load" in snapshot.rollups
      let replay = exchange(native, request)?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == fixture.oracle("linux-replay", reference)?
      assert fixture.snapshot(native)? == fixture.snapshot(reference)?
      assert fixture.snapshot(native)?.samples == snapshot.samples
      let history = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
      assert history.head.starts_with(b"HTTP/1.1 200 ")
      assert history.body == fixture.oracle("history", reference)?
    }
  }
}

test duplicate_linux_samples_refresh_host_facts_without_changing_history {
  with native_root = fs.tempdir_in(p".work/tmp")? {
    with node_root = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(native_root)?
      let reference = fixture.setup(node_root)?
      let frame = fixture.oracle("linux-frame", reference, .Original)?
      let first = exchange(native, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
      assert first.head.starts_with(b"HTTP/1.1 200 ")
      assert first.body == fixture.oracle("linux-ingest", reference, .Original)?
      let snapshot = fixture.snapshot(native)?
      assert snapshot == fixture.snapshot(reference)?
      assert snapshot.systems != "[]"
      let changed = fixture.oracle("linux-frame", reference, .Changed)?
      assert changed != frame
      let replay = exchange(native, post(changed, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
      assert replay.head.starts_with(b"HTTP/1.1 200 ")
      assert replay.body == fixture.oracle("linux-replay", reference, .Changed)?
      let after = fixture.snapshot(native)?
      assert after == fixture.snapshot(reference)?
      assert after.samples == snapshot.samples and after.rollups == snapshot.rollups
      assert "threadripper-replay" in after.systems
      let history = exchange(native, history_request(f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
      assert history.body == fixture.oracle("history", reference)?
    }
  }
}

test node_replays_native_ingest_and_native_replays_node_duplicate {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.head.find(b"\r\nContent-Type: application/vnd.stats.ingest-ack.v2\r\n") != null
    assert reply.head.find(b"Retry-After:") == null
    assert reply.body == b"STA2\x02\x01\x00\x00"
    let _ = fixture.oracle("replay", database)?
  }
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle("seed", database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body == b"STA2\x02\x00\x01\x00"
    with control = fs.tempdir_in(p".work/tmp")? {
      let reference = fixture.setup(control)?
      let _ = fixture.oracle("seed", reference)?
      let _ = fixture.oracle("replay", reference)?
      assert fixture.snapshot(database)? == fixture.snapshot(reference)?
    }
  }
}

test node_replays_native_multi_and_history_matches_node_bytes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/partial-acceptance.stb2".read_bytes()?
    let reply = exchange(database, post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert reply.head.starts_with(b"HTTP/1.1 200 ")
    assert reply.body.hex() == "53544132020200020101808080808080801001"
    let expected = fixture.oracle("history", database)?
    let headers = f"Stats-Gateway-Secret: {GATEWAY}\r\nStats-Tailnet-Identity: user:synthetic\r\n"
    let actual = exchange(database, history_request(headers))?
    assert actual.head.starts_with(b"HTTP/1.1 200 ")
    assert actual.body == expected
    let _ = fixture.oracle("replay-multi", database)?
  }
}

test seventh_request_matches_the_host_rate_limit_without_another_charge {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let request = post(frame, fixture.TOKEN, "application/vnd.stats.ingest.v2")
    for _ in range(6) {
      let reply = exchange(database, request)?
      assert reply.head.starts_with(b"HTTP/1.1 200 ")
      assert reply.head.find(b"Retry-After:") == null
    }
    let before = fixture.snapshot(database)?
    let refused = exchange(database, request)?
    assert refused.head.starts_with(b"HTTP/1.1 429 ")
    assert refused.head.find(b"\r\nRetry-After: 60\r\n") != null
    assert refused.body == bytes.from_text(json.encode({error: {code: "rate_limited", message: "host request rate exceeded"}})?)
    assert fixture.snapshot(database)? == before
  }
}

test unauthorized_and_invalid_requests_leave_database_untouched {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let unauthenticated = exchange(database, history_request(""))?
    assert unauthenticated.head.starts_with(b"HTTP/1.1 401 ")
    let crossed = exchange(database, history_request(f"Authorization: Bearer {fixture.TOKEN}\r\nStats-Tailnet-Identity: user:synthetic\r\n"))?
    assert crossed.head.starts_with(b"HTTP/1.1 401 ")
    let wrong = exchange(database, post(frame, GATEWAY, "application/vnd.stats.ingest.v2"))?
    assert wrong.head.starts_with(b"HTTP/1.1 401 ")
    let media = exchange(database, post(frame, fixture.TOKEN, "application/json"))?
    assert media.head.starts_with(b"HTTP/1.1 415 ")
    let malformed = exchange(database, post(b"broken", fixture.TOKEN, "application/vnd.stats.ingest.v2"))?
    assert malformed.head.starts_with(b"HTTP/1.1 400 ")
    let oversized = exchange(database, b"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nContent-Length: 65537\r\n\r\n")?
    assert oversized.head.starts_with(b"HTTP/1.1 413 ")
    assert fixture.snapshot(database)? == before
  }
}
