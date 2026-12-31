use storage
use wire

proc setup(path: Path) -> Result[Unit, Error] {
  with db = sqlite.open(path)? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, token_hash TEXT NOT NULL, revoked_at_ms INTEGER, retired_at_ms INTEGER, last_received_at_ms INTEGER)")?
    let _ = db.execute("CREATE TABLE samples (host_id TEXT NOT NULL, boot_id TEXT NOT NULL, seq TEXT NOT NULL, at_ms INTEGER NOT NULL, received_at_ms INTEGER NOT NULL, mono_ms INTEGER NOT NULL, elapsed_ms INTEGER NOT NULL, delta TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(host_id, boot_id, seq))")?
    let _ = db.execute("CREATE TABLE host_history_versions (host_id TEXT PRIMARY KEY, version INTEGER NOT NULL)")?
    let _ = db.execute("INSERT INTO hosts (host_id, token_hash) VALUES (?, ?)", ["host", hash.sha256(bytes.from_text("token")).hex()])?
  }
}

pure batch(payload: Str) -> wire.Batch {
  wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Sample(seq: "1", at_ms: 1000, mono_ms: 100, payload:)])
}

test test_storage_commit_reopen_duplicate_conflict_and_auth {
  tempdir dir {
    let path = dir / "stats.sqlite"
    setup(path)
    let first = storage.ingest(path, "token", batch("{\"seq\":\"1\"}"), 1000)?
    assert first.accepted == 1 and first.duplicates == 0
    let rows = storage.history(path, "host")?
    assert rows.len() == 1 and rows[0].payload == "{\"seq\":\"1\"}"
    let duplicate = storage.ingest(path, "token", batch("{\"seq\":\"1\"}"), 1000)?
    assert duplicate.duplicates == 1
    let conflict = storage.ingest(path, "token", batch("{\"seq\":\"different\"}"), 1000)?
    assert conflict.conflicts == ["1"]
    assert storage.ingest(path, "wrong", batch("{}"), 1000) is Err(storage.StorageError.Unauthorized {..})
    let later = wire.Batch(host_id: "host", boot_id: "boot", samples: [wire.Sample(seq: "2", at_ms: 2000, mono_ms: 200, payload: "{}")])
    assert storage.ingest(path, "token", later, 2000) is Err(storage.StorageError.Unsupported {..})
    assert storage.history(path, "host")?.len() == 1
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
    assert storage.ingest(path, "token", batch("{}"), 1000) is Err(_)
    assert storage.history(path, "host")?.is_empty()
  }
}
