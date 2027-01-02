use fixture
use storage
use wire

const HOST = "h_0123456789abcdef0123456789abcdef"
const NOW = 1793510460000
type HostWindow = {window_start_ms: Int, window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}

test test_v16_aborted_rollup_rolls_back_and_node_accepts_retry {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let before = fixture.snapshot(database)?
    assert before.samples == "[]" and before.versions == "[]" and before.rollups == "[]" and before.pending == "[]"
    with db = sqlite.open(database, mode: .ReadOnly)? {
      let window = sqlite.rows(db, "SELECT window_start_ms, window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?", [HOST])?.require(List[HostWindow])?
      assert window.len() == 1 and window[0].window_start_ms == 0 and window[0].window_count == 0 and window[0].last_received_at_ms == null and window[0].last_rejected_at_ms == null
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let version = db.query("SELECT version FROM schema_version")?
      assert version.rows[0][0] == 16
      let _ = db.execute("CREATE TRIGGER abort_receiver BEFORE INSERT ON rollups WHEN (SELECT COUNT(*) FROM samples) = 1 AND (SELECT window_count FROM hosts WHERE host_id = 'h_0123456789abcdef0123456789abcdef') = 1 AND (SELECT version FROM host_history_versions WHERE host_id = 'h_0123456789abcdef0123456789abcdef') = 1 BEGIN SELECT RAISE(ABORT, 'synthetic rollback'); END")?
    }
    let token = (scratch.host_path()? / "token").read_text()?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let batch = wire.decode(frame)?
    let result = storage.ingest(database, token, batch, NOW)
    if let Err(SqliteError.Constraint {extended_code, ..}) = result {
      assert extended_code == 1811
    } else { test.fail("expected the injected SQLite trigger failure") }
    assert storage.history(database, HOST)?.is_empty()
    assert fixture.snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TRIGGER abort_receiver")?
    }
    let retried = storage.ingest(database, token, batch, NOW)?
    assert retried.accepted == 1 and retried.duplicates == 0 and retried.rejected.is_empty()
    assert storage.history(database, HOST)?.len() == 1
    let duplicate = storage.ingest(database, token, batch, NOW)?
    assert wire.ack(duplicate.accepted, duplicate.duplicates, duplicate.rejected)? == b"STA2\x02\x00\x01\x00"
    assert storage.history(database, HOST)?.len() == 1
    let expected = json.decode(p"packages/xsh-receiver/fixtures/node/restart_test/minimal_retried.json".read_text()?)?.require(fixture.Snapshot)?
    assert fixture.snapshot(database)? == expected
  }
}
