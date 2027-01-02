##! Scheduled database maintenance and service health probes.
use dispatch
use maintenance
use metrics
use rollups
use runtime

const DAY_MS = 86400000
const HOUR_MS = 3600000
const RAW_RETENTION_MS = 2 * DAY_MS
const MINUTE_RETENTION_MS = 7 * DAY_MS
const HOUR_RETENTION_MS = 30 * DAY_MS
const DEPLOYMENT_RETENTION_MS = 30 * DAY_MS
const PROJECT_SAMPLE_RETENTION_MS = 7 * DAY_MS
const PURGE_BATCH = 1000
const PENDING_HOURS_PER_PASS = 1000
const DEPLOYMENT_BUCKET_MS = 300000
const PROBE_TIMEOUT_MS = 2000
const MAX_PROBE_BODY = 4096
const MAX_TRANSITIONS = 200

type ProbeCheck = {name: Str, status: Str}
type ProbeBody = {status: Str, checks: List[ProbeCheck]}
type ProbeResult = {status: Str, http_status: Int?, ms: Int, at_ms: Int, checks: List[ProbeCheck], reason: Str?}
type ServiceTarget = {name: Str, health_url: Str}
type ProbeValue = {value: Float}
type LastTransition = {status: Str, http_status: Int?, reason: Str?}
type DeletedHost = {host_id: Str}
type StateRecord = {state: Str}
type HealthUrlRow = {health_url: Str?}
type Point = {metric: Str, value: Float}

proc maintenance_open(database: Path) -> Result[Bool, Error] {
  with db = sqlite.open(database, mode: .ReadOnly, busy_timeout: 1s)? {
    let rows = sqlite.rows(db, "SELECT state FROM stats_maintenance WHERE id = 1")?.require(List[StateRecord])?
    if rows.is_empty() { true } else { rows[0].state == "open" }
  }?
}

pure string_value(value: Any) -> Str? {
  match value.require(Str) {
    Ok(text) => text
    Err(_) => null
  }
}

pure integer_value(value: Any) -> Int? {
  match value.require(Int) {
    Ok(number) => number
    Err(_) => {
      match value.require(Float) {
        Ok(number) => {
          guard let whole = number.floor() else { return null }
          if whole.float() == number and whole >= -9007199254740991 and whole <= 9007199254740991 { whole } else { null }
        }
        Err(_) => null
      }
    }
  }
}

proc decode_health(text: Str, name: Str) -> ProbeBody? {
  guard let decoded = json.decode(text) else { return null }
  guard let root = decoded.require(Map[Any]) else { return null }
  let service = if "service" in root { string_value(root.get("service") ?? null) } else { null }
  let status = if "status" in root { string_value(root.get("status") ?? null) } else { null }
  guard service == name else { return null }
  guard status != null and (status == "ok" or status == "degraded" or status == "down") else { return null }
  if "release" in root {
    let release = root.get("release") ?? null
    if release != null {
      guard string_value(release) != null else { return null }
    }
  }
  if !("checks" in root) { return null }
  guard let checks_map = (root.get("checks") ?? null).require(Map[Any]) else { return null }
  let names = json.declared_keys(text, path: ["checks"]) ?? []
  var checks: List[ProbeCheck] = []
  for check_name in names {
    if check_name == "" { return null }
    if !(check_name in checks_map) { return null }
    let raw = checks_map.get(check_name) ?? null
    guard let item = raw.require(Map[Any]) else { return null }
    let item_status = if "status" in item { string_value(item.get("status") ?? null) } else { null }
    guard item_status != null and (item_status == "ok" or item_status == "degraded" or item_status == "down") else { return null }
    if "ms" in item {
      let raw_ms = item.get("ms") ?? null
      if raw_ms != null {
        guard let ms = integer_value(raw_ms) else { return null }
        if ms < 0 { return null }
      }
    }
    if "detail" in item {
      let raw_detail = item.get("detail") ?? null
      if raw_detail != null {
        guard let detail = string_value(raw_detail) else { return null }
        if detail.count_chars() > 256 { return null }
      }
    }
    if item_status != "ok" {
      checks += [ProbeCheck(name: check_name, status: item_status ?? "down")]
    }
  }
  ProbeBody(status: status ?? "down", checks: checks)
}

proc probe_service(name: Str, url: Str, now_ms: Int) [net, time, error] -> Result[ProbeResult, Error] {
  let started = time.monotonic()?
  let response = net.request({
    method: "GET", url: url, timeout: 2s, redirects: 0, redirect_limit: "return",
    max_body_bytes: MAX_PROBE_BODY + 1, truncate_body: true,
  })
  let elapsed = (time.monotonic()? - started + 500000) / 1000000
  let ms = if elapsed < 0 { 0 } else { elapsed }
  match response {
    Err(NetError.Timeout) => Ok(ProbeResult(status: "down", http_status: null, ms: ms, at_ms: now_ms, checks: [], reason: "timeout"))
    Err(_) => Ok(ProbeResult(status: "down", http_status: null, ms: ms, at_ms: now_ms, checks: [], reason: "connection error"))
    Ok(reply) => {
      let http_status = reply.status
      var body_result: ProbeBody? = null
      if http_status == 200 or http_status == 503 {
        if !reply.truncated and reply.body.len() <= MAX_PROBE_BODY {
          if let Ok(text) = reply.body.utf8() {
            body_result = decode_health(text, name)
          }
        }
      }
      var reason: Str? = null
      if http_status != 200 and http_status != 503 {
        reason = f"http {http_status}"
      } else if http_status != 200 {
        reason = f"http {http_status}"
      } else if body_result == null {
        reason = "invalid body"
      } else if body_result?.status == "down" {
        reason = "reported down"
      }
      let status = if http_status == 200 and (body_result?.status == "ok" or body_result?.status == "degraded") {
        body_result?.status ?? "down"
      } else { "down" }
      Ok(ProbeResult(status: status, http_status: http_status, ms: ms, at_ms: now_ms, checks: body_result?.checks ?? [], reason: reason))
    }
  }
}

pure json_checks(checks: List[ProbeCheck]) -> Result[Str, Error] {
  json.encode(checks)
}

proc probe_value(db: SqliteDb, owner: Str, metric: Str, bucket_ms: Int, fallback: Float) -> Result[Float, Error] {
  let rows = sqlite.rows(db, "SELECT value FROM project_samples WHERE project = ? AND metric = ? AND bucket_ms = ?", [owner, metric, bucket_ms])?.require(List[ProbeValue])?
  if rows.is_empty() { fallback } else { rows[0].value }
}

proc upsert_points(db: SqliteDb, owner: Str, bucket_ms: Int, up: Float, ms: Float, degraded: Float) -> Result[Unit, Error] {
  let points = [Point(metric: "probe.health.up", value: up), Point(metric: "probe.health.ms", value: ms), Point(metric: "probe.health.degraded", value: degraded)]
  let hour_ms = bucket_ms / HOUR_MS * HOUR_MS
  for point in points {
    let metric = point.metric
    let value = point.value
    let changed = db.execute("INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES (?, ?, ?, ?) ON CONFLICT (project, metric, bucket_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value", [owner, metric, bucket_ms, value])?
    if changed == 0 { continue }
    let aggregate = if metric.ends_with(".up") { "MIN" } else { "MAX" }
    let _ = db.execute(f"INSERT INTO project_hours (project, metric, hour_ms, value) SELECT project, metric, ?, {aggregate}(value) FROM project_samples WHERE project = ? AND metric = ? AND bucket_ms >= ? AND bucket_ms < ? GROUP BY project, metric ON CONFLICT (project, metric, hour_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value", [hour_ms, owner, metric, hour_ms, hour_ms + HOUR_MS])?
  }
  Ok(())
}

proc record_transition(db: SqliteDb, service: Str, result: ProbeResult) -> Result[Unit, Error] {
  let last = sqlite.rows(db, "SELECT status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY rowid DESC LIMIT 1", [service])?.require(List[LastTransition])?
  if !last.is_empty() and last[0].status == result.status and last[0].http_status == result.http_status and last[0].reason == result.reason {
    return Ok(())
  }
  let _ = db.execute("INSERT OR IGNORE INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES (?, ?, ?, ?, ?)", [service, result.at_ms, result.status, result.http_status, result.reason])?
  let _ = db.execute("DELETE FROM service_probe_transitions WHERE service = ? AND at_ms NOT IN (SELECT at_ms FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT ?)", [service, service, MAX_TRANSITIONS])?
  Ok(())
}

proc store_probe(db: SqliteDb, name: Str, url: Str, result: ProbeResult) -> Result[Unit, Error] {
  let rows = sqlite.rows(db, "SELECT health_url FROM services WHERE name = ?", [name])?.require(List[HealthUrlRow])?
  if rows.is_empty() or rows[0].health_url != url { return Ok(()) }
  let owner = f"service:{name}"
  let bucket_ms = result.at_ms / DEPLOYMENT_BUCKET_MS * DEPLOYMENT_BUCKET_MS
  let prior_up = probe_value(db, owner, "probe.health.up", bucket_ms, 1.0)?
  let target_up: Float = if result.status == "down" { 0.0 } else { 1.0 }
  let up: Float = if prior_up < target_up { prior_up } else { target_up }
  let prior_ms = probe_value(db, owner, "probe.health.ms", bucket_ms, 0.0)?
  let ms_value = result.ms.float()
  let ms: Float = if prior_ms > ms_value { prior_ms } else { ms_value }
  let prior_degraded = probe_value(db, owner, "probe.health.degraded", bucket_ms, 0.0)?
  let target_degraded: Float = if result.status == "degraded" { 1.0 } else { 0.0 }
  let degraded: Float = if prior_degraded > target_degraded { prior_degraded } else { target_degraded }
  upsert_points(db, owner, bucket_ms, up, ms, degraded)?
  record_transition(db, name, result)?
  let checks = json_checks(result.checks)?
  let _ = db.execute("INSERT INTO service_probe_results (service, status, http_status, latency_ms, at_ms, checks, reason) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (service) DO UPDATE SET status = excluded.status, http_status = excluded.http_status, latency_ms = excluded.latency_ms, at_ms = excluded.at_ms, checks = excluded.checks, reason = excluded.reason", [name, result.status, result.http_status, result.ms, result.at_ms, checks, result.reason])?
  Ok(())
}

## Run one service probe round, always recording its completion time when open.
export proc collect_probes(db: SqliteDb, database: Path, now_ms: Int) [net, fs, time, error] -> Result[Unit, Error] {
  guard maintenance_open(database)? else { return Ok(()) }
  let targets = sqlite.rows(db, "SELECT name, health_url FROM services WHERE health_url IS NOT NULL ORDER BY name")?.require(List[ServiceTarget])?
  var results: List[ProbeResult] = []
  var names: List[Str] = []
  var urls: List[Str] = []
  for target in targets {
    let result = probe_service(target.name, target.health_url, now_ms)?
    names += [target.name]
    urls += [target.health_url]
    results += [result]
  }
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  for i in range(results.len()) {
    store_probe(db, names[i], urls[i], results[i])?
  }
  let _ = db.execute("INSERT INTO service_probe_round (id, completed_at_ms) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET completed_at_ms = excluded.completed_at_ms", [now_ms])?
  db.commit()
  Ok(())
}

proc bump_history(db: SqliteDb, host_id: Str) -> Result[Unit, Error] {
  let _ = db.execute("INSERT INTO host_history_versions (host_id, version) VALUES (?, 1) ON CONFLICT(host_id) DO UPDATE SET version = version + 1", [host_id])?
  Ok(())
}

proc touch_deleted(db: SqliteDb, table: Str, predicate: Str, cutoff: Int, limit: Int) -> Result[List[Str], Error] {
  let rows = sqlite.rows(db, f"SELECT DISTINCT host_id FROM {table} WHERE {predicate} LIMIT ?", [cutoff, limit])?.require(List[DeletedHost])?
  if rows.is_empty() { return Ok([]) }
  let subquery = f"SELECT rowid FROM {table} WHERE {predicate} LIMIT ?"
  let _ = db.execute(f"DELETE FROM {table} WHERE rowid IN ({subquery})", [cutoff, limit])?
  Ok([row.host_id for row in rows])
}

proc finalize_pending(db: SqliteDb) -> Result[Int, Error] {
  rollups.finalize_hours(db, null)
}

## Run hour finalization, retention and observation retention once.
export proc retain(db: SqliteDb, database: Path, now_ms: Int) [fs, error] -> Result[Unit, Error] {
  guard maintenance_open(database)? else { return Ok(()) }
  match try {
    let cutoff = now_ms - DEPLOYMENT_RETENTION_MS
    let _ = db.execute("DELETE FROM service_deployments WHERE rowid IN (SELECT rowid FROM service_deployments WHERE at_ms < ? LIMIT ?)", [cutoff, PURGE_BATCH])?
  } {
    Ok(_) => {}
    Err(_) => { eprint --flush r"""{"event":"deployment_retention_failed"}""" }
  }
  match try {
    let cutoff = now_ms - MINUTE_RETENTION_MS
    let _ = db.execute("DELETE FROM service_probe_transitions WHERE rowid IN (SELECT t.rowid FROM service_probe_transitions t WHERE t.at_ms < ? AND t.at_ms < (SELECT MAX(u.at_ms) FROM service_probe_transitions u WHERE u.service = t.service AND u.at_ms <= ?) LIMIT ?)", [cutoff, cutoff, PURGE_BATCH])?
  } {
    Ok(_) => {}
    Err(_) => { eprint --flush r"""{"event":"deployment_retention_failed"}""" }
  }
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { db.rollback() } }
  let finalized = finalize_pending(db)?
  var affected: List[Str] = []
  let raw_cutoff = now_ms - RAW_RETENTION_MS
  affected += touch_deleted(db, "samples", "received_at_ms < ?", raw_cutoff, PURGE_BATCH)?
  if finalized < PENDING_HOURS_PER_PASS {
    let minute_cutoff = now_ms - MINUTE_RETENTION_MS
    affected += touch_deleted(db, "rollups", "resolution = '1m' AND bucket_ms < ?", minute_cutoff, PURGE_BATCH)?
  }
  let hour_cutoff = now_ms - HOUR_RETENTION_MS
  affected += touch_deleted(db, "rollups", "resolution = '1h' AND bucket_ms < ?", hour_cutoff, PURGE_BATCH)?
  var touched: Set[Str] = set.empty()
  for host_id in affected {
    if !(host_id in touched) {
      touched = touched.add(host_id)
      bump_history(db, host_id)?
    }
  }
  let _ = db.execute("DELETE FROM project_samples WHERE (project, metric, bucket_ms) IN (SELECT project, metric, bucket_ms FROM project_samples WHERE bucket_ms < ? LIMIT ?)", [now_ms - PROJECT_SAMPLE_RETENTION_MS, PURGE_BATCH])?
  let _ = db.execute("DELETE FROM project_hours WHERE (project, metric, hour_ms) IN (SELECT project, metric, hour_ms FROM project_hours WHERE hour_ms < ? LIMIT ?)", [now_ms - HOUR_RETENTION_MS, PURGE_BATCH])?
  db.commit()
  let _ = dispatch.retain_observations(database, now_ms)?
  Ok(())
}

## Run a truncating checkpoint and publish its counters to the runtime snapshot.
export proc checkpoint(state_path: Path, database: Path, metrics_database: Path, installation: SqliteDb, metric_store: SqliteDb) -> Result[Unit, Error] {
  let result = metrics.checkpoint(installation)?
  with file = fs.open_file(state_path)? {
    with map = fs.map_shared(file, runtime.STATE_BYTES)? {
      runtime.set_checkpoint(map, result.busy, result.log, result.checkpointed)?
    }
  }
  let _ = metrics.checkpoint(metric_store)?
  Ok(())
}

## Record one native runtime sample in the metrics database.
export proc sample(state_path: Path, database: Path, metrics_database: Path, metric_store: SqliteDb, identity: runtime.Identity, start_time_ms: Int, state: metrics.RecordState) [fs, env, process, time, io, error] -> Result[metrics.RecordState, Error] {
  let payload = runtime.sample_payload_json(state_path, database, metrics_database, identity, start_time_ms)?
  let at_ms = time.now()
  metrics.record(metric_store, at_ms, payload, state)
}
