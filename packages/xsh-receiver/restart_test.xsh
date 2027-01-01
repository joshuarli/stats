use fixture
use storage
use wire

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

test interrupted_synthetic_xsh_transaction_rolls_back_before_node_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = fixture.setup(root)?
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
    process.kill(process.current_pid()?, "KILL")
  }?
}
""")
    let child = run.capture --text xsh $script -- $database $marker
    assert child.status.signaled() and child.status.signal_number()? == 9
    assert marker.exists()?, child.stderr
    assert marker.read_text()? == "uncommitted"
    assert node_snapshot(database)? == before
    let _ = fixture.oracle("seed", database)?
    let _ = fixture.oracle("replay", database)?
  }
}

test interrupted_synthetic_node_transaction_rolls_back_before_xsh_retry {
  with root = fs.tempdir_in(p".work/tmp")? {
    let dir = root.host_path()?
    let database = fixture.setup(root)?
    let before = fixture.snapshot(database)?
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
    assert fixture.snapshot(database)? == before
    let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
    let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x01\x00\x00"
    assert storage.history(database, fixture.HOST)?.len() == 1
    let _ = fixture.oracle("replay", database)?
  }
}
