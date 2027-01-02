##! Two bounded loopback receiver workers contend on one disposable fixture.
use fixture
use storage
use wire

type Count = {n: Int}
enum ReplyStatus { Success, Internal }
type Reply = {status: ReplyStatus, body: Bytes}
type Problem = {code: Str, message: Str}
type ProblemBody = {error: Problem}

proc read_port(control: TcpConnection) -> Result[Int, Error] {
  var raw = b""
  for _ in range(6) {
    let value = control.recv(1, timeout: 10s)?
    return raw.utf8()?.parse_int() when value == b"\n"
    assert !value.is_empty()
    raw = bytes.concat([raw, value])
  }
  fail "worker sent an invalid port"
}

proc request(frame: Bytes) -> Bytes {
  let header = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {fixture.TOKEN}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {frame.len()}\r\n\r\n"
  bytes.concat([bytes.from_text(header), frame])
}

proc reply(client: TcpConnection) -> Result[Reply, Error] {
  var raw = b""
  var closed = false
  for _ in range(16) {
    let part = client.recv(65536, timeout: 15s)?
    if part.is_empty() { closed = true; break }
    raw = bytes.concat([raw, part])
  }
  client.close()
  assert closed
  guard let end = raw.find(b"\r\n\r\n") else { fail "missing response head" }
  let head = raw[..end]
  let status: ReplyStatus = if head.starts_with(b"HTTP/1.1 200 ") { .Success } else if head.starts_with(b"HTTP/1.1 500 ") { .Internal } else { fail "unexpected response status" }
  Ok(Reply(status:, body: raw[end + 4..]))
}

proc wave(database: Path, frame: Bytes, worker_path: Path) -> Result[List[Reply], Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let executable = process.which("xsh")?
  let module_path = path.absolute(p"packages/xsh-receiver")?.display()
  let tmp = path.absolute(p".work/tmp")?.display()
  let arguments = [executable.display(), worker_path.display()]
  let environment = {PATH: e"PATH" ?? "", TMPDIR: tmp, HOME: tmp, XDG_CACHE_HOME: tmp, XSH_MODULE_PATH: module_path,
    STATS_CONTENTION_DATABASE: database.display(), STATS_CONTENTION_PORT: f"{listener.port}"}
  let first = spawn process.command_argv(executable, arguments, env: environment, env_clear: true) ?
  var first_reaped = false
  defer { if !first_reaped { first.cancel(signal: "KILL", kill_after: 0ms) } }
  let second = spawn process.command_argv(executable, arguments, env: environment, env_clear: true) ?
  var second_reaped = false
  defer { if !second_reaped { second.cancel(signal: "KILL", kill_after: 0ms) } }
  let control_a = listener.accept(timeout: 10s)?
  let control_b = listener.accept(timeout: 10s)?
  let a = net.connect("127.0.0.1", read_port(control_a)?, timeout: 5s)?
  let b = net.connect("127.0.0.1", read_port(control_b)?, timeout: 5s)?
  let bytes_value = request(frame)
  a.send(bytes_value, timeout: 5s)
  b.send(bytes_value, timeout: 5s)
  assert control_a.recv(1, timeout: 10s)? == b"R"
  assert control_b.recv(1, timeout: 10s)? == b"R"
  control_a.send(b"G", timeout: 5s)
  control_b.send(b"G", timeout: 5s)
  let replies = [reply(a)?, reply(b)?]
  control_a.close()
  control_b.close()
  listener.close()
  let finish_a = process.wait_timeout([first], 10s)?
  guard let result_a = finish_a else { fail "first worker did not exit" }
  first_reaped = true
  assert result_a.status.ok
  let finish_b = process.wait_timeout([second], 10s)?
  guard let result_b = finish_b else { fail "second worker did not exit" }
  second_reaped = true
  assert result_b.status.ok
  Ok(replies)
}

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

test concurrent_receivers_refuse_writer_lock_then_retry_once {
  if system.uname()?.sysname != "Linux" { test.skip("contention proof uses Linux loopback and SQLite") }
  with root = fs.tempdir_in(p".work/tmp")? {
    with oracle = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let reference = fixture.setup(oracle)?
      let worker = root.host_path()? / "worker.xsh"
      worker.write(r"""use fixture
use http
use routes
use transport
proc clock_now() -> Int { fixture.NOW }
proc main() {
  guard let database_text = e"STATS_CONTENTION_DATABASE" else { fail "missing contention database" }
  guard let port_text = e"STATS_CONTENTION_PORT" else { fail "missing contention coordinator port" }
  let database = fp"{database_text}"
  let coordinator_port = port_text as Int
  let control = net.connect("127.0.0.1", coordinator_port, timeout: 5s)?
  let listener = net.listen("127.0.0.1", 0)?
  control.send(bytes.from_text(f"{listener.port}\n"), timeout: 5s)?
  let connection = listener.accept(timeout: 10s)?
  control.send(b"R", timeout: 5s)?
  assert control.recv(1, timeout: 10s)? == b"G"
  let wire = http.Wire(tcp: connection, fd: -1)
  let started = time.monotonic()?
  let pending = http.read_head(wire, started + 5000000000, started + 5000000000)?
  let request = http.read_body(wire, pending, http.MAX_BODY, started + 5000000000)?
  let inner = transport.Request(method: request.method, target: request.target, authorization: http.header(request, "authorization"), content_type: http.header(request, "content-type"), encoding: http.header(request, "content-encoding"), gateway_secret: null, tailnet_identity: null, body: request.body, origin: http.header(request, "origin"), request_origin: request.origin, sec_fetch_site: http.header(request, "sec-fetch-site"), if_none_match: http.header(request, "if-none-match"), content_length: if request.too_large { http.MAX_BODY + 1 } else { request.body.len() })
  var response = transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    match routes.handle(inner, db, null, clock_now) {
      Ok(value) => { response = value }
      Err(_) => {}
    }
  }
  let outgoing = http.Response(status: response.status, media: if response.media == "" { null } else { response.media }, body: response.body, headers: [])
  http.write_response(wire, outgoing, request.method)?
  connection.close()
  listener.close()
  control.close()
}
main()
""")
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let before = fixture.snapshot(database)?
      with lock = sqlite.open(database, mode: .ReadWrite)? {
        lock.begin(mode: .Immediate)
        let blocked = wave(database, frame, worker)?
        assert blocked.len() == 2 and blocked[0].status == .Internal and blocked[1].status == .Internal
        for item in blocked {
          let problem = json.decode(item.body as Str)?.require(ProblemBody)?
          assert problem.error.code == "internal" and problem.error.message == "internal error"
        }
        lock.rollback()
      }
      assert fixture.snapshot(database)? == before
      let retries = wave(database, frame, worker)?
      assert retries.len() == 2
      assert retries[0].status == .Success and retries[1].status == .Success
      let accepted = b"STA2\x02\x01\x00\x00"
      let duplicate = b"STA2\x02\x00\x01\x00"
      assert (retries[0].body == accepted and retries[1].body == duplicate) or (retries[0].body == duplicate and retries[1].body == accepted)
      assert native_ingest(reference, frame)? == accepted
      assert native_ingest(reference, frame)? == duplicate
      with db = sqlite.open(database, mode: .ReadOnly)? {
        let count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples")?.require(List[Count])?
        assert count.len() == 1 and count[0].n == 1
        assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
      }
      assert fixture.snapshot(database)? == fixture.snapshot(reference)?
      assert fixture.read_history(database, fixture.HOST, fixture.NOW)? == fixture.read_history(reference, fixture.HOST, fixture.NOW)?
    }
  }
}
