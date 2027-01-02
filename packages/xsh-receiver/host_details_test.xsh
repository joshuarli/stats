use fixture
use host_details
use storage
use wire

type Oracle = {status: Int, media: Str, body: Any}
type Latest = {sample: Any, receivedAtMs: Int, retired: Retirement?}
type Retirement = {atMs: Int, reason: Str}


## Create a private synthetic fixture from the committed Node-migrated database.
proc setup(root: FsRoot, seed = false) -> Result[Path, Error] {
  let dir = root.host_path()?
  let database = dir / "host.db"
  p"packages/xsh-receiver/fixtures/node/setup.sqlite".copy(to: database)?
  if seed {
    let frame = p"fixtures/v2/frames/linux-normal-system.stb2".read_bytes()?
    let outcome = storage.ingest(database, fixture.TOKEN, wire.decode(frame)?, fixture.NOW)?
    assert wire.ack(outcome.accepted, outcome.duplicates, outcome.rejected)? == b"STA2\x02\x02\x00\x00"
  }
  database
}

proc expected(label: Str) -> Result[Oracle, Error] {
  let table = json.decode(p"packages/xsh-receiver/fixtures/node/host_details_test/expected.json".read_text()?)?.require(Map[Any])?
  table.get(label)?.require(Oracle)?
}

proc compare(database: Path, host: Str, system: Bool, label: Str) {
  let reference = expected(label)?
  let actual = host_details.response(database, host, system)?
  assert actual.status == reference.status
  assert actual.media == reference.media
  assert actual.retry_after_seconds == null
  assert json.encode(json.decode(actual.body as Str)?)? == json.encode(reference.body)?
}

proc execute(db: SqliteDb, statement: Str) {
  let _ = db.execute(statement)?
}

test empty_missing_and_rejected_ids {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch)?
    let before = fixture.snapshot(database)?
    for system in [false, true] {
      let action = if system { "system" } else { "latest" }
      compare(database, fixture.HOST, system, f"empty_{action}_host")
      compare(database, "h_ffffffffffffffffffffffffffffffff", system, f"empty_{action}_missing")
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
    compare(database, fixture.HOST, false, "seed_latest")
    compare(database, fixture.HOST, true, "seed_system")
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
    for i in range(profiles.len()) {
      let profile = profiles[i]
      with db = sqlite.open(database, mode: .ReadWrite)? {
        let _ = db.execute("UPDATE hosts SET collection = ? WHERE host_id = ?", [profile, fixture.HOST])?
      }
      compare(database, fixture.HOST, false, f"profile_{i}")
    }
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET retired_at_ms = 123, retired_reason = NULL")
    }
    let before = fixture.snapshot(database)?
    compare(database, fixture.HOST, false, "retired_latest")
    compare(database, fixture.HOST, true, "retired_system")
    let value = json.decode(host_details.response(database, fixture.HOST, false)?.body as Str)?.require(Latest)?
    assert value.receivedAtMs == 11
    assert value.retired != null and value.retired.atMs == 123 and value.retired.reason == ""
    assert json.encode(value.sample)? == r"""{"choice":"winner","counter":"18446744073709551615"}"""
    assert fixture.snapshot(database)? == before
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE hosts SET retired_reason = 'lease ended'")
    }
    compare(database, fixture.HOST, false, "retired_reason")
  }
}

test orphaned_and_independent_rows {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch, true)?
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DELETE FROM hosts") }
    compare(database, fixture.HOST, false, "orphan_latest")
    compare(database, fixture.HOST, true, "orphan_system")
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DELETE FROM samples") }
    compare(database, fixture.HOST, false, "nosample_latest")
    compare(database, fixture.HOST, true, "nosample_system")
    assert host_details.response(database, fixture.HOST, false)?.status == 404
    assert host_details.response(database, fixture.HOST, true)?.status == 200
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DROP TABLE samples") }
    compare(database, fixture.HOST, false, "nosampletable_latest")
    compare(database, fixture.HOST, true, "nosampletable_system")
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    assert host_details.response(database, fixture.HOST, true)?.status == 200
  }
}

test malformed_rows_and_sql_failures_return_internal {
  with scratch = fs.tempdir_in(p".work/tmp")? {
    let database = setup(scratch, true)?
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE host_system SET payload = '{bad'") }
    compare(database, fixture.HOST, true, "bad_system")
    assert host_details.response(database, fixture.HOST, true)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "UPDATE samples SET payload = '{bad'") }
    compare(database, fixture.HOST, false, "bad_latest")
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? {
      execute(db, "UPDATE samples SET payload = '{}' WHERE at_ms = (SELECT MAX(at_ms) FROM samples)")
      execute(db, "UPDATE hosts SET collection = '{bad'")
    }
    compare(database, fixture.HOST, false, "bad_latest_collection")
    assert host_details.response(database, fixture.HOST, false)?.status == 500
    with db = sqlite.open(database, mode: .ReadWrite)? { execute(db, "DROP TABLE host_system") }
    compare(database, fixture.HOST, true, "dropped_system")
    assert host_details.response(database, fixture.HOST, true)?.status == 500
  }
}
