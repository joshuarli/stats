##! Installation database schema and migrations, matching the Node release.

type Column = {name: Str}
type Version = {version: Int}
type Migration = {version: Int, statements: List[Str]}

const M1: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS hosts (
  host_id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  revoked_at_ms INTEGER,
  last_received_at_ms INTEGER,
  window_start_ms INTEGER NOT NULL DEFAULT 0,
  window_count INTEGER NOT NULL DEFAULT 0
) STRICT""",
  r"""CREATE TABLE IF NOT EXISTS samples (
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
) STRICT""",
  "CREATE INDEX IF NOT EXISTS samples_by_time ON samples (host_id, at_ms)",
  "CREATE INDEX IF NOT EXISTS samples_by_mono ON samples (host_id, boot_id, mono_ms)",
  r"""CREATE TABLE IF NOT EXISTS rollups (
  host_id TEXT NOT NULL,
  resolution TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  coverage_ms INTEGER NOT NULL,
  partial INTEGER NOT NULL,
  payload TEXT NOT NULL,
  PRIMARY KEY (host_id, resolution, bucket_ms)
) STRICT""",
  "CREATE INDEX IF NOT EXISTS rollups_by_time ON rollups (host_id, resolution, bucket_ms)",
]

const M2: List[Str] = [
  "CREATE INDEX IF NOT EXISTS samples_by_received ON samples (received_at_ms)",
  "CREATE INDEX IF NOT EXISTS rollups_by_expiry ON rollups (resolution, bucket_ms)",
]

const M3: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS host_system (
  host_id TEXT PRIMARY KEY,
  reported_at_ms INTEGER NOT NULL,
  payload TEXT NOT NULL
) STRICT""",
]

const M4: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS project_samples (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  bucket_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, bucket_ms)
) STRICT, WITHOUT ROWID""",
  "CREATE INDEX IF NOT EXISTS project_samples_by_bucket ON project_samples (bucket_ms)",
  r"""CREATE TABLE IF NOT EXISTS project_hours (
  project TEXT NOT NULL,
  metric TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  value REAL NOT NULL,
  PRIMARY KEY (project, metric, hour_ms)
) STRICT, WITHOUT ROWID""",
  "CREATE INDEX IF NOT EXISTS project_hours_by_hour ON project_hours (hour_ms)",
  r"""CREATE TABLE IF NOT EXISTS collector_runs (
  id INTEGER PRIMARY KEY,
  at_ms INTEGER NOT NULL,
  ok INTEGER NOT NULL,
  detail TEXT NOT NULL,
  rows_read INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL
) STRICT""",
]

const M5: List[Str] = [
  r"""DELETE FROM project_samples WHERE bucket_ms < 1793565600000 AND ((metric LIKE 'worker.%' AND metric <> 'worker.cpuMsMax') OR metric LIKE 'route.%' OR metric LIKE 'r2.%.ops.%' OR metric IN ('d1.queries', 'd1.rowsRead', 'd1.rowsWritten') OR metric LIKE 'd1q.%')""",
  r"""DELETE FROM project_hours WHERE hour_ms < 1793565600000 AND ((metric LIKE 'worker.%' AND metric <> 'worker.cpuMsMax') OR metric LIKE 'route.%' OR metric LIKE 'r2.%.ops.%' OR metric IN ('d1.queries', 'd1.rowsRead', 'd1.rowsWritten') OR metric LIKE 'd1q.%')""",
]

const M6: List[Str] = [
  "DELETE FROM collector_runs WHERE at_ms < 1793571049204",
]

const M7: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS host_history_versions (
  host_id TEXT PRIMARY KEY,
  version INTEGER NOT NULL
) STRICT""",
  "INSERT OR IGNORE INTO host_history_versions (host_id, version) SELECT host_id, 0 FROM hosts",
]

const M8: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS services (
  name TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL,
  host_ids TEXT NOT NULL,
  health_url TEXT,
  unit TEXT,
  created_at_ms INTEGER NOT NULL
) STRICT""",
  r"""CREATE TABLE IF NOT EXISTS service_deployments (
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

const M10: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS rollup_pending_hours (
  host_id TEXT NOT NULL,
  hour_ms INTEGER NOT NULL,
  PRIMARY KEY (host_id, hour_ms)
) STRICT, WITHOUT ROWID""",
]

const M11: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS service_probe_results (
  service TEXT PRIMARY KEY,
  status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
  http_status INTEGER,
  latency_ms INTEGER NOT NULL CHECK (latency_ms >= 0),
  at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
  checks TEXT NOT NULL,
  reason TEXT
) STRICT""",
  r"""CREATE TABLE IF NOT EXISTS service_probe_round (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  completed_at_ms INTEGER NOT NULL
) STRICT""",
]

const M12: List[Str] = [
  r"""CREATE TABLE IF NOT EXISTS service_probe_transitions (
  service TEXT NOT NULL,
  at_ms INTEGER NOT NULL CHECK (at_ms >= 0),
  status TEXT NOT NULL CHECK (status IN ('ok', 'degraded', 'down')),
  http_status INTEGER,
  reason TEXT,
  PRIMARY KEY (service, at_ms)
) STRICT""",
]

const MIGRATIONS: List[Migration] = [
  Migration(version: 1, statements: M1),
  Migration(version: 2, statements: M2),
  Migration(version: 3, statements: M3),
  Migration(version: 4, statements: M4),
  Migration(version: 5, statements: M5),
  Migration(version: 6, statements: M6),
  Migration(version: 7, statements: M7),
  Migration(version: 8, statements: M8),
  Migration(version: 9, statements: []),
  Migration(version: 10, statements: M10),
  Migration(version: 11, statements: M11),
  Migration(version: 12, statements: M12),
  Migration(version: 13, statements: []),
  Migration(version: 14, statements: []),
  Migration(version: 15, statements: []),
  Migration(version: 16, statements: []),
]

proc has_column(db: SqliteDb, table: Str, column: Str) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, f"SELECT name FROM pragma_table_info('{table}')")?.require(List[Column])?
  Ok(rows |> any { .name == column })
}

proc add_column(db: SqliteDb, table: Str, column: Str, definition: Str) -> Result[Unit, Error] {
  guard !has_column(db, table, column)? else { return Ok(()) }
  let _ = db.execute(f"ALTER TABLE {table} ADD COLUMN {column} {definition}")?
  Ok(())
}

proc apply_alterations(db: SqliteDb, wanted_version: Int) -> Result[Unit, Error] {
  if wanted_version == 9 { let _ = add_column(db, "services", "ingest_token_hash", "TEXT")? }
  if wanted_version == 13 {
    let _ = add_column(db, "services", "expected_producers", "INTEGER CHECK (expected_producers IS NULL OR expected_producers BETWEEN 1 AND 256)")?
  }
  if wanted_version == 14 {
    let _ = add_column(db, "hosts", "collection", "TEXT")?
    let _ = add_column(db, "hosts", "last_rejected_at_ms", "INTEGER")?
    let _ = add_column(db, "services", "lifecycle", "TEXT NOT NULL DEFAULT 'continuous' CHECK (lifecycle IN ('continuous', 'finite'))")?
  }
  if wanted_version == 15 {
    let _ = add_column(db, "hosts", "retired_at_ms", "INTEGER")?
    let _ = add_column(db, "hosts", "retired_reason", "TEXT")?
    let _ = db.execute("CREATE INDEX IF NOT EXISTS hosts_active ON hosts (host_id) WHERE retired_at_ms IS NULL")?
    let _ = db.execute("CREATE INDEX IF NOT EXISTS hosts_by_retirement ON hosts (retired_at_ms, host_id) WHERE retired_at_ms IS NOT NULL")?
  }
  if wanted_version == 16 { let _ = add_column(db, "hosts", "guest_of", "TEXT")? }
  Ok(())
}

proc apply_migration(db: SqliteDb, migration: Migration, has_row: Bool) -> Result[Unit, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  for statement in migration.statements {
    let _ = db.execute(statement)?
  }
  apply_alterations(db, migration.version)?
  if has_row {
    let _ = db.execute("UPDATE schema_version SET version = ?", [migration.version])?
  } else {
    let _ = db.execute("INSERT INTO schema_version (version) VALUES (?)", [migration.version])?
  }
  db.commit()
  Ok(())
}

## Apply installation migrations up to the Node schema version 16.
export proc migrate(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER NOT NULL)")?
  let rows = sqlite.rows(db, "SELECT version FROM schema_version LIMIT 1")?.require(List[Version])?
  var has_row = !rows.is_empty()
  var current = if has_row { rows[0].version } else { 0 }
  for migration in MIGRATIONS {
    continue when migration.version <= current
    apply_migration(db, migration, has_row)?
    current = migration.version
    has_row = true
  }
  let _ = db.execute(r"""CREATE TABLE IF NOT EXISTS stats_maintenance (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  state TEXT NOT NULL CHECK (state IN ('fenced', 'importing'))
) STRICT""")?
  let _ = db.execute(r"""CREATE TABLE IF NOT EXISTS stats_import (
  table_name TEXT PRIMARY KEY,
  manifest TEXT NOT NULL,
  rows INTEGER NOT NULL
) STRICT""")?
  Ok(())
}

## Open a database, enable WAL and FULL synchronous writes, and migrate it.
export proc configure(database: Path, busy_timeout = 1s) -> Result[SqliteDb, Error] {
  let db = sqlite.open(database, mode: .Create, busy_timeout: busy_timeout)?
  let journal = db.query("PRAGMA journal_mode = WAL")?
  fail "SQLite could not enable WAL" unless journal.rows.len() == 1 and journal.rows[0][0] == "wal"
  let _ = db.execute("PRAGMA synchronous = FULL")?
  let _ = db.query("PRAGMA busy_timeout = 1000")?
  let _ = db.begin(mode: .Immediate)?
  db.commit()
  Ok(db)
}

## Read the installation schema version, or zero when none is stored.
export proc version(db: SqliteDb) -> Result[Int, Error] {
  let exists = sqlite.rows(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'schema_version'")?
  return Ok(0) when exists.is_empty()
  let rows = sqlite.rows(db, "SELECT version FROM schema_version LIMIT 1")?.require(List[Version])?
  Ok(if rows.is_empty() { 0 } else { rows[0].version })
}

## Read the installation schema version from an existing database, or zero.
export proc version_at(database: Path) -> Int {
  let db = match sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s) {
    Ok(value) => value
    Err(_) => { return 0 }
  }
  defer { let _ = db.close() }
  match version(db) {
    Ok(value) => value
    Err(_) => 0
  }
}

## Initialize a fresh installation database and close the handle.
export proc initialize(database: Path) -> Result[Unit, Error] {
  let db = configure(database)?
  defer {
    let _ = try { db.close() }
  }
  migrate(db)
}
