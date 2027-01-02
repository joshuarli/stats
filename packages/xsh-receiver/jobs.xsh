##! Schedulable retention, hour finalization, and probe cadence jobs.
use alarm_state
use maintenance
use probes
use rollups

const RETENTION_BACKLOG_ROWS = 1000
const PENDING_HOURS_PER_PASS = 1000
const DEPLOYMENT_RETENTION_MS = 2592000000
const RAW_RETENTION_MS = 172800000
const MINUTE_RETENTION_MS = 604800000
const HOUR_RETENTION_MS = 2592000000
const MINUTE_MS = 60000

type HostIdRow = {host_id: Str}
type StateRow = {state: Str}
type Deleted = {raw: Int, minute: Int, hour: Int, project: Int, pendingHours: Int}

## What one retention pass deleted and when the next one is due.
export type RetentionReport = {ran: Bool, expired: Int, backlog: Int, pendingHours: Int, raw: Int, minute: Int, hour: Int, projectSamples: Int, projectHours: Int, nextAtMs: Int?}

## Next minute boundary at which a probe round runs.
export pure next_probe_at_ms(now_ms: Int) -> Int {
  let floor_minute = if now_ms >= 0 { now_ms / MINUTE_MS } else { 0 - ((0 - now_ms + MINUTE_MS - 1) / MINUTE_MS) }
  (floor_minute + 1) * MINUTE_MS
}

## Delay before the next retention pass after deleting rows.
export pure retention_delay_ms(deleted: Deleted) -> Int {
  var maximum = 0
  for count in [deleted.raw, deleted.minute, deleted.hour, deleted.project, deleted.pendingHours] {
    if count > maximum { maximum = count }
  }
  if maximum >= RETENTION_BACKLOG_ROWS { 60000 } else { 600000 }
}

## Finalize every pending hour across hosts in one transaction.
export proc finalize_hours_job(db: SqliteDb, host_id: Str? = null) -> Result[Int, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let count = rollups.finalize_hours(db, host_id)?
  db.commit()
  Ok(count)
}

proc maintenance_state(db: SqliteDb) -> Result[Str, Error] {
  let rows = sqlite.rows(db, "SELECT state FROM stats_maintenance WHERE id = 1")?.require(List[StateRow])?
  if rows.is_empty() { "open" } else { rows[0].state }
}

proc touch_hosts(db: SqliteDb, host_ids: List[Str]) -> Result[Unit, Error] {
  for host_id in host_ids |> unique-by . |> sort() {
    let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES (?, 1) ON CONFLICT(host_id) DO UPDATE SET version = version + 1", [host_id])?
  }
}

proc expire_hosts(db: SqliteDb, sql: Str, params: List[Union[Int, Float, Str, Bytes, Bool]?]) -> Result[List[Str], Error] {
  let result = db.query(sql + " RETURNING host_id", params)?
  [row[0].require(Str)? for row in result.rows]
}

## Purge expired service deployments in bounded batches.
export proc purge_service_deployments(db: SqliteDb, now_ms: Int) -> Result[Int, Error] {
  let cutoff = now_ms - DEPLOYMENT_RETENTION_MS
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let changed = db.execute("DELETE FROM service_deployments WHERE rowid IN (SELECT rowid FROM service_deployments WHERE at_ms < ? LIMIT 1000)", [cutoff])?
  db.commit()
  Ok(changed)
}

proc record_alarm(db: SqliteDb, at_ms: Int?) {
  match alarm_state.write(db, at_ms) {
    Ok(_) => {}
    Err(_) => {}
  }
}

## Run one maintenance alarm: deployment and probe expiry, pending hours, and row retention.
export proc alarm(db: SqliteDb, now_ms: Int) -> Result[RetentionReport, Error] {
  if maintenance_state(db)? != "open" {
    record_alarm(db, null)
    return Ok(RetentionReport(ran: false, expired: 0, backlog: 0, pendingHours: 0, raw: 0, minute: 0, hour: 0, projectSamples: 0, projectHours: 0, nextAtMs: null))
  }
  let _ = purge_service_deployments(db, now_ms)?
  let _ = probes.purge_probe_transitions(db, now_ms)?

  var finalized = 0
  var finalize_failure: Str? = null
  match rollups.finalize_hours_isolated(db, null) {
    Ok(outcome) => {
      finalized = outcome.processed
      finalize_failure = outcome.failure
    }
    Err(problem) => { finalize_failure = problem.message }
  }

  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  let raw_cutoff = now_ms - RAW_RETENTION_MS
  let minute_cutoff = now_ms - MINUTE_RETENTION_MS
  let hour_cutoff = now_ms - HOUR_RETENTION_MS
  let samples = expire_hosts(db, "DELETE FROM samples WHERE rowid IN (SELECT rowid FROM samples WHERE received_at_ms < ? LIMIT 1000)", [raw_cutoff])?
  let minutes = if finalized >= PENDING_HOURS_PER_PASS {
    []
  } else {
    expire_hosts(db, "DELETE FROM rollups WHERE rowid IN (SELECT rowid FROM rollups WHERE resolution = '1m' AND bucket_ms < ? LIMIT 1000)", [minute_cutoff])?
  }
  let hours = expire_hosts(db, "DELETE FROM rollups WHERE rowid IN (SELECT rowid FROM rollups WHERE resolution = '1h' AND bucket_ms < ? LIMIT 1000)", [hour_cutoff])?
  touch_hosts(db, [@samples, @minutes, @hours])?

  let project_samples_result = db.query("DELETE FROM project_samples WHERE (project, metric, bucket_ms) IN (SELECT project, metric, bucket_ms FROM project_samples WHERE bucket_ms < ? LIMIT 1000) RETURNING 1", [minute_cutoff])?
  let project_hours_result = db.query("DELETE FROM project_hours WHERE (project, metric, hour_ms) IN (SELECT project, metric, hour_ms FROM project_hours WHERE hour_ms < ? LIMIT 1000) RETURNING 1", [hour_cutoff])?
  let project_samples = project_samples_result.rows.len()
  let project_hours = project_hours_result.rows.len()
  db.commit()

  let raw_count = samples.len()
  let minute_count = minutes.len()
  let hour_count = hours.len()
  let project_count = if project_samples > project_hours { project_samples } else { project_hours }
  let expired = raw_count + minute_count + hour_count + project_samples + project_hours
  var backlog = 0
  for count in [raw_count, minute_count, hour_count, project_samples, project_hours] {
    if count >= RETENTION_BACKLOG_ROWS { backlog += 1 }
  }
  let delay = retention_delay_ms({raw: raw_count, minute: minute_count, hour: hour_count, project: project_count, pendingHours: finalized})
  let report = RetentionReport(ran: true, expired:, backlog:, pendingHours: finalized, raw: raw_count, minute: minute_count, hour: hour_count, projectSamples: project_samples, projectHours: project_hours, nextAtMs: now_ms + delay)
  if let problem = finalize_failure {
    record_alarm(db, now_ms + 60000)
    fail problem
  }
  record_alarm(db, report.nextAtMs)
  Ok(report)
}
