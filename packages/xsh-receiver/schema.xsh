##! Stats installation schema and migrations through version 16.
type VersionRow = {version: Int}
type ColumnRow = {name: Str}

const HOSTS = """CREATE TABLE IF NOT EXISTS hosts (
  host_id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  revoked_at_ms INTEGER,
  last_received_at_ms INTEGER,
  window_start_ms INTEGER NOT NULL DEFAULT 0,
  window_count INTEGER NOT NULL DEFAULT 0
) STRICT"""
const SAMPLES = """CREATE TABLE IF NOT EXISTS samples (
  host_id TEXT NOT NULL,
  boot_id TEXT NOT NULL,
  seq TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  received_at_ms INTEGER NOT NULL,
  mono_ms INTEGER NOT NULL,
  elapsed_ms INTEGER NOT NULL,
  delta TEXT NOT NULL DEFAULT '{}',
  payload TEXT NOT NULL,
  PRIMARY KEY (host_id, boot_id, seq)
) STRICT"""
const SAMPLE_TIME = "CREATE INDEX IF NOT EXISTS samples_by_time ON samples (host_id, at_ms)"
const SAMPLE_MONO = "CREATE INDEX IF NOT EXISTS samples_by_mono ON samples (host_id, boot_id, mono_ms)"
const ROLLUPS = """CREATE TABLE IF NOT EXISTS rollups (
  host_id TEXT NOT NULL,
  resolution TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  coverage_ms INTEGER NOT NULL,
  partial INTEGER NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY (host_id, resolution, bucket_ms)
) STRICT"""
const ROLLUP_TIME = "CREATE INDEX IF NOT EXISTS rollups_by_time ON rollups (host_id, resolution, bucket_ms)"
const SAMPLE_EXPIRY = "CREATE INDEX IF NOT EXISTS samples_by_received ON samples (received_at_ms)"
const ROLLUP_EXPIRY = "CREATE INDEX IF NOT EXISTS rollups_by_expiry ON rollups (resolution, bucket_ms)"
const HOST_SYSTEM = """CREATE TABLE IF NOT EXISTS host_system (
  host_id TEXT PRIMARY KEY,
  reported_at_ms INTEGER NOT NULL,
  payload TEXT NOT NULL
) STRICT"""
const HOST_HISTORY_VERSIONS = """CREATE TABLE IF NOT EXISTS host_history_versions (
  host_id TEXT PRIMARY KEY,
  version INTEGER NOT NULL
) STRICT"""
const ROLLUP_PENDING_HOURS = """CREATE TABLE IF NOT EXISTS rollup_pending_hours (
  host_id TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  PRIMARY KEY (host_id, hour_ms)
) STRICT, WITHOUT ROWID"""
const SCHEMA_VERSION = "CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)"

const PROJECT_STATEMENTS = [
  """CREATE TABLE IF NOT EXISTS project_samples (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, bucket_ms)
) STRICT, WITHOUT ROWID""",
  "CREATE INDEX IF NOT EXISTS project_samples_by_bucket ON project_samples (bucket_ms)",
  """CREATE TABLE IF NOT EXISTS project_hours (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, hour_ms)
) STRICT, WITHOUT ROWID""",
  "CREATE INDEX IF NOT EXISTS project_hours_by_hour ON project_hours (hour_ms)",
  """CREATE TABLE IF NOT EXISTS collector_runs (
  id INTEGER PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  ok INTEGER NOT NULL,
  detail TEXT NOT NULL,
  rows_read INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL
) STRICT""",
]

const SERVICE_STATEMENTS = [
  """CREATE TABLE IF NOT EXISTS services (
  name TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL,
  host_ids TEXT NOT NULL,
  health_url TEXT,
  unit TEXT,
  created_at_ms INTEGER NOT NULL
) STRICT""",
  """CREATE TABLE IF NOT EXISTS service_deployments (
  service TEXT NOT NULL,
  marker_id TEXT NOT NULL,
  id TEXT NOT NULL,
  at_ms INTEGER NOT NULL,
  host_ids TEXT NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY (service, marker_id)
) STRICT""",
  "CREATE INDEX IF NOT EXISTS service_deployments_by_time ON service_deployments (service, at_ms)",
  "CREATE INDEX IF NOT EXISTS service_deployments_by_expiry ON service_deployments (at_ms)",
]

const SERVICE_PROBE_RESULTS = """CREATE TABLE IF NOT EXISTS service_probe_results (
      service TEXT PRIMARY KEY,
      status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
      http_status INTEGER,
      latency_ms INTEGER NOT NULL CHECK (latency_ms >= 0),
      at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
      checks TEXT NOT NULL,
      reason TEXT
    ) STRICT"""
const SERVICE_PROBE_ROUND = "CREATE TABLE IF NOT EXISTS service_probe_round (id INTEGER PRIMARY KEY CHECK (id = 1), completed_at_ms INTEGER NOT NULL) STRICT"
const SERVICE_PROBE_TRANSITIONS = """CREATE TABLE IF NOT EXISTS service_probe_transitions (
      service TEXT NOT NULL,
      at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
      status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
      http_status INTEGER,
      reason TEXT,
      PRIMARY KEY (service, at_ms)
    ) STRICT"""

const WEIGHTED_HISTORY_ENDS_MS = 1793565600000
const WEIGHTED_METRICS = "(metric LIKE 'worker.%' AND metric <> 'worker.cpuMsMax') OR metric LIKE 'route.%' OR metric LIKE 'r2.%.ops.%' OR metric IN ('d1.queries', 'd1.rowsRead', 'd1.rowsWritten') OR metric LIKE 'd1q.%'"
const UNCORRECTED_RUNS_END_MS = 1793571049204

## True when a table has the named column already.
export pure column_exists(rows: List[ColumnRow], name: Str) -> Bool {
  [row for row in rows if row.name == name].len() > 0
}

proc table_columns(db: SqliteDb, table: Str) -> Result[List[ColumnRow], Error] {
  sqlite.rows(db, f"PRAGMA table_info({table})")?.require(List[ColumnRow])?
}

proc add_column(db: SqliteDb, table: Str, column: Str, definition: Str) -> Result[Unit, Error] {
  let columns = table_columns(db, table)?
  if !column_exists(columns, column) {
    let _ = db.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition}")?
  }
}

proc apply(db: SqliteDb, version: Int) -> Result[Unit, Error] {
  match version {
    9 => add_column(db, "services", "ingest_token_hash", "TEXT")?
    13 => add_column(db, "services", "expected_producers", "INTEGER CHECK (expected_producers IS NULL OR expected_producers BETWEEN 1 AND 256)")?
    14 => {
      add_column(db, "hosts", "collection", "TEXT")?
      add_column(db, "hosts", "last_rejected_at_ms", "INTEGER")?
      add_column(db, "services", "lifecycle", "TEXT NOT NULL DEFAULT 'continuous' CHECK (lifecycle IN ('continuous', 'finite'))")?
    }
    15 => {
      add_column(db, "hosts", "retired_at_ms", "INTEGER")?
      add_column(db, "hosts", "retired_reason", "TEXT")?
      let _ = db.execute("CREATE INDEX IF NOT EXISTS hosts_active ON hosts (host_id) WHERE retired_at_ms IS NULL")?
      let _ = db.execute("CREATE INDEX IF NOT EXISTS hosts_by_retirement ON hosts (retired_at_ms, host_id) WHERE retired_at_ms IS NOT NULL")?
    }
    16 => add_column(db, "hosts", "guest_of", "TEXT")?
    else => {}
  }
}

proc statements(db: SqliteDb, version: Int) -> Result[Unit, Error] {
  match version {
    1 => {
      for statement in [HOSTS, SAMPLES, SAMPLE_TIME, SAMPLE_MONO, ROLLUPS, ROLLUP_TIME] {
        let _ = db.execute(statement)?
      }
    }
    2 => {
      for statement in [SAMPLE_EXPIRY, ROLLUP_EXPIRY] { let _ = db.execute(statement)? }
    }
    3 => { let _ = db.execute(HOST_SYSTEM)? }
    4 => { for statement in PROJECT_STATEMENTS { let _ = db.execute(statement)? } }
    5 => {
      let _ = db.execute(f"DELETE FROM project_samples WHERE bucket_ms < {WEIGHTED_HISTORY_ENDS_MS} AND ({WEIGHTED_METRICS})")?
      let _ = db.execute(f"DELETE FROM project_hours WHERE hour_ms < {WEIGHTED_HISTORY_ENDS_MS} AND ({WEIGHTED_METRICS})")?
    }
    6 => { let _ = db.execute(f"DELETE FROM collector_runs WHERE at_ms < {UNCORRECTED_RUNS_END_MS}")? }
    7 => {
      let _ = db.execute(HOST_HISTORY_VERSIONS)?
      let _ = db.execute("INSERT OR IGNORE INTO host_history_versions (host_id, version) SELECT host_id, 0 FROM hosts")?
    }
    8 => { for statement in SERVICE_STATEMENTS { let _ = db.execute(statement)? } }
    10 => { let _ = db.execute(ROLLUP_PENDING_HOURS)? }
    11 => {
      let _ = db.execute(SERVICE_PROBE_RESULTS)?
      let _ = db.execute(SERVICE_PROBE_ROUND)?
    }
    12 => { let _ = db.execute(SERVICE_PROBE_TRANSITIONS)? }
    else => {}
  }
}

proc step(db: SqliteDb, version: Int) -> Result[Unit, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  statements(db, version)?
  apply(db, version)?
  let existing = sqlite.rows(db, "SELECT version FROM schema_version LIMIT 1")?.require(List[VersionRow])?
  if existing.is_empty() {
    let _ = db.execute("INSERT INTO schema_version (version) VALUES (?)", [version])?
  } else {
    let _ = db.execute("UPDATE schema_version SET version = ?", [version])?
  }
  db.commit()
}

## Migrate a database through version 16, matching the Node receiver's schema_version table.
export proc migrate(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute(SCHEMA_VERSION)?
  let row = sqlite.rows(db, "SELECT version FROM schema_version LIMIT 1")?.require(List[VersionRow])?
  var current = if row.is_empty() { 0 } else { row[0].version }
  for version in range(1, 17) {
    continue when version <= current
    step(db, version)?
    current = version
  }
}

## Create the schema, migrations, and maintenance fence tables on an opened connection.
export proc initialize(db: SqliteDb) -> Result[Unit, Error] {
  migrate(db)?
  let _ = db.execute("CREATE TABLE IF NOT EXISTS stats_maintenance (id INTEGER PRIMARY KEY CHECK (id = 1), state TEXT NOT NULL CHECK (state IN ('fenced', 'importing'))) STRICT")?
  let _ = db.execute("CREATE TABLE IF NOT EXISTS stats_import (table_name TEXT PRIMARY KEY, manifest TEXT NOT NULL, rows INTEGER NOT NULL) STRICT")?
}
