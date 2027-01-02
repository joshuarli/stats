##! Native runtime metric storage and series queries.

const NATIVE_SERIES_CAP = 8640
const RETENTION_MS = 86400000
const EXPIRY_INTERVAL_MS = 3600000
const FAMILIES = [
  "cpu_user_us", "cpu_system_us", "rss_bytes", "heap_used_bytes", "heap_total_bytes", "external_bytes",
  "array_buffers_bytes", "open_fds", "start_time_ms", "event_loop_delay_p50_ns", "event_loop_delay_p99_ns",
  "event_loop_delay_max_ns", "event_loop_utilization", "gc_count", "gc_pause_us", "active_requests",
  "inflight_streams", "response_bytes", "sqlite_statements", "sqlite_statement_us", "sqlite_transactions",
  "sqlite_transaction_us", "sqlite_busy", "sqlite_main_bytes", "sqlite_wal_bytes", "sqlite_retention_lateness_ms",
  "sqlite_checkpoint_busy", "sqlite_checkpoint_log", "sqlite_checkpoint_checkpointed", "telemetry_admitted",
  "telemetry_sent", "telemetry_dropped", "telemetry_retried", "telemetry_queue_high",
]

type Row = {at_ms: Int, payload: Str}
type CheckpointRow = {busy: Int, log: Int, checkpointed: Int}
## Mutable sampling state carried by the metrics writer.
export type RecordState = {trimmed: Bool, expired_at: Int?}

## Fresh sampling state before the first recorded point.
export pure fresh() -> RecordState {
  RecordState(trimmed: false, expired_at: null)
}

## Whether a native metric family name exists in the catalog.
export pure known_family(name: Str) -> Bool {
  name in FAMILIES
}

## Create and configure the metrics database.
export proc initialize(database: Path) -> Result[Unit, Error] {
  database.parent().mkdir(parents: true)?
  with db = sqlite.open(database, mode: .Create, busy_timeout: 1s)? {
    let journal = db.query("PRAGMA journal_mode = WAL")?
    fail "SQLite could not enable WAL" unless journal.rows.len() == 1 and journal.rows[0][0] == "wal"
    let _ = db.execute("PRAGMA synchronous = FULL")?
    let _ = db.query("PRAGMA busy_timeout = 1000")?
    let _ = db.begin(mode: .Immediate)?
    let _ = db.execute("CREATE TABLE IF NOT EXISTS native_runtime_samples (at_ms INTEGER PRIMARY KEY, payload TEXT NOT NULL)")?
    db.commit()
  }
  Ok(())
}

## Store one runtime sample and apply the Node retention and trim rules.
export proc record(db: SqliteDb, at_ms: Int, payload: Str, state: RecordState) -> Result[RecordState, Error] {
  let delta = if let prior = state.expired_at { at_ms - prior } else { EXPIRY_INTERVAL_MS + 1 }
  let magnitude = if delta < 0 { -delta } else { delta }
  let expire = state.expired_at == null or magnitude >= EXPIRY_INTERVAL_MS
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let _ = db.execute("INSERT OR REPLACE INTO native_runtime_samples (at_ms, payload) VALUES (?, ?)", [at_ms, payload])?
  if expire {
    let _ = db.execute("DELETE FROM native_runtime_samples WHERE at_ms <= ?", [at_ms - RETENTION_MS])?
  }
  if !state.trimmed {
    let _ = db.execute(f"DELETE FROM native_runtime_samples WHERE at_ms IN (SELECT at_ms FROM native_runtime_samples ORDER BY at_ms DESC LIMIT -1 OFFSET {NATIVE_SERIES_CAP})")?
  }
  db.commit()
  let expired_at = if expire { at_ms } else { state.expired_at }
  Ok(RecordState(trimmed: true, expired_at: expired_at))
}

## Whether the metrics database answers its health query.
export proc healthy(database: Path) -> Bool {
  match sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s) {
    Ok(db) => {
      defer { let _ = match db.close() { Ok(_) => 0, Err(_) => 0 } }
      match db.query("SELECT at_ms FROM native_runtime_samples LIMIT 1") {
        Ok(_) => true
        Err(_) => false
      }
    }
    Err(_) => false
  }
}

## Read the newest native samples in a window as the public series document.
export proc series_json(database: Path, family: Str, from_ms: Int, to_ms: Int) -> Result[Str, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT at_ms, payload FROM native_runtime_samples WHERE at_ms >= ? AND at_ms <= ? ORDER BY at_ms DESC LIMIT ?", [from_ms, to_ms, NATIVE_SERIES_CAP])?.require(List[Row])?
    var identities: List[Str] = []
    var indexes: Map[Int] = {}
    var points: List[Str] = []
    for row in rows {
      let root = json.decode(row.payload)?.require(Map[Any])?
      let identity: Any = if "identity" in root { root.get("identity") ?? null } else { null }
      let key = json.encode(identity)?
      var index = indexes.get(key) ?? -1
      if index < 0 {
        identities += [key]
        index = identities.len() - 1
        indexes[key] = index
      }
      var value: Any = null
      if "families" in root {
        let families = root.get("families") ?? null
        if let Ok(decoded) = families.require(Map[Any]) {
          if family in decoded { value = decoded.get(family) ?? null }
        }
      }
      points += [f"""{{"atMs":{row.at_ms},"identity":{index},"value":{json.encode(value)?}}}"""]
    }
    var reversed: List[Str] = []
    for i in range(points.len()) {
      reversed += [points[points.len() - 1 - i]]
    }
    f"""{{"family":{json.encode(family)?},"fromMs":{from_ms},"toMs":{to_ms},"identities":[{identities.join(",")}],"points":[{reversed.join(",")}]}}"""
  }?
}

## Run a truncating WAL checkpoint and return its counters.
export proc checkpoint(db: SqliteDb) -> Result[CheckpointRow, Error] {
  let rows = sqlite.rows(db, "PRAGMA wal_checkpoint(TRUNCATE)")?.require(List[CheckpointRow])?
  fail "SQLite checkpoint returned an invalid result" unless rows.len() == 1
  Ok(rows[0])
}
