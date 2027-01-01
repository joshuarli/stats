##! Two bounded loopback receiver workers contend on one disposable fixture.
use fixture
use node_control
use receiver

const WORKER_ID = "packages/xsh-receiver/contention_test.xsh::serve_worker"

type Count = {n: Int}
enum ReplyStatus { Success, Internal }
type Reply = {status: ReplyStatus, body: Bytes}
type Problem = {code: Str, message: Str}
type ProblemBody = {error: Problem}

# The parent selects this test in two subprocesses. Ordinary suite discovery
# skips it, since only the coordinator supplies a disposable fixture and port.
test serve_worker {
  guard let database_text = e"STATS_CONTENTION_DATABASE" else { test.skip("coordinator-only worker"); return }
  guard let port_text = e"STATS_CONTENTION_PORT" else { fail "missing coordinator port" }
  let database = fp"{database_text}"
  let coordinator_port = port_text as Int
  node_control.validate(database)
  let control = net.connect("127.0.0.1", coordinator_port, timeout: 5s)?
  let listener = net.listen("127.0.0.1", 0)?
  control.send(bytes.from_text(f"{listener.port}\n"), timeout: 5s)
  let connection = listener.accept(timeout: 10s)?
  control.send(b"R", timeout: 5s)
  assert control.recv(1, timeout: 10s)? == b"G"
  receiver.serve(connection, database, "synthetic-gateway", fixture.NOW)
  connection.close()
  listener.close()
  control.close()
}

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

proc wave(database: Path, frame: Bytes) -> Result[List[Reply], Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let executable = process.which("xsht")?
  let module_path = path.absolute(p"packages/xsh-receiver")?.display()
  let tmp = path.absolute(p".work/tmp")?.display()
  let arguments = [executable.display(), "test", "-j", "1", "--exact-id", WORKER_ID]
  let environment = {PATH: e"PATH" ?? "", TMPDIR: tmp, XSH_MODULE_PATH: module_path,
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

test concurrent_receivers_refuse_writer_lock_then_retry_once {
  if system.uname()?.sysname != "Linux" { test.skip("contention proof uses Linux loopback and SQLite") }
  with root = fs.tempdir_in(p".work/tmp")? {
    with oracle = fs.tempdir_in(p".work/tmp")? {
      let database = fixture.setup(root)?
      let reference = fixture.setup(oracle)?
      let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
      let before = fixture.snapshot(database)?
      with lock = sqlite.open(database, mode: .ReadWrite)? {
        lock.begin(mode: .Immediate)
        let blocked = wave(database, frame)?
        assert blocked.len() == 2 and blocked[0].status == .Internal and blocked[1].status == .Internal
        for item in blocked {
          let problem = json.decode(item.body as Str)?.require(ProblemBody)?
          assert problem.error.code == "internal" and problem.error.message == "receiver failed"
        }
        lock.rollback()
      }
      assert fixture.snapshot(database)? == before
      let retries = wave(database, frame)?
      assert retries.len() == 2
      assert retries[0].status == .Success and retries[1].status == .Success
      let accepted = b"STA2\x02\x01\x00\x00"
      let duplicate = b"STA2\x02\x00\x01\x00"
      assert (retries[0].body == accepted and retries[1].body == duplicate) or (retries[0].body == duplicate and retries[1].body == accepted)
      assert node_control.ingest(reference, frame)? == accepted
      assert node_control.ingest(reference, frame)? == duplicate
      with db = sqlite.open(database, mode: .ReadOnly)? {
        let count = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples")?.require(List[Count])?
        assert count.len() == 1 and count[0].n == 1
        assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
      }
      assert fixture.snapshot(database)? == fixture.snapshot(reference)?
      assert node_control.history(database)? == node_control.history(reference)?
    }
  }
}
