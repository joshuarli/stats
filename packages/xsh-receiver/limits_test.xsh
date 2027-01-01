use limits

type Host = {window_start_ms: Int, window_count: Int, last_received_at_ms: Int?, last_rejected_at_ms: Int?}

proc host(db: SqliteDb) -> Result[Host, Error] {
  sqlite.rows(db, "SELECT window_start_ms, window_count, last_received_at_ms, last_rejected_at_ms FROM hosts WHERE host_id = ?", ["host"])?.require(List[Host])?[0]
}

test test_window_admission_and_reset {
  var window = limits.Window(window_start_ms: 0, window_count: 0)
  for n in range(6) {
    let next = limits.check(window, 59999) ?? limits.Charge(window_start_ms: -999, window_count: -999, now_ms: -999)
    assert next.window_start_ms == 0 and next.window_count == n + 1
    window = limits.Window(window_start_ms: next.window_start_ms, window_count: next.window_count)
  }
  assert limits.check(window, 59999) == null
  let next = limits.check(window, 60000) ?? limits.Charge(window_start_ms: -999, window_count: -999, now_ms: -999)
  assert next.window_start_ms == 60000 and next.window_count == 1
  let backwards = limits.check(window, -1) ?? limits.Charge(window_start_ms: -999, window_count: -999, now_ms: -999)
  assert backwards.window_start_ms == -60000 and backwards.window_count == 1
}

test test_charge_rejection_duplicate_and_rollback {
  with db = sqlite.memory()? {
    let _ = db.execute("CREATE TABLE hosts (host_id TEXT PRIMARY KEY, window_start_ms INTEGER NOT NULL, window_count INTEGER NOT NULL, last_received_at_ms INTEGER, last_rejected_at_ms INTEGER)")?
    let _ = db.execute("INSERT INTO hosts VALUES ('host', 0, 0, NULL, NULL)")?
    let first = limits.Charge(window_start_ms: 60000, window_count: 1, now_ms: 60001)
    assert limits.charge(db, "host", first, false) is Err(_)
    db.begin(mode: .Immediate)
    limits.charge(db, "host", first, false)
    db.commit()
    assert host(db)? == Host(window_start_ms: 60000, window_count: 1, last_received_at_ms: null, last_rejected_at_ms: 60001)
    let second = limits.Charge(window_start_ms: 60000, window_count: 2, now_ms: 60002)
    db.begin(mode: .Immediate)
    limits.charge(db, "host", second, true)
    db.rollback()
    assert host(db)?.window_count == 1
    db.begin(mode: .Immediate)
    limits.charge(db, "host", second, true)
    db.commit()
    assert host(db)? == Host(window_start_ms: 60000, window_count: 2, last_received_at_ms: 60002, last_rejected_at_ms: 60001)
  }
}
