use fixture
use host_details
use node_control

type Oracle = {status: Int, media: Str, body: Any}
type Latest = {sample: Any, receivedAtMs: Int, retired: Retirement?}
type Retirement = {atMs: Int, reason: Str}


## Create a private synthetic fixture using the production migration and ingest.
proc setup(root: FsRoot, seed = false) -> Result[Path, Error] {
  let dir = root.host_path()?
  node_control.prepare_token(dir)
  let database = dir / "host.db"
  with file = fs.open_file(database, create: true, exclusive: true)? { database.chmod(0o600) }
  let node = p"/opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node"
  let source = r"""
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { tokenHash } from './cloudflare/src/auth.ts';
import { InstallationCore } from './cloudflare/src/core/installation/installation.ts';
import { nodeSqlScopes } from './cloudflare/src/node/sql.ts';
const [path, tokenPath, seed] = process.argv.slice(1);
const token = readFileSync(tokenPath, 'utf8').trim();
if (token !== `nft_${'a'.repeat(43)}` || !['yes', 'no'].includes(seed)) throw new Error('invalid synthetic fixture');
const db = new DatabaseSync(path);
try {
  const now = 1793510460000;
  const core = new InstallationCore({ sql: nodeSqlScopes(db), clock: { now: () => now }, scheduler: { pending: async () => null, at: async () => {} }, operations: { invocation: () => {}, operation: () => {} }, probesServices: false }, { projects: () => '[]', deploymentsEnabled: () => false });
  core.initialize();
  db.prepare('INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES (?, ?, ?, ?)').run('h_0123456789abcdef0123456789abcdef', 'synthetic', await tokenHash(token), now);
  if (seed === 'yes') {
    const body = readFileSync('fixtures/v2/frames/linux-normal-system.stb2');
    const response = await core.fetch(new Request('http://127.0.0.1/ingest', { method: 'POST', headers: { authorization: `Bearer ${token}`, 'content-type': 'application/vnd.stats.ingest.v2' }, body }));
    if (response.status !== 200 || Buffer.from(await response.arrayBuffer()).toString('hex') !== '5354413202020000') throw new Error('synthetic ingest failed');
  }
} finally { db.close(); }
"""
  let mode = if seed { "yes" } else { "no" }
  let token = dir / "token"
  let argv = [node.display(), "--input-type=module", "-e", source, database.display(), token.display(), mode]
  let plan = process.command_argv(node, argv, env_clear: true, timeout: 10s)
  let status = process.run(plan)?
  fail "synthetic fixture setup failed" unless status.ok
  database
}

proc compare(database: Path, host: Str, system: Bool) {
  node_control.validate(database)
  let output = database.parent() / "host-details-oracle.json"
  let node = p"/opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node"
  let action = if system { "system" } else { "latest" }
  let target = f"/api/v1/hosts/{host}/{action}?ignored=1"
  let argv = [node.display(), "packages/xsh-receiver/oracle/host_list.mts", database.display(), target, f"{fixture.NOW}"]
  let plan = process.command_argv(node, argv, env_clear: true, stdout: output, timeout: 10s)
  let status = process.run(plan)?
  fail "host details Node control failed" unless status.ok
  let expected = json.decode(output.read_text()?)?.require(Oracle)?
  let actual = host_details.response(database, host, system)?
  assert actual.status == expected.status
  assert actual.media == expected.media
  assert actual.retry_after_seconds == null
  assert json.encode(json.decode(actual.body as Str)?)? == json.encode(expected.body)?
}

proc execute(db: SqliteDb, statement: Str) {
  let _ = db.execute(statement)?
}

test empty_missing_and_rejected_ids {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch)?
    let before = fixture.snapshot(database)?
    for system in [false, true] {
      compare(database, fixture.HOST, system)
      compare(database, "h_ffffffffffffffffffffffffffffffff", system)
      assert host_details.response(database, fixture.HOST, system)?.status == 404
      for bad in ["", "h_0123456789ABCDEF0123456789abcdef", "h_0123456789abcdef0123456789abcde", "h_0123456789abcdef0123456789abcdef/extra", "h_0123456789abcdef0123456789abcdef\n"] {
        assert host_details.response(database, bad, system) is Err(_)
      }
      let missing = scratch.host_path()? / "missing.db"
      assert host_details.response(missing, fixture.HOST, system) is Err(_)
      assert !missing.exists()?
    }
    assert fixture.snapshot(database)? == before
  }
}

test populated_profiles_retirement_and_ordering {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch, true)?
    compare(database, fixture.HOST, false)
    compare(database, fixture.HOST, true)
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) SELECT host_id, 'order', '1', 9999999999999, 10, mono_ms, elapsed_ms, delta, '{\"choice\":\"earlier-receipt\"}' FROM samples LIMIT 1")
      execute(db, "INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) SELECT host_id, 'order', '2', 9999999999999, 11, mono_ms, elapsed_ms, delta, '{\"choice\":\"winner\",\"counter\":\"18446744073709551615\"}' FROM samples LIMIT 1")
      execute(db, "INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) SELECT host_id, 'order', '3', 9999999999998, 99, mono_ms, elapsed_ms, delta, '{\"choice\":\"older-sample\"}' FROM samples LIMIT 1")
    }
    let profiles = [
      r"""{"profile":"persistent","sampleIntervalMs":15000,"uploadIntervalMs":30001,"requestTimeoutMs":10000,"maxQueueSamples":16,"families":["cpu"]}""",
      r"""{"profile":"persistent","sampleIntervalMs":15000,"uploadIntervalMs":20000,"requestTimeoutMs":10000,"maxQueueSamples":16,"families":["cpu"]}""",
      r"""{"profile":"persistent","sampleIntervalMs":15000,"uploadIntervalMs":3600000,"requestTimeoutMs":10000,"maxQueueSamples":256,"families":["cpu"]}"""
    ]
    for profile in profiles {
      with db = sqlite.open(database, mode: .ReadWrite)? {
        let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [profile, fixture.HOST])?
      }
      compare(database, fixture.HOST, false)
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET retired_at_ms = 123, retired_reason = NULL")
    }
    let before = fixture.snapshot(database)?
    compare(database, fixture.HOST, false)
    compare(database, fixture.HOST, true)
    let value = json.decode(host_details.response(database, fixture.HOST, false)?.body as Str)?.require(Latest)?
    assert value.receivedAtMs == 11
    assert value.retired != null and value.retired.atMs == 123 and value.retired.reason == ""
    assert json.encode(value.sample)? == r"""{"choice":"winner","counter":"18446744073709551615"}"""
    assert fixture.snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET retired_reason = 'lease ended'")
    }
    compare(database, fixture.HOST, false)
  }
}

test orphaned_and_independent_rows {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch, true)?
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DELETE FROM hosts") }
    compare(database, fixture.HOST, false)
    compare(database, fixture.HOST, true)
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DELETE FROM samples") }
    compare(database, fixture.HOST, false)
    compare(database, fixture.HOST, true)
    assert host_details.response(database, fixture.HOST, false)?.status == 404
    assert host_details.response(database, fixture.HOST, true)?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DROP TABLE samples") }
    compare(database, fixture.HOST, false)
    compare(database, fixture.HOST, true)
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    assert host_details.response(database, fixture.HOST, true)?.status == 200
  }
}

test malformed_rows_and_sql_failures_return_internal {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch, true)?
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE host_system SET payload = '{bad'") }
    compare(database, fixture.HOST, true)
    assert host_details.response(database, fixture.HOST, true)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE samples SET payload = '{bad'") }
    compare(database, fixture.HOST, false)
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE samples SET payload = '{}' WHERE at_ms = (SELECT MAX(at_ms) FROM samples)")
      execute(db, "UPDATE hosts SET collection = '{bad'")
    }
    compare(database, fixture.HOST, false)
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DROP TABLE host_system") }
    compare(database, fixture.HOST, true)
    assert host_details.response(database, fixture.HOST, true)?.status == 500
  }
}
