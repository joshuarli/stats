use fixture
use node_control
use storage
use wire

const NODE_WRITER = r"""
import { DatabaseSync } from 'node:sqlite';
import { readFileSync, writeFileSync, openSync, renameSync } from 'node:fs';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [path, ready, fifo, port] = process.argv.slice(1);
const db = new DatabaseSync(path);
db.exec('PRAGMA journal_mode=WAL; PRAGMA cache_size=1; PRAGMA cache_spill=ON; CREATE TABLE crash_spill (data BLOB);');
db.function('crash_pause', () => { writeFileSync(ready + '.tmp', 'ready'); renameSync(ready + '.tmp', ready); openSync(fifo, 'r'); return 0; });
db.exec('CREATE TRIGGER crash_boundary AFTER INSERT ON samples BEGIN INSERT INTO crash_spill VALUES (zeroblob(2097152)); SELECT crash_pause(); END; PRAGMA wal_checkpoint(TRUNCATE);');
const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => 1793510460000 }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
await core.fetch(new Request(`http://127.0.0.1:${port}/ingest`, { method: 'POST', headers: { authorization: 'Bearer nft_' + 'a'.repeat(43), 'content-type': 'application/vnd.stats.ingest.v2' }, body: readFileSync('fixtures/v2/frames/minimal.stb2') }));
throw new Error('writer crossed the pause');
"""

proc native_ingest(database: Path, frame: Bytes) -> Result[Bytes, Error] {
  let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
  wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)?
}

test node_uncommitted_wal_is_discarded_before_native_retry { |ctx|
  if system.uname()?.sysname != "Linux" { test.skip("WAL interruption proof requires Linux") }
  with root = fs.tempdir_in(p".work/tmp")? {
    with recovery_root = fs.tempdir_in(p".work/tmp")? {
      with control_root = fs.tempdir_in(p".work/tmp")? {
        let database = fixture.setup(root)?
        let recovered = fixture.setup(recovery_root)?
        let control = fixture.setup(control_root)?
        let before = fixture.snapshot(database)?
        let directory = root.host_path()?
        let ready = directory / "ready"
        let fifo = directory / "pause"
        fs.mknod(fifo, "fifo", 0o600)
        let events = fs.watch([], [ready], 10s)?
        let listener = net.listen("127.0.0.1", 0)?
        let node = process.which("node")?
        let path_value = e"PATH" ?? ""
        let command = process.command_argv(node, [node.display(), "--input-type=module", "-e", NODE_WRITER, database.display(), ready.display(), fifo.display(), f"{listener.port}"], env_clear: true, env: {PATH: path_value})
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
          assert bytes.read_be(bytes_value, 4, offset: offset) == 0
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
        assert node_control.ingest(control, frame)? == b"STA2\x02\x01\x00\x00"
        assert native_ingest(recovered, frame)? == b"STA2\x02\x00\x01\x00"
        assert node_control.ingest(control, frame)? == b"STA2\x02\x00\x01\x00"
        assert fixture.snapshot(recovered)? == fixture.snapshot(control)?
        assert fixture.read_history(recovered, fixture.HOST, fixture.NOW)? == node_control.history(control)?
        with db = sqlite.open(recovered, mode: .ReadOnly)? {
          assert db.query("PRAGMA integrity_check")?.rows[0][0] == "ok"
          assert db.query("SELECT window_count FROM hosts")?.rows[0][0] == 2
          assert db.query("SELECT version FROM host_history_versions")?.rows[0][0] == 2
        }
      }
    }
  }
}
