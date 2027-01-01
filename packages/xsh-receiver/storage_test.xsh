use storage
use wire
type RejectedHost = {window_count: Int, last_rejected_at_ms: Int}

proc setup(path: Path) -> Result[Unit, Error] {
  with db = sqlite.open(path)? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, token_hash TEXT NOT NULL, revoked_at_ms INTEGER, retired_at_ms INTEGER, last_received_at_ms INTEGER, last_rejected_at_ms INTEGER, collection TEXT, window_start_ms INTEGER NOT NULL DEFAULT 0, window_count INTEGER NOT NULL DEFAULT 0)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT NOT NULL, boot_id TEXT NOT NULL, seq TEXT NOT NULL, at_ms INTEGER NOT NULL, received_at_ms INTEGER NOT NULL, mono_ms INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL, delta TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(host_id, boot_id, seq))")?
    let _ = db.execute("CREATE TABLE host_history_versions (host_id TEXT PRIMARY KEY, version INTEGER NOT NULL)")?
    let _ = db.execute("CREATE TABLE rollups (host_id TEXT NOT NULL, resolution TEXT NOT NULL, bucket_ms INTEGER NOT NULL, coverage_ms INTEGER NOT NULL, partial INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(host_id, resolution, bucket_ms))")?
    let _ = db.execute("CREATE TABLE rollup_pending_hours (host_id TEXT NOT NULL, hour_ms INTEGER NOT NULL, PRIMARY KEY(host_id, hour_ms))")?
    let _ = db.execute("INSERT INTO hosts (host_id, token_hash) VALUES (?, ?)", ["host", hash.sha256(bytes.from_text("token")).hex()])?
  }
}

pure batch(payload: Str) -> wire.Batch {
  let sample = wire.Sample(seq: "1", at_ms: 1000, mono_ms: 100, payload:)
  wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Entry(seq: "1", sample:)])
}

test test_storage_commit_reopen_duplicate_conflict_and_auth {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let first = storage.ingest(path, "token", batch(cpu_sample(1, 100, 10).payload), 1000)?
    assert first.accepted == 1 and first.duplicates == 0
    let rows = storage.history(path, "host")?
    assert rows.len() == 1 and rows[0].payload == cpu_sample(1, 100, 10).payload
    let duplicate = storage.ingest(path, "token", batch(cpu_sample(1, 100, 10).payload), 1000)?
    assert duplicate.duplicates == 1
    let conflict = storage.ingest(path, "token", batch(cpu_sample(1, 100, 20).payload), 1000)?
    assert conflict.rejected == [wire.Rejection(seq: "1", code: "conflict")]
    assert storage.ingest(path, "wrong", batch("{}"), 1000) is Err(storage.StorageError.Unauthorized {..})
    with db = sqlite.open(path)? {
      let _ = db.execute("UPDATE hosts SET revoked_at_ms = 1 WHERE host_id = ?", ["host"])?
    }
    assert storage.ingest(path, "token", batch("{}"), 1000) is Err(storage.StorageError.Unauthorized {..})
  }
}

test test_storage_failure_rolls_back {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    with db = sqlite.open(path)? {
      let _ = db.execute("CREATE TRIGGER fail_history BEFORE INSERT ON host_history_versions BEGIN SELECT RAISE(ABORT, 'failure'); END")?
    }
    assert storage.ingest(path, "token", batch(cpu_sample(1, 100, 10).payload), 1000) is Err(_)
    assert storage.history(path, "host")?.is_empty()
  }
}

pure cpu_sample(seq: Int, mono: Int, cpu: Int) -> wire.Sample {
  let payload = f"""{{"atMs":"1000","cpu":{{"idle":"{cpu}","system":"{cpu}","total":"{cpu}","user":"{cpu}"}},"monoMs":"{mono}","seq":"{seq}"}}"""
  wire.Sample(seq: f"{seq}", at_ms: 1000, mono_ms: mono, payload:)
}

pure cpu_batch(samples: List[wire.Sample]) -> wire.Batch {
  wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Entry(seq: sample.seq, sample:) for sample in samples])
}

test test_multi_sample_out_of_order_repairs_next_and_preserves_partial_conflicts {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let result = storage.ingest(path, "token", cpu_batch([cpu_sample(3, 300, 30), cpu_sample(1, 100, 10)]), 1000)?
    assert result.accepted == 2
    let next = storage.ingest(path, "token", cpu_batch([cpu_sample(2, 200, 20), cpu_sample(1, 100, 11), cpu_sample(3, 300, 30)]), 1000)?
    assert next.accepted == 1 and next.duplicates == 1 and next.rejected == [wire.Rejection(seq: "1", code: "conflict")]
    let rows = storage.history(path, "host")?
    assert rows.len() == 3
    assert rows[0].elapsed_ms == 0
    assert rows[1].elapsed_ms == 100 and rows[2].elapsed_ms == 100
    assert rows[2].delta == """{"intervalMs":100,"cpu":{"user":"10","system":"10","idle":"10","total":"10"},"disks":{},"nets":{}}"""
  }
}

test test_duplicate_clock_rejects_one_sample {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let outcome = storage.ingest(path, "token", cpu_batch([cpu_sample(1, 100, 10), cpu_sample(2, 100, 20)]), 1000)?
    assert outcome.accepted == 1 and outcome.rejected == [wire.Rejection(seq: "2", code: "invalid_sample")]
    assert storage.history(path, "host")?.len() == 1
  }
}

test test_unsupported_groups_and_database_failures_roll_back_batch {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let bad = wire.Sample(seq: "2", at_ms: 1000, mono_ms: 200, payload: """{"atMs":"1000","cpu":{"idle":"4","system":"4","total":"4","user":"4"},"mem":{},"monoMs":"200","seq":"2"}""")
    assert storage.ingest(path, "token", cpu_batch([cpu_sample(1, 100, 10), bad]), 1000) is Err(storage.StorageError.Unsupported {..})
    assert storage.history(path, "host")?.is_empty()
    with db = sqlite.open(path)? {
      let _ = db.execute("CREATE TRIGGER fail_second BEFORE INSERT ON samples WHEN NEW.seq = '2' BEGIN SELECT RAISE(ABORT, 'failure'); END")?
    }
    assert storage.ingest(path, "token", cpu_batch([cpu_sample(1, 100, 10), cpu_sample(2, 200, 20)]), 1000) is Err(_)
    assert storage.history(path, "host")?.is_empty()
  }
}

test test_rejected_frames_charge_and_rate_limit {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let invalid = wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Entry(seq: "9", sample: null)])
    for _ in range(6) {
      let outcome = storage.ingest(path, "token", invalid, 1000)?
      assert outcome.rejected == [wire.Rejection(seq: "9", code: "invalid_sample")]
    }
    assert storage.ingest(path, "token", invalid, 1000) is Err(storage.StorageError.RateLimited {..})
    with db = sqlite.open(path)? {
      let rows = sqlite.rows(db, "SELECT window_count, last_rejected_at_ms FROM hosts WHERE host_id = ?", ["host"])?.require(List[RejectedHost])?
      assert rows[0].window_count == 6 and rows[0].last_rejected_at_ms == 1000
    }
  }
}

test test_rejections_keep_validation_order_before_conflicts {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let old = cpu_sample(1, 100, 10)
    let invalid = wire.Entry(seq: "99", sample: null)
    let input = wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Entry(seq: old.seq, sample: old), invalid])
    let result = storage.ingest(path, "token", input, 200000000)?
    assert result.rejected == [wire.Rejection(seq: "1", code: "too_old"), wire.Rejection(seq: "99", code: "invalid_sample")]
    assert storage.history(path, "host")?.is_empty()
  }
}
