use storage
use wire

const HOST = "h_0123456789abcdef0123456789abcdef"
const NOW = 1793510460000

proc node_snapshot(database: Path) -> Result[Str, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.argv[1], { readOnly: true });
try {
  const tables = ['samples', 'rollups', 'rollup_pending_hours', 'host_history_versions'];
  const rows = tables.map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1, 2`).all());
  const host = db.prepare('SELECT window_start_ms, window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?').get('h_0123456789abcdef0123456789abcdef');
  process.stdout.write(JSON.stringify({ rows, host }));
} finally { db.close(); }
"""
  run.text node --input-type=module -e $source $database
}

test test_v16_aborted_rollup_rolls_back_and_node_accepts_retry {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let dir = scratch.host_path()?
    let database = dir / "stats.sqlite"
    let token_file = dir / "token"
    token_file.write("nft_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", mode: 0o600)
    run node packages/xsh-receiver/oracle/oracle.ts setup $database $token_file
    let before = node_snapshot(database)?
    assert before == """{"rows":[[],[],[],[]],"host":{"window_start_ms":0,"window_count":0,"last_received_at_ms":null,"last_rejected_at_ms":null}}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let version = db.query("SELECT version FROM schema_version")?
      assert version.rows[0][0] == 16
      let _ = db.execute("CREATE TRIGGER abort_receiver BEFORE INSERT ON rollups WHEN (SELECT COUNT(*) FROM samples) = 1 AND (SELECT window_count FROM hosts WHERE host_id = 'h_0123456789abcdef0123456789abcdef') = 1 AND (SELECT version FROM host_history_versions WHERE host_id = 'h_0123456789abcdef0123456789abcdef') = 1 BEGIN SELECT RAISE(ABORT, 'synthetic rollback'); END")?
    }
    let token = token_file.read_text()?
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let batch = wire.decode(frame)?
    let result = storage.ingest(database, token, batch, NOW)
    if let Err(SqliteError.Constraint {extended_code, ..}) = result {
      assert extended_code == 1811
    } else { test.fail("expected the injected SQLite trigger failure") }
    assert storage.history(database, HOST)?.is_empty()
    assert node_snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("DROP TRIGGER abort_receiver")?
    }
    let retried = storage.ingest(database, token, batch, NOW)?
    assert retried.accepted == 1 and retried.duplicates == 0 and retried.rejected.is_empty()
    assert storage.history(database, HOST)?.len() == 1
    run node packages/xsh-receiver/oracle/oracle.ts replay $database $token_file
    assert storage.history(database, HOST)?.len() == 1
  }
}
