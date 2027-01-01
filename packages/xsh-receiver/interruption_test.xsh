use fixture
use node_control
use receiver

# SQLite locks PENDING_BYTE when a writer seeks exclusive access to commit.
const SQLITE_PENDING_BYTE = 1073741824
type PageCount = {page_count: Int}
type PageSize = {page_size: Int}
type CacheSize = {cache_size: Int}

proc node_snapshot(database: Path) -> Result[Str, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.argv[1]);
try {
  const tables = ['hosts', 'samples', 'host_history_versions', 'rollups', 'rollup_pending_hours', 'host_system'];
  process.stdout.write(JSON.stringify(tables.map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1, 2`).all())));
} finally { db.close(); }
"""
  run.text node --input-type=module -e $source $database
}

proc exchange(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let listener = net.listen("127.0.0.1", 0)?
  let client = net.connect("127.0.0.1", listener.port, timeout: 5s)?
  let server = listener.accept(timeout: 5s)?
  let token = fixture.TOKEN
  let length = frame.len()
  let headers = f"POST /ingest/v2/batches HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {token}\r\nContent-Type: application/vnd.stats.ingest.v2\r\nContent-Length: {length}\r\n\r\n"
  client.send(bytes.concat([bytes.from_text(headers), frame]), timeout: 5s)
  receiver.serve(server, database, "synthetic-gateway", fixture.NOW)
  server.close()
  var output = b""
  while true {
    let chunk = client.recv(65536, timeout: 5s)?
    break when chunk.is_empty()
    output = bytes.concat([output, chunk])
  }
  client.close()
  guard let end = output.find(b"\r\n\r\n") else { fail "missing response header" }
  fail "unexpected ingest status" unless output.starts_with(b"HTTP/1.1 200 ")
  output[end + 4..]
}

proc interrupted(database: Path, xsh: Path) {
  let listener = net.listen("127.0.0.1", 0)?
  let journal = fp"{database}-journal"
  assert !journal.exists()?
  let argv = [xsh.display(), "packages/xsh-receiver/fixtures/interrupted_writer.xsh", "--", database.display(), f"{listener.port}"]
  let command = process.command_argv(xsh, argv, env: {XSH_MODULE_PATH: "packages/xsh-receiver"})
  with probe = fs.open_file(database, writable: false)? {
    with reader = sqlite.open(database, mode: .ReadOnly)? {
      let mode = reader.query("PRAGMA journal_mode")?
      let pages = sqlite.rows(reader, "PRAGMA page_count")?.require(List[PageCount])?
      let page_size = sqlite.rows(reader, "PRAGMA page_size")?.require(List[PageSize])?
      let cache = sqlite.rows(reader, "PRAGMA cache_size")?.require(List[CacheSize])?
      assert mode.rows[0][0] == "delete"
      assert pages[0].page_count * page_size[0].page_size < 1000000
      assert cache[0].cache_size <= -2000
      reader.begin()
      let snapshot = reader.query("SELECT COUNT(*) FROM hosts")?
      assert snapshot.rows[0][0] == 1
      assert !fs.range_blocked(probe, SQLITE_PENDING_BYTE, 1, .Shared)?
      let child = spawn command ?
      var reaped = false
      defer {
        if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) }
      }
      let ready = listener.accept(timeout: 5s)?
      assert ready.recv(1, timeout: 5s)? == b"R"
      ready.close()
      within 4s {
        while !fs.range_blocked(probe, SQLITE_PENDING_BYTE, 1, .Shared) { time.sleep(2ms) }
      }
      assert journal.metadata()?.size > 0
      process.kill(child.pid, signal: "KILL")
      let result = process.wait_timeout([child], 5s)?
      guard let finished = result else { fail "interrupted writer did not exit" }
      reaped = true
      assert finished.status.signaled() and finished.status.signal_number()? == 9
      reader.rollback()
    }
  }
}

test interrupted_native_ingest_rolls_back_for_both_writers { |ctx|
  if system.uname()?.sysname != "Linux" { test.skip("SQLite POSIX pending-lock observation requires Linux") }
  for native_first in [true, false] {
    with root = fs.tempdir_in(p".work/tmp")? {
      with control_root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        let control = fixture.setup(control_root)?
        let before = fixture.snapshot(database)?
        let node_before = node_snapshot(database)?
        interrupted(database, ctx.xsh_bin)
        let journal = fp"{database}-journal"
        assert journal.exists()?
        if native_first {
          assert fixture.snapshot(database)? == before
          assert node_snapshot(database)? == node_before
        } else {
          assert node_snapshot(database)? == node_before
          assert fixture.snapshot(database)? == before
        }
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        assert node_control.history(database)? == node_control.history(control)?
        let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
        let reference = node_control.ingest(control, frame)?
        assert reference == b"STA2\x02\x01\x00\x00"
        let accepted = if native_first { exchange(database, frame)? } else { node_control.ingest(database, frame)? }
        assert accepted == reference
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        let duplicate = if native_first { node_control.ingest(database, frame)? } else { exchange(database, frame)? }
        let expected_duplicate = node_control.ingest(control, frame)?
        assert duplicate == b"STA2\x02\x00\x01\x00" and duplicate == expected_duplicate
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        assert node_control.history(database)? == node_control.history(control)?
      }
    }
  }
}
