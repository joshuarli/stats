use fixture
use host_list
use node_control

type Oracle = {status: Int, media: Str, body: Any}
type Listed = {hostId: Str, revoked: Bool, online: Bool, observedSampleIntervalMs: Int?}
type Roster = {hosts: List[Listed], retiredHosts: Int?}

proc compare(database: Path, target: Str, now: Int) {
  node_control.validate(database)
  let output = database.parent() / "host-list-oracle.json"
  let node = p"/opt/stats-observer/node-v26.13.1-linux-x64-musl/bin/node"
  let script = "packages/xsh-receiver/oracle/host_list.mts"
  let argv = [node.display(), script, database.display(), target, f"{now}"]
  let plan = process.command_argv(node, argv, env_clear: true, stdout: output, timeout: 10s)
  let status = process.run(plan)?
  fail "host list Node control failed" unless status.ok
  let expected = json.decode(output.read_text()?)?.require(Oracle)?
  let actual = host_list.response(database, target, now)?
  assert actual.status == expected.status
  assert actual.media == expected.media
  assert actual.retry_after_seconds == null
  assert json.encode(json.decode(actual.body as Str)?)? == json.encode(expected.body)?
}

proc execute(db: SqliteDb, statement: Str) {
  let _ = db.execute(statement)?
}

test empty_and_unprofiled_rosters {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let before = fixture.snapshot(database)?
    compare(database, "/api/v1/hosts?ignored=1&ignored=2", fixture.NOW)
    assert fixture.snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET last_received_at_ms = 1793510415000")
    }
    compare(database, "/api/v1/hosts", fixture.NOW)
    compare(database, "/api/v1/hosts", fixture.NOW + 1)
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DELETE FROM hosts") }
    compare(database, "/api/v1/hosts", fixture.NOW)
  }
}

test profiles_retirement_order_cadence_and_freshness {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    let profile = r"""{"profile":"persistent","sampleIntervalMs":15000,"uploadIntervalMs":30001,"requestTimeoutMs":10000,"maxQueueSamples":16,"families":["cpu","load"]}"""
    with db = sqlite.open(database, mode: .ReadWrite)? {
      let _ = db.execute("UPDATE hosts SET collection = ?, last_received_at_ms = ? WHERE host_id = ?", [profile, fixture.NOW, fixture.HOST])?
      execute(db, "INSERT INTO hosts (host_id,name,token_hash,created_at_ms,guest_of,revoked_at_ms,last_received_at_ms,collection) SELECT 'h_00000000000000000000000000000000','revoked',token_hash,created_at_ms,host_id,1,1793510460000,collection FROM hosts LIMIT 1")
      execute(db, "INSERT INTO hosts (host_id,name,token_hash,created_at_ms,retired_at_ms) SELECT 'h_ffffffffffffffffffffffffffffffff','retired',token_hash,created_at_ms,1 FROM hosts LIMIT 1")
      execute(db, "INSERT INTO hosts (host_id,name,token_hash,created_at_ms,last_rejected_at_ms,collection) SELECT 'h_11111111111111111111111111111111','awaiting',token_hash,created_at_ms,1793510460000,collection FROM hosts WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")
      let intervals = [999, 40, 20, 10, 30, -10]
      for i in range(intervals.len()) {
        let _ = db.execute("INSERT INTO samples (host_id,boot_id,seq,at_ms,received_at_ms,mono_ms,elapsed_ms,delta,payload) SELECT host_id, 'cadence', ?, 1793510500000 + ?, received_at_ms, mono_ms, ?, delta, payload FROM samples WHERE host_id = ? LIMIT 1", [f"{i}", i, intervals[i], fixture.HOST])?
      }
    }
    let listing = host_list.response(database, "/api/v1/hosts", fixture.NOW)?
    let roster = json.decode(listing.body as Str)?.require(Roster)?
    assert roster.retiredHosts == 1 and roster.hosts.len() == 3
    assert roster.hosts[0].hostId == "h_00000000000000000000000000000000" and roster.hosts[0].revoked
    assert roster.hosts[1].hostId == fixture.HOST and roster.hosts[1].online
    assert roster.hosts[1].observedSampleIntervalMs == 30
    let before = fixture.snapshot(database)?
    for offset in [-45002, -45001, 0, 45001, 45002, 105003, 105004, 400000] {
      compare(database, "/api/v1/hosts?x=%2F", fixture.NOW + offset)
    }
    assert fixture.snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET last_rejected_at_ms = 1793510506000 WHERE host_id = 'h_0123456789abcdef0123456789abcdef'")
    }
    compare(database, "/api/v1/hosts", fixture.NOW + 46000)
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE hosts SET retired_at_ms = 1") }
    compare(database, "/api/v1/hosts", fixture.NOW)
  }
}

test invalid_inputs_and_missing_database_fail_closed {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(scratch)?
    assert host_list.response(database, "/api/v1/hosts/other", fixture.NOW) is Err(_)
    assert host_list.response(database, "/api/v1/hosts", 9007199254740992) is Err(_)
    let missing = scratch.host_path()? / "missing.db"
    assert host_list.response(missing, "/api/v1/hosts", fixture.NOW) is Err(_)
    assert !missing.exists()?
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE hosts SET collection = '{bad'") }
    assert host_list.response(database, "/api/v1/hosts", fixture.NOW) is Err(_)
  }
}
