use fixture
use routes
use storage
use transport
use wire

type Count = {n: Int}

proc clock_now() -> Int { fixture.NOW }

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

proc routed_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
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

proc count(db: SqliteDb) -> Result[Int, Error] {
  let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples")?.require(List[Count])?
  rows[0].n
}

proc crash_with_wal(database: Path, recovered: Path, xsh: Path) {
  let listener = net.listen("127.0.0.1", 0)?
  let wal = fp"{database}-wal"
  let recovered_wal = fp"{recovered}-wal"
  with reader = sqlite.open(database, mode: .ReadWrite)? {
    let mode = reader.query("PRAGMA journal_mode=WAL")?
    assert mode.rows[0][0] == "wal"
    reader.begin()
    assert count(reader)? == 0
    let main_before = database.read_bytes()?
    let port = f"{listener.port}"
    let script = database.parent() / "wal_writer.xsh"
    script.write(r"""use storage
use wire
cli main(database: Path, ready_port: Int) {
  with anchor = sqlite.open(database, mode: .ReadOnly)? {
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let outcome = storage.ingest(database, "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", wire.decode(frame)?, 1793510460000)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x01\x00\x00"
    let ready = net.connect("127.0.0.1", ready_port, timeout: 5s)?
    ready.send(b"R", timeout: 5s)?
    let _ = ready.recv(1, timeout: 30s)?
    ready.close()
  }
}
""")
    let argv = [xsh.display(), script.display(), "--", database.display(), port]
    let command = process.command_argv(xsh, argv, env: {XSH_MODULE_PATH: "packages/xsh-receiver"})
    let child = spawn command ?
    var reaped = false
    defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
    let ready = listener.accept(timeout: 10s)?
    assert ready.recv(1, timeout: 10s)? == b"R"
    assert count(reader)? == 0
    assert wal.metadata()?.size > 32
    assert database.read_bytes()? == main_before
    process.kill(child.pid, signal: "KILL")
    let result = process.wait_timeout([child], 5s)?
    guard let finished = result else { fail "WAL writer did not exit" }
    reaped = true
    assert finished.status.signaled() and finished.status.signal_number()? == 9
    ready.close()
    # Copy a stable main file and its committed WAL, deliberately excluding shared memory.
    recovered.remove()
    database.copy(to: recovered)
    wal.copy(to: recovered_wal)
    assert recovered.read_bytes()? == main_before
    assert recovered_wal.read_bytes()? == wal.read_bytes()?
    reader.rollback()
  }
}

test committed_wal_recovers_in_alternate_writer_with_snapshot_isolation {
  if system.uname()?.sysname != "Linux" { test.skip("WAL crash proof is qualified on Linux") }
  for alternate in [false, true] {
    with root = fs.tempdir_in(p".work/tmp")? {
      with recovery_root = fs.tempdir_in(p".work/tmp")? {
        with control_root = fs.tempdir_in(p".work/tmp")? {
          let database = fixture.setup(root)?
          let recovered = fixture.setup(recovery_root)?
          let control = fixture.setup(control_root)?
          let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
          assert native_ingest(control, frame)? == b"STA2\x02\x01\x00\x00"
          crash_with_wal(database, recovered, process.which("xsh")?)
          let recovered_shm = fp"{recovered}-shm"
          assert !recovered_shm.exists()?
          let duplicate = if alternate { routed_ingest(recovered, frame)?.hex() } else { native_ingest(recovered, frame)?.hex() }
          assert duplicate == "5354413202000100"
          assert native_ingest(control, frame)?.hex() == duplicate
          assert fixture.snapshot(recovered)? == fixture.snapshot(control)?
          with db = sqlite.open(recovered, mode: .ReadOnly)? {
            assert db.query("PRAGMA journal_mode")?.rows[0][0] == "wal"
            assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
            assert count(db)? == 1
            assert db.query("SELECT window_count FROM hosts")?.rows[0][0] == 2
            assert db.query("SELECT version FROM host_history_versions")?.rows[0][0] == 2
          }
          assert fixture.read_history(recovered, fixture.HOST, fixture.NOW)? == fixture.read_history(control, fixture.HOST, fixture.NOW)?
        }
      }
    }
  }
}
