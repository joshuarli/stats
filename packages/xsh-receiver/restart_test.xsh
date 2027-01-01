use storage
use wire

const HOST = "h_0123456789abcdef0123456789abcdef"
const TOKEN = "nft_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const NOW = 1793510460000

type Snapshot = {hosts: Str, samples: Str, versions: Str, rollups: Str, pending: Str, systems: Str}

proc snapshot(database: Path) -> Result[Snapshot, Error] {
  with db = sqlite.open(database, mode: .ReadOnly)? {
    Snapshot(
      hosts: json.encode(sqlite.rows(db, "SELECT * FROM hosts ORDER BY host_id")?)?,
      samples: json.encode(sqlite.rows(db, "SELECT * FROM samples ORDER BY host_id, boot_id, seq")?)?,
      versions: json.encode(sqlite.rows(db, "SELECT * FROM host_history_versions ORDER BY host_id")?)?,
      rollups: json.encode(sqlite.rows(db, "SELECT * FROM rollups ORDER BY host_id, resolution, bucket_ms")?)?,
      pending: json.encode(sqlite.rows(db, "SELECT * FROM rollup_pending_hours ORDER BY host_id, hour_ms")?)?,
      systems: json.encode(sqlite.rows(db, "SELECT * FROM host_system ORDER BY host_id")?)?
    )
  }
}

proc node_snapshot(database: Path) -> Result[Str, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.argv[1], { readOnly: true });
const tables = ['hosts', 'samples', 'host_history_versions', 'rollups', 'rollup_pending_hours', 'host_system'];
try { process.stdout.write(JSON.stringify(tables.map(table => db.prepare(`SELECT * FROM ${table} ORDER BY 1, 2`).all()))); }
finally { db.close(); }
"""
  run.text node --input-type=module -e $source $database
}

proc setup(dir: Path) -> Result[Path, Error] {
  let database = dir / "stats.sqlite"
  let token_file = dir / "token"
  token_file.write(TOKEN, mode: 0o600)
  run node packages/xsh-receiver/oracle/oracle.ts setup $database $token_file
  Ok(database)
}

proc node_retry(database: Path, dir: Path) -> Result[Unit, Error] {
  let token_file = dir / "token"
  run node packages/xsh-receiver/oracle/oracle.ts replay $database $token_file
}

test interrupted_synthetic_xsh_transaction_rolls_back_before_node_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = setup(dir)?
    let before = node_snapshot(database)?
    let script = dir / "interrupted.xsh"
    let marker = dir / "in-transaction"
    script.write(r"""
proc main(...args: List[Str]) {
  with db = sqlite.open(Path(args[0]), mode: .ReadWrite)? {
    db.begin(mode: .Immediate)
    let _ = db.execute("UPDATE hosts SET window_count = 99 WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")?
    let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES ('h_0123456789abcdef0123456789abcdef', 99)")?
    assert db.in_transaction()?
    Path(args[1]).write("uncommitted")
    run node -e "process.kill(process.ppid, 'SIGKILL')"
  }?
}
""")
    let child = run.capture --text xsh $script -- $database $marker
    assert child.status.signaled() and child.status.signal_number()? == 9
    assert marker.exists()?, child.stderr
    assert marker.read_text()? == "uncommitted"
    assert node_snapshot(database)? == before
    let token_file = dir / "token"
    run node packages/xsh-receiver/oracle/oracle.ts seed $database $token_file
    node_retry(database, dir)?
  }
}

test interrupted_synthetic_node_transaction_rolls_back_before_xsh_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = setup(dir)?
    let before = snapshot(database)?
    let marker = dir / "in-transaction"
    let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { writeFileSync } from 'node:fs';
const db = new DatabaseSync(process.argv[1]);
db.exec('BEGIN IMMEDIATE');
db.exec("UPDATE hosts SET window_count = 99 WHERE host_id = 'h_0123456789abcdef0123456789abcdef'");
db.exec("INSERT INTO host_history_versions (host_id, version) VALUES ('h_0123456789abcdef0123456789abcdef', 99)");
if (!db.isTransaction) throw new Error('transaction ended');
writeFileSync(process.argv[2], 'uncommitted');
process.kill(process.pid, 'SIGKILL');
"""
    let child = run.capture --text node --input-type=module -e $source $database $marker
    assert child.status.signaled() and child.status.signal_number()? == 9
    assert marker.read_text()? == "uncommitted"
    assert snapshot(database)? == before
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let outcome = storage.ingest(database, TOKEN, wire.decode(frame)?, NOW)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x01\x00\x00"
    assert storage.history(database, HOST)?.len() == 1
    node_retry(database, dir)?
  }
}
