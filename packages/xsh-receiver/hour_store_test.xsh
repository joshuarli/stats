use fixture
use meter
use rollups

type Count = {n: Int}

proc drain(database: Path, host: Str?, tally: SqliteDb? = null) -> Result[Int, Error] {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    db.begin(mode: .Immediate)
    defer { if db.in_transaction() { db.rollback() } }
    let count = rollups.finalize_hours(db, host, tally)?
    db.commit()
    count
  }?
}

proc execute(database: Path, sql: Str) {
  with db = sqlite.open(database, mode: .ReadWrite)? {
    let _ = db.execute(sql)?
  }
}

proc linux_state(root: FsRoot) -> Result[Path, Error] {
  let database = fixture.setup(root)?
  database.write(p"packages/xsh-receiver/fixtures/node/linux-ingested.sqlite".read_bytes()?)
  database
}

proc expected_snapshot(name: Str) -> Result[fixture.Snapshot, Error] {
  json.decode(fp"packages/xsh-receiver/fixtures/node/hour_store_test/{name}".read_text()?)?.require(fixture.Snapshot)?
}

proc compare(native: Path, host: Str?, count: Int) {
  assert drain(native, host)? == count
}

test hourly_updates_are_atomic_retryable_and_match_the_node_database {
  with left = fs.tempdir_in(p".work/tmp")? {
    let native = linux_state(left)?
    execute(native, "CREATE TRIGGER stop_delete BEFORE DELETE ON rollup_pending_hours BEGIN SELECT RAISE(ABORT, 'leave queued'); END")
    let before = fixture.snapshot(native)?
    assert before.pending != "[]"
    assert drain(native, fixture.HOST) is Err(_)
    assert fixture.snapshot(native)? == before
    execute(native, "DROP TRIGGER stop_delete")
    compare(native, fixture.HOST, 1)
    assert fixture.snapshot(native)? == expected_snapshot("finalized.json")?
    let after = fixture.snapshot(native)?
    assert after.pending == "[]" and after.rollups != before.rollups
    compare(native, null, 0)
    execute(native, "INSERT INTO rollup_pending_hours SELECT host_id, bucket_ms FROM rollups WHERE resolution = '1h'")
    execute(native, "UPDATE rollups SET payload = '{}', coverage_ms = -1, partial = -1 WHERE resolution = '1h'")
    compare(native, null, 1)
    assert fixture.snapshot(native)? == after
    execute(native, "INSERT INTO rollup_pending_hours SELECT host_id, bucket_ms FROM rollups WHERE resolution = '1h'")
    execute(native, "DELETE FROM rollups WHERE resolution = '1m'")
    compare(native, null, 1)
    assert fixture.snapshot(native)? == expected_snapshot("empty.json")?
    assert fixture.snapshot(native)?.rollups == "[]"
  }
}

test host_reads_leave_other_hosts_pending_and_count_only_actual_writes {
  with left = fs.tempdir_in(p".work/tmp")? {
    let native = linux_state(left)?
    execute(native, "INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('other', 'other', 'unused', 0)")
    execute(native, "INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES ('other', 0)")
    with tally = sqlite.memory()? {
      meter.initialize(tally)
      assert drain(native, fixture.HOST, tally)? == 1
      assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 2, statements: 5)
      assert drain(native, fixture.HOST, tally)? == 0
      assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 2, statements: 6)
    }
    let after = fixture.snapshot(native)?
    assert after == expected_snapshot("host_drained.json")?
    assert "other" in after.pending
    compare(native, null, 1)
    assert fixture.snapshot(native)? == expected_snapshot("all_drained.json")?
    assert fixture.snapshot(native)?.pending == "[]"
  }
}

test invalid_queued_buckets_preserve_the_pending_work {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = linux_state(root)?
    for invalid in [-3600000, 1, 9007199254800000] {
      execute(database, f"UPDATE rollup_pending_hours SET hour_ms = {invalid}")
      let before = fixture.snapshot(database)?
      assert drain(database, null) is Err(_)
      assert fixture.snapshot(database)? == before
    }
  }
}

test maintenance_drains_at_most_one_thousand_but_host_queries_drain_all {
  with left = fs.tempdir_in(p".work/tmp")? {
    let native = fixture.setup(left)?
    execute(native, "WITH RECURSIVE hours(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM hours WHERE i < 2000) INSERT INTO rollup_pending_hours SELECT host_id, i * 3600000 FROM hours CROSS JOIN hosts")
    compare(native, null, 1000)
    with db = sqlite.open(native, mode: .ReadOnly)? {
      let rows = sqlite.rows(db, "SELECT COUNT(*) AS n FROM rollup_pending_hours")?.require(List[Count])?
      assert rows.len() == 1 and rows[0].n == 1001
    }
    compare(native, fixture.HOST, 1001)
    assert fixture.snapshot(native)?.pending == "[]"
  }
}

test hour_queue_rejects_autocommit_and_rolls_back_invalid_minutes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = linux_state(root)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      assert rollups.finalize_hours(db, null) is Err(_)
      let _ = db.execute("UPDATE rollups SET payload = '{}' WHERE resolution = '1m'")?
    }
    let before = fixture.snapshot(database)?
    assert drain(database, null) is Err(_)
    assert fixture.snapshot(database)? == before
  }
}
