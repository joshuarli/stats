##! Store schema initialization and upgrades, matching the Node release.
use observe_model
use observe_schema_sql as sql

const OCCURRENCE_COPIED_COLUMNS = "id, invocation_key, ordinal, fingerprint, observed_at, trace_id, version, has_stack, propagated, source, operation, name, message, frames"

type ColumnInfo = {name: Str}
type NameRow = {name: Str}
type SqlRow = {sql: Str?}
type NameSql = {name: Str?, sql: Str?}

## True when a table with this name exists.
export proc has_table(db: SqliteDb, name: Str) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [name])?
  Ok(!rows.is_empty())
}

proc column_names(db: SqliteDb, table: Str) -> Result[List[Str], Error] {
  let rows = sqlite.rows(db, f"PRAGMA table_info({table})")?.require(List[ColumnInfo])?
  var names: List[Str] = []
  for row in rows { names += [row.name] }
  Ok(names)
}

proc initialize_maintenance(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute(sql.MAINTENANCE_CREATE)?
  let _ = db.execute(sql.IMPORT_CREATE)?
  Ok(())
}

proc upgrade_occurrence_sources(db: SqliteDb) -> Result[Unit, Error] {
  let rows = sqlite.rows(db, "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'observe_occurrences'")?.require(List[SqlRow])?
  if rows.is_empty() { return Ok(()) }
  let text = rows[0].sql ?? ""
  if sql.OCCURRENCE_SOURCE_CHECK in text { return Ok(()) }
  let next_create = sql.OCCURRENCE_CREATE.replace("CREATE TABLE IF NOT EXISTS observe_occurrences (", with: "CREATE TABLE IF NOT EXISTS observe_occurrences_next (")
  let _ = db.execute(next_create)?
  let _ = db.execute(f"INSERT INTO observe_occurrences_next ({OCCURRENCE_COPIED_COLUMNS}) SELECT {OCCURRENCE_COPIED_COLUMNS} FROM observe_occurrences")?
  let _ = db.execute("DROP TABLE observe_occurrences")?
  let _ = db.execute("ALTER TABLE observe_occurrences_next RENAME TO observe_occurrences")?
  for statement in sql.OCCURRENCE_INDEXES { let _ = db.execute(statement)? }
  Ok(())
}

proc create_projection(db: SqliteDb) -> Result[Unit, Error] {
  if has_table(db, "observe_application_projection")? { return Ok(()) }
  let _ = db.execute(sql.PROJECTION_CREATE)?
  let _ = db.execute(sql.PROJECTION_BACKFILL)?
  Ok(())
}

proc create_rollups(db: SqliteDb) -> Result[Unit, Error] {
  if has_table(db, "observe_application_rollups")? { return Ok(()) }
  let _ = db.execute(sql.ROLLUP_CREATE)?
  let _ = db.execute(sql.ROLLUP_BACKFILL_SECOND_SQL)?
  let _ = db.execute(sql.ROLLUP_BACKFILL_MINUTE_SQL)?
  Ok(())
}

proc create_frame_digests(db: SqliteDb) -> Result[Unit, Error] {
  let present = sqlite.rows(db, "SELECT 1 FROM sqlite_master WHERE name IN (?, ?, ?)", ["observe_frame_digests", "observe_frame_digest_insert", "observe_frame_digest_delete"])?
  let trigger_rows = sqlite.rows(db, "SELECT sql FROM sqlite_master WHERE type = 'trigger' AND name = ?", ["observe_frame_digest_insert"])?.require(List[SqlRow])?
  let current = !trigger_rows.is_empty() and ("AS cancelled" in (trigger_rows[0].sql ?? ""))
  if present.len() == 3 and current { return Ok(()) }
  let _ = db.execute(sql.DROP_FRAME_DIGEST_INSERT)?
  let _ = db.execute(sql.DROP_FRAME_DIGEST_DELETE)?
  let _ = db.execute(sql.DROP_FRAME_DIGESTS)?
  let _ = db.execute(sql.FRAME_DIGEST_CREATE)?
  let _ = db.execute(sql.FRAME_DIGEST_INSERT_TRIGGER)?
  let _ = db.execute(sql.FRAME_DIGEST_DELETE_TRIGGER)?
  let _ = db.execute(sql.FRAME_DIGEST_BACKFILL)?
  Ok(())
}

proc create_retention(db: SqliteDb) -> Result[Unit, Error] {
  let _ = db.execute(sql.RETENTION_CREATE)?
  let _ = db.execute(sql.RETENTION_BACKFILL)?
  for name in ["observe_projection_insert", "observe_projection_delete", "observe_projection_update", "observe_rollup_insert", "observe_rollup_delete"] {
    let _ = db.execute(f"DROP TRIGGER IF EXISTS {name}")?
  }
  let _ = db.execute(sql.PROJECTION_INSERT_TRIGGER)?
  let _ = db.execute(sql.PROJECTION_DELETE_TRIGGER)?
  let _ = db.execute(sql.EXTERNAL_IMMUTABLE_TRIGGER)?
  let _ = db.execute(sql.ROLLUP_INSERT_TRIGGER)?
  let _ = db.execute(sql.ROLLUP_DELETE_TRIGGER)?
  let _ = db.execute(sql.RETENTION_INSERT_TRIGGER)?
  let _ = db.execute(sql.RETENTION_DELETE_TRIGGER)?
  Ok(())
}

proc upgrade_application_state(db: SqliteDb) -> Result[Unit, Error] {
  initialize_maintenance(db)?
  create_projection(db)?
  create_rollups(db)?
  create_frame_digests(db)?
  if !has_table(db, "observe_external_retention")? { create_retention(db)? }
  let _ = db.execute(sql.DROP_COVERING_INDEX)?
  Ok(())
}

## Creates every observe table, index and trigger, upgrading older stores in one transaction.
export proc initialize_store(db: SqliteDb) -> Result[Unit, Error] {
  let evidence_existed = has_table(db, "observe_event_evidence")?
  let _ = db.execute("BEGIN IMMEDIATE")?
  defer {
    match db.in_transaction() {
      Ok(active) => if active { let _ = db.rollback() }
      Err(_) => {}
    }
  }
  for statement in sql.SCHEMA_STATEMENTS { let _ = db.execute(statement)? }
  upgrade_occurrence_sources(db)?
  var columns = column_names(db, "observe_issues")?
  if !("resolved_at" in columns) {
    let _ = db.execute(sql.ALTER_ISSUES_RESOLVED)?
  }
  columns = column_names(db, "observe_issues")?
  if !("occurrence_total" in columns) {
    let _ = db.execute(sql.ALTER_ISSUES_OCCURRENCE_TOTAL)?
    let _ = db.execute(sql.ALTER_ISSUES_FIRST_SEEN)?
    let _ = db.execute(sql.ALTER_ISSUES_LAST_SEEN)?
    let _ = db.execute(sql.ALTER_ISSUES_COUNTS_EXACT)?
    let _ = db.execute(sql.UPDATE_ISSUES_COUNTS)?
  }
  upgrade_application_state(db)?
  if !evidence_existed {
    let _ = db.execute(sql.EVIDENCE_BACKFILL)?
  }
  let _ = db.execute(sql.EVIDENCE_INSERT_TRIGGER)?
  let _ = db.execute("COMMIT")?
  Ok(())
}
