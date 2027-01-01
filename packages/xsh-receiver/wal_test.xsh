use fixture
use node_control
use storage
use wire

type Count = {n: Int}

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

# Open the copied database in Node first, without the XSH validation helper opening it.
proc node_duplicate(database: Path) -> Result[Str, Error] {
  let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const db = new DatabaseSync(process.argv[1]);
try {
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  const response = await core.fetch(new Request('https://installation/ingest', {method: 'POST', headers: {authorization: 'Bearer nft_' + 'a'.repeat(43), 'content-type': 'application/vnd.stats.ingest.v2'}, body: readFileSync('fixtures/v2/frames/minimal.stb2')}));
  if (response.status !== 200) throw new Error('ingest failed');
  process.stdout.write(Buffer.from(await response.arrayBuffer()).toString('hex'));
} finally { db.close(); }
"""
  run.text node --input-type=module -e $source $database
}

proc count(db: SqliteDb) -> Result[Int, Error] {
  let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM samples")?.require(List[Count])?
  rows[0].n
}

proc crash_with_wal(database: Path, recovered: Path, xsh: Path, native: Bool) {
  let listener = net.listen("127.0.0.1", 0)?
  let wal = fp"{database}-wal"
  let recovered_wal = fp"{recovered}-wal"
  with reader = sqlite.open(database, mode: .ReadWrite)? {
    let mode = reader.query("PRAGMA journal_mode=WAL")?
    assert mode.rows[0][0] == "wal"
    reader.begin()
    assert count(reader)? == 0
    let main_before = database.read_bytes()?
    let source = r"""
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import { createConnection } from 'node:net';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [path, port] = process.argv.slice(1);
const db = new DatabaseSync(path);
const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
const body = readFileSync('fixtures/v2/frames/minimal.stb2');
const response = await core.fetch(new Request('https://installation/ingest', {method: 'POST', headers: {authorization: 'Bearer nft_' + 'a'.repeat(43), 'content-type': 'application/vnd.stats.ingest.v2'}, body}));
const ack = Buffer.from(await response.arrayBuffer());
if (response.status !== 200 || ack.toString('hex') !== '5354413202010000') throw new Error('unexpected acknowledgement');
const socket = createConnection({host: '127.0.0.1', port: Number(port)}, () => socket.write('R'));
socket.on('data', () => { db.close(); socket.end(); });
"""
    let port = f"{listener.port}"
    let argv = if native { [xsh.display(), "fixtures/v2/receiver/wal_writer.xsh", "--", database.display(), port] } else { ["node", "--input-type=module", "-e", source, database.display(), port] }
    let executable = if native { xsh.display() } else { "node" }
    let command = process.command_argv(executable, argv, env: {XSH_MODULE_PATH: "packages/xsh-receiver"})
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

test committed_wal_recovers_in_alternate_writer_with_snapshot_isolation { |ctx|
  if system.uname()?.sysname != "Linux" { test.skip("WAL crash proof is qualified on Linux") }
  for native in [true, false] {
    with root = fs.tempdir_in(p".work/tmp")? {
      with recovery_root = fs.tempdir_in(p".work/tmp")? {
        with control_root = fs.tempdir_in(p".work/tmp")? {
          let database = fixture.setup(root)?
          let recovered = fixture.setup(recovery_root)?
          let control = fixture.setup(control_root)?
          let frame = p"fixtures/v2/frames/minimal.stb2".read_bytes()?
          assert node_control.ingest(control, frame)? == b"STA2\x02\x01\x00\x00"
          crash_with_wal(database, recovered, ctx.xsh_bin, native)
          let duplicate = if native { node_duplicate(recovered)? } else { native_ingest(recovered, frame)?.hex() }
          assert duplicate == "5354413202000100"
          assert node_control.ingest(control, frame)?.hex() == duplicate
          assert fixture.snapshot(recovered)? == fixture.snapshot(control)?
          with db = sqlite.open(recovered, mode: .ReadOnly)? {
            assert db.query("PRAGMA journal_mode")?.rows[0][0] == "wal"
            assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
            assert count(db)? == 1
            assert db.query("SELECT window_count FROM hosts")?.rows[0][0] == 2
            assert db.query("SELECT version FROM host_history_versions")?.rows[0][0] == 2
          }
          assert node_control.history(recovered)? == node_control.history(control)?
        }
      }
    }
  }
}
