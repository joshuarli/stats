use fixture
use storage
use wire

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

test node_uncommitted_wal_is_discarded_before_native_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    with recovery_root = fs.tempdir_in(p".work/tmp")? {
      with control_root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        let recovered = fixture.setup(recovery_root)?
        let control = fixture.setup(control_root)?
        let before = fixture.snapshot(database)?
        let directory = root.host_path()?
        let ready = directory / "ready"
        let writer = directory / "wal_writer.xsh"
        writer.write(r"""use fixture
cli main(database: Path, ready: Path) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.query("PRAGMA journal_mode=WAL")?
    let _ = db.execute("PRAGMA cache_size=1")?
    let _ = db.execute("PRAGMA cache_spill=ON")?
    let _ = db.execute("CREATE TABLE crash_spill (data BLOB)")?
    let _ = db.execute("CREATE TRIGGER crash_boundary AFTER INSERT ON samples BEGIN INSERT INTO crash_spill VALUES (zeroblob(131072)); END")?
    let _ = db.query("PRAGMA wal_checkpoint(TRUNCATE)")?
    db.begin(mode: .Immediate)
    let payload = "{\"seq\":\"1\",\"atMs\":\"1793510460000\",\"monoMs\":\"1\",\"cpuCount\":8,\"uptimeMs\":\"1\"}"
    let _ = db.execute("INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) VALUES (?,?,?,?,?,?,?,?,?)", [fixture.HOST, "boot", "1", 1793510460000, 1793510460000, 1, 0, "{}", payload])?
    ready.write("ready")
    time.sleep(60s)
  }
}
""")
        let events = fs.watch([], [ready], 10s)?
        let xsh = process.which("xsh")?
        let command = process.command_argv(xsh, [xsh.display(), writer.display(), database.display(), ready.display()], env_clear: true, env: {PATH: e"PATH" ?? "", XSH_MODULE_PATH: path.absolute(p"packages/xsh-receiver")?.display(), TMPDIR: e"TMPDIR" ?? ".work/tmp", HOME: e"HOME" ?? "", XDG_CACHE_HOME: e"XDG_CACHE_HOME" ?? (e"HOME" ?? "")})
        let child = spawn command ?
        var reaped = false
        defer { if !reaped { child.cancel(signal: "KILL", kill_after: 0ms) } }
        for changed in events {
          assert changed and ready.read_text()? == "ready"
          break
        }
        let wal = fp"{database}-wal"
        let bytes_value = wal.read_bytes()?
        let page_size = bytes.read_be(bytes_value, 4, offset: 8) ?? 0
        assert page_size >= 512 and bytes_value.len() > 32
        let frame_size = page_size + 24
        assert (bytes_value.len() - 32) % frame_size == 0
        let frames = (bytes_value.len() - 32) / frame_size
        assert frames > 0
        for index in range(frames) {
          let offset = 32 + index * frame_size + 4
          assert bytes.read_be(bytes_value, 4, offset:) == 0
        }
        process.kill(child.pid, signal: "KILL")
        let result = process.wait_timeout([child], 5s)?
        guard let finished = result else { fail "paused WAL writer did not exit" }
        reaped = true
        assert finished.status.signaled() and finished.status.signal_number()? == 9
        recovered.remove()
        database.copy(to: recovered)
        wal.copy(to: fp"{recovered}-wal")
        assert !fp"{recovered}-shm".exists()?
        assert fixture.snapshot(recovered)? == before
        with db = sqlite.open(recovered, mode: .ReadWrite)? {
          assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
          assert db.query("SELECT count(*) FROM crash_spill")?.rows[0][0] == 0
          let _ = db.execute("DROP TRIGGER crash_boundary")?
          let _ = db.execute("DROP TABLE crash_spill")?
        }
        let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
        assert native_ingest(recovered, frame)? == b"STA2\x02\x01\x00\x00"
        assert native_ingest(control, frame)? == b"STA2\x02\x01\x00\x00"
        assert native_ingest(recovered, frame)? == b"STA2\x02\x00\x01\x00"
        assert native_ingest(control, frame)? == b"STA2\x02\x00\x01\x00"
        assert fixture.snapshot(recovered)? == fixture.snapshot(control)?
        assert fixture.read_history(recovered, fixture.HOST, fixture.NOW)? == fixture.read_history(control, fixture.HOST, fixture.NOW)?
        with db = sqlite.open(recovered, mode: .ReadOnly)? {
          assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
          assert db.query("SELECT window_count FROM hosts")?.rows[0][0] == 2
          assert db.query("SELECT version FROM host_history_versions")?.rows[0][0] == 2
        }
      }
    }
  }
}
