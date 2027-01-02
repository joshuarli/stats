use fixture
use routes
use storage
use transport
use wire

# SQLite locks PENDING_BYTE when a writer seeks exclusive access to commit.
const SQLITE_PENDING_BYTE = 1073741824
type PageCount = {page_count: Int}
type PageSize = {page_size: Int}
type CacheSize = {cache_size: Int}

proc clock_now() -> Int { fixture.NOW }

proc exchange(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let request = transport.Request(method: "POST", target: "/ingest/v2/batches", authorization: f"Bearer {fixture.TOKEN}", content_type: "application/vnd.stats.ingest.v2", encoding: null, gateway_secret: null, tailnet_identity: null, body: frame)
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let response = match routes.handle(request, db, null, clock_now) {
      Ok(value) => value
      Err(_) => transport.Response(status: 500, media: "application/json", body: b"{\"error\":{\"code\":\"internal\",\"message\":\"internal error\"}}", retry_after_seconds: null)
    }
    assert response.status == 200
    response.body
  }
}

proc direct_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

proc interrupted(database: Path, xsh: Path) {
  let listener = net.listen("127.0.0.1", 0)?
  let journal = fp"{database}-journal"
  assert !journal.exists()?
  let script = database.parent() / "interrupted_writer.xsh"
  script.write(r"""use storage
use wire
cli main(database: Path, ready_port: Int) {
  let ready = net.connect("127.0.0.1", ready_port, timeout: 5s)?
  ready.send(b"R", timeout: 5s)?
  ready.close()
  let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
  let _ = storage.ingest(database, "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wire.decode(frame)?, 1793510460000)?
  fail "writer committed before interruption"
}
""")
  let argv = [xsh.display(), script.display(), "--", database.display(), f"{listener.port}"]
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

test interrupted_native_ingest_rolls_back_for_both_writers {
  if system.uname()?.sysname != "Linux" { test.skip("SQLite POSIX pending-lock observation requires Linux") }
  for native_first in [true, false] {
    with root = fs.tempdir_in(p".work/tmp")? {
      with control_root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        let control = fixture.setup(control_root)?
        let before = fixture.snapshot(database)?
        interrupted(database, process.which("xsh")?)
        let journal = fp"{database}-journal"
        assert journal.exists()?
        assert fixture.snapshot(database)? == before
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        assert fixture.read_history(database, fixture.HOST, fixture.NOW)? == fixture.read_history(control, fixture.HOST, fixture.NOW)?
        let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
        let reference = direct_ingest(control, frame)?
        assert reference == b"STA2\x02\x01\x00\x00"
        let accepted = if native_first { exchange(database, frame)? } else { direct_ingest(database, frame)? }
        assert accepted == reference
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        let duplicate = if native_first { direct_ingest(database, frame)? } else { exchange(database, frame)? }
        let expected_duplicate = direct_ingest(control, frame)?
        assert duplicate == b"STA2\x02\x00\x01\x00" and duplicate == expected_duplicate
        assert fixture.snapshot(database)? == fixture.snapshot(control)?
        assert fixture.read_history(database, fixture.HOST, fixture.NOW)? == fixture.read_history(control, fixture.HOST, fixture.NOW)?
      }
    }
  }
}
