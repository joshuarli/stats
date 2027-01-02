##! Service health probe decisions, storage, and transition history.
use maintenance
use transport

const SERVICE_PROBE_NAME = "health"
const DEPLOYMENT_BUCKET_MS = 300000
const HOUR_MS = 3600000
const MAX_PROBE_TRANSITIONS = 200
const PROBE_TRANSITION_RETENTION_MS = 604800000

## One non-ok check reported by a service health endpoint.
export type Check = {name: Str, status: Str}
## Decoded health body.
export type DecodedHealth = {status: Str, checks: List[Check]}
## A completed or failed probe observation in milliseconds.
export type Observation = {httpStatus: Int?, body: Bytes?, complete: Bool, failure: Str?}
## A service health probe result ready for storage.
export type ProbeResult = {status: Str, httpStatus: Int?, ms: Int, atMs: Int, checks: List[Check], reason: Str?}
## One probed target and its result.
export type Observed = {name: Str, url: Str, result: ProbeResult}
## Stored probe result row.
export type HealthRow = {status: Str, http_status: Int?, latency_ms: Int, at_ms: Int, checks: Str, reason: Str?}
type ServiceTarget = {name: Str, health_url: Str?}
type ServiceRow = {name: Str, host_ids: Str, health_url: Str?, expected_producers: Int?, lifecycle: Str}
type MetricRow = {metric: Str, value: Float}
type TransitionRow = {status: Str, http_status: Int?, reason: Str?}
type StateRow = {state: Str}

## Owner project name for one service's probe metrics.
export pure service_probe_owner(name: Str) -> Str {
  f"service:{name}"
}

pure status_valid(value: Str) -> Bool {
  value == "ok" or value == "degraded" or value == "down"
}

pure integral(value: Any) -> Int? {
  if let Ok(integer) = value.require(Int) { return integer }
  if let Ok(decimal) = value.require(Float) {
    guard let whole = decimal.floor() else { return null }
    if whole.float() != decimal { return null }
    return whole
  }
  null
}

## Decode a service health body, matching decodeHealthBody's checks.
export pure decode_health(value: Any, name: Str, order: List[Str]?) -> DecodedHealth? {
  guard let row = value.require(Map[Any]) else { return null }
  guard let service_raw = row.get("service") else { return null }
  guard let service = service_raw.require(Str) else { return null }
  if service != name { return null }
  guard let status_raw = row.get("status") else { return null }
  guard let status = status_raw.require(Str) else { return null }
  if !status_valid(status) { return null }
  if "release" in row {
    guard let release_raw = row.get("release") else { return null }
    guard let _ = release_raw.require(Str) else { return null }
  }
  guard "checks" in row else { return null }
  guard let checks_raw = row.get("checks") else { return null }
  guard let checks_map = checks_raw.require(Map[Any]) else { return null }
  let names = order ?? checks_map.keys()
  var checks: List[Check] = []
  for check_name in names {
    if check_name == "" { return null }
    guard let item_raw = checks_map.get(check_name) else { return null }
    guard let item = item_raw.require(Map[Any]) else { return null }
    guard let item_status_raw = item.get("status") else { return null }
    guard let item_status = item_status_raw.require(Str) else { return null }
    if !status_valid(item_status) { return null }
    if "ms" in item {
      guard let ms_raw = item.get("ms") else { return null }
      guard let raw = integral(ms_raw) else { return null }
      if raw < 0 { return null }
    }
    if "detail" in item {
      guard let detail_raw = item.get("detail") else { return null }
      guard let detail = detail_raw.require(Str) else { return null }
      if detail.count_chars() > 256 { return null }
    }
    if item_status != "ok" {
      checks += [Check(name: check_name, status: item_status)]
    }
  }
  DecodedHealth(status:, checks:)
}

## Decode health JSON from a bounded response body.
export pure decode_health_text(text: Str, name: Str) -> DecodedHealth? {
  guard let parsed = json.decode(text) else { return null }
  let names: List[Str]? = match json.declared_keys(text, path: ["checks"]) {
    Ok(found) => found
    Err(_) => null
  }
  decode_health(parsed, name, names)
}

pure body_text(body: Bytes?) -> Str {
  guard let data = body else { return "" }
  match data.utf8() {
    Ok(value) => value
    Err(_) => ""
  }
}

## Decide one probe result from the HTTP observation and elapsed time.
export pure evaluate_probe(name: Str, observation: Observation, elapsed_ms: Int, at_ms: Int) -> ProbeResult {
  let http_status = observation.httpStatus
  var result: DecodedHealth? = null
  var reason: Str? = null
  if let failure = observation.failure {
    reason = failure
  } else if let status = http_status {
    if status != 200 and status != 503 {
      reason = f"http {status}"
    } else if !observation.complete or observation.body == null {
      reason = if status == 200 { "invalid body" } else { f"http {status}" }
    } else {
      let decoded = decode_health_text(body_text(observation.body), name)
      result = decoded
      if status != 200 {
        reason = f"http {status}"
      } else if decoded == null {
        reason = "invalid body"
      } else if decoded?.status == "down" {
        reason = "reported down"
      }
    }
  } else {
    reason = "connection error"
  }
  var final_status = "down"
  if http_status == 200 {
    if let value = result {
      if value.status == "ok" or value.status == "degraded" { final_status = value.status }
    }
  }
  let checks = if let value = result { value.checks } else { [] }
  let rounded = if elapsed_ms < 0 { 0 } else { elapsed_ms }
  ProbeResult(status: final_status, httpStatus: http_status, ms: rounded, atMs: at_ms, checks:, reason:)
}

# Classify a transport failure as a timeout or a connection error.
pure failure_reason(error: Error) -> Str {
  match error {
    NetError.Timeout {..} => "timeout"
    NetError.ConnectTimeout {..} => "timeout"
    else => "connection error"
  }
}

## Probe one health URL and return the decision to record.
export proc probe_service(name: Str, url: Str, now_ms: Int) -> Result[ProbeResult, Error] {
  let started = time.monotonic()?
  let request = {url: url, method: "GET", redirects: 0, redirect_limit: "return", timeout: 2s, fail_status: false, max_body_bytes: 4097, truncate_body: true}
  let outcome = net.request(request)
  let elapsed_ns = time.monotonic()? - started
  let elapsed_ms = (elapsed_ns + 500000) / 1000000
  let observation = match outcome {
    Ok(response) => {
      let complete = !response.truncated and response.body.len() <= 4096
      Observation(httpStatus: response.status, body: response.body, complete:, failure: null)
    }
    Err(error) => Observation(httpStatus: null, body: null, complete: false, failure: failure_reason(error))
  }
  Ok(evaluate_probe(name, observation, elapsed_ms, now_ms))
}

proc maintenance_open(db: SqliteDb) -> Result[Bool, Error] {
  let rows = sqlite.rows(db, "SELECT state FROM stats_maintenance WHERE id = 1")?.require(List[StateRow])?
  Ok(rows.is_empty())
}

proc affected(db: SqliteDb, sql: Str, params: List[Union[Int, Float, Str, Bytes, Bool]?]) -> Result[Int, Error] {
  let result = db.query(sql + " RETURNING 1", params)?
  Ok(result.rows.len())
}

pure previous_value(rows: List[MetricRow], metric: Str, fallback: Float) -> Float {
  var found = fallback
  for row in rows {
    if row.metric == metric { found = row.value }
  }
  found
}

pure checks_json(checks: List[Check]) -> Result[Str, Error] {
  let items = collect {
    for check in checks {
      yield f"{{\"name\":{json.encode(check.name)?},\"status\":{json.encode(check.status)?}}}"
    }
  }
  Ok("[" + items.join(",") + "]")
}

proc upsert_point(db: SqliteDb, owner: Str, metric: Str, bucket_ms: Int, value: Float) -> Result[Unit, Error] {
  let changed = affected(db, "INSERT INTO project_samples (project, metric, bucket_ms, value) VALUES (?, ?, ?, ?) ON CONFLICT (project, metric, bucket_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value", [owner, metric, bucket_ms, value])?
  if changed == 0 { return }
  let hour_ms = bucket_ms / HOUR_MS * HOUR_MS
  let aggregate = if metric.ends_with(".up") { "MIN" } else { "MAX" }
  let _ = db.execute(
    f"INSERT INTO project_hours (project, metric, hour_ms, value) SELECT project, metric, ?, {aggregate}(value) FROM project_samples WHERE project = ? AND metric = ? AND bucket_ms >= ? AND bucket_ms < ? GROUP BY project, metric ON CONFLICT (project, metric, hour_ms) DO UPDATE SET value = excluded.value WHERE value <> excluded.value",
    [hour_ms, owner, metric, hour_ms, hour_ms + HOUR_MS],
  )?
}

proc record_transition(db: SqliteDb, service: Str, result: ProbeResult) -> Result[Unit, Error] {
  let last = sqlite.rows(db, "SELECT status, http_status, reason FROM service_probe_transitions WHERE service = ? ORDER BY rowid DESC LIMIT 1", [service])?.require(List[TransitionRow])?
  if !last.is_empty() {
    let item = last[0]
    if item.status == result.status and item.http_status == result.httpStatus and item.reason == result.reason {
      return
    }
  }
  let _ = db.execute("INSERT OR IGNORE INTO service_probe_transitions (service, at_ms, status, http_status, reason) VALUES (?, ?, ?, ?, ?)", [service, result.atMs, result.status, result.httpStatus, result.reason])?
  let _ = db.execute(
    "DELETE FROM service_probe_transitions WHERE service = ? AND at_ms NOT IN (SELECT at_ms FROM service_probe_transitions WHERE service = ? ORDER BY at_ms DESC LIMIT ?)",
    [service, service, MAX_PROBE_TRANSITIONS],
  )?
}

## Store a round of probe results in one transaction, matching collectServiceProbes.
export proc record_results(db: SqliteDb, entries: List[Observed], now_ms: Int) -> Result[Int, Error] {
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  if !maintenance_open(db)? { db.commit(); return Ok(0) }
  var recorded = 0
  let bucket_ms = now_ms / DEPLOYMENT_BUCKET_MS * DEPLOYMENT_BUCKET_MS
  let prefix = f"probe.{SERVICE_PROBE_NAME}"
  for entry in entries {
    let services = sqlite.rows(db, "SELECT name, host_ids, health_url, expected_producers, lifecycle FROM services WHERE name = ?", [entry.name])?.require(List[ServiceRow])?
    if services.is_empty() { continue }
    let service = services[0]
    if service.health_url != entry.url { continue }
    let owner = service_probe_owner(entry.name)
    let previous = sqlite.rows(db, "SELECT metric, value FROM project_samples WHERE project = ? AND bucket_ms = ?", [owner, bucket_ms])?.require(List[MetricRow])?
    let up = previous_value(previous, f"{prefix}.up", 1.0)
    let slow = previous_value(previous, f"{prefix}.ms", 0.0)
    let degraded = previous_value(previous, f"{prefix}.degraded", 0.0)
    let up_value = if up < (if entry.result.status == "down" { 0.0 } else { 1.0 }) { up } else { if entry.result.status == "down" { 0.0 } else { 1.0 } }
    let ms_value = if slow > entry.result.ms.float() { slow } else { entry.result.ms.float() }
    let degraded_value = if degraded > (if entry.result.status == "degraded" { 1.0 } else { 0.0 }) { degraded } else { if entry.result.status == "degraded" { 1.0 } else { 0.0 } }
    upsert_point(db, owner, f"{prefix}.up", bucket_ms, up_value)?
    upsert_point(db, owner, f"{prefix}.ms", bucket_ms, ms_value)?
    upsert_point(db, owner, f"{prefix}.degraded", bucket_ms, degraded_value)?
    record_transition(db, entry.name, entry.result)?
    let _ = db.execute(
      "INSERT INTO service_probe_results (service, status, http_status, latency_ms, at_ms, checks, reason) VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (service) DO UPDATE SET status = excluded.status, http_status = excluded.http_status, latency_ms = excluded.latency_ms, at_ms = excluded.at_ms, checks = excluded.checks, reason = excluded.reason",
      [entry.name, entry.result.status, entry.result.httpStatus, entry.result.ms, entry.result.atMs, checks_json(entry.result.checks)?, entry.result.reason],
    )?
    recorded += 1
  }
  let _ = db.execute("INSERT INTO service_probe_round (id, completed_at_ms) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET completed_at_ms = excluded.completed_at_ms", [now_ms])?
  db.commit()
  Ok(recorded)
}

## Probe every service with a health URL and store one round.
export proc collect(db: SqliteDb, now_ms: Int) -> Result[Int, Error] {
  db.begin()
  defer { if db.in_transaction() { let _ = db.rollback() } }
  if !maintenance_open(db)? { return Ok(0) }
  let targets = sqlite.rows(db, "SELECT name, health_url FROM services ORDER BY name")?.require(List[ServiceTarget])?
  db.commit()
  let entries = targets |> where .health_url != null |> par-map(jobs: 8) { |target|
    let url = target.health_url ?? ""
    Observed(name: target.name, url:, result: probe_service(target.name, url, now_ms)?)
  } |> collect()
  record_results(db, entries, now_ms)
}

## Drop old transitions while keeping the newest row at or before the cutoff.
export proc purge_probe_transitions(db: SqliteDb, now_ms: Int) -> Result[Int, Error] {
  let cutoff = now_ms - PROBE_TRANSITION_RETENTION_MS
  db.begin(mode: .Immediate)
  defer { if db.in_transaction() { let _ = db.rollback() } }
  maintenance.check(db, true)?
  let changed = db.execute(
    "DELETE FROM service_probe_transitions WHERE rowid IN (SELECT t.rowid FROM service_probe_transitions t WHERE t.at_ms < ? AND t.at_ms < (SELECT MAX(u.at_ms) FROM service_probe_transitions u WHERE u.service = t.service AND u.at_ms <= ?) LIMIT ?)",
    [cutoff, cutoff, 1000],
  )?
  db.commit()
  Ok(changed)
}
