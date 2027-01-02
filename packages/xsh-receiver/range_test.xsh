use fixture
use history_window
use node_control
use receiver

const SECRET = "synthetic-gateway"
type Reply = {head: Bytes, body: Bytes}

proc exchange(database: Path, target: Str, authenticated = true, method = "GET") -> Result[Reply, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 2s)?
  let server = listener.accept(timeout: 2s)?
  let headers = if authenticated { f"Stats-Gateway-Secret: {SECRET}\r\nStats-Tailnet-Identity: user:synthetic\r\n" } else { "" }
  client.send(bytes.from_text(f"{method} {target} HTTP/1.1\r\nHost: localhost\r\n{headers}\r\n"), timeout: 2s)
  receiver.serve(server, database, SECRET, fixture.NOW + 1234)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 2s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  client.close()
  listener.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response head" }
  Ok(Reply(head: output[..end], body: output[end + 4..]))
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
      with root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        populate(database, count, cadence)
        let reference = node_control.history_response(database, .SixHours, fixture.NOW + 1234)?
        assert reference.status == 200
        assert reference.media == "application/vnd.stats.history.v1"
        let actual = fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours)?
        assert actual == reference.body
        let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
        let reply = exchange(database, target)?
        assert reply.head.starts_with(b"HTTP/1.1 200 ")
        assert reply.head.find(b"\r\nContent-Type: application/vnd.stats.history.v1\r\n") != null
        assert reply.body == actual
      }
    }
  }
}

test six_hour_rejects_bad_paths_methods_and_unauthorized {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let valid = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, valid, authenticated: false)?.head.starts_with(b"HTTP/1.1 401 ")
    assert exchange(database, valid, method: "POST")?.head.starts_with(b"HTTP/1.1 404 ")
    assert exchange(database, f"/api/v1/hosts/{fixture.HOST}/history?range=12h&kind=summary")?.head.starts_with(b"HTTP/1.1 400 ")
    assert exchange(database, f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=disks")?.head.starts_with(b"HTTP/1.1 200 ")
    let extra = exchange(database, f"{valid}&extra=1")?
    assert extra.head.starts_with(b"HTTP/1.1 200 ") and extra.body == exchange(database, valid)?.body
    for target in [f"/api/v1/hosts/{fixture.HOST}/extra/history?range=6h&kind=summary", "/api/v1/hosts/invalid/history?range=6h&kind=summary"] {
      assert exchange(database, target)?.head.starts_with(b"HTTP/1.1 404 ")
    }
    let near_epoch = node_control.history_response(database, .SixHours, 21599999)?
    let frame = fixture.read_history(database, fixture.HOST, 21599999, range: .SixHours)?
    assert near_epoch.status == 200 and near_epoch.media == "application/vnd.stats.history.v1"
    assert frame == near_epoch.body
    assert frame.find(b"\"fromMs\":-15000,\"toMs\":21585000") != null
    assert fixture.read_history(database, fixture.HOST, -1, range: .SixHours) is Err(_)
    assert fixture.read_history(database, "missing", fixture.NOW, range: .SixHours) is Err(_)
  }
}

test six_hour_linux_metrics_and_existing_hour_match_node {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    let ranges: List[history_window.Range] = [.Hour, .SixHours]
    for range in ranges {
      let reference = node_control.history_response(database, range, fixture.NOW + 1234)?
      let actual = fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range:)?
      assert reference.status == 200 and actual == reference.body
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE samples SET payload = ? WHERE host_id = ?", ["{\"gpu\":null}", fixture.HOST])?
    }
    assert fixture.read_history(database, fixture.HOST, fixture.NOW + 1234, range: .SixHours) is Err(_)
    let target = f"/api/v1/hosts/{fixture.HOST}/history?range=6h&kind=summary"
    assert exchange(database, target)?.head.starts_with(b"HTTP/1.1 500 ")
  }
}
