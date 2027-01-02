use fixture
use meter
use node_control
use rollups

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

proc compare(native: Path, reference: Path, host: Str?, count: Int) {
  let expected = node_control.call(.FinalizeHours, reference, host ?? "")?.utf8()?
  assert expected == f"{count}"
  assert drain(native, host)? == count
  assert fixture.snapshot(native)? == fixture.snapshot(reference)?
}

test hourly_updates_are_atomic_retryable_and_match_the_node_database {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      for database in [native, reference] {
        let _ = fixture.oracle(.LinuxIngest, database)?
        execute(database, "CREATE TRIGGER stop_delete BEFORE DELETE ON rollup_pending_hours BEGIN SELECT RAISE(ABORT, 'leave queued'); END")
      }
      let before = fixture.snapshot(native)?
      assert before.pending != "[]"
      assert drain(native, fixture.HOST) is Err(_)
      assert node_control.call(.FinalizeHours, reference, fixture.HOST) is Err(_)
      for database in [native, reference] {
        assert fixture.snapshot(database)? == before
        execute(database, "DROP TRIGGER stop_delete")
      }
      compare(native, reference, fixture.HOST, 1)
      let after = fixture.snapshot(native)?
      assert after.pending == "[]" and after.rollups != before.rollups
      compare(native, reference, null, 0)
      for database in [native, reference] {
        execute(database, "INSERT INTO rollup_pending_hours SELECT host_id, bucket_ms FROM rollups WHERE resolution = '1h'")
        execute(database, "UPDATE rollups SET payload = '{}', coverage_ms = -1, partial = -1 WHERE resolution = '1h'")
      }
      compare(native, reference, null, 1)
      assert fixture.snapshot(native)? == after
      for database in [native, reference] {
        execute(database, "INSERT INTO rollup_pending_hours SELECT host_id, bucket_ms FROM rollups WHERE resolution = '1h'")
        execute(database, "DELETE FROM rollups WHERE resolution = '1m'")
      }
      compare(native, reference, null, 1)
      assert fixture.snapshot(native)?.rollups == "[]"
    }
  }
}

test host_reads_leave_other_hosts_pending_and_count_only_actual_writes {
  with left = fs.tempdir_in(p".work/tmp")? {
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      for database in [native, reference] {
        let _ = fixture.oracle(.LinuxIngest, database)?
        execute(database, "INSERT INTO hosts (host_id, name, token_hash, created_at_ms) VALUES ('other', 'other', 'unused', 0)")
        execute(database, "INSERT INTO rollup_pending_hours (host_id, hour_ms) VALUES ('other', 0)")
      }
      with tally = sqlite.memory()? {
        meter.initialize(tally)
        assert drain(native, fixture.HOST, tally)? == 1
        assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 2, statements: 5)
        assert drain(native, fixture.HOST, tally)? == 0
        assert meter.snapshot(tally)? == meter.Rows(read: 0, written: 2, statements: 6)
      }
      assert node_control.call(.FinalizeHours, reference, fixture.HOST)?.utf8()? == "1"
      let after = fixture.snapshot(native)?
      assert after == fixture.snapshot(reference)?
      assert "other" in after.pending
      compare(native, reference, null, 1)
      assert fixture.snapshot(native)?.pending == "[]"
    }
  }
}

test invalid_queued_buckets_preserve_the_pending_work {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.LinuxIngest, database)?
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
    with right = fs.tempdir_in(p".work/tmp")? {
      let native = fixture.setup(left)?
      let reference = fixture.setup(right)?
      for database in [native, reference] {
        execute(database, "WITH RECURSIVE hours(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM hours WHERE i < 2000) INSERT INTO rollup_pending_hours SELECT host_id, i * 3600000 FROM hours CROSS JOIN hosts")
      }
      compare(native, reference, null, 1000)
      compare(native, reference, fixture.HOST, 1001)
      assert fixture.snapshot(native)?.pending == "[]"
    }
  }
}

test hour_queue_rejects_autocommit_and_rolls_back_invalid_minutes {
  with root = fs.tempdir_in(p".work/tmp")? {
    let database = fixture.setup(root)?
    let _ = fixture.oracle(.LinuxIngest, database)?
    with db = sqlite.open(database, mode: .ReadWrite)? {
      assert rollups.finalize_hours(db, null) is Err(_)
      let _ = db.execute("UPDATE rollups SET payload = '{}' WHERE resolution = '1m'")?
    }
    let before = fixture.snapshot(database)?
    assert drain(database, null) is Err(_)
    assert fixture.snapshot(database)? == before
  }
}
